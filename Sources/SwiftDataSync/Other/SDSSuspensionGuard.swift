import Foundation
import CoreData
import os

/// Keeps the process from being suspended while it writes to the synchronization data, or skips the write if it's about to be.
///
/// A process that is suspended while it holds a file lock in a shared container gets terminated (0xdead10cc), e.g. an app
/// extension that is dismissed while a save writes to the synchronization data in an app group. SQLite locks the store for
/// every write transaction. So writes ask the system to wait with suspending the process until they're done. If the process is
/// about to be suspended already, the write is skipped and throws `SuspendingError`, as if the process had been terminated
/// right before it.
struct SDSSuspensionGuard: Sendable {

    /// Thrown instead of writing when the process is about to be suspended.
    struct SuspendingError: LocalizedError {
        var errorDescription: String? { "The process is about to be suspended" }
    }

    /// Asks to keep the process from being suspended, and returns the closure that ends that, or `nil` if it's about to be
    /// suspended. Tests replace it.
    private let begin: @Sendable (_ reason: String) -> (@Sendable () -> Void)?

    init(begin: @escaping @Sendable (_ reason: String) -> (@Sendable () -> Void)?) {
        self.begin = begin
    }

    /// Lets every write run, e.g. where processes aren't suspended like this.
    static let none = SDSSuspensionGuard { _ in {} }

    /// Asks the system, with `ProcessInfo.performExpiringActivity`.
    static let system: SDSSuspensionGuard = {
        #if os(macOS)
        // Processes on macOS aren't suspended like this, and performExpiringActivity isn't available
        return .none
        #else
        return SDSSuspensionGuard(begin: ExpiringActivity.begin(reason:))
        #endif
    }()

    /// What a write does if the process is about to be suspended.
    enum WhenSuspending {
        /// It's skipped, for writes that can be done again later, e.g. of downloaded records, which are downloaded again.
        case skip
        /// It's done anyway, like without the guard, for writes of what only exists in memory, e.g. the changes the app saved,
        /// which would be lost if the process was terminated while suspended. It can still get the process terminated.
        case runAnyway
    }

    /// Runs `work` while the process isn't suspended. If it's about to be, throws `SuspendingError` without running `work`,
    /// or runs it anyway, as `whenSuspending` says.
    ///
    /// `work` runs on the calling thread, e.g. a context's queue. Nested calls on the same thread run within the outer one.
    func run<T>(_ reason: String, whenSuspending: WhenSuspending = .skip, _ work: () throws -> T) throws -> T {
        if Self.isRunning { return try work() }
        guard let end = begin(reason) else {
            let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "SwiftDataSync", category: "SDSSuspensionGuard")
            switch whenSuspending {
            case .skip:
                logger.log("Skipped \(reason, privacy: .public), as the process is about to be suspended")
                throw SuspendingError()
            case .runAnyway:
                logger.log("\(reason, privacy: .public) although the process is about to be suspended")
                return try work()
            }
        }
        defer { end() }
        Self.isRunning = true
        defer { Self.isRunning = false }
        return try work()
    }

    private static let threadKey = "SDSSuspensionGuard.isRunning"

    /// Whether a call of `run` holds off suspension on this thread.
    private static var isRunning: Bool {
        get { Thread.current.threadDictionary[threadKey] as? Bool ?? false }
        set { Thread.current.threadDictionary[threadKey] = newValue ? true : nil }
    }
}

extension NSManagedObjectContext {
    /// Saves while the process isn't suspended. If it's about to be, throws `SDSSuspensionGuard.SuspendingError` without saving,
    /// like a save that fails, or saves anyway, as `whenSuspending` says. Has to be called on the context's queue.
    func save(guardedBy suspensionGuard: SDSSuspensionGuard, whenSuspending: SDSSuspensionGuard.WhenSuspending = .skip) throws {
        try suspensionGuard.run("saving the synchronization data", whenSuspending: whenSuspending) {
            try save()
        }
    }
}

#if !os(macOS)
/// One `performExpiringActivity` call, whose block holds off suspension until the work is done.
///
/// The block runs on a queue of its own, and is called again with `expired` once the time runs out, while the first call may
/// still be running. The first call decides: if it's already `expired`, the process is about to be suspended.
private final class ExpiringActivity: @unchecked Sendable {
    private enum State {
        case waiting
        /// The first call of the block runs, and holds off suspension until `end()`.
        case granted
        case denied
        /// The caller stopped waiting for the block, which then returns right away.
        case abandoned
    }

    /// How long the caller waits for the block to be called. It's called right away, unless the system is very busy.
    private static let timeout: DispatchTimeInterval = .seconds(5)

    private let lock = NSLock()
    private var state = State.waiting
    private let decided = DispatchSemaphore(value: 0)
    private let ended = DispatchSemaphore(value: 0)

    static func begin(reason: String) -> (@Sendable () -> Void)? {
        let activity = ExpiringActivity()
        ProcessInfo.processInfo.performExpiringActivity(withReason: reason) { expired in
            activity.blockCalled(expired: expired)
        }
        guard activity.waitForDecision() else { return nil }
        return { @Sendable in activity.end() }
    }

    private func blockCalled(expired: Bool) {
        let isGranted: Bool? = lock.withLock {
            // A second call, or one after the caller stopped waiting
            guard state == .waiting else { return nil }
            state = expired ? .denied : .granted
            return !expired
        }
        guard let isGranted else { return }
        decided.signal()
        if isGranted {
            // Returning lets the process be suspended
            ended.wait()
        }
    }

    /// Returns whether the process isn't suspended until `end()`.
    private func waitForDecision() -> Bool {
        _ = decided.wait(timeout: .now() + Self.timeout)
        return lock.withLock {
            if state == .waiting {
                state = .abandoned
            }
            return state == .granted
        }
    }

    private func end() {
        ended.signal()
    }
}
#endif
