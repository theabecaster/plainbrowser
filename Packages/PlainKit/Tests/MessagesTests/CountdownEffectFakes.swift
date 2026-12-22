import Foundation
@testable import Messages
import MessagesCore
import PlainShared
import Testing

// Deterministic, controllable test fakes for the four effect ports and store-facts source
// (plan §3.3). Compiles and runs on macOS in `MessagesTests` with zero wall-clock sleeps.

private extension Array {
    mutating func moveElement(from source: Int, to destination: Int) -> Bool {
        guard indices.contains(source), indices.contains(destination), source != destination else { return false }
        insert(remove(at: source), at: destination)
        return true
    }
}

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    /// The fakes' calls of the test that made this one (`awaitBounded` reads them).
    private let progress = FakeProgress.forCurrentTest()
    init(_ value: Value) { self.value = value }
    func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        progress?.tick()
        lock.lock(); defer { lock.unlock() }
        return try body(&value)
    }
}

/// How many times the countdown fakes made by one test were called: the runner's work going on.
/// `awaitBounded` fails a wait only when its operation stalls (no fake was called for its bound),
/// never because a loaded Mac makes a long operation take longer: a pass with failing stores took
/// over 10 s in a full parallel run (FLAKY in the merge gates of 2026-12-15) while every step went on.
final class FakeProgress: @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var byTest: [String: FakeProgress] = [:]
    private let lock = NSLock()
    private var calls = 0

    /// The current test's (shared by its parameterized cases), made on first use; nil outside a test.
    static func forCurrentTest() -> FakeProgress? {
        guard let test = Test.current else { return nil }
        let key = "\(test.id)"
        lock.lock(); defer { lock.unlock() }
        if let existing = byTest[key] { return existing }
        let made = FakeProgress()
        byTest[key] = made
        return made
    }

    /// The current test's, only if its fakes were made already.
    static func existingForCurrentTest() -> FakeProgress? {
        guard let test = Test.current else { return nil }
        lock.lock(); defer { lock.unlock() }
        return byTest["\(test.id)"]
    }

    func tick() {
        lock.lock(); defer { lock.unlock() }
        calls &+= 1
    }

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return calls
    }
}

private final class CancelableThrowingContinuation<T: Sendable>: @unchecked Sendable {
    private struct BoxState {
        var continuation: CheckedContinuation<T, any Error>?
        var pending: Result<T, any Error>?
        var done = false
    }
    private let state = Locked(BoxState())

    var isDone: Bool { state.withLock { $0.done } }

    func attach(_ continuation: CheckedContinuation<T, any Error>) {
        let immediate: Result<T, any Error>? = state.withLock { s in
            if let pending = s.pending {
                s.pending = nil
                s.done = true
                return pending
            }
            s.continuation = continuation
            return nil
        }
        if let immediate {
            continuation.resume(with: immediate)
        }
    }

    func resume(with result: Result<T, any Error>) {
        let cont: CheckedContinuation<T, any Error>? = state.withLock { s in
            guard !s.done else { return nil }
            s.done = true
            if let existing = s.continuation {
                s.continuation = nil
                return existing
            }
            s.pending = result
            return nil
        }
        cont?.resume(with: result)
    }
}

private final class CancelableVoidContinuation: @unchecked Sendable {
    private struct BoxState {
        var continuation: CheckedContinuation<Void, Never>?
        var done = false
    }
    private let state = Locked(BoxState())

    var isDone: Bool { state.withLock { $0.done } }

    func attach(_ continuation: CheckedContinuation<Void, Never>) {
        let immediate: Bool = state.withLock { s in
            if s.done { return true }
            s.continuation = continuation
            return false
        }
        if immediate {
            continuation.resume()
        }
    }

    func resume() {
        let cont: CheckedContinuation<Void, Never>? = state.withLock { s in
            guard !s.done else { return nil }
            s.done = true
            let existing = s.continuation
            s.continuation = nil
            return existing
        }
        cont?.resume()
    }
}

/// Shared FIFO controllable call queue for `FakeNotificationCenter` and `FakeActivityKit`:
/// supports deferring async/sync calls, applying by index, reordering, dropping, and crash orphaning.
final class FakeCallQueue<Call: Sendable>: @unchecked Sendable {
    private struct Entry { var id: UUID = UUID(); var call: Call; var run: @Sendable () -> Void; var fail: (@Sendable (any Error) -> Void)? }
    private struct State {
        var deferCalls = false, entries: [Entry] = []
        var waiters: [(id: UUID, minCount: Int, box: CancelableVoidContinuation)] = []
        mutating func popReadyWaiters() -> [CancelableVoidContinuation] {
            let ready = waiters.filter { entries.count >= $0.minCount }.map(\.box)
            waiters.removeAll { entries.count >= $0.minCount }
            return ready
        }
    }

    private let state = Locked(State())
    var deferCalls: Bool { get { state.withLock { $0.deferCalls } } set { state.withLock { $0.deferCalls = newValue } } }
    var count: Int { state.withLock { $0.entries.count } }
    var waiterCount: Int { state.withLock { $0.waiters.count } }
    var queuedCalls: [Call] { state.withLock { $0.entries.map(\.call) } }

    func submit<T: Sendable>(_ call: Call, perform: @escaping @Sendable () throws -> T) async throws -> T {
        guard deferCalls else { return try perform() }
        let entryID = UUID()
        let box = CancelableThrowingContinuation<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.attach(continuation)
                if Task.isCancelled {
                    box.resume(with: .failure(CancellationError()))
                    return
                }
                let ready = state.withLock { s -> [CancelableVoidContinuation] in
                    guard !box.isDone else { return [] }
                    s.entries.append(Entry(
                        id: entryID,
                        call: call,
                        run: {
                            guard !box.isDone else { return }
                            box.resume(with: Result { try perform() })
                        },
                        fail: { box.resume(with: .failure($0)) }
                    ))
                    return s.popReadyWaiters()
                }
                ready.forEach { $0.resume() }
            }
        } onCancel: {
            state.withLock { s in
                s.entries.removeAll { $0.id == entryID }
            }
            box.resume(with: .failure(CancellationError()))
        }
    }

    func submitSync(_ call: Call, perform: @escaping @Sendable () -> Void) {
        let ready: [CancelableVoidContinuation]? = state.withLock { s in
            guard s.deferCalls else { return nil }
            s.entries.append(Entry(call: call, run: perform, fail: nil))
            return s.popReadyWaiters()
        }
        if let ready { ready.forEach { $0.resume() } } else { perform() }
    }

    func waitForCalls(atLeast minCount: Int = 1) async {
        let waiterID = UUID()
        let box = CancelableVoidContinuation()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                box.attach(continuation)
                if Task.isCancelled {
                    box.resume()
                    return
                }
                let immediate = state.withLock { s -> Bool in
                    if s.entries.count >= minCount || box.isDone { return true }
                    s.waiters.append((id: waiterID, minCount: minCount, box: box))
                    return false
                }
                if immediate { box.resume() }
            }
        } onCancel: {
            state.withLock { s in
                s.waiters.removeAll { $0.id == waiterID }
            }
            box.resume()
        }
    }

    @discardableResult func applyNext() -> Bool { apply(at: 0) }
    @discardableResult func apply(at index: Int) -> Bool { guard let run = pop(at: index)?.run else { return false }; run(); return true }
    @discardableResult func applyAll() -> Int { var n = 0; while applyNext() { n += 1 }; return n }
    @discardableResult func reorder(from source: Int, to destination: Int) -> Bool { state.withLock { $0.entries.moveElement(from: source, to: destination) } }
    @discardableResult func drop(at index: Int, throwing error: (any Error)? = nil) -> Bool {
        guard let entry = pop(at: index) else { return false }
        if let error { entry.fail?(error) }; return true
    }

    /// Fails suspended continuations; `removingEntries: false` simulates process death while leaving calls in OS.
    func failAll(removingEntries: Bool, error: any Error) {
        let fails = state.withLock { s -> [@Sendable (any Error) -> Void] in
            if removingEntries { defer { s.entries.removeAll() }; return s.entries.compactMap(\.fail) }
            var list: [@Sendable (any Error) -> Void] = []
            for i in s.entries.indices { if let fail = s.entries[i].fail { list.append(fail); s.entries[i].fail = nil } }
            return list
        }
        fails.forEach { $0(error) }
    }

    private func pop(at index: Int) -> Entry? { state.withLock { $0.entries.indices.contains(index) ? $0.entries.remove(at: index) : nil } }
}

protocol HasFakeCallQueue: AnyObject {
    associatedtype Call: Sendable
    var calls: FakeCallQueue<Call> { get }
}

extension HasFakeCallQueue {
    var deferCalls: Bool { get { calls.deferCalls } set { calls.deferCalls = newValue } }
    var queuedCallCount: Int { calls.count }
    func waitForQueuedCalls(atLeast count: Int = 1) async { await calls.waitForCalls(atLeast: count) }
    @discardableResult func applyNextCall() -> Bool { calls.applyNext() }
    @discardableResult func reorderCall(from source: Int, to destination: Int) -> Bool { calls.reorder(from: source, to: destination) }
}

/// Deterministic clock fake implementing `CountdownClockLike` (G2 unsampled/sampled per boot).
final class FakeClock: CountdownClockLike, @unchecked Sendable {
    private struct State {
        var trueServerNowMs: UInt64, sampled: Bool, skewMs: Int64, highWaterMarkMs: UInt64, wallOffsetMs: Int64, boot: Int64
        mutating func serverNow() -> UInt64? {
            guard sampled else { return nil }
            highWaterMarkMs = max(FakeClock.shifted(trueServerNowMs, by: skewMs), highWaterMarkMs)
            return highWaterMarkMs
        }
    }

    private let state: Locked<State>
    var badClockDetected: Bool { false }
    var bootSession: Int64 { state.withLock { $0.boot } }

    init(serverNowMs: UInt64 = 10_000_000, wallOffsetMs: Int64 = 0, sampled: Bool = true, skewMs: Int64 = 0, bootSession: Int64 = 1) {
        self.state = Locked(State(
            trueServerNowMs: serverNowMs, sampled: sampled, skewMs: skewMs,
            highWaterMarkMs: sampled ? Self.shifted(serverNowMs, by: skewMs) : 0, wallOffsetMs: wallOffsetMs, boot: bootSession
        ))
    }

    func trueServerNowMs() -> UInt64 { state.withLock { $0.trueServerNowMs } }
    func wallNowMs() -> UInt64 { state.withLock { Self.shifted($0.trueServerNowMs, by: $0.wallOffsetMs) } }
    func sampledServerNowMs() -> UInt64? { state.withLock { $0.serverNow() } }
    func serverMinusWallMs() -> Int64? {
        state.withLock { s in
            guard let server = s.serverNow() else { return nil }
            return Int64(clamping: server) &- Int64(clamping: Self.shifted(s.trueServerNowMs, by: s.wallOffsetMs))
        }
    }
    func advanceServer(byMs delta: UInt64) {
        state.withLock { let (n, ov) = $0.trueServerNowMs.addingReportingOverflow(delta); $0.trueServerNowMs = ov ? .max : n }
    }
    func sample(skewMs newSkew: Int64 = 0) {
        state.withLock { $0.skewMs = newSkew; $0.sampled = true; $0.highWaterMarkMs = max($0.highWaterMarkMs, Self.shifted($0.trueServerNowMs, by: newSkew)) }
    }
    func jumpWall(byMs delta: Int64) { state.withLock { $0.wallOffsetMs &+= delta } }
    func reboot() { state.withLock { $0.boot &+= 1; $0.sampled = false; $0.skewMs = 0; $0.highWaterMarkMs = 0 } }

    private static func shifted(_ base: UInt64, by delta: Int64) -> UInt64 {
        if delta >= 0 { let (s, ov) = base.addingReportingOverflow(UInt64(delta)); return ov ? .max : s }
        let mag = UInt64(bitPattern: 0 &- delta)
        return base > mag ? base - mag : 0
    }
}

/// Deterministic App Group record store fake implementing `CountdownRecordStoreLike`.
final class FakeRecordStore: CountdownRecordStoreLike, @unchecked Sendable {
    enum FakeError: Error, Equatable, Sendable { case signOutDeleteFailed, writeFailed }
    typealias BeforeUpdateHook = @Sendable () async -> Void
    private struct State {
        var revCounter = 0, records: [String: CountdownRecordContent] = [:], unlocked = true
        var failDeletes = false, failWrites = false
        var writeAttempts = 0
        var writtenRecords: [CountdownRecordContent] = []
        var beforeUpdateHook: BeforeUpdateHook? = nil
    }
    private let state = Locked(State())

    var failDeletes: Bool {
        get { state.withLock { $0.failDeletes } }
        set { state.withLock { $0.failDeletes = newValue } }
    }
    var failWrites: Bool {
        get { state.withLock { $0.failWrites } }
        set { state.withLock { $0.failWrites = newValue } }
    }
    var writeAttempts: Int { state.withLock { $0.writeAttempts } }
    func clearWriteAttempts() { state.withLock { $0.writeAttempts = 0 } }
    var writtenRecords: [CountdownRecordContent] { state.withLock { $0.writtenRecords } }
    func clearWrittenRecords() { state.withLock { $0.writtenRecords.removeAll() } }

    func readAll() async -> (revCounter: Int, records: [String: CountdownRecordContent]) { snapshot() }
    func peekRecords() -> [String: CountdownRecordContent]? { snapshot().records }
    func updateCheckedNow<T>(
        wait: Duration,
        gate: CountdownWriteGate,
        precheck: () -> Bool,
        _ transform: (_ revCounter: inout Int, _ records: inout [String: CountdownRecordContent]) -> T
    ) -> T? {
        gate.run { () -> T? in
            guard precheck() else { return nil }
            return state.withLock { s -> T? in
                var nextRev = s.revCounter
                var nextRecords = s.records
                let result = transform(&nextRev, &nextRecords)
                if nextRev != s.revCounter || nextRecords != s.records {
                    s.writeAttempts += 1
                    if s.failWrites { return nil }
                    s.revCounter = nextRev
                    s.records = nextRecords
                    s.writtenRecords.append(contentsOf: nextRecords.values)
                }
                return result
            }
        } ?? nil
    }
    func write(revCounter newRev: Int, records newRecords: [String: CountdownRecordContent]) async throws {
        try state.withLock { s in
            s.writeAttempts += 1
            if s.failWrites { throw FakeError.writeFailed }
            s.revCounter = newRev
            s.records = newRecords
            s.writtenRecords.append(contentsOf: newRecords.values)
        }
    }
    @discardableResult
    func update<T: Sendable>(
        _ transform: @Sendable (_ revCounter: inout Int, _ records: inout [String: CountdownRecordContent]) -> T
    ) async throws -> T {
        let hook = state.withLock { $0.beforeUpdateHook }
        if let hook { await hook() }
        return try state.withLock { s in
            let beforeRev = s.revCounter
            let beforeRecords = s.records
            var nextRev = beforeRev
            var nextRecords = beforeRecords
            let result = transform(&nextRev, &nextRecords)
            if nextRev != beforeRev || nextRecords != beforeRecords {
                s.writeAttempts += 1
                if s.failWrites { throw FakeError.writeFailed }
            }
            if s.failDeletes, nextRecords.count < beforeRecords.count {
                // Simulate failed filesystem delete/overwrite keeping deleted keys on disk.
                for (key, value) in beforeRecords where nextRecords[key] == nil {
                    nextRecords[key] = value
                }
            }
            s.revCounter = nextRev
            s.records = nextRecords
            for (key, value) in s.records where beforeRecords[key] != value {
                s.writtenRecords.append(value)
            }
            return result
        }
    }
    func removeRecordsForSignOut(signOutTag: String, keepingAccountTag: String?) async throws {
        let hook = state.withLock { $0.beforeUpdateHook }
        if let hook { await hook() }
        try state.withLock { s in
            if s.failDeletes || s.failWrites { throw FakeError.signOutDeleteFailed }
            s.records = s.records.filter { _, rec in
                !CountdownEffects.matchesSignOutTarget(
                    artifactAccountTag: rec.accountTag,
                    signOutTag: signOutTag,
                    signedInAccountTag: keepingAccountTag
                )
            }
            s.revCounter += 1
        }
    }
    func setBeforeUpdateHook(_ hook: BeforeUpdateHook?) { state.withLock { $0.beforeUpdateHook = hook } }
    func isUnlocked() async -> Bool { state.withLock { $0.unlocked } }
    func setUnlocked(_ value: Bool) { state.withLock { $0.unlocked = value } }
    func snapshot() -> (revCounter: Int, records: [String: CountdownRecordContent]) { state.withLock { ($0.revCounter, $0.records) } }
    func record(for key: String) -> CountdownRecordContent? { state.withLock { $0.records[key] } }
    func renderCard(
        for key: String, cardAccountTag: String?, wallNowMs: UInt64, staleWallMs: UInt64?
    ) -> CountdownRecordContent? {
        let (rec, unlocked) = state.withLock { ($0.records[key], $0.unlocked) }
        let matched = rec.flatMap {
            CountdownActivityRecord.matchesAccountTag($0.accountTag, cardAccountTag: cardAccountTag) ? $0 : nil
        }
        return CountdownEffects.renderCard(record: matched, unlocked: unlocked, wallNowMs: wallNowMs, staleWallMs: staleWallMs)
    }
}

/// Deterministic notification center fake implementing `NotificationCenterLike`.
final class FakeNotificationCenter: NotificationCenterLike, HasFakeCallQueue, @unchecked Sendable {
    enum FakeError: Error, Equatable, Sendable { case addFailed, orphaned }
    enum QueuedCallKind: Equatable, Sendable { case add(CountdownReminderPayload), removePending([String]), removeDelivered([String]) }

    typealias BeforeAddHook = @Sendable (CountdownReminderPayload) async -> Void
    typealias BeforeDeliveredHook = @Sendable () async -> Void
    typealias BeforeRemoveTaggedDeliveredHook = @Sendable (String) async -> Void

    struct DeliveredNotificationRecord: Equatable, Sendable {
        var id: String
        var userInfo: [String: String]

        init(id: String, userInfo: [String: String] = [:]) {
            self.id = id
            self.userInfo = userInfo
        }
    }

    private struct State {
        var settings = CountdownNotificationSettings(authorizationAllowed: true, showPreviewsAlways: true)
        var settingsQueue: [CountdownNotificationSettings] = []
        var pendingByID: [String: CountdownRequestSnapshot] = [:]
        var deliveredList: [CountdownDeliveredRowSnapshot] = [], hiddenRings: [CountdownDeliveredRowSnapshot] = []
        var deliveredUserNotifications: [DeliveredNotificationRecord] = []
        var failNextAdd = false, failAllAdds = false, delayListShowingRing = false
        var rings = 0, firedIDs: [String] = [], droppedIDs: [String] = [], removalsSubmitted = 0, addAttempts = 0
        var removedDeliveredIdentifiers: [String] = []
        var removeDeliveredTaggedCalls: [String] = []
        var beforeAddHook: BeforeAddHook? = nil
        var beforeDeliveredHook: BeforeDeliveredHook? = nil
        var beforeRemoveTaggedDeliveredHook: BeforeRemoveTaggedDeliveredHook? = nil
        mutating func replaceDelivered(_ row: CountdownDeliveredRowSnapshot) {
            deliveredList.removeAll { $0.id == row.id }; deliveredList.append(row)
        }
    }

    private let clock: FakeClock, dueWindowMs: UInt64, state = Locked(State())
    let calls = FakeCallQueue<QueuedCallKind>()
    init(clock: FakeClock, dueWindowMs: UInt64 = CountdownChoices.dueWindowMs) { self.clock = clock; self.dueWindowMs = dueWindowMs }

    var failNextAdd: Bool { get { state.withLock { $0.failNextAdd } } set { state.withLock { $0.failNextAdd = newValue } } }
    var failAllAdds: Bool { get { state.withLock { $0.failAllAdds } } set { state.withLock { $0.failAllAdds = newValue } } }
    var delayListShowingRing: Bool { get { state.withLock { $0.delayListShowingRing } } set { state.withLock { $0.delayListShowingRing = newValue } } }
    var rings: Int { state.withLock { $0.rings } }
    var firedIDs: [String] { state.withLock { $0.firedIDs } }
    var droppedIDs: [String] { state.withLock { $0.droppedIDs } }
    var removalsSubmitted: Int { state.withLock { $0.removalsSubmitted } }
    var addAttempts: Int { state.withLock { $0.addAttempts } }
    var removedDeliveredIdentifiers: [String] { state.withLock { $0.removedDeliveredIdentifiers } }
    var removeDeliveredTaggedCalls: [String] { state.withLock { $0.removeDeliveredTaggedCalls } }
    func setBeforeAddHook(_ hook: BeforeAddHook?) { state.withLock { $0.beforeAddHook = hook } }
    func setBeforeDeliveredHook(_ hook: BeforeDeliveredHook?) { state.withLock { $0.beforeDeliveredHook = hook } }
    func setBeforeRemoveTaggedDeliveredHook(_ hook: BeforeRemoveTaggedDeliveredHook?) {
        state.withLock { $0.beforeRemoveTaggedDeliveredHook = hook }
    }

    func setSettings(_ newSettings: CountdownNotificationSettings) { state.withLock { $0.settings = newSettings } }
    func settings() async -> CountdownNotificationSettings {
        state.withLock { s in
            // A queued value is answered once, in order: a setting that changes between two reads.
            if !s.settingsQueue.isEmpty { s.settings = s.settingsQueue.removeFirst() }
            return s.settings
        }
    }
    /// The next reads of `settings()` answer these, one each, then keep the last.
    func queueSettings(_ next: [CountdownNotificationSettings]) { state.withLock { $0.settingsQueue = next } }
    func pendingRequests() async -> [CountdownRequestSnapshot] { pendingSnapshot() }
    func deliveredNotifications() async -> [CountdownDeliveredRowSnapshot] {
        let hook = state.withLock { $0.beforeDeliveredHook }
        if let hook { await hook() }
        return deliveredSnapshot()
    }

    func add(_ payload: CountdownReminderPayload) async throws {
        let hook = state.withLock { s -> BeforeAddHook? in
            s.addAttempts += 1
            return s.beforeAddHook
        }
        if let hook { await hook(payload) }
        try await calls.submit(.add(payload)) { [self] in
            try state.withLock { s in
                if s.failAllAdds { throw FakeError.addFailed }
                if s.failNextAdd { s.failNextAdd = false; throw FakeError.addFailed }
                guard s.settings.authorizationAllowed else { throw FakeError.addFailed }
                let wallNow = clock.wallNowMs()
                let intervalMs = UInt64(max(1_000.0, (payload.intervalSeconds * 1_000.0).rounded()))
                let (fireWall, ov) = wallNow.addingReportingOverflow(intervalMs)
                let fireWallMs = ov ? UInt64.max : fireWall
                let id = payload.accountTag.isEmpty ? payload.id : CountdownEffects.reminderID(accountTag: payload.accountTag, key: payload.key)
                let tag = CountdownEffects.parseReminderID(id)?.accountTag ?? (payload.accountTag.isEmpty ? nil : payload.accountTag)
                s.pendingByID[id] = CountdownRequestSnapshot(
                    id: id, key: payload.key, accountTag: tag, fireWallMs: fireWallMs, endServerMs: payload.endServerMs,
                    redacted: payload.redacted, dueOpen: fireWallMs <= wallNow || fireWallMs - wallNow <= dueWindowMs,
                    title: payload.title, subtitle: payload.subtitle, body: payload.body
                )
            }
        }
    }

    func removePending(identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        state.withLock { $0.removalsSubmitted += 1 }
        calls.submitSync(.removePending(identifiers)) { [self] in
            state.withLock { s in for id in identifiers { s.pendingByID.removeValue(forKey: id) } }
        }
    }

    func removeDelivered(identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        state.withLock { $0.removedDeliveredIdentifiers.append(contentsOf: identifiers) }
        calls.submitSync(.removeDelivered(identifiers)) { [self] in
            let idSet = Set(identifiers)
            state.withLock { s in
                s.deliveredList.removeAll { idSet.contains($0.id) }
                s.hiddenRings.removeAll { idSet.contains($0.id) }
                s.deliveredUserNotifications.removeAll { idSet.contains($0.id) }
            }
        }
    }

    func removeDeliveredCountdownNotifications(forAccountTag accountTag: String) async {
        guard !accountTag.isEmpty, !CountdownAccountEffectsStore.isWildcardSignOutTag(accountTag) else { return }
        let hook = state.withLock { s -> BeforeRemoveTaggedDeliveredHook? in
            s.removeDeliveredTaggedCalls.append(accountTag)
            return s.beforeRemoveTaggedDeliveredHook
        }
        if let hook { await hook(accountTag) }
        guard !Task.isCancelled else { return }
        let matchingIDs: [String] = state.withLock { s in
            s.deliveredUserNotifications.compactMap { row in
                row.userInfo[CountdownNotifications.accountTagKey] == accountTag ? row.id : nil
            }
        }
        guard !matchingIDs.isEmpty else { return }
        removeDelivered(identifiers: matchingIDs)
    }

    func seedDeliveredNotification(id: String, userInfo: [String: String] = [:]) {
        state.withLock { s in
            s.deliveredUserNotifications.removeAll { $0.id == id }
            s.deliveredUserNotifications.append(DeliveredNotificationRecord(id: id, userInfo: userInfo))
        }
    }

    func seedDeliveredCountdownNotification(id: String, accountTag: String) {
        seedDeliveredNotification(id: id, userInfo: [CountdownNotifications.accountTagKey: accountTag])
    }

    func deliveredUserNotificationsSnapshot() -> [DeliveredNotificationRecord] {
        state.withLock { $0.deliveredUserNotifications }
    }

    func inFlightNotifications() async -> [String: CountdownInFlightNotifications] {
        calls.queuedCalls.reduce(into: [:]) { perKey, call in
            switch call {
            case .add(let p):
                var e = perKey[p.key, default: .init()]
                e.hasAddInFlight = true; e.hasUnredactedAddInFlight = e.hasUnredactedAddInFlight || !p.redacted; e.lastCallIsRemoval = false
                perKey[p.key] = e
            case .removePending(let ids):
                for id in ids {
                    guard let key = CountdownEffects.parseReminderID(id)?.key else { continue }
                    var e = perKey[key, default: .init()]
                    e.hasRemovalInFlight = true; e.hasUnredactedAddInFlight = false; e.lastCallIsRemoval = true
                    perKey[key] = e
                }
            case .removeDelivered: break
            }
        }
    }

    @discardableResult func reorderDelivered(from source: Int, to destination: Int) -> Bool { state.withLock { $0.deliveredList.moveElement(from: source, to: destination) } }
    func orphanPendingContinuations() { calls.failAll(removingEntries: false, error: FakeError.orphaned) }

    @discardableResult func fire(id: String) -> Bool {
        state.withLock { s in
            guard let req = s.pendingByID.removeValue(forKey: id) else { return false }
            s.firedIDs.append(id)
            guard s.settings.authorizationAllowed else { return true }
            s.rings += 1
            let row = CountdownDeliveredRowSnapshot(
                id: req.id, key: req.key, accountTag: req.accountTag,
                words: req.redacted ? .redacted : .full, endServerMs: req.endServerMs, body: req.body
            )
            if s.delayListShowingRing { s.hiddenRings.append(row) } else { s.replaceDelivered(row) }
            return true
        }
    }

    @discardableResult func revealDelayedRings() -> Int {
        state.withLock { s in
            let count = s.hiddenRings.count
            for row in s.hiddenRings { s.replaceDelivered(row) }
            s.hiddenRings.removeAll(); return count
        }
    }

    @discardableResult func dropPending(id: String) -> Bool {
        state.withLock { s in
            guard s.pendingByID.removeValue(forKey: id) != nil else { return false }
            s.droppedIDs.append(id); return true
        }
    }

    func setDueOpen(id: String, _ isDue: Bool) { state.withLock { $0.pendingByID[id]?.dueOpen = isDue } }
    func pendingSnapshot() -> [CountdownRequestSnapshot] { state.withLock { $0.pendingByID.values.sorted { $0.id < $1.id } } }
    func deliveredSnapshot() -> [CountdownDeliveredRowSnapshot] { state.withLock { $0.deliveredList } }
    func hiddenRingsSnapshot() -> [CountdownDeliveredRowSnapshot] { state.withLock { $0.hiddenRings } }
}

/// Deterministic ActivityKit fake implementing `ActivityKitLike`.
final class FakeActivityKit: ActivityKitLike, HasFakeCallQueue, @unchecked Sendable {
    enum FakeError: Error, Equatable, Sendable { case startFailed, updateFailed, endFailed, orphaned }
    enum QueuedCall: Sendable { case start, update, end }

    private typealias StreamContinuation = AsyncStream<CountdownActivityEvent>.Continuation
    private typealias Emitted = [(CountdownActivityEvent, [StreamContinuation])]

    struct RecordedUpdateCall: Equatable, Sendable {
        var cardID: String
        var content: CountdownCardContent
        var staleWallMs: UInt64?
        var timestampSeconds: Int64
    }

    typealias AfterUpdateHook = @Sendable (CountdownCardSnapshot) async -> Void

    private struct State {
        var enabled = true, cardsByID: [String: CountdownCardSnapshot] = [:], nextCardSeq = 1
        var streams: [UUID: StreamContinuation] = [:], bufferedEvents: [CountdownActivityEvent] = []
        var deferEvents = false, dropNextEvent = false, failNextStart = false, failNextCall = false, refuseStarts = false
        var emitContentUpdateOnUpdate = false
        var startAttempts = 0
        var startedKeys: [String] = []
        var updateCalls: [RecordedUpdateCall] = []
        var beforeUpdateHook: (@Sendable () -> Void)? = nil
        var afterUpdateHook: AfterUpdateHook? = nil
        var beforeEndHook: (@Sendable (String) async -> Void)? = nil
    }

    private let clock: FakeClock
    private let renderRecord: @Sendable (String, String?, UInt64, UInt64?) -> CountdownRecordContent?
    private let state = Locked(State())
    let calls = FakeCallQueue<QueuedCall>()

    init(clock: FakeClock, recordStore: FakeRecordStore) {
        self.clock = clock
        self.renderRecord = { key, cardAccountTag, wallNowMs, staleWallMs in
            recordStore.renderCard(
                for: key, cardAccountTag: cardAccountTag, wallNowMs: wallNowMs, staleWallMs: staleWallMs
            )
        }
    }

    init(clock: FakeClock, recordStore: SystemCountdownRecordStore) {
        self.clock = clock
        let url = recordStore.url
        self.renderRecord = { key, cardAccountTag, wallNowMs, staleWallMs in
            guard let url,
                  let data = try? Data(contentsOf: url),
                  let records = SystemCountdownRecordStore.decodeRecords(from: data)
            else { return nil }
            let matched = records[key].flatMap {
                CountdownActivityRecord.matchesAccountTag($0.accountTag, cardAccountTag: cardAccountTag) ? $0 : nil
            }
            return CountdownEffects.renderCard(
                record: matched, unlocked: true, wallNowMs: wallNowMs, staleWallMs: staleWallMs
            )
        }
    }

    var deferEvents: Bool { get { state.withLock { $0.deferEvents } } set { state.withLock { $0.deferEvents = newValue } } }
    var dropNextEvent: Bool { get { state.withLock { $0.dropNextEvent } } set { state.withLock { $0.dropNextEvent = newValue } } }
    var failNextStart: Bool { get { state.withLock { $0.failNextStart } } set { state.withLock { $0.failNextStart = newValue } } }
    var failNextCall: Bool { get { state.withLock { $0.failNextCall } } set { state.withLock { $0.failNextCall = newValue } } }
    var refuseStarts: Bool { get { state.withLock { $0.refuseStarts } } set { state.withLock { $0.refuseStarts = newValue } } }
    var emitContentUpdateOnUpdate: Bool { get { state.withLock { $0.emitContentUpdateOnUpdate } } set { state.withLock { $0.emitContentUpdateOnUpdate = newValue } } }
    var startAttempts: Int { state.withLock { $0.startAttempts } }
    var startedKeys: [String] { state.withLock { $0.startedKeys } }
    var updateCalls: [RecordedUpdateCall] { state.withLock { $0.updateCalls } }
    func clearUpdateCalls() { state.withLock { $0.updateCalls.removeAll() } }
    func setBeforeUpdateHook(_ hook: (@Sendable () -> Void)?) { state.withLock { $0.beforeUpdateHook = hook } }
    func setAfterUpdateHook(_ hook: AfterUpdateHook?) { state.withLock { $0.afterUpdateHook = hook } }
    func setBeforeEndHook(_ hook: (@Sendable (String) async -> Void)?) { state.withLock { $0.beforeEndHook = hook } }
    var bufferedEventCount: Int { state.withLock { $0.bufferedEvents.count } }

    func areActivitiesEnabled() async -> Bool { state.withLock { $0.enabled } }
    func liveActivities() async -> [CountdownCardSnapshot] { liveSnapshot() }

    func start(_ request: CountdownActivityStartRequest) async throws -> CountdownCardSnapshot {
        state.withLock {
            $0.startAttempts += 1
            $0.startedKeys.append(request.key)
        }
        return try await calls.submit(.start) { [self] in
            try state.withLock { s in
                if s.failNextStart { s.failNextStart = false; throw FakeError.startFailed }
                if s.failNextCall { s.failNextCall = false; throw FakeError.startFailed }
                guard s.enabled, !s.refuseStarts else { throw FakeError.startFailed }
                let wallNow = clock.wallNowMs(), id = "local-\(s.nextCardSeq)"; s.nextCardSeq += 1
                let card = makeCard(
                    id: id, key: request.key, accountTag: request.accountTag, isPushed: false,
                    content: CountdownCardContent(endServerMs: request.endServerMs, zero: false, stamp: request.initialStamp),
                    appliedStamp: Int64(clamping: wallNow / 1_000), staleWallMs: request.staleWallMs, wallNow: wallNow,
                    localStartIntentID: request.startIntentID.isEmpty ? nil : request.startIntentID
                )
                s.cardsByID[id] = card; return card
            }
        }
    }

    func update(cardID: String, content: CountdownCardContent, staleWallMs: UInt64?, timestampSeconds: Int64) async throws -> CountdownCardSnapshot? {
        let updated = try await calls.submit(.update) { [self] in
            let hook = state.withLock { $0.beforeUpdateHook }
            hook?()
            return try withLockedEmission { s -> (CountdownCardSnapshot?, [CountdownActivityEvent]) in
                if s.failNextCall { s.failNextCall = false; throw FakeError.updateFailed }
                s.updateCalls.append(RecordedUpdateCall(
                    cardID: cardID, content: content, staleWallMs: staleWallMs, timestampSeconds: timestampSeconds
                ))
                guard var card = s.cardsByID[cardID] else { return (nil, []) }
                var events: [CountdownActivityEvent] = []
                if timestampSeconds >= card.appliedStamp {
                    if !card.isPushed { card.content = content }
                    card.key = card.content.shownKey ?? card.startKey
                    card.appliedStamp = timestampSeconds
                    if let staleWallMs { card.staleWallMs = staleWallMs }
                    redraw(&card, wallNow: clock.wallNowMs()); s.cardsByID[cardID] = card
                    if s.emitContentUpdateOnUpdate {
                        events.append(.contentUpdated(card))
                    }
                }
                return (card, events)
            }
        }
        if let updated {
            let afterHook = state.withLock { $0.afterUpdateHook }
            if let afterHook {
                await afterHook(updated)
            }
        }
        return updated
    }

    func end(cardID: String, timestampSeconds: Int64) async throws {
        let hook = state.withLock { $0.beforeEndHook }
        if let hook {
            await hook(cardID)
        }
        try await calls.submit(.end) { [self] in
            try state.withLock { s in
                if s.failNextCall { s.failNextCall = false; throw FakeError.endFailed }
                s.cardsByID.removeValue(forKey: cardID)
            }
        }
    }

    func events() -> AsyncStream<CountdownActivityEvent> {
        let id = UUID(), state = self.state
        return AsyncStream { continuation in
            state.withLock { $0.streams[id] = continuation }
            continuation.onTermination = { [weak state] _ in _ = state?.withLock { $0.streams.removeValue(forKey: id) } }
        }
    }

    @discardableResult func reorderEvent(from source: Int, to destination: Int) -> Bool { state.withLock { $0.bufferedEvents.moveElement(from: source, to: destination) } }
    @discardableResult func dropBufferedEvent(at index: Int) -> Bool {
        state.withLock { guard $0.bufferedEvents.indices.contains(index) else { return false }; $0.bufferedEvents.remove(at: index); return true }
    }
    @discardableResult func deliverNextEvent() -> Bool {
        let (event, targets) = state.withLock { s -> (CountdownActivityEvent?, [StreamContinuation]) in
            guard !s.bufferedEvents.isEmpty else { return (nil, []) }
            let next = s.bufferedEvents.removeFirst()
            if s.dropNextEvent { s.dropNextEvent = false; return (nil, []) }
            return (next, Array(s.streams.values))
        }
        guard let event else { return false }
        targets.forEach { $0.yield(event) }; return true
    }
    @discardableResult func deliverAllEvents() -> Int { var n = 0; while bufferedEventCount > 0 { if deliverNextEvent() { n += 1 } }; return n }

    @discardableResult func deliverPushToStart(accountTag: String?, key: String, content: CountdownCardContent, staleWallMs: UInt64?) -> CountdownCardSnapshot {
        let wallNow = clock.wallNowMs()
        return withLockedEmission { s in
            let id = "push-\(s.nextCardSeq)"; s.nextCardSeq += 1
            let card = makeCard(id: id, key: key, accountTag: accountTag, isPushed: true, content: content, appliedStamp: content.stamp, staleWallMs: staleWallMs, wallNow: wallNow)
            s.cardsByID[id] = card; return (card, [.started(card)])
        }
    }

    func deliverChannelContent(key: String, content: CountdownCardContent, staleWallMs: UInt64?, end: Bool = false) {
        let wallNow = clock.wallNowMs()
        withLockedEmission { s in
            var events: [CountdownActivityEvent] = []
            // A channel is the countdown its cards started for (`attributes.c`), whatever they show.
            for (id, existing) in s.cardsByID where existing.isPushed && existing.startKey == key && content.stamp >= existing.appliedStamp {
                if end {
                    s.cardsByID.removeValue(forKey: id)
                    events.append(.stateChanged(cardID: id, key: key, dismissedOrEnded: true))
                } else {
                    var updated = existing
                    updated.content = content; updated.appliedStamp = content.stamp; updated.staleWallMs = staleWallMs
                    updated.key = content.shownKey ?? updated.startKey
                    redraw(&updated, wallNow: wallNow); s.cardsByID[id] = updated
                    events.append(.contentUpdated(updated))
                }
            }
            return ((), events)
        }
    }

    @discardableResult func swipe(cardID: String) -> Bool {
        withLockedEmission { s in
            guard let card = s.cardsByID.removeValue(forKey: cardID) else { return (false, []) }
            return (true, [.stateChanged(cardID: cardID, key: card.key, dismissedOrEnded: true)])
        }
    }

    func setActivitiesEnabled(_ value: Bool) {
        withLockedEmission { s in
            s.enabled = value
            var events = value ? [] : s.cardsByID.values.map { CountdownActivityEvent.stateChanged(cardID: $0.id, key: $0.key, dismissedOrEnded: true) }
            if !value { s.cardsByID.removeAll() }
            events.append(.enablementChanged(value)); return ((), events)
        }
    }

    func seedCard(_ card: CountdownCardSnapshot) { state.withLock { $0.cardsByID[card.id] = card } }
    func liveSnapshot() -> [CountdownCardSnapshot] { state.withLock { $0.cardsByID.values.sorted { $0.id < $1.id } } }
    func orphanPendingContinuations() { calls.failAll(removingEntries: false, error: FakeError.orphaned) }
    func reboot() { state.withLock { $0.cardsByID.removeAll() }; calls.failAll(removingEntries: true, error: FakeError.orphaned) }

    private func makeCard(
        id: String, key: String, accountTag: String?, isPushed: Bool,
        content: CountdownCardContent, appliedStamp: Int64, staleWallMs: UInt64?, wallNow: UInt64,
        localStartIntentID: String? = nil
    ) -> CountdownCardSnapshot {
        var card = CountdownCardSnapshot(
            id: id, key: key, accountTag: accountTag, isPushed: isPushed, content: content,
            appliedStamp: appliedStamp, staleWallMs: staleWallMs, localStartIntentID: localStartIntentID
        )
        redraw(&card, wallNow: wallNow); return card
    }

    private func redraw(_ card: inout CountdownCardSnapshot, wallNow: UInt64) {
        card.drawn = renderRecord(card.key, card.accountTag, wallNow, card.staleWallMs)
        card.drawnWallMs = wallNow; card.isStaleAtDraw = card.staleWallMs.map { wallNow >= $0 } ?? false
    }

    @discardableResult private func withLockedEmission<T>(_ body: (inout State) throws -> (T, [CountdownActivityEvent])) rethrows -> T {
        let (value, emitted) = try state.withLock { s -> (T, Emitted) in
            let (v, events) = try body(&s); var out: Emitted = []
            for event in events {
                if s.deferEvents { s.bufferedEvents.append(event); continue }
                if s.dropNextEvent { s.dropNextEvent = false; continue }
                let targets = Array(s.streams.values); if !targets.isEmpty { out.append((event, targets)) }
            }
            return (v, out)
        }
        for (event, targets) in emitted { targets.forEach { $0.yield(event) } }
        return value
    }
}

/// Deterministic store-facts fake implementing `CountdownFactsSource` backed by a real
/// `CountdownIntakeJournal` and `CountdownOrder`.
final class FakeFactsSource: CountdownFactsSource, @unchecked Sendable {
    typealias AnswerHandler = @Sendable (CountdownAnswer?, String, Bool, inout CountdownFactsSnapshot) -> CountdownAnswerOutcome
    typealias BeforeAnswerHook = @Sendable (CountdownAnswer?, String, Bool) async -> Void
    typealias OnSaveLocalHook = @Sendable (CountdownLocalState, String, String?) async -> Void
    typealias SnapshotMutationHook = @Sendable (inout CountdownFactsSnapshot) -> Void
    typealias CatchUpHandler = @Sendable (inout CountdownFactsSnapshot) -> Bool
    typealias BeforeCatchUpHook = @Sendable () async -> Void
    typealias BeforeTapCatchUpHook = @Sendable (Int64) async -> Void

    enum TapCatchUpMode: Sendable {
        case reachHead
        case timeout
        case noOp
    }

    private struct State {
        var snapshot: CountdownFactsSnapshot
        var actionsByKey: [String: [CountdownActionRecord]] = [:]
        var unreadTargetsByLc: [Int64: CountdownUnreadTarget] = [:]
        var cutsByKey: [String: Int64] = [:]
        var chatLeavesByConv: [String: (seen: Int, cut: Int)] = [:]
        var customAnswerHandler: AnswerHandler? = nil
        var beforeAnswerHook: BeforeAnswerHook? = nil
        var afterAnswerHook: BeforeAnswerHook? = nil
        var onSaveLocalHook: OnSaveLocalHook? = nil
        var oneShotSnapshotHook: SnapshotMutationHook? = nil
        var oneShotSnapshotHookCountdown: Int = 0
        var failedReadsLeft: Int = 0
        var customCatchUpHandler: CatchUpHandler? = nil
        var beforeCatchUpHook: BeforeCatchUpHook? = nil
        var beforeTapCatchUpHook: BeforeTapCatchUpHook? = nil
        var tapCatchUpMode: TapCatchUpMode = .reachHead
        var recordedAnswers: [(answer: CountdownAnswer?, key: String, fromRow: Bool)] = []
        var promotedKeys: [[Int64]] = []
        var catchUpRequests = 0, tapCatchUpRequests = 0, signOutCompletions: [String] = []
        var orphanSweeps: [String?] = []
        var failSignOutPersist = false
        var failJournalRemoval = false
    }

    let journal: CountdownIntakeJournal
    private let ownsTempDir: URL?
    private let state: Locked<State>

    init(
        initial: CountdownFactsSnapshot = CountdownFactsSnapshot(),
        journal: CountdownIntakeJournal? = nil
    ) {
        if let journal {
            self.journal = journal
            self.ownsTempDir = nil
        } else {
            let dir = FileManager.default.temporaryDirectory
                .appending(path: "plain-cd-fake-journal-\(UUID().uuidString)", directoryHint: .isDirectory)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.journal = CountdownIntakeJournal(directory: dir)
            self.ownsTempDir = dir
        }
        var initState = State(snapshot: initial)
        for (key, fold) in initial.foldsByKey {
            if !fold.orderState.actions.isEmpty {
                initState.actionsByKey[key] = fold.orderState.actions
            }
            if let cut = fold.orderState.cutLc {
                initState.cutsByKey[key] = cut
            }
        }
        self.state = Locked(initState)
    }

    deinit {
        if let ownsTempDir {
            try? FileManager.default.removeItem(at: ownsTempDir)
        }
    }

    var recordedAnswers: [(answer: CountdownAnswer?, key: String, fromRow: Bool)] { state.withLock { $0.recordedAnswers } }
    var catchUpRequests: Int { state.withLock { $0.catchUpRequests } }
    var tapCatchUpRequests: Int { state.withLock { $0.tapCatchUpRequests } }
    var signOutCompletions: [String] { state.withLock { $0.signOutCompletions } }
    var orphanSweeps: [String?] { state.withLock { $0.orphanSweeps } }
    var promotedKeys: [[Int64]] { state.withLock { $0.promotedKeys } }
    var failSignOutPersist: Bool {
        get { state.withLock { $0.failSignOutPersist } }
        set { state.withLock { $0.failSignOutPersist = newValue } }
    }
    var tapCatchUpMode: TapCatchUpMode {
        get { state.withLock { $0.tapCatchUpMode } }
        set { state.withLock { $0.tapCatchUpMode = newValue } }
    }

    func actions(for key: String) -> [CountdownActionRecord] {
        state.withLock { $0.actionsByKey[key] ?? [] }
    }

    func seedAction(_ action: CountdownActionRecord) {
        state.withLock { s in
            var list = s.actionsByKey[action.key] ?? []
            list.removeAll { $0.lc == action.lc }
            list.append(action)
            list.sort { $0.lc < $1.lc }
            s.actionsByKey[action.key] = list
            if var fold = s.snapshot.foldsByKey[action.key] {
                fold.orderState.actions = list
                s.snapshot.foldsByKey[action.key] = fold
            }
        }
    }

    func unreadTarget(forLc lc: Int64) -> CountdownUnreadTarget? {
        state.withLock { $0.unreadTargetsByLc[lc] }
    }

    func cutLc(for key: String) -> Int64? {
        state.withLock { $0.cutsByKey[key] }
    }

    func setCut(key: String, cutLc: Int64) {
        state.withLock { s in
            s.cutsByKey[key] = max(s.cutsByKey[key] ?? cutLc, cutLc)
            if var fold = s.snapshot.foldsByKey[key] {
                fold.orderState.cutLc = s.cutsByKey[key]
                s.snapshot.foldsByKey[key] = fold
            }
        }
    }

    func setActionSentState(key: String, lc: Int64, sentState: CountdownActionSentState) {
        state.withLock { s in
            guard var list = s.actionsByKey[key], let idx = list.firstIndex(where: { $0.lc == lc }) else { return }
            list[idx].sentState = sentState
            s.actionsByKey[key] = list
            if var fold = s.snapshot.foldsByKey[key] {
                fold.orderState.actions = list
                s.snapshot.foldsByKey[key] = fold
            }
        }
    }

    func recordChatLeaveSeen(conversationServerID: String) {
        state.withLock { s in
            var cur = s.chatLeavesByConv[conversationServerID] ?? (0, 0)
            cur.seen += 1
            s.chatLeavesByConv[conversationServerID] = cur
        }
    }

    func resetAccountOrderState(from folds: [String: CountdownFoldSnapshot]) {
        state.withLock { s in
            s.actionsByKey = [:]
            s.cutsByKey = [:]
            s.unreadTargetsByLc = [:]
            for (key, fold) in folds {
                if !fold.orderState.actions.isEmpty {
                    s.actionsByKey[key] = fold.orderState.actions
                }
                if let cut = fold.orderState.cutLc {
                    s.cutsByKey[key] = cut
                }
            }
        }
    }

    func snapshot() async -> CountdownFactsSnapshot {
        state.withLock { s in
            guard s.oneShotSnapshotHook != nil else { return }
            s.oneShotSnapshotHookCountdown -= 1
            if s.oneShotSnapshotHookCountdown <= 0, let hook = s.oneShotSnapshotHook {
                s.oneShotSnapshotHook = nil
                s.oneShotSnapshotHookCountdown = 0
                let beforeTag = s.snapshot.signedInAccountTag
                let beforeIdentity = s.snapshot.accountIdentity
                hook(&s.snapshot)
                if s.snapshot.accountIdentity == beforeIdentity && s.snapshot.signedInAccountTag != beforeTag {
                    if let tag = s.snapshot.signedInAccountTag, !tag.isEmpty {
                        s.snapshot.accountIdentity = .signedIn(accountTag: tag)
                    } else {
                        s.snapshot.accountIdentity = .signedOut
                    }
                }
            }
        }
        let base = currentSnapshot()
        guard let tag = base.signedInAccountTag, !tag.isEmpty else { return base }
        journal.raiseLcFloor(to: base.nextLc, for: tag)
        let journalSnap = (try? await journal.snapshot(for: tag)) ?? CountdownJournalAccountSnapshot()
        let snap = state.withLock { s -> CountdownFactsSnapshot in
            let resolvedNextLc = max(s.snapshot.nextLc, journalSnap.nextLc, CountdownChoices.initialLc)
            s.snapshot.nextLc = resolvedNextLc
            var snap = s.snapshot
            snap.nextLc = resolvedNextLc
            snap.pendingCantRemovals = journalSnap.entries.compactMap { entry in
                guard !entry.lost, case .tap(let tap) = entry.kind, let removal = tap.cantReminderRemoval else {
                    return nil
                }
                return CountdownPendingCantRemoval(key: tap.key, lc: entry.lc, removal: removal)
            }
            for (key, var fold) in snap.foldsByKey {
                fold.orderState.fold.held = fold.held
                fold.orderState.fold.state = fold.state
                fold.orderState.fold.endServerMs = fold.endServerMs
                fold.orderState.journal = journalSnap.entries.filter { entry in
                    if case .tap(let tap) = entry.kind { return tap.key == key }
                    return false
                }
                if let stored = s.actionsByKey[key] {
                    fold.orderState.actions = stored
                }
                if let cut = s.cutsByKey[key] {
                    fold.orderState.cutLc = cut
                }
                snap.foldsByKey[key] = fold
            }
            return snap
        }
        journal.raiseLcFloor(to: snap.nextLc, for: tag)
        let failThisRead = state.withLock { s -> Bool in
            guard s.failedReadsLeft > 0 else { return false }
            s.failedReadsLeft -= 1
            return true
        }
        guard failThisRead else { return snap }
        // A failed store read, as `EngineCountdownFacts` reports it: no local rows, flagged.
        var failed = snap
        failed.localByKey = [:]
        failed.storeReadFailed = true
        return failed
    }

    /// The next `count` `snapshot()` calls report a failed store read (no local rows,
    /// `storeReadFailed`) without changing the live state.
    func failNextSnapshotReads(_ count: Int) { state.withLock { $0.failedReadsLeft = max(0, count) } }

    func saveLocalState(
        _ local: CountdownLocalState,
        for key: String,
        accountTag: String?,
        expectedGeneration _: UInt64?
    ) async {
        setLocalState(local, for: key)
        let hook = state.withLock { $0.onSaveLocalHook }
        if let hook {
            await hook(local, key, accountTag)
        }
    }

    func setSignOutOpen(for accountTag: String, keepingAccountTag: String? = nil) async throws {
        let (shouldFail, retiringEpoch) = state.withLock { ($0.failSignOutPersist, $0.snapshot.sessionEpoch) }
        if shouldFail { throw CountdownAccountEffectsStore.PersistenceError.writeFailed }
        try await journal.markAllTapsLost(
            for: accountTag,
            keepingAccountTag: keepingAccountTag,
            retiringEpoch: retiringEpoch
        )
        state.withLock { s in
            s.snapshot.signOutOpenForAccountTag = accountTag
            if s.snapshot.signedInAccountTag == accountTag {
                s.snapshot.signedInAccountTag = nil
                s.snapshot.accountIdentity = .signedOut
            }
            s.snapshot.sessionEpoch += 1
        }
    }

    func completeSignOut(for accountTag: String) async throws {
        try await completeSignOut(for: accountTag, keepingAccountTag: nil)
    }

    func completeSignOut(for accountTag: String, keepingAccountTag: String?) async throws {
        let shouldFail = state.withLock { $0.failSignOutPersist }
        if shouldFail { throw CountdownAccountEffectsStore.PersistenceError.writeFailed }
        try await journal.dropAccountBucket(for: accountTag, keepingAccountTag: keepingAccountTag)
        state.withLock { s in
            if s.snapshot.signOutOpenForAccountTag == accountTag { s.snapshot.signOutOpenForAccountTag = nil }
            s.signOutCompletions.append(accountTag)
        }
    }

    @discardableResult
    func sweepOrphanJournalBuckets(
        expectedIdentity: CountdownAccountIdentityState,
        expectedSessionEpoch: Int
    ) async -> Bool {
        guard expectedIdentity != .unavailable else { return false }
        let keepingTag: String? = switch expectedIdentity {
        case .signedIn(let tag): tag
        case .signedOut: nil
        case .unavailable: nil
        }
        let matches: Bool = state.withLock { s in
            guard s.snapshot.sessionEpoch == expectedSessionEpoch,
                  s.snapshot.accountIdentity == expectedIdentity
            else { return false }
            s.orphanSweeps.append(keepingTag)
            return true
        }
        guard matches else { return false }
        return (try? await journal.dropOrphanBuckets(
            keepingAccountTag: keepingTag,
            expectedSessionEpoch: expectedSessionEpoch
        )) ?? false
    }

    func allocateTapLc(
        for accountTag: String,
        expectedOwnership: CountdownOpOwnership?
    ) async -> Int64? {
        guard !accountTag.isEmpty else { return nil }
        let floor = state.withLock { $0.snapshot.nextLc }
        journal.raiseLcFloor(to: floor, for: accountTag)
        let fence: CountdownIntakeJournal.OwnershipFence? = expectedOwnership.flatMap { own in
            guard own.hasAccount, let tag = own.accountTag else { return nil }
            return CountdownIntakeJournal.OwnershipFence(accountTag: tag, sessionEpoch: own.sessionEpoch)
        }
        guard let lc = try? await journal.allocateReadLc(accountTag: accountTag, ownership: fence) else { return nil }
        state.withLock { s in
            s.snapshot.nextLc = max(s.snapshot.nextLc, lc + 1)
        }
        return lc
    }

    func appendJournalTap(
        accountTag: String,
        key: String,
        answer: CountdownJournalAnswer,
        momentServerMs: UInt64?,
        fromRow: Bool,
        postEnd: Bool,
        unread: Bool,
        unreadTarget: CountdownUnreadTarget?,
        tappedWallMs: UInt64,
        preallocatedLc: Int64?,
        plainReaction: CountdownPlainReactionPayload?,
        cantReminderRemoval: CountdownCantReminderRemoval?,
        expectedOwnership: CountdownOpOwnership?
    ) async -> CountdownJournalEntry? {
        guard !accountTag.isEmpty else { return nil }
        let floor = state.withLock { $0.snapshot.nextLc }
        journal.raiseLcFloor(to: floor, for: accountTag)
        let fence: CountdownIntakeJournal.OwnershipFence? = expectedOwnership.flatMap { own in
            guard own.hasAccount, let tag = own.accountTag else { return nil }
            return CountdownIntakeJournal.OwnershipFence(accountTag: tag, sessionEpoch: own.sessionEpoch)
        }
        let entry = try? await journal.appendTap(
            accountTag: accountTag,
            key: key,
            answer: answer,
            momentServerMs: momentServerMs,
            fromRow: fromRow,
            postEnd: postEnd,
            unread: unread,
            unreadTarget: unreadTarget,
            tappedWallMs: tappedWallMs,
            preallocatedLc: preallocatedLc,
            plainReaction: plainReaction,
            cantReminderRemoval: cantReminderRemoval,
            ownership: fence
        )
        if let entry {
            state.withLock { s in
                s.snapshot.nextLc = max(s.snapshot.nextLc, entry.lc + 1)
            }
        }
        return entry
    }

    /// Appends a `.cut` entry to `journal` while keeping `snapshot.nextLc` and `journal`'s lc
    /// floor synchronized, mirroring `MessagesEngine.recordBlockCut` / `recordImmediateLeaveCut`.
    @discardableResult
    func appendJournalCut(
        accountTag: String,
        scope: CountdownCutScope,
        key: String? = nil,
        conversationServerID: String? = nil,
        senderAccountID: String? = nil,
        provisionalWallMs: UInt64
    ) async -> CountdownJournalEntry? {
        guard !accountTag.isEmpty else { return nil }
        let floor = state.withLock { $0.snapshot.nextLc }
        journal.raiseLcFloor(to: floor, for: accountTag)
        guard let entry = try? await journal.appendCut(
            accountTag: accountTag,
            scope: scope,
            key: key,
            conversationServerID: conversationServerID,
            senderAccountID: senderAccountID,
            provisionalWallMs: provisionalWallMs
        ) else { return nil }
        state.withLock { s in
            s.snapshot.nextLc = max(s.snapshot.nextLc, entry.lc + 1)
        }
        return entry
    }

    /// Mirrors `MessagesEngine.drainQueue()` reaching head: allocates a fresh `readLc` from the
    /// unified monotonic `nextLc` / journal floor and advances `readLc`, `fullReadLc`, and `nextLc`.
    @discardableResult
    func completeFullQueueDrain() async -> Int64 {
        let (tag, floor) = state.withLock { s -> (String?, Int64) in
            let maxSeen = s.snapshot.localByKey.values.flatMap { $0.seenLcByCardID.values }.max() ?? 0
            let resolvedFloor = max(
                s.snapshot.nextLc,
                s.snapshot.readLc + 1,
                s.snapshot.fullReadLc + 1,
                maxSeen,
                CountdownChoices.initialLc
            )
            return (s.snapshot.signedInAccountTag, resolvedFloor)
        }
        let allocated: Int64
        if let tag, !tag.isEmpty {
            journal.raiseLcFloor(to: floor, for: tag)
            if let journalLc = try? await journal.allocateReadLc(accountTag: tag) {
                allocated = max(journalLc, floor)
            } else {
                allocated = floor
            }
            journal.raiseLcFloor(to: allocated + 1, for: tag)
        } else {
            allocated = floor
        }
        state.withLock { s in
            s.snapshot.nextLc = max(s.snapshot.nextLc, allocated + 1)
            s.snapshot.readLc = max(s.snapshot.readLc, allocated)
            s.snapshot.fullReadLc = max(s.snapshot.fullReadLc, allocated)
        }
        return allocated
    }

    func headJournalEntry(for accountTag: String) async -> CountdownJournalEntry? {
        guard !accountTag.isEmpty else { return nil }
        return try? await journal.headEntry(for: accountTag)
    }

    func setFailJournalRemoval(_ value: Bool) {
        state.withLock { $0.failJournalRemoval = value }
    }

    @discardableResult
    func removeJournalEntry(accountTag: String, lc: Int64) async -> Bool {
        guard !accountTag.isEmpty else { return false }
        let shouldFail = state.withLock { $0.failJournalRemoval }
        if shouldFail { return false }
        do {
            _ = try await journal.removeEntry(accountTag: accountTag, lc: lc)
            return true
        } catch {
            return false
        }
    }

    func drainJournalEntry(
        _ entry: CountdownJournalEntry,
        accountTag: String,
        expectedOwnership: CountdownOpOwnership?,
        hasOwnDeliveredRow: Bool
    ) async -> CountdownJournalDrainOutcome {
        if case .tap(let tap) = entry.kind {
            let isBlocked = state.withLock { s -> Bool in
                s.snapshot.signedInAccountTag == accountTag && s.snapshot.readLc <= entry.lc
            }
            if isBlocked {
                return .blockedWaitingForRead(entryLc: entry.lc)
            }
            let hook = state.withLock { $0.beforeAnswerHook }
            if let hook {
                await hook(tap.answer.countdownAnswer, tap.key, tap.fromRow)
            }
        }
        let outcome: CountdownJournalDrainOutcome = state.withLock { s in
            if let expectedOwnership, !expectedOwnership.matches(s.snapshot) {
                return .ownershipMismatch
            }
            guard s.snapshot.signedInAccountTag == accountTag else {
                return .ownershipMismatch
            }
            let signedIn = s.snapshot.signOutOpenForAccountTag != accountTag
            switch entry.kind {
            case .cut(let cut):
                let decision = CountdownOrder.drainDecision(
                    head: entry,
                    readLc: s.snapshot.readLc,
                    isAccountSignedIn: true,
                    signedIn: signedIn,
                    fold: CountdownOrderFold(),
                    answerable: false,
                    cutLc: nil,
                    stopLc: nil,
                    hasOwnDeliveredRow: false
                )
                guard case .cut(let resolvedCut, let newCutLc) = decision else {
                    return .ownershipMismatch
                }
                var affectedKey: String? = resolvedCut.key
                for (key, var fold) in s.snapshot.foldsByKey {
                    let matches: Bool = switch resolvedCut.scope {
                    case .key: resolvedCut.key == key
                    case .chat: resolvedCut.conversationServerID == fold.conversationID
                    case .sender: resolvedCut.senderAccountID == fold.senderAccountID
                    }
                    if matches {
                        let merged = max(s.cutsByKey[key] ?? newCutLc, newCutLc)
                        s.cutsByKey[key] = merged
                        fold.orderState.cutLc = merged
                        s.snapshot.foldsByKey[key] = fold
                        if affectedKey == nil { affectedKey = key }
                    }
                }
                return .drained(affectedKey: affectedKey, answerAccepted: false, markRowAnsweredNothing: false, enqueuedOutbox: false)

            case .tap(let tap):
                if s.snapshot.readLc <= entry.lc {
                    return .blockedWaitingForRead(entryLc: entry.lc)
                }
                let existingFold = s.snapshot.foldsByKey[tap.key]
                var orderFold = existingFold?.orderState.fold ?? CountdownOrderFold(
                    held: existingFold?.held ?? false,
                    state: existingFold?.state ?? .running,
                    endServerMs: existingFold?.endServerMs ?? 0
                )
                var answerable: Bool
                var tapForDecision = entry
                if signedIn && !entry.lost {
                    s.recordedAnswers.append((tap.answer.countdownAnswer, tap.key, tap.fromRow))
                }
                if let handler = s.customAnswerHandler, signedIn && !entry.lost {
                    let custom = handler(tap.answer.countdownAnswer, tap.key, tap.fromRow, &s.snapshot)
                    switch custom {
                    case .accepted:
                        answerable = true
                        var t = tap
                        t.momentServerMs = nil
                        tapForDecision = CountdownJournalEntry(lc: entry.lc, kind: .tap(t), lost: entry.lost)
                    case .ignoredLate:
                        answerable = true
                        var t = tap
                        t.momentServerMs = orderFold.endServerMs
                        tapForDecision = CountdownJournalEntry(lc: entry.lc, kind: .tap(t), lost: entry.lost)
                    case .ignoredNotAnswerable:
                        answerable = false
                    }
                } else {
                    answerable = signedIn
                        && (existingFold.map { f in
                            f.held && f.state == .running && !f.senderBlocked && f.member
                                && !f.deleted && !f.void && !f.historyIncomplete && !f.isMine
                        } ?? false)
                }
                if let refreshedFold = s.snapshot.foldsByKey[tap.key] {
                    orderFold.held = refreshedFold.held
                    orderFold.state = refreshedFold.state
                    orderFold.endServerMs = refreshedFold.endServerMs
                }
                let cutLc = s.cutsByKey[tap.key] ?? existingFold?.orderState.cutLc
                let stopLc = s.snapshot.localByKey[tap.key]?.stopLc
                let clientID = "fake-cid-\(entry.lc)"
                let decision = CountdownOrder.drainDecision(
                    head: tapForDecision,
                    readLc: s.snapshot.readLc,
                    isAccountSignedIn: true,
                    signedIn: signedIn,
                    fold: orderFold,
                    answerable: answerable,
                    cutLc: cutLc,
                    stopLc: stopLc,
                    hasOwnDeliveredRow: hasOwnDeliveredRow,
                    actionClientID: clientID
                )
                switch decision {
                case .empty, .cut:
                    return .ownershipMismatch
                case .blockedWaitingForRead:
                    return .blockedWaitingForRead(entryLc: entry.lc)
                case .tap(let action, let clearStop, let markRowAnsweredNothing):
                    var actions = s.actionsByKey[tap.key] ?? []
                    if !actions.contains(where: { $0.lc == action.lc }) {
                        actions.append(action)
                        actions.sort { $0.lc < $1.lc }
                        s.actionsByKey[tap.key] = actions
                    }
                    if action.unread, let target = tap.unreadTarget {
                        s.unreadTargetsByLc[action.lc] = target
                    }
                    if var fold = s.snapshot.foldsByKey[tap.key] {
                        fold.orderState.actions = actions
                        s.snapshot.foldsByKey[tap.key] = fold
                    }
                    if clearStop || markRowAnsweredNothing {
                        var local = s.snapshot.localByKey[tap.key] ?? CountdownLocalState()
                        if clearStop {
                            local.stopLc = nil
                            local.stopMark = false
                            local.stopRemoveOpen = false
                            local.stopEndOpen = []
                        }
                        if markRowAnsweredNothing {
                            local.rowAnsweredNothing = true
                        }
                        s.snapshot.localByKey[tap.key] = local
                    }
                    return .drained(
                        affectedKey: tap.key,
                        answerAccepted: action.sentState != .ignored,
                        markRowAnsweredNothing: markRowAnsweredNothing,
                        enqueuedOutbox: !action.unread && action.sentState == .queued
                    )
                }
            }
        }
        if case .tap(let tap) = entry.kind {
            let afterHook = state.withLock { $0.afterAnswerHook }
            if let afterHook {
                await afterHook(tap.answer.countdownAnswer, tap.key, tap.fromRow)
            }
        }
        return outcome
    }

    @discardableResult
    func promotePendingUnread(for accountTag: String) async -> Bool {
        state.withLock { s in
            guard s.snapshot.signedInAccountTag == accountTag,
                  s.snapshot.signOutOpenForAccountTag != accountTag
            else { return false }
            var promotedAny = false
            for key in s.actionsByKey.keys.sorted() {
                guard var fold = s.snapshot.foldsByKey[key], fold.held else { continue }
                let actions = s.actionsByKey[key] ?? []
                guard actions.contains(where: \.unread) else { continue }
                let answerable = fold.state == .running && !fold.senderBlocked && fold.member
                    && !fold.deleted && !fold.void && !fold.historyIncomplete && !fold.isMine
                let stopLc = s.snapshot.localByKey[key]?.stopLc
                guard let decision = CountdownOrder.promoteDecision(
                    actions: actions,
                    foldHeld: true,
                    answerable: answerable,
                    stopLc: stopLc
                ) else { continue }
                s.actionsByKey[key] = decision.updatedActions
                fold.orderState.actions = decision.updatedActions
                s.snapshot.foldsByKey[key] = fold
                s.promotedKeys.append(decision.promotedLcs)
                if decision.clearStop {
                    var local = s.snapshot.localByKey[key] ?? CountdownLocalState()
                    local.stopLc = nil
                    local.stopMark = false
                    local.stopRemoveOpen = false
                    local.stopEndOpen = []
                    s.snapshot.localByKey[key] = local
                }
                promotedAny = true
            }
            return promotedAny
        }
    }

    @discardableResult
    func processPendingLeaveCuts(for accountTag: String) async -> Bool {
        let pending = state.withLock { s -> [(conv: String, seen: Int, cut: Int)] in
            guard s.snapshot.signedInAccountTag == accountTag,
                  s.snapshot.signOutOpenForAccountTag != accountTag
            else { return [] }
            return s.chatLeavesByConv
                .filter { $0.value.seen > $0.value.cut }
                .sorted { $0.key < $1.key }
                .map { ($0.key, $0.value.seen, $0.value.cut) }
        }
        guard !pending.isEmpty else { return false }
        var didWork = false
        for item in pending {
            var currentCut = item.cut
            while true {
                let floor = state.withLock { $0.snapshot.nextLc }
                journal.raiseLcFloor(to: floor, for: accountTag)
                let nextLc = (try? await journal.peekNextLc(for: accountTag)) ?? CountdownChoices.initialLc
                guard let decision = CountdownOrder.leaveCutDecision(
                    isAccountSignedIn: true,
                    leavesSeen: item.seen,
                    leavesCut: currentCut,
                    nextLc: nextLc
                ) else { break }
                guard let entry = try? await journal.appendCut(
                    accountTag: accountTag,
                    scope: .chat,
                    conversationServerID: item.conv,
                    provisionalWallMs: 0
                ) else { break }
                state.withLock { s in
                    s.snapshot.nextLc = max(s.snapshot.nextLc, entry.lc + 1)
                    s.chatLeavesByConv[item.conv] = (seen: item.seen, cut: decision.newLeavesCut)
                    for (key, var fold) in s.snapshot.foldsByKey where fold.conversationID == item.conv {
                        let merged = max(s.cutsByKey[key] ?? entry.lc, entry.lc)
                        s.cutsByKey[key] = merged
                        fold.orderState.cutLc = merged
                        s.snapshot.foldsByKey[key] = fold
                    }
                }
                currentCut = decision.newLeavesCut
                didWork = true
            }
        }
        return didWork
    }

    @discardableResult
    func catchUpForTap(throughLc: Int64) async -> Bool {
        let hook = state.withLock { s -> BeforeTapCatchUpHook? in
            s.tapCatchUpRequests += 1
            return s.beforeTapCatchUpHook
        }
        if let hook { await hook(throughLc) }
        let (tag, mode, floor) = state.withLock { ($0.snapshot.signedInAccountTag, $0.tapCatchUpMode, $0.snapshot.nextLc) }
        guard let tag, !tag.isEmpty else { return false }
        switch mode {
        case .noOp:
            return false
        case .timeout:
            journal.raiseLcFloor(to: max(floor, throughLc + 1), for: tag)
            guard let readLc = try? await journal.allocateReadLc(accountTag: tag) else { return false }
            let nextFloor = state.withLock { s -> Int64 in
                let target = max(readLc, throughLc + 1)
                s.snapshot.readLc = max(s.snapshot.readLc, target)
                s.snapshot.nextLc = max(s.snapshot.nextLc, target + 1)
                return s.snapshot.nextLc
            }
            journal.raiseLcFloor(to: nextFloor, for: tag)
            return false
        case .reachHead:
            journal.raiseLcFloor(to: max(floor, throughLc + 1), for: tag)
            guard let readLc = try? await journal.allocateReadLc(accountTag: tag) else { return false }
            let nextFloor = state.withLock { s -> Int64 in
                let target = max(readLc, throughLc + 1)
                s.snapshot.readLc = max(s.snapshot.readLc, target)
                s.snapshot.fullReadLc = max(s.snapshot.fullReadLc, target)
                s.snapshot.nextLc = max(s.snapshot.nextLc, target + 1)
                return s.snapshot.nextLc
            }
            journal.raiseLcFloor(to: nextFloor, for: tag)
            return true
        }
    }

    @discardableResult
    func requestCatchUp() async -> Bool {
        let hook = state.withLock { $0.beforeCatchUpHook }
        if let hook { await hook() }
        return state.withLock { s in
            s.catchUpRequests += 1
            if let handler = s.customCatchUpHandler {
                return handler(&s.snapshot)
            }
            return false
        }
    }

    func isFoldHiddenSync(for key: String) -> Bool {
        state.withLock { $0.snapshot.foldsByKey[key]?.isHidden == true }
    }

    func mutate(_ body: (inout CountdownFactsSnapshot) -> Void) {
        state.withLock { s in
            let beforeTag = s.snapshot.signedInAccountTag
            let beforeIdentity = s.snapshot.accountIdentity
            body(&s.snapshot)
            if s.snapshot.accountIdentity == beforeIdentity && s.snapshot.signedInAccountTag != beforeTag {
                if let tag = s.snapshot.signedInAccountTag, !tag.isEmpty {
                    s.snapshot.accountIdentity = .signedIn(accountTag: tag)
                } else {
                    s.snapshot.accountIdentity = .signedOut
                }
            }
        }
    }
    func setAnswerHandler(_ handler: AnswerHandler?) { state.withLock { $0.customAnswerHandler = handler } }
    func setBeforeAnswerHook(_ hook: BeforeAnswerHook?) { state.withLock { $0.beforeAnswerHook = hook } }
    func setAfterAnswerHook(_ hook: BeforeAnswerHook?) { state.withLock { $0.afterAnswerHook = hook } }
    func setOnSaveLocalHook(_ hook: OnSaveLocalHook?) { state.withLock { $0.onSaveLocalHook = hook } }
    /// Runs `hook` once against the live snapshot state at the start of the `onCall`-th subsequent
    /// `snapshot()` call (1-based: `onCall == 1` runs on the very next `snapshot()`).
    func setOneShotSnapshotHook(onCall: Int = 1, _ hook: SnapshotMutationHook?) {
        state.withLock { s in
            if let hook {
                s.oneShotSnapshotHook = hook
                s.oneShotSnapshotHookCountdown = max(1, onCall)
            } else {
                s.oneShotSnapshotHook = nil
                s.oneShotSnapshotHookCountdown = 0
            }
        }
    }
    func setCatchUpHandler(_ handler: CatchUpHandler?) { state.withLock { $0.customCatchUpHandler = handler } }
    func setBeforeCatchUpHook(_ hook: BeforeCatchUpHook?) { state.withLock { $0.beforeCatchUpHook = hook } }
    func setBeforeTapCatchUpHook(_ hook: BeforeTapCatchUpHook?) { state.withLock { $0.beforeTapCatchUpHook = hook } }
    /// Mirrors process relaunch with durable L3b watermarks: `readLc`, `fullReadLc`, `nextLc`,
    /// and persisted `seenLcByCardID` survive relaunch untouched (no launch reset needed because
    /// `lc` values are durable).
    func simulateRelaunch() {
        let sync: (String?, Int64) = state.withLock { s in
            let maxSeen = s.snapshot.localByKey.values.flatMap { $0.seenLcByCardID.values }.max() ?? 0
            let resolved = max(s.snapshot.nextLc, s.snapshot.readLc + 1, s.snapshot.fullReadLc + 1, maxSeen, CountdownChoices.initialLc)
            s.snapshot.nextLc = resolved
            return (s.snapshot.signedInAccountTag, resolved)
        }
        if let tag = sync.0, !tag.isEmpty {
            journal.raiseLcFloor(to: sync.1, for: tag)
        }
    }
    func currentSnapshot() -> CountdownFactsSnapshot {
        state.withLock { s in
            var snap = s.snapshot
            for (key, var fold) in snap.foldsByKey {
                fold.orderState.fold.held = fold.held
                fold.orderState.fold.state = fold.state
                fold.orderState.fold.endServerMs = fold.endServerMs
                if let stored = s.actionsByKey[key] {
                    fold.orderState.actions = stored
                }
                if let cut = s.cutsByKey[key] {
                    fold.orderState.cutLc = cut
                }
                snap.foldsByKey[key] = fold
            }
            return snap
        }
    }
    func localState(for key: String) -> CountdownLocalState { state.withLock { $0.snapshot.localByKey[key] ?? CountdownLocalState() } }
    func setFold(_ fold: CountdownFoldSnapshot) {
        state.withLock { s in
            var updated = fold
            updated.orderState.fold.held = updated.held
            updated.orderState.fold.state = updated.state
            updated.orderState.fold.endServerMs = updated.endServerMs
            if let existingActions = s.actionsByKey[fold.key], !existingActions.isEmpty, updated.orderState.actions.isEmpty {
                updated.orderState.actions = existingActions
            } else if !updated.orderState.actions.isEmpty {
                s.actionsByKey[fold.key] = updated.orderState.actions
            }
            if let existingCut = s.cutsByKey[fold.key], updated.orderState.cutLc == nil {
                updated.orderState.cutLc = existingCut
            } else if let cut = updated.orderState.cutLc {
                s.cutsByKey[fold.key] = cut
            }
            s.snapshot.foldsByKey[fold.key] = updated
        }
    }
    func setLocalState(_ local: CountdownLocalState, for key: String) { state.withLock { $0.snapshot.localByKey[key] = local } }
}

/// Complete deterministic test harness wiring `CountdownEffectsRunner` to all 5 fakes and
/// supporting simulated process crash + relaunch.
final class FakeCountdownEnvironment: @unchecked Sendable {
    let clock: FakeClock, recordStore: FakeRecordStore, notifications: FakeNotificationCenter
    let activityKit: FakeActivityKit, facts: FakeFactsSource, config: CountdownEffectsConfig
    private let rules: Locked<[String]>
    private let makeRunner: @Sendable (CountdownEffectLock) -> CountdownEffectsRunner
    private(set) var lock: CountdownEffectLock
    private(set) var runner: CountdownEffectsRunner

    init(
        accountTag: String? = "acctA", serverNowMs: UInt64 = 10_000_000, sampled: Bool = true,
        config: CountdownEffectsConfig = .default, lockDirectory: URL? = nil,
        nseFiles: (any CountdownNSEFilesLike)? = nil
    ) {
        let clock = FakeClock(serverNowMs: serverNowMs, sampled: sampled), recordStore = FakeRecordStore()
        let notifications = FakeNotificationCenter(clock: clock, dueWindowMs: config.dueWindowMs)
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let facts = FakeFactsSource(initial: CountdownFactsSnapshot(
            signedInAccountTag: accountTag, isForeground: true, readLc: 0, fullReadLc: 0, nextLc: 1
        ))
        let effectLock = CountdownEffectLock(lockDirectory: lockDirectory)
        let rules = Locked<[String]>([])
        let factory: @Sendable (CountdownEffectLock) -> CountdownEffectsRunner = { lock in
            CountdownEffectsRunner(
                notifications: notifications, activityKit: activityKit, recordStore: recordStore,
                clock: clock, lock: lock, facts: facts, nseFiles: nseFiles,
                config: config, scheduleBoundaryTimer: false,
                onRuleHit: { rule in rules.withLock { $0.append(rule) } }
            )
        }
        self.clock = clock; self.recordStore = recordStore; self.notifications = notifications
        self.activityKit = activityKit; self.facts = facts; self.config = config
        self.rules = rules; self.lock = effectLock; self.makeRunner = factory
        self.runner = factory(effectLock)
    }

    var rulesHit: [String] { rules.withLock { $0 } }
    func clearRulesHit() { rules.withLock { $0.removeAll() } }

    @discardableResult func simulateProcessCrash(lockDirectory: URL? = nil) async -> CountdownEffectsRunner {
        await runner.stop()
        notifications.orphanPendingContinuations(); activityKit.orphanPendingContinuations()
        lock = CountdownEffectLock(lockDirectory: lockDirectory)
        runner = makeRunner(lock)
        return runner
    }

    @discardableResult func simulateProcessRelaunch(lockDirectory: URL? = nil) async -> CountdownEffectsRunner {
        let next = await simulateProcessCrash(lockDirectory: lockDirectory)
        facts.simulateRelaunch()
        return next
    }
}

private final class BoundedAwaitGate<T: Sendable>: @unchecked Sendable {
    enum Outcome: Sendable {
        case value(T)
        case failure(any Error)
        case timedOut
        case cancelled
    }

    private let lock = NSLock()
    private var continuation: CheckedContinuation<Outcome, Never>?
    private var pending: Outcome?
    private var done = false

    func wait() async -> Outcome {
        await withCheckedContinuation { cont in
            let immediate: Outcome? = {
                lock.lock(); defer { lock.unlock() }
                if let pending {
                    self.pending = nil
                    done = true
                    return pending
                }
                continuation = cont
                return nil
            }()
            if let immediate {
                cont.resume(returning: immediate)
            }
        }
    }

    func finish(_ outcome: Outcome) {
        let cont: CheckedContinuation<Outcome, Never>? = {
            lock.lock(); defer { lock.unlock() }
            guard !done else { return nil }
            done = true
            if let existing = continuation {
                continuation = nil
                return existing
            }
            pending = outcome
            return nil
        }()
        cont?.resume(returning: outcome)
    }
}

/// Awaits `operation` with a hang guard by racing two unstructured tasks (`operation` and a
/// timer) against a single shared continuation (`BoundedAwaitGate`), cancelling whichever side
/// loses without waiting for an operation that ignores cancellation. If the operation stalls for
/// the bound, reports a timeout naming `label` (recording a test failure via `Issue.record` unless
/// `onTimeout` is supplied) and returns `nil` instead of hanging. A stall is time with no call to
/// this test's countdown fakes (`FakeProgress`); a test that made none has a plain deadline. A
/// spin that keeps calling them meets the suite's time limit, which cancels the wait.
@discardableResult
func awaitBounded<T: Sendable>(
    _ label: String,
    // 10 s default: generous enough that normal async hops never flake on a loaded test Mac,
    // while failing fast with the stuck await's label well under the 1-minute suite time limit.
    seconds: Double = 10,
    fileID: String = #fileID,
    line: Int = #line,
    onTimeout: (@Sendable (String) -> Void)? = nil,
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T? {
    try Task.checkCancellation()
    let gate = BoundedAwaitGate<T>()
    let opTask = Task {
        do {
            let value = try await operation()
            gate.finish(.value(value))
        } catch {
            gate.finish(.failure(error))
        }
    }
    let progress = FakeProgress.existingForCurrentTest()
    let timerTask = Task {
        let bound = Duration.seconds(seconds)
        var seen = progress?.count
        var quietSince = ContinuousClock.now
        do {
            while true {
                // The hang guard's look (not a timing guess): with no fakes, one look at the bound;
                // with them, a look a quarter-bound apart, the bound restarting at each call seen.
                let now = ContinuousClock.now
                let remaining = bound - quietSince.duration(to: now)
                if remaining <= .zero {
                    gate.finish(.timedOut)
                    return
                }
                try await Task.sleep(for: progress == nil ? remaining : min(remaining, bound / 4))
                if let progress, progress.count != seen {
                    seen = progress.count
                    quietSince = ContinuousClock.now
                }
            }
        } catch {
            // Cancelled before the bound elapsed.
        }
    }
    let outcome = await withTaskCancellationHandler {
        await gate.wait()
    } onCancel: {
        opTask.cancel()
        timerTask.cancel()
        gate.finish(.cancelled)
    }
    opTask.cancel()
    timerTask.cancel()
    switch outcome {
    case .value(let value):
        return value
    case .failure(let error):
        throw error
    case .timedOut:
        let stalled = progress == nil ? "" : " with no countdown fake called"
        let message = "Timed out after \(seconds)s\(stalled) waiting for \(label) (\(fileID):\(line))"
        if let onTimeout {
            onTimeout(message)
        } else {
            Issue.record("\(message)")
        }
        return nil
    case .cancelled:
        // The suite's time limit, most likely: name the wait it ended.
        Issue.record("Cancelled while waiting for \(label) (\(fileID):\(line))")
        throw CancellationError()
    }
}
