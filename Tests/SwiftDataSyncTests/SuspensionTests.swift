import Foundation
import CloudKit
import SwiftData
import Testing
import os
@testable import SwiftDataSync

/// A process that the system is about to suspend, e.g. an app extension that was just dismissed: while `isSuspending`, every
/// write to the synchronization data is skipped, as holding the store's lock while suspended gets the process terminated.
final class FakeSuspension: Sendable {
    /// Which calls are denied, counted from 1, besides all of them while `isSuspending`.
    enum Denial: Sendable, CustomStringConvertible {
        case none
        /// This call and all later ones, like a process that is suspended from then on.
        case from(Int)
        /// Only this call, like a process that is about to be suspended, but then isn't, e.g. as it's used again.
        case only(Int)

        var description: String {
            switch self {
            case .none: "none"
            case .from(let call): "from call \(call)"
            case .only(let call): "only call \(call)"
            }
        }
    }

    private struct State {
        var isSuspending = false
        var denial = Denial.none
        var calls = 0
        var skipped = 0
        var granted = 0
        var ended = 0
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(denial: Denial = .none) {
        state.withLock { $0.denial = denial }
    }

    var isSuspending: Bool {
        get { state.withLock { $0.isSuspending } }
        set { state.withLock { $0.isSuspending = newValue } }
    }
    var denial: Denial {
        get { state.withLock { $0.denial } }
        set { state.withLock { $0.denial = newValue } }
    }
    var calls: Int { state.withLock { $0.calls } }
    var skipped: Int { state.withLock { $0.skipped } }
    var granted: Int { state.withLock { $0.granted } }
    var ended: Int { state.withLock { $0.ended } }

    var suspensionGuard: SDSSuspensionGuard {
        SDSSuspensionGuard { [self] _ in
            let isGranted = state.withLock { state in
                state.calls += 1
                let isDenied = switch state.denial {
                case .none: false
                case .from(let call): state.calls >= call
                case .only(let call): state.calls == call
                }
                if state.isSuspending || isDenied {
                    state.skipped += 1
                    return false
                }
                state.granted += 1
                return true
            }
            guard isGranted else { return nil }
            return { self.state.withLock { $0.ended += 1 } }
        }
    }
}

/// The problems of a device's states, errors and losing the account, also of ones that a later state replaced right away.
@MainActor
final class ErrorStateRecorder {
    private(set) var errors: [String] = []

    init() {}

    /// Records the states of the device's running synchronizer.
    convenience init(_ device: TestDevice) {
        self.init()
        device.viewModel.stateWasSet = record
    }

    /// Records the states of the synchronizers the device launches from now on.
    func record(_ device: TestDevice) {
        device.stateWasSet = { [weak self] state in self?.record(state) }
    }

    func record(_ state: SDSSynchronizationViewModel.State) {
        switch state {
        case .error(let error): errors.append(String(describing: error))
        case .notLoggedIntoIcloud: errors.append("not logged into iCloud")
        default: break
        }
    }
}

/// Writes to the synchronization data while the process is about to be suspended, which are skipped, see `SDSSuspensionGuard`.
@Suite(.coreDataReady, .serialized, .timeLimit(.minutes(3)))
struct SuspensionTests {

    // MARK: The Guard

    @Test func runsWorkWhileGranted() throws {
        let suspension = FakeSuspension()
        let value = try suspension.suspensionGuard.run("test") { 42 }
        #expect(value == 42)
        #expect(suspension.granted == 1)
        #expect(suspension.ended == 1)
    }

    @Test func skipsWorkWhileSuspending() {
        let suspension = FakeSuspension()
        suspension.isSuspending = true
        var didRun = false
        #expect(throws: SDSSuspensionGuard.SuspendingError.self) {
            try suspension.suspensionGuard.run("test") { didRun = true }
        }
        #expect(!didRun)
        #expect(suspension.skipped == 1)
    }

    @Test func endsAlsoWhenWorkThrows() {
        struct WorkError: Error {}
        let suspension = FakeSuspension()
        #expect(throws: WorkError.self) {
            try suspension.suspensionGuard.run("test") { throw WorkError() }
        }
        #expect(suspension.ended == 1)
        // The thread doesn't stay marked as guarded
        _ = try? suspension.suspensionGuard.run("test") {}
        #expect(suspension.granted == 2)
    }

    /// E.g. a save whose notification saves again on the same thread.
    @Test func nestedRunsUseTheOuterOne() throws {
        let suspension = FakeSuspension()
        let guardian = suspension.suspensionGuard
        try guardian.run("outer") {
            // Suspending meanwhile doesn't skip work that runs within a granted call
            suspension.isSuspending = true
            try guardian.run("inner") {}
        }
        #expect(suspension.granted == 1)
        #expect(suspension.skipped == 0)
        #expect(suspension.ended == 1)
    }

    /// Where the system suspends processes, e.g. on iOS, its activities are granted to a process in the foreground, also many
    /// at once and from the main thread.
    @Test func systemGuardRunsWork() async throws {
        #expect(try SDSSuspensionGuard.system.run("test") { 1 } == 1)
        let onMain = try await MainActor.run {
            try SDSSuspensionGuard.system.run("test on the main thread") { 2 }
        }
        #expect(onMain == 2)
        let results = try await withThrowingTaskGroup(of: Int.self) { group in
            for index in 0..<32 {
                group.addTask {
                    try SDSSuspensionGuard.system.run("test \(index)") {
                        try SDSSuspensionGuard.system.run("nested test \(index)") { index }
                    }
                }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(results.sorted() == Array(0..<32))
    }

    @Test func suspendingEndsTheSynchronizationWithoutUploading() {
        let error = SDSSuspensionGuard.SuspendingError()
        #expect(!SDSSynchronizer.allowsUploading(after: error))
    }

    // MARK: Synchronizing

    /// The process is about to be suspended after the records of a download were saved, but before its objects: nothing more
    /// is saved, the synchronization ends without an error, and the next one downloads the objects without duplicates.
    @Test(arguments: [false, true])
    func downloadIsDownloadedAgainAfterSuspending(afterTheObjects: Bool) async throws {
        let server = FakeCloudServer()
        let suspension = FakeSuspension()
        let a = TestDevice("A", server: server)
        a.suspensionGuard = suspension.suspensionGuard
        let b = TestDevice("B", server: server)
        try await a.launch()
        try await b.launch()
        try b.insertSubscriptions(feedLinks(1...20))
        try b.change { context in
            for index in 1...10 { context.insert(ScenarioNote(text: "Note \(index)")) }
        }
        await b.sync()
        #expect(b.serverSubscriptions().count == 20)

        let recorder = await ErrorStateRecorder(a)
        let suspend: @Sendable () -> Void = { suspension.isSuspending = true }
        if afterTheObjects {
            a.synchronizer.afterSavingDownloadedObjects = suspend
        } else {
            a.synchronizer.afterSavingDownloadedRecords = suspend
        }
        await a.sync()
        a.synchronizer.afterSavingDownloadedObjects = nil
        a.synchronizer.afterSavingDownloadedRecords = nil
        #expect(suspension.skipped > 0)
        do { let state = await a.state; #expect(state.error == nil, "\(state)") }

        suspension.isSuspending = false
        await a.sync()
        do { let state = await a.state; #expect(state.error == nil, "\(state)") }
        #expect(try a.subscriptions() == b.serverSubscriptions())
        #expect(try a.notes() == (1...10).map { "Note \($0)" }.sorted())
        #expect(a.serverSubscriptions().count == 20)
        #expect(a.serverNotes().count == 10)
        let errors = await recorder.errors
        #expect(errors.isEmpty, "Error states: \(errors)")
        a.terminate()
        b.terminate()
    }

    /// The process is about to be suspended once an upload reached iCloud, so what was uploaded isn't saved. It's uploaded
    /// again later, without duplicates, and the other device gets everything.
    @Test func uploadIsUploadedAgainAfterSuspending() async throws {
        let server = FakeCloudServer()
        let suspension = FakeSuspension()
        let a = TestDevice("A", server: server)
        a.suspensionGuard = suspension.suspensionGuard
        let b = TestDevice("B", server: server)
        try await a.launch()
        try await b.launch()

        let recorder = await ErrorStateRecorder(a)
        server.beforeModifyRecords = { device, _ in
            if device == "A" { suspension.isSuspending = true }
        }
        try a.insertSubscriptions(feedLinks(1...30))
        try a.change { context in
            for index in 1...5 { context.insert(ScenarioNote(text: "Note \(index)")) }
            if let subscription = try context.fetch(FetchDescriptor<ScenarioSubscription>()).first {
                context.delete(subscription)
            }
        }
        await a.settle()
        server.beforeModifyRecords = nil
        #expect(suspension.skipped > 0)
        do { let state = await a.state; #expect(state.error == nil, "\(state)") }

        suspension.isSuspending = false
        await a.sync()
        await b.sync()
        do { let state = await a.state; #expect(state.error == nil, "\(state)") }
        #expect(try a.subscriptions() == a.serverSubscriptions())
        #expect(a.serverSubscriptions().count == 29)
        #expect(a.serverNotes() == (1...5).map { "Note \($0)" }.sorted())
        #expect(try b.subscriptions() == a.serverSubscriptions())
        #expect(try b.notes() == (1...5).map { "Note \($0)" }.sorted())
        let errors = await recorder.errors
        #expect(errors.isEmpty, "Error states: \(errors)")
        a.terminate()
        b.terminate()
    }

    /// The app saves while the process is about to be suspended. Its pending changes are saved anyway, as they'd be lost if the
    /// process was terminated while suspended, but the synchronization it starts is skipped. They're uploaded once the process
    /// isn't suspending anymore.
    @Test func changesSavedWhileSuspendingAreUploadedLater() async throws {
        let server = FakeCloudServer()
        let suspension = FakeSuspension()
        let a = TestDevice("A", server: server)
        a.suspensionGuard = suspension.suspensionGuard
        try await a.launch()
        try a.insertSubscriptions(feedLinks(1...3))
        await a.sync()

        let recorder = await ErrorStateRecorder(a)
        suspension.isSuspending = true
        try a.change { context in
            context.insert(ScenarioNote(text: "Saved while suspending"))
            let subscriptions = try context.fetch(FetchDescriptor<ScenarioSubscription>())
            subscriptions.first { $0.feedLink == feedLinks(1...1)[0] }?.title = "Edited while suspending"
        }
        await a.settle()
        #expect(suspension.skipped > 0)
        do { let state = await a.state; #expect(state.error == nil, "\(state)") }
        #expect(a.serverNotes().isEmpty)

        suspension.isSuspending = false
        await a.sync()
        do { let state = await a.state; #expect(state.error == nil, "\(state)") }
        #expect(a.serverNotes() == ["Saved while suspending"])
        #expect(a.serverSubscriptions().first { $0.feedLink == feedLinks(1...1)[0] }?.title == "Edited while suspending")
        #expect(try a.subscriptions() == a.serverSubscriptions())
        let errors = await recorder.errors
        #expect(errors.isEmpty, "Error states: \(errors)")
        a.terminate()
    }

    // MARK: Terminated After Skipping

    /// The process skips writes as it's about to be suspended, and is then terminated while suspended, e.g. as the system
    /// needs its memory. What the app saved before is uploaded once it's launched again.
    @Test(arguments: [false, true])
    func changesSurviveTerminationAfterSkipping(duringDownload: Bool) async throws {
        let server = FakeCloudServer()
        let suspension = FakeSuspension()
        let a = TestDevice("A", server: server)
        a.suspensionGuard = suspension.suspensionGuard
        let b = TestDevice("B", server: server)
        try await a.launch()
        try await b.launch()
        try a.insertSubscriptions(feedLinks(1...4))
        await a.sync()
        await b.sync()

        if duringDownload {
            // B's changes are downloaded while A's are pending
            try b.editSubscription(feedLinks(4...4)[0]) { $0.title = "Edited by B" }
            await b.sync()
            a.synchronizer.afterSavingDownloadedRecords = { suspension.isSuspending = true }
            a.synchronizer.stop()
        } else {
            suspension.isSuspending = true
        }
        try a.editSubscription(feedLinks(1...1)[0]) { $0.title = "Edited by A" }
        try a.deleteSubscription(feedLinks(2...2)[0])
        try a.change { context in context.insert(ScenarioNote(text: "Inserted by A")) }
        await a.settle()
        if duringDownload {
            a.synchronizer.start()
            await a.settle()
            await a.sync()
        }
        #expect(suspension.skipped > 0)

        // Terminated while suspended, and launched again once its lease expired, which it couldn't release
        a.terminate()
        try a.expireSyncLease()
        let relaunched = FakeSuspension()
        a.suspensionGuard = relaunched.suspensionGuard
        try await a.launch()
        await a.sync()
        await b.sync()

        let cloud = a.serverSubscriptions()
        #expect(cloud.map(\.feedLink) == [feedLinks(1...1)[0], feedLinks(3...3)[0], feedLinks(4...4)[0]], "\(cloud.map(\.description))")
        #expect(cloud.first { $0.feedLink == feedLinks(1...1)[0] }?.title == "Edited by A")
        if duringDownload {
            #expect(cloud.first { $0.feedLink == feedLinks(4...4)[0] }?.title == "Edited by B")
        }
        #expect(a.serverNotes() == ["Inserted by A"])
        #expect(try a.subscriptions() == cloud)
        #expect(try b.subscriptions() == cloud)
        a.terminate()
        b.terminate()
    }
}

/// Every write to the synchronization data skipped in turn, which takes a while, so these have more time than the other tests.
///
/// Only on macOS: the hundreds of devices keep their stores open after they're terminated (see `TestDevice.terminate()`),
/// which is more files than a process in the iOS simulator may open. The fake suspension replaces the system's, so the same
/// code runs on every platform. The system's is tested in `SuspensionTests.systemGuardRunsWork()`.
#if os(macOS)
@Suite(.coreDataReady, .serialized, .timeLimit(.minutes(10)))
struct SuspensionSweepTests {

    // MARK: Every Write

    /// Two devices that synchronize, edit, delete and synchronize again, with A's writes to the synchronization data denied
    /// as `denial` says. Returns the number of A's guarded writes until the denial ends, and what went wrong.
    /// - Parameter terminatingA: Whether A is terminated while it's suspended, and launched again, rather than resumed.
    private func runScenario(denial: FakeSuspension.Denial, terminatingA: Bool = false) async throws -> (calls: Int, problems: [String]) {
        let server = FakeCloudServer()
        let suspension = FakeSuspension(denial: denial)
        let recorder = await ErrorStateRecorder()
        let a = TestDevice("A", server: server)
        a.suspensionGuard = suspension.suspensionGuard
        await recorder.record(a)
        let b = TestDevice("B", server: server)
        defer {
            a.terminate()
            b.terminate()
        }

        // Saved before synchronizing, so they're backfilled
        try a.insertSubscriptions(feedLinks(1...6))
        try a.change { context in
            for index in 1...3 { context.insert(ScenarioNote(text: "Note \(index)")) }
        }
        try await a.launch()
        try await b.launch()
        try b.insertSubscriptions(feedLinks(7...9))
        await b.sync()
        await a.sync()

        // An older edit of B, if it has the subscription, which A's later one wins over, also while A downloads it before
        // uploading its own
        if try b.subscription(feedLinks(1...1)[0]) != nil {
            try b.editSubscription(feedLinks(1...1)[0]) { $0.title = "Edited by B before A" }
            await b.sync()
        }
        try a.editSubscription(feedLinks(1...1)[0]) { $0.title = "Edited by A" }
        try a.deleteSubscription(feedLinks(2...2)[0])
        try a.change { context in context.insert(ScenarioNote(text: "Note 4")) }
        await a.settle()
        // B's own, which it has also if A's writes were skipped before it uploaded anything
        try b.editSubscription(feedLinks(7...7)[0]) { $0.title = "Edited by B" }
        await b.sync()
        await a.sync()
        let calls = suspension.calls

        if terminatingA {
            // Terminated while suspended, and launched again once its lease expired, which it couldn't release
            a.terminate()
            try a.expireSyncLease()
            a.suspensionGuard = FakeSuspension().suspensionGuard
            try await a.launch()
        }
        // The process isn't suspended anymore
        suspension.denial = .none
        await a.sync()
        await b.sync()
        await a.sync()

        var problems = await recorder.errors.map { "A's state: \($0)" }
        let expectedLinks = feedLinks(1...9).filter { $0 != feedLinks(2...2)[0] }
        let server_ = a.serverSubscriptions()
        if server_.map(\.feedLink) != expectedLinks { problems.append("iCloud has \(server_.map(\.feedLink))") }
        if server_.first(where: { $0.feedLink == feedLinks(1...1)[0] })?.title != "Edited by A" { problems.append("A's edit is missing") }
        if server_.first(where: { $0.feedLink == feedLinks(7...7)[0] })?.title != "Edited by B" { problems.append("B's edit is missing") }
        if try a.subscriptions() != server_ { problems.append("A's subscriptions differ: \(try a.subscriptions().map(\.description))") }
        if try b.subscriptions() != server_ { problems.append("B's subscriptions differ: \(try b.subscriptions().map(\.description))") }
        let expectedNotes = (1...4).map { "Note \($0)" }
        if a.serverNotes() != expectedNotes { problems.append("iCloud's notes: \(a.serverNotes())") }
        if try a.notes() != expectedNotes { problems.append("A's notes: \(try a.notes())") }
        if try b.notes() != expectedNotes { problems.append("B's notes: \(try b.notes())") }
        return (calls, problems)
    }

    /// Denies every write of A from one on, for every write the scenario makes, like a process that is suspended from there on
    /// and used again later: nothing is ever an error, and everything arrives once A isn't suspended anymore.
    @Test
    func everyWriteCanBeSkippedFromThereOn() async throws {
        let clean = try await runScenario(denial: .none)
        #expect(clean.problems.isEmpty, "Without suspending: \(clean.problems)")
        #expect(clean.calls > 10)
        for call in 1...clean.calls {
            let run = try await runScenario(denial: .from(call))
            #expect(run.problems.isEmpty, "Denied from call \(call) of \(clean.calls): \(run.problems)")
        }
    }

    /// Denies every write of A from one on, and terminates A while it's suspended, e.g. as the system needs its memory: what A
    /// saved before still arrives once it's launched again.
    @Test
    func everyWriteCanBeSkippedBeforeTermination() async throws {
        let clean = try await runScenario(denial: .none)
        for call in 1...clean.calls {
            let run = try await runScenario(denial: .from(call), terminatingA: true)
            #expect(run.problems.isEmpty, "Denied from call \(call) of \(clean.calls), then terminated: \(run.problems)")
        }
    }

    /// Denies a single write of A, like a process that was about to be suspended, but then wasn't, e.g. as the wait for the
    /// system timed out: the writes after it are granted.
    @Test
    func everyWriteCanBeSkippedAlone() async throws {
        let clean = try await runScenario(denial: .none)
        for call in 1...clean.calls {
            let run = try await runScenario(denial: .only(call))
            #expect(run.problems.isEmpty, "Denied only call \(call) of \(clean.calls): \(run.problems)")
        }
    }
}
#endif
