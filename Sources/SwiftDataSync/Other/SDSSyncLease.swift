import Foundation
import os

/// Makes sure only one process synchronizes at a time, e.g. an app and its extensions that share the synchronization data.
///
/// The lease is stored in a file next to the synchronization data. The file is only locked while the lease is read and written,
/// as processes that are suspended while holding a file lock in a shared container get terminated.
/// While synchronizing, the lease is renewed regularly, so it expires when the holding process gets suspended or terminated.
final class SDSSyncLease: @unchecked Sendable {
    
    /// Thrown when another process holds the lease.
    struct UnavailableError: Error {}
    
    private struct Lease: Codable, Equatable {
        let ownerId: String
        let expiryDate: Date
    }
    
    static let duration: TimeInterval = 30
    
    private let url: URL?
    private let suspensionGuard: SDSSuspensionGuard
    private let ownerId = UUID().uuidString
    private let heartbeatLock = NSLock()
    private var heartbeat: Task<Void, Never>?
    
    init(url: URL?, suspensionGuard: SDSSuspensionGuard = .system) {
        self.url = url
        self.suspensionGuard = suspensionGuard
    }
    
    /// Acquires the lease if no other process holds it and keeps renewing it until it is released.
    func acquire() -> Bool {
        let result = updateLease { lease in
            guard let lease, lease.ownerId != self.ownerId, lease.expiryDate > .now else {
                return self.newLease()
            }
            return lease
        }
        guard result == .held else { return false }
        
        heartbeatLock.withLock {
            heartbeat?.cancel()
            heartbeat = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(Self.duration / 3))
                    // A renewal that was skipped as the process is about to be suspended is tried again, in case it isn't
                    guard !Task.isCancelled, let self, self.updateLease(self.renewal) != .notHeld else { return }
                }
            }
        }
        return true
    }
    
    /// Renews the lease and returns whether this process still holds it.
    func renew() -> Bool {
        updateLease(renewal) == .held
    }
    
    func release() {
        heartbeatLock.withLock {
            heartbeat?.cancel()
            heartbeat = nil
        }
        
        _ = updateLease { lease in
            lease?.ownerId == self.ownerId ? nil : lease
        }
    }
    
    private func newLease() -> Lease {
        Lease(ownerId: ownerId, expiryDate: .now.addingTimeInterval(Self.duration))
    }
    
    private func renewal(_ lease: Lease?) -> Lease? {
        lease?.ownerId == ownerId ? newLease() : lease
    }
    
    fileprivate enum UpdateResult {
        /// This process holds the lease.
        case held
        /// Another process holds the lease.
        case notHeld
        /// The lease was left alone, as the process is about to be suspended.
        case skipped
    }
    
    /// Replaces the lease with the result of `update` while the lease file is locked and returns whether this process holds the lease afterwards.
    ///
    /// The file is only locked while the system has promised not to suspend the process, as a process that is suspended while
    /// it holds a file lock in a shared container gets terminated (0xdead10cc), see `SDSSuspensionGuard`. When the process is
    /// about to be suspended, the lease is left alone: it expires on its own if this process held it.
    private func updateLease(_ update: @escaping @Sendable (Lease?) -> Lease?) -> UpdateResult {
        guard let url else { return .held }
        do {
            return try suspensionGuard.run("updating the synchronization lease") {
                updateLockedLease(at: url, update) ? .held : .notHeld
            }
        } catch {
            return .skipped
        }
    }
    
    private func updateLockedLease(at url: URL, _ update: (Lease?) -> Lease?) -> Bool {
        let descriptor = open(url.path, O_RDWR | O_CREAT, 0o644)
        // Synchronizing without the lease is better than not synchronizing at all
        guard descriptor >= 0 else { return true }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        
        // Other processes only hold the file lock for a moment, so waiting a little is enough
        var isLocked = false
        for _ in 0..<100 {
            isLocked = flock(descriptor, LOCK_EX | LOCK_NB) == 0
            if isLocked { break }
            usleep(1_000)
        }
        guard isLocked else { return false }
        defer { flock(descriptor, LOCK_UN) }
        
        let lease = (try? handle.readToEnd()).flatMap { try? JSONDecoder().decode(Lease.self, from: $0) }
        let updatedLease = update(lease)
        
        if updatedLease != lease {
            try? handle.truncate(atOffset: 0)
            if let data = try? updatedLease.map(JSONEncoder().encode) {
                try? handle.write(contentsOf: data)
            }
        }
        
        return updatedLease?.ownerId == ownerId
    }
}
