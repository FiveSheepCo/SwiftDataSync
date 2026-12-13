import Foundation
import OSLog
import os
import CloudKit

/// A model which contains the current sync state.
@Observable @MainActor
public final class SDSSynchronizationViewModel {
    /// The shared instance of the view model, the one of `SDSSynchronizer.shared`.
    nonisolated public static let shared = SDSSynchronizationViewModel()

    /// The synchronizer whose state this is. Set once, when the synchronizer is made, possibly off the main actor.
    nonisolated var synchronizer: SDSSynchronizer? {
        get { synchronizerReference.withLock { $0.value } }
        set { synchronizerReference.withLock { $0.value = newValue } }
    }
    @ObservationIgnored
    private nonisolated let synchronizerReference = OSAllocatedUnfairLock(initialState: WeakSynchronizer())
    private struct WeakSynchronizer: @unchecked Sendable {
        weak var value: SDSSynchronizer?
    }
    
    public enum State: Sendable {
        case waitingForSetup
        case waitingForNetwork
        case waitingForContainerDetection
        case bootstrapping
        case uploading
        case downloading
        case idle
        
        case processingSaveEvent
        case savingShare
        
        case notLoggedIntoIcloud
        case error(Error)

        /// Synchronizing was stopped with `SDSSynchronizer.stop()`.
        case stopped
    }

    // MARK: Properties

    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "SwiftDataSync", category: "SDSSynchronizationViewModel")
    
    public private(set) var lastStateChange: Date = .now
    public private(set) var state: State = .waitingForSetup
    
    public private(set) var lastCompletionDate: Date? = nil
    
    public internal(set) var isLoggedIntoiCloud: Bool = false
    
    public internal(set) var updatesToSend: Int = 0
    
    /// Called with every state that's set. Tests use it to see states that a later one replaced right away.
    @ObservationIgnored
    var stateWasSet: ((State) -> Void)?

    @ObservationIgnored
    private var syncWasRequestedWhileSavingShare = false

    @ObservationIgnored
    private var syncWasRequestedWhileSyncing = false

    public var isSavingShare: Bool {
        if case .savingShare = state {
            return true
        }
        return false
    }
    
    // MARK: Initializer
    
    /// Tests make a view model for each of their synchronizers.
    nonisolated init() {}
    
    // MARK: Functions
    
    func setWaitingForContainerDetection() {
        guard case .waitingForSetup = state else { return }
        
        self.set(state: .waitingForContainerDetection)
    }
    
    /// Starts a synchronization unless another one or another operation is running.
    ///
    /// The state is checked and set without suspending, so nothing else can start in between.
    func attemptSyncStart() -> Bool {
        switch state {
        case .idle, .waitingForNetwork, .notLoggedIntoIcloud: break
        case .error(let error):
            // CloudKit can ask to wait before retrying, e.g. while it throttles requests. The routine synchronization retries later.
            if let retrySeconds = (error as? CKError)?.retryAfterSeconds, -lastStateChange.timeIntervalSinceNow < retrySeconds {
                return false
            }
        case .savingShare:
            // Nothing else starts it once the share is saved
            syncWasRequestedWhileSavingShare = true
            return false
        case .bootstrapping, .uploading, .downloading:
            // The running synchronization might not include what it was requested for, e.g. a push for a change that was
            // uploaded after its download began, so another one follows, see `takeSyncRequestedWhileSyncing()`
            syncWasRequestedWhileSyncing = true
            return false
        default: return false
        }

        self.set(state: .bootstrapping)
        return true
    }

    /// Returns whether a synchronization was requested while one was running, and forgets it.
    func takeSyncRequestedWhileSyncing() -> Bool {
        defer { syncWasRequestedWhileSyncing = false }
        return syncWasRequestedWhileSyncing
    }

    /// Ends the `.stopped` state once synchronizing starts again.
    func endStop() {
        guard case .stopped = state else { return }
        set(state: .idle)
    }
    
    /// A state and when it was set, so it can be restored after another operation.
    /// Keeping the date keeps a delay CloudKit asked for from starting over.
    struct StateSnapshot: Sendable {
        let state: State
        let lastStateChange: Date
    }
    
    /// Restores `state` after saving a share. Returns whether a synchronization was requested in the meantime.
    func endSavingShare(restoring snapshot: StateSnapshot) -> Bool {
        let syncWasRequested = syncWasRequestedWhileSavingShare
        syncWasRequestedWhileSavingShare = false
        
        restore(snapshot)
        return syncWasRequested
    }
    
    func restore(_ snapshot: StateSnapshot) {
        // Synchronizing was stopped meanwhile, which stays visible
        if case .stopped = state { return }

        logger.log("Restored State: \(String(describing: snapshot.state), privacy: .public)")
        self.state = snapshot.state
        self.lastStateChange = snapshot.lastStateChange
    }

    private var isSettable: Bool {
        switch state {
        case .idle, .error, .waitingForNetwork, .notLoggedIntoIcloud, .stopped: true
        default: false
        }
    }
    
    /// Waits until no synchronization is running, then sets `state`. Returns the state it replaced, to restore it afterwards.
    /// Throws if the task is cancelled while waiting.
    func waitForIdle(setting state: State) async throws -> StateSnapshot {
        while !isSettable {
            try await Task.sleep(for: .seconds(1))
        }
        
        let previousState = StateSnapshot(state: self.state, lastStateChange: lastStateChange)
        self.set(state: state)
        return previousState
    }
    
    func set(state: State) {
        logger.log("New State: \(String(describing: state), privacy: .public)")
        self.state = state
        self.lastStateChange = .now
        stateWasSet?(state)
    }
    
    nonisolated func set(lastCompletionDate: Date) {
        Task { @MainActor in
            self.lastCompletionDate = lastCompletionDate
        }
    }
    
    func set(loggedIntoiCloud: Bool) {
        self.isLoggedIntoiCloud = loggedIntoiCloud
    }
    
    func set(updatesToSend: Int) {
        self.updatesToSend = updatesToSend
    }
    
    func forceSync() {
        synchronizer?.forceSyncEverything()
    }
    
    var forceSyncDisabled: Bool {
        // E.g. after the user deleted the app's data in iCloud, until the app starts synchronizing again, which changes the state
        if synchronizer?.isStopped == true { return true }
        switch state {
        case .idle, .error: return false
        default: return true
        }
    }
}
