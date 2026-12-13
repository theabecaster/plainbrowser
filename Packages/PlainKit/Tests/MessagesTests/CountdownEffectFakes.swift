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
    init(_ value: Value) { self.value = value }
    func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        lock.lock(); defer { lock.unlock() }
        return try body(&value)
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

    typealias BeforeDeliveredHook = @Sendable () async -> Void

    private struct State {
        var settings = CountdownNotificationSettings(authorizationAllowed: true, showPreviewsAlways: true)
        var pendingByID: [String: CountdownRequestSnapshot] = [:]
        var deliveredList: [CountdownDeliveredRowSnapshot] = [], hiddenRings: [CountdownDeliveredRowSnapshot] = []
        var failNextAdd = false, failAllAdds = false, delayListShowingRing = false
        var rings = 0, firedIDs: [String] = [], droppedIDs: [String] = [], removalsSubmitted = 0, addAttempts = 0
        var removedDeliveredIdentifiers: [String] = []
        var beforeDeliveredHook: BeforeDeliveredHook? = nil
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
    func setBeforeDeliveredHook(_ hook: BeforeDeliveredHook?) { state.withLock { $0.beforeDeliveredHook = hook } }

    func setSettings(_ newSettings: CountdownNotificationSettings) { state.withLock { $0.settings = newSettings } }
    func settings() async -> CountdownNotificationSettings { state.withLock { $0.settings } }
    func pendingRequests() async -> [CountdownRequestSnapshot] { pendingSnapshot() }
    func deliveredNotifications() async -> [CountdownDeliveredRowSnapshot] {
        let hook = state.withLock { $0.beforeDeliveredHook }
        if let hook { await hook() }
        return deliveredSnapshot()
    }

    func add(_ payload: CountdownReminderPayload) async throws {
        state.withLock { $0.addAttempts += 1 }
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
            state.withLock { s in s.deliveredList.removeAll { idSet.contains($0.id) }; s.hiddenRings.removeAll { idSet.contains($0.id) } }
        }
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
    var updateCalls: [RecordedUpdateCall] { state.withLock { $0.updateCalls } }
    func clearUpdateCalls() { state.withLock { $0.updateCalls.removeAll() } }
    func setBeforeUpdateHook(_ hook: (@Sendable () -> Void)?) { state.withLock { $0.beforeUpdateHook = hook } }
    func setAfterUpdateHook(_ hook: AfterUpdateHook?) { state.withLock { $0.afterUpdateHook = hook } }
    func setBeforeEndHook(_ hook: (@Sendable (String) async -> Void)?) { state.withLock { $0.beforeEndHook = hook } }
    var bufferedEventCount: Int { state.withLock { $0.bufferedEvents.count } }

    func areActivitiesEnabled() async -> Bool { state.withLock { $0.enabled } }
    func liveActivities() async -> [CountdownCardSnapshot] { liveSnapshot() }

    func start(_ request: CountdownActivityStartRequest) async throws -> CountdownCardSnapshot {
        state.withLock { $0.startAttempts += 1 }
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
            for (id, existing) in s.cardsByID where existing.isPushed && existing.key == key && content.stamp >= existing.appliedStamp {
                if end {
                    s.cardsByID.removeValue(forKey: id)
                    events.append(.stateChanged(cardID: id, key: key, dismissedOrEnded: true))
                } else {
                    var updated = existing
                    updated.content = content; updated.appliedStamp = content.stamp; updated.staleWallMs = staleWallMs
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

/// Deterministic store-facts fake implementing `CountdownFactsSource`.
final class FakeFactsSource: CountdownFactsSource, @unchecked Sendable {
    typealias AnswerHandler = @Sendable (CountdownAnswer?, String, Bool, inout CountdownFactsSnapshot) -> CountdownAnswerOutcome
    typealias BeforeAnswerHook = @Sendable (CountdownAnswer?, String, Bool) async -> Void
    typealias OnSaveLocalHook = @Sendable (CountdownLocalState, String, String?) async -> Void
    typealias CatchUpHandler = @Sendable (inout CountdownFactsSnapshot) -> Bool
    typealias BeforeCatchUpHook = @Sendable () async -> Void

    private struct AnswerSeqKey: Hashable {
        var accountTag: String?
        var sessionEpoch: Int
        var key: String
    }

    private struct State {
        var snapshot: CountdownFactsSnapshot
        var customAnswerHandler: AnswerHandler? = nil
        var beforeAnswerHook: BeforeAnswerHook? = nil
        var afterAnswerHook: BeforeAnswerHook? = nil
        var onSaveLocalHook: OnSaveLocalHook? = nil
        var customCatchUpHandler: CatchUpHandler? = nil
        var beforeCatchUpHook: BeforeCatchUpHook? = nil
        var recordedAnswers: [(answer: CountdownAnswer?, key: String, fromRow: Bool)] = []
        var highestAnswerSeqByKey: [AnswerSeqKey: Int] = [:]
        var catchUpRequests = 0, signOutCompletions: [String] = []
        var failSignOutPersist = false
    }

    private let state: Locked<State>
    init(initial: CountdownFactsSnapshot = CountdownFactsSnapshot()) { self.state = Locked(State(snapshot: initial)) }

    var recordedAnswers: [(answer: CountdownAnswer?, key: String, fromRow: Bool)] { state.withLock { $0.recordedAnswers } }
    var catchUpRequests: Int { state.withLock { $0.catchUpRequests } }
    var signOutCompletions: [String] { state.withLock { $0.signOutCompletions } }
    var failSignOutPersist: Bool {
        get { state.withLock { $0.failSignOutPersist } }
        set { state.withLock { $0.failSignOutPersist = newValue } }
    }

    func snapshot() async -> CountdownFactsSnapshot { currentSnapshot() }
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
    func setSignOutOpen(for accountTag: String, keepingAccountTag _: String? = nil) async throws {
        try state.withLock { s in
            if s.failSignOutPersist { throw CountdownAccountEffectsStore.PersistenceError.writeFailed }
            s.snapshot.signOutOpenForAccountTag = accountTag
            if s.snapshot.signedInAccountTag == accountTag { s.snapshot.signedInAccountTag = nil }
        }
    }
    func completeSignOut(for accountTag: String) async throws {
        try state.withLock { s in
            if s.failSignOutPersist { throw CountdownAccountEffectsStore.PersistenceError.writeFailed }
            if s.snapshot.signOutOpenForAccountTag == accountTag { s.snapshot.signOutOpenForAccountTag = nil }
            s.signOutCompletions.append(accountTag)
        }
    }
    func recordAnswer(
        _ answer: CountdownAnswer?,
        for key: String,
        fromRow: Bool,
        expectedOwnership: CountdownOpOwnership?,
        answerSeq: Int?
    ) async -> CountdownAnswerOutcome {
        let hook = state.withLock { $0.beforeAnswerHook }
        if let hook {
            await hook(answer, key, fromRow)
        }
        let outcome: CountdownAnswerOutcome = state.withLock { s in
            if let expectedOwnership, !expectedOwnership.matchesSignedIn(s.snapshot) {
                return .ignoredNotAnswerable
            }
            if let answerSeq {
                let seqKey = AnswerSeqKey(
                    accountTag: s.snapshot.signedInAccountTag,
                    sessionEpoch: s.snapshot.sessionEpoch,
                    key: key
                )
                if let highest = s.highestAnswerSeqByKey[seqKey], answerSeq <= highest {
                    return .ignoredNotAnswerable
                }
                s.highestAnswerSeqByKey[seqKey] = answerSeq
            }
            s.recordedAnswers.append((answer, key, fromRow))
            if let handler = s.customAnswerHandler { return handler(answer, key, fromRow, &s.snapshot) }
            guard var fold = s.snapshot.foldsByKey[key], fold.held, fold.state == .running,
                  !fold.senderBlocked, fold.member, !fold.deleted, !fold.void else { return .ignoredNotAnswerable }
            fold.effectiveAnswer = answer; fold.selectionAnswer = answer
            if answer?.asksForReminder == true { fold.isSuppressed = false }
            s.snapshot.foldsByKey[key] = fold; return .accepted
        }
        let afterHook = state.withLock { $0.afterAnswerHook }
        if let afterHook {
            await afterHook(answer, key, fromRow)
        }
        return outcome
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

    func mutate(_ body: (inout CountdownFactsSnapshot) -> Void) { state.withLock { body(&$0.snapshot) } }
    func setAnswerHandler(_ handler: AnswerHandler?) { state.withLock { $0.customAnswerHandler = handler } }
    func setBeforeAnswerHook(_ hook: BeforeAnswerHook?) { state.withLock { $0.beforeAnswerHook = hook } }
    func setAfterAnswerHook(_ hook: BeforeAnswerHook?) { state.withLock { $0.afterAnswerHook = hook } }
    func setOnSaveLocalHook(_ hook: OnSaveLocalHook?) { state.withLock { $0.onSaveLocalHook = hook } }
    func setCatchUpHandler(_ handler: CatchUpHandler?) { state.withLock { $0.customCatchUpHandler = handler } }
    func setBeforeCatchUpHook(_ hook: BeforeCatchUpHook?) { state.withLock { $0.beforeCatchUpHook = hook } }
    /// Mirrors `MessagesEngine.openEnrolledStore()` on process relaunch: resets process-local
    /// drain start/completion generations to 0 and normalizes prior-launch card sightings to 0
    /// so every prior sighting requires a drain that starts AFTER launch (§13.4 row 8).
    func simulateRelaunch() {
        state.withLock { s in
            s.snapshot.drainStartGeneration = 0
            s.snapshot.drainsCompleted = 0
            for (k, var loc) in s.snapshot.localByKey {
                if !loc.seenDrainByCardID.isEmpty {
                    for cardID in loc.seenDrainByCardID.keys {
                        loc.seenDrainByCardID[cardID] = 0
                    }
                    s.snapshot.localByKey[k] = loc
                }
            }
        }
    }
    func currentSnapshot() -> CountdownFactsSnapshot { state.withLock { $0.snapshot } }
    func localState(for key: String) -> CountdownLocalState { state.withLock { $0.snapshot.localByKey[key] ?? CountdownLocalState() } }
    func setFold(_ fold: CountdownFoldSnapshot) { state.withLock { $0.snapshot.foldsByKey[fold.key] = fold } }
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
        config: CountdownEffectsConfig = .default, lockDirectory: URL? = nil
    ) {
        let clock = FakeClock(serverNowMs: serverNowMs, sampled: sampled), recordStore = FakeRecordStore()
        let notifications = FakeNotificationCenter(clock: clock, dueWindowMs: config.dueWindowMs)
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let facts = FakeFactsSource(initial: CountdownFactsSnapshot(signedInAccountTag: accountTag, isForeground: true, drainsCompleted: 1))
        let effectLock = CountdownEffectLock(lockDirectory: lockDirectory)
        let rules = Locked<[String]>([])
        let factory: @Sendable (CountdownEffectLock) -> CountdownEffectsRunner = { lock in
            CountdownEffectsRunner(
                notifications: notifications, activityKit: activityKit, recordStore: recordStore,
                clock: clock, lock: lock, facts: facts, config: config, scheduleBoundaryTimer: false,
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

/// Awaits `operation` with a hard time bound by racing two unstructured tasks (`operation` and a
/// timer) against a single shared continuation (`BoundedAwaitGate`), cancelling whichever side
/// loses without waiting for an operation that ignores cancellation. If the bound expires, reports
/// a timeout naming `label` (recording a test failure via `Issue.record` unless `onTimeout` is
/// supplied) and returns `nil` instead of hanging.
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
    let timerTask = Task {
        do {
            try await Task.sleep(for: .seconds(seconds))
            gate.finish(.timedOut)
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
        let message = "Timed out after \(seconds)s waiting for \(label) (\(fileID):\(line))"
        if let onTimeout {
            onTimeout(message)
        } else {
            Issue.record("\(message)")
        }
        return nil
    case .cancelled:
        throw CancellationError()
    }
}
