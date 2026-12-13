import Foundation
import CoreData
import CloudKit

/// A change of a saved synchronizable object. It's read on the queue of the object's context, so it can be handled anywhere.
/// Its record id and zone are looked up later, on the synchronizer's queue, see `setUpdates(for:)`.
struct SDSObjectChange: Sendable {
    /// The URI of the object's ID.
    let localId: String
    /// See `SDSSynchronizableContainer.sharableRootLocalId`.
    let sharableRootLocalId: String?
    let entityName: String
    var changedKeys: [String]
    /// The record name the object's identity gives it, if its entity has one. See `SDSConfiguration.Entity.sync`.
    var identityRecordName: String? = nil
    /// Whether an identity value changed, so the object is moved to the record of its new identity.
    var identityChanged = false
    /// Every synchronized key, uploaded when the object is moved to another record, or doesn't have one yet.
    var allKeys: [String] = []
    /// The URIs of the objects the object referenced before its relationships changed, see `CloudKitUpdate.previousReferences`.
    var previousReferenceLocalIds: [String] = []
    /// The names of records the object's record references in iCloud, whose objects have other records now, e.g. one a
    /// download replaced, see `CloudKitUpdate.previousReferences`.
    var previousReferenceRecordIds: [String] = []
}

/// A deletion of a synchronizable object, read while the object can still be read, when its save starts. It's stored once
/// it's saved, as it can still be discarded before, e.g. by a rollback, see `contextSaved`.
struct SDSObjectDeletion: Sendable {
    /// The URI of the object's ID.
    let localId: String
    /// See `SDSSynchronizableContainer.sharableRootLocalId`.
    let sharableRootLocalId: String?
    let isSharable: Bool
}

extension SDSSynchronizer {
    
    func setupNotifications() {
        NotificationCenter.default.addObserver(self, selector: #selector(contextWillSave(_:)), name: .NSManagedObjectContextWillSave, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(contextChangedWhileSaving(_:)), name: .NSManagedObjectContextObjectsDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(contextSaved(_:)), name: .NSManagedObjectContextDidSave, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(accountChanged(_:)), name: .CKAccountChanged, object: nil)
    }

    /// The account is checked again with the next synchronization, which starts over if it's another one, see `checkLoggedIntoIcloud()`.
    /// A running synchronization ends at its next step, as it could otherwise upload to or download from another account
    /// with the data of the previous one, see `checkNotStopped()`. Also while stopped, so `start()` checks the account.
    @objc func accountChanged(_ notification: Notification) {
        noteAccountChange()
        Task {
            await viewModel.set(loggedIntoiCloud: false)
            startSync()
        }
    }
    
    /// Checks whether the notification is valid and has user info.
    func userInfo(from validNotification: Notification) -> [AnyHashable : Any]? {
        guard
            let context = validNotification.object as? NSManagedObjectContext,
            context.persistentStoreCoordinator == observedStore,
            context != self.observedUpdateContext,
            let userInfo = validNotification.userInfo
        else { return nil }
        
        return userInfo
    }
    
    /// Changes are stored once they're saved, see `contextSaved`. The keys are read from what is being saved, rather than
    /// when changes are made: uploads read the values from the store, and changes that are discarded, e.g. by a rollback,
    /// an undo or a child context that isn't saved, would otherwise be uploaded with the store's values, over newer ones of
    /// other devices, and keep the downloaded values of those keys from being stored meanwhile.
    @objc func contextWillSave(_ notification: Notification) {
        guard
            let context = notification.object as? NSManagedObjectContext,
            context.persistentStoreCoordinator == observedStore,
            context != observedUpdateContext,
            // A child context only saves to its parent, whose save is handled
            context.parent == nil
        else { return }

        // Pending changes are processed first, so the changes and deletions that delete rules cascade to are included, e.g.
        // an ordered relationship that loses a deleted object
        context.processPendingChanges()
        var keys: [NSManagedObjectID: Set<String>] = [:]
        var previousReferences: [NSManagedObjectID: Set<String>] = [:]
        for object in context.updatedObjects where !object.objectID.isTemporaryID {
            guard let container = container(for: object) else { continue }
            let synchronizedKeys = Set(container.syncKeys + [container.parentKey].compactMap { $0 })
            let savedKeys = synchronizedKeys.intersection(object.changedValues().keys)
            if !savedKeys.isEmpty {
                keys[object.objectID] = savedKeys
            }
            // What the record in iCloud might still reference, as it's read from the saved values
            let relationshipKeys = savedKeys.filter { object.entity.relationshipsByName[$0] != nil }
            if !relationshipKeys.isEmpty {
                let referenced = object.committedValues(forKeys: Array(relationshipKeys)).values.flatMap { value -> [NSManagedObject] in
                    if let object = value as? NSManagedObject { return [object] }
                    if let objects = value as? NSOrderedSet { return objects.array.compactMap { $0 as? NSManagedObject } }
                    if let objects = value as? NSSet { return objects.allObjects.compactMap { $0 as? NSManagedObject } }
                    return []
                }
                let localIds = Set(referenced.filter { !$0.objectID.isTemporaryID }.map { $0.objectID.uriRepresentation().absoluteString })
                if !localIds.isEmpty {
                    previousReferences[object.objectID] = localIds
                }
            }
        }
        let token = rememberKeysBeingSaved(keys, previousReferences: previousReferences, by: context)
        // Runs once the save is over, as blocks on the context's queue run one after another. A save that failed didn't post
        // `NSManagedObjectContextDidSave`, so its keys are still there, and would keep downloaded values from being stored.
        // Contexts confined to a thread don't have a queue, and their keys expire instead.
        if context.concurrencyType.rawValue != 0 {
            let contextId = ObjectIdentifier(context)
            context.perform { [weak self] in
                self?.dropKeysOfFailedSave(token, by: contextId)
            }
        }

        // Deletions are read now, as their objects can't be read anymore once they're saved, see `contextSaved`. Only the
        // ones being saved, rather than all that are made, which can still be discarded, e.g. by a rollback.
        var deletions: [NSManagedObjectID: SDSObjectDeletion] = [:]
        for object in context.deletedObjects where !object.objectID.isTemporaryID && !wasDeletedBySynchronizer(object.objectID) {
            guard let deleted = onlyIfSyncronizable(object: object) else { continue }
            deletions[object.objectID] = SDSObjectDeletion(
                localId: object.objectID.uriRepresentation().absoluteString,
                sharableRootLocalId: deleted.sharableRootLocalId,
                isSharable: deleted is SDSSharableContainer
            )
        }
        // Downloads leave their records alone until the removals are stored, see `isDeletionPending(localId:)`
        rememberDeletionsBeingSaved(deletions, token: token, by: context)
    }
    
    /// Values can still change once a save started, e.g. in `NSManagedObject.willSave()`, which Core Data calls after
    /// `NSManagedObjectContextWillSave`, or in an app's observer of it that runs after this one's. They're saved too, so their
    /// keys are added to the ones being saved. Only while the context saves, so changes that are discarded never are.
    @objc func contextChangedWhileSaving(_ notification: Notification) {
        guard
            let context = notification.object as? NSManagedObjectContext,
            context.persistentStoreCoordinator == observedStore,
            context != observedUpdateContext,
            context.parent == nil,
            isSavingKeys(by: context),
            let updated = notification.userInfo?[NSUpdatedObjectsKey] as? Set<NSManagedObject>
        else { return }

        var keys: [NSManagedObjectID: Set<String>] = [:]
        for object in updated where !object.objectID.isTemporaryID && !object.isInserted {
            guard let container = container(for: object) else { continue }
            let synchronizedKeys = Set(container.syncKeys + [container.parentKey].compactMap { $0 })
            let changedKeys = synchronizedKeys.intersection(object.changedValues().keys)
            if !changedKeys.isEmpty {
                keys[object.objectID] = changedKeys
            }
        }
        addKeysBeingSaved(keys, by: context)
    }

    @objc func contextSaved(_ notification:Notification) {
        guard
            let savingContext = notification.object as? NSManagedObjectContext,
            // A child context only saves to its parent, whose save is handled. Its inserted objects don't have permanent IDs yet.
            savingContext.parent == nil,
            savingContext.persistentStoreCoordinator == observedStore,
            savingContext != observedUpdateContext
        else { return }
        // The keys of every save of the context that started, as saves nest, and the deletions of the objects this one deleted,
        // see `takeKeysBeingSaved(by:)`
        let saved = takeKeysBeingSaved(by: savingContext)
        let deletedByThisSave = (notification.userInfo?[NSDeletedObjectsKey] as? NSSet ?? []).compactMap { ($0 as? NSManagedObject)?.objectID }
        let readDeletions = takeDeletionsBeingSaved(by: savingContext, deleted: deletedByThisSave)
        // Forgotten only once they're stored, as blocks on `context`'s queue run in order, so a download that looks for local
        // changes finds them in one place or the other, see `CKDownloadHandler.keepLocalChanges(in:)`
        defer {
            if let token = saved?.token {
                context.perform { self.forgetSavedKeys(token) }
            }
        }
        guard let userInfo = userInfo(from: notification) else {
            finishStoringRemovals(of: Array(readDeletions.values))
            return
        }
        let savedChanges = saved?.keys ?? [:]
        let previousReferences = saved?.previousReferences ?? [:]
        // Deletions are stored once they're saved, rather than when they're made, so ones that are discarded aren't uploaded
        let configuration = self.configuration
        let deletedObjectIDs = (userInfo[NSDeletedObjectsKey] as? NSSet ?? []).compactMap { ($0 as? NSManagedObject)?.objectID }.filter { objectID in
            configuration?.entities[objectID.entity.name ?? ""] != nil && !objectID.isTemporaryID
        }
        // See `resetSyncData(beforeForgetting:)`
        guard !isForgetting else {
            finishStoringRemovals(of: Array(readDeletions.values))
            return
        }
        let deletions = deletedObjectIDs.compactMap { objectID -> SDSObjectDeletion? in
            // Read when the save started, while only the app deleted it: a download that saves before this runs can take in
            // the deletion, which then looks like the synchronizer's, see `saveObservedUpdateContext`
            if let deletion = readDeletions[objectID] {
                return deletion
            }
            guard !wasDeletedBySynchronizer(objectID) else { return nil }
            // E.g. one a validation deleted. Its parent can't be read anymore, so it's sent to the private database.
            return SDSObjectDeletion(
                localId: objectID.uriRepresentation().absoluteString,
                sharableRootLocalId: nil,
                isSharable: configuration?.entities[objectID.entity.name ?? ""]?.isSharable == true
            )
        }
        // Before the changes, so a model saved with the identity of a deleted one gets its record, see `storeUpdates`
        storeRemovals(deletions, finishing: Array(readDeletions.values))
        
        // Changes that were saved are stored again, so their saved values are uploaded too, see `contextWillSave`. Also of
        // objects this notification doesn't list, as the keys can be of a save this one is nested in, see `takeKeysBeingSaved(by:)`.
        let listedObjects = (userInfo[NSUpdatedObjectsKey] as? NSSet ?? []).compactMap { $0 as? NSManagedObject }
        // Not the ones this save deleted, which aren't marked as deleted anymore while its notification is posted
        let skippedIDs = Set(listedObjects.map(\.objectID)).union(deletedByThisSave)
        let otherObjects = savedChanges.keys.filter { !skippedIDs.contains($0) }.compactMap { objectID -> NSManagedObject? in
            // Read on the queue of the context, which is posting the notification
            guard let object = savingContext.registeredObject(for: objectID) ?? (try? savingContext.existingObject(with: objectID)) else { return nil }
            return object.isDeleted ? nil : object
        }
        var updatedChanges: [SDSObjectChange] = []
        for object in listedObjects + otherObjects {
            guard let keys = savedChanges[object.objectID], let container = container(for: object) else { continue }
            var change = identifying(SDSObjectChange(
                localId: object.objectID.uriRepresentation().absoluteString,
                sharableRootLocalId: container.sharableRootLocalId,
                entityName: object.entity.name!,
                changedKeys: Array(keys),
                allKeys: container.syncKeys + [container.parentKey].compactMap { $0 }
            ), of: container, inserted: false)
            change.previousReferenceLocalIds = Array(previousReferences[object.objectID] ?? [])
            updatedChanges.append(change)
            if change.identityChanged {
                // Their records reference the record the object moves away from until they're uploaded
                updatedChanges += referencingChanges(to: object).map { referencing in
                    var referencing = referencing
                    referencing.previousReferenceLocalIds = [change.localId]
                    return referencing
                }
            }
        }

        let insertedObjects = (userInfo[NSInsertedObjectsKey] as? NSSet ?? []).compactMap(onlyIfSyncronizable)

        // Inserted objects are handled from the contextSaved notification
        // Inserted objects only have a valid managed object id after being saved
        // Changes cannot be handled here as we do not get useful information about the properties that have changed
        // The objects belong to the context that was saved, so they are read now, while on its queue
        // They are stored right away, like other changes, and together with the saved changes of updated objects.
        // Otherwise a running upload could upload a record that references an inserted object before the object,
        // and another device that downloads in between couldn't store the record.
        let synchronizedChanges = updatedChanges + changes(of: insertedObjects, inserted: true)
        setUpdates(for: synchronizedChanges)

        // E.g. saves of models or keys that aren't synchronized don't need a synchronization
        guard !synchronizedChanges.isEmpty || !deletions.isEmpty else { return }

        // The changes are saved right away, rather than when no synchronization runs, so they aren't lost if the app
        // is terminated while one does. Blocks run on the context's queue in order, so this saves them.
        // Also while the process is about to be suspended: they only exist in memory, and would be lost if it was terminated
        // while suspended, which also loses edits and deletions the store has, as only inserts are backfilled.
        let context = self.context
        context.perform {
            do {
                try context.save(guardedBy: self.suspensionGuard, whenSuspending: .runAnyway)
            } catch {
                // The pending changes stay in the context, so they are saved with its next save
                self.logger.log("Failed to save pending changes: \(error.localizedDescription)")
            }
        }

        synchronizeAfterSave()
    }

    /// Synchronizes shortly after a save, or once the running synchronization is done.
    /// Saves meanwhile are synchronized by the same synchronization.
    private func synchronizeAfterSave() {
        startTask(at: \.saveSync) {
            // Nothing cancels this task.
            // While stopped, the changes are only saved, and the state keeps showing that synchronizing is stopped.
            let isStopped = self.isStopped
            // The state shows that a synchronization follows right away, e.g. to apps that wait for it before being suspended.
            var previousState: SDSSynchronizationViewModel.StateSnapshot?
            if !isStopped {
                guard let state = try? await self.viewModel.waitForIdle(setting: .processingSaveEvent) else {
                    self.finishTask(at: \.saveSync)
                    return
                }
                previousState = state
            }
            try? await Task.sleep(for: self.timing.saveSynchronizationDelay)

            // A running download keeps the objects it inserted unsaved in the observed update context, which mustn't be
            // saved without their records, so this waits for it to end, also while synchronizing is stopped
            try? await self.beginExclusiveActivity()

            // E.g. another process using the same synchronization data can keep the store busy, which must not crash
            if let observedUpdateContext = self.observedUpdateContext {
                observedUpdateContext.performAndWait {
                    do {
                        try self.saveObservedUpdateContext(observedUpdateContext)
                    } catch {
                        // Nothing else changes this context while no synchronization is running, so nothing of value is discarded
                        self.logger.log("Failed to save the observed update context: \(error.localizedDescription)")
                        observedUpdateContext.rollback()
                    }
                }
            }

            let context = self.context
            context.performAndWait {
                do {
                    // Pending changes, like above
                    try context.save(guardedBy: self.suspensionGuard, whenSuspending: .runAnyway)
                } catch {
                    // The pending changes stay in the context, so they are saved with its next save
                    self.logger.log("Failed to save pending changes: \(error.localizedDescription)")
                }
            }

            // Saves from now on schedule another synchronization, as the one started now might not include them
            self.finishTask(at: \.saveSync)

            if let previousState {
                // E.g. an error's retry delay isn't forgotten, which a synchronization started now has to respect
                await self.viewModel.restore(previousState)
            }
            // `start()` and `stop()` only change the state they find, which this task could have replaced meanwhile
            await self.updateStoppedState()
            self.endActivity()

            self.startSync()
        }
    }
    
    /// Has to be called on the queue of the objects' context.
    func changes(of objects: [SDSSynchronizableContainer], inserted: Bool) -> [SDSObjectChange] {
        objects.compactMap { updated in
            let parentKey = updated.parentKey
            let syncKeys = updated.syncKeys
            let keysToSync: [String]
            
            let allSyncKeys = syncKeys + [parentKey].compactMap { $0 }
            if inserted {
                // Inserted objects have all keys changed automatically
                keysToSync = allSyncKeys
                logger.log("Setting Initial Keys: \(keysToSync)")
            } else {
                // Keys that should sync are keys that have changed and are marked to sync
                let changedKeys = Array(updated.object.changedValuesForCurrentEvent().keys)
                
                keysToSync = changedKeys.filter { key -> Bool in
                    allSyncKeys.contains(key)
                }
                logger.log("Setting Update Keys: \(keysToSync)")
            }
            
            // Make sure there are keys that have changed
            guard !keysToSync.isEmpty else { return nil }

            // Callers only pass saved objects. Others don't have a record yet, see `contextSaved`.
            guard !updated.object.objectID.isTemporaryID else { return nil }

            let entityName = updated.object.entity.name!

            return identifying(SDSObjectChange(
                localId: updated.object.objectID.uriRepresentation().absoluteString,
                sharableRootLocalId: updated.sharableRootLocalId,
                entityName: entityName,
                changedKeys: keysToSync,
                allKeys: allSyncKeys
            ), of: updated, inserted: inserted)
        }
    }

    /// Adds what the identity of the object's entity, if it has one, needs to the change. Has to be called on the queue of the object's context.
    private func identifying(_ change: SDSObjectChange, of container: SDSSynchronizableContainer, inserted: Bool) -> SDSObjectChange {
        guard
            let identity = configuration?.entities[change.entityName]?.identity,
            !identity.isEmpty
        else { return change }

        var change = change
        change.identityRecordName = identityRecordName(for: container.object)
        change.identityChanged = !inserted && identity.contains(where: change.changedKeys.contains)
        change.allKeys = container.syncKeys + [container.parentKey].compactMap { $0 }
        return change
    }

    /// Changes of the objects that reference the object through synchronized relationships, so their records reference its
    /// record again once it moved to another record: as its identity changed, or it was given the record of its identity,
    /// see `CloudKitLocalEntity.adopt`. Its previous record is deleted. Has to be called on the queue of the object's context.
    func referencingChanges(to object: NSManagedObject) -> [SDSObjectChange] {
        guard
            let context = object.managedObjectContext,
            let model = context.persistentStoreCoordinator?.managedObjectModel,
            let entities = configuration?.entities
        else { return [] }

        var keysByObject: [NSManagedObject: Set<String>] = [:]
        for (entityName, entity) in entities {
            guard let description = model.entitiesByName[entityName] else { continue }
            for key in entity.syncedProperties + [entity.parentKey].compactMap({ $0 }) {
                guard
                    let relationship = description.relationshipsByName[key],
                    let destination = relationship.destinationEntity,
                    object.entity.isKindOf(entity: destination)
                else { continue }

                let request = NSFetchRequest<NSManagedObject>(entityName: entityName)
                // Subentities are fetched with their own configurations
                request.includesSubentities = false
                request.predicate = NSPredicate(format: relationship.isToMany ? "ANY %K == %@" : "%K == %@", key, object)
                // Objects that aren't saved yet are uploaded with every key once they are
                for referencing in (try? context.fetch(request)) ?? [] where referencing != object && !referencing.objectID.isTemporaryID && !referencing.isDeleted {
                    keysByObject[referencing, default: []].insert(key)
                }
            }
        }

        return keysByObject.compactMap { referencing, keys in
            guard let container = container(for: referencing) else { return nil }
            return identifying(SDSObjectChange(
                localId: referencing.objectID.uriRepresentation().absoluteString,
                sharableRootLocalId: container.sharableRootLocalId,
                entityName: referencing.entity.name!,
                changedKeys: Array(keys),
                allKeys: container.syncKeys + [container.parentKey].compactMap { $0 }
            ), of: container, inserted: false)
        }
    }

    /// Stores the changes at once, so an upload never selects some of them without the others.
    ///
    /// They're stored without waiting for `context`, as notifications are often handled on the main thread, which must never wait for it.
    /// Blocks run on its queue in order, so anything that reads the changes on its queue afterwards finds them.
    func setUpdates(for changes: [SDSObjectChange]) {
        guard !changes.isEmpty else { return }

        let context = self.context
        context.perform {
            self.storeUpdates(changes)
        }
    }

    /// Stores the removals without waiting for `context`, like `setUpdates(for:)`.
    /// - Parameter finishing: Deletions that downloads leave alone until now, see `isDeletionPending(localId:)`.
    func storeRemovals(_ deletions: [SDSObjectDeletion], finishing: [SDSObjectDeletion] = []) {
        guard !deletions.isEmpty || !finishing.isEmpty else { return }

        let context = self.context
        context.perform {
            defer { self.finishStoringRemovals(of: finishing) }
            for deletion in deletions {
                // An object without a record was never uploaded, so there's nothing to delete
                guard let id = self.existingRecordId(forLocalId: deletion.localId) else { continue }
                // Read before the share is deleted, which would send the removal to the private database
                let zoneId = self.sharedZoneId(forRootLocalId: deletion.sharableRootLocalId)

                // Delete the share if neccesary
                if deletion.isSharable {
                    CloudKitShare.updateShare(nil, for: id, context: context)
                }

                self.setRemoval(id: id, zoneId: zoneId)
            }
        }
    }
}
