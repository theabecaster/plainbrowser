import Foundation
@testable import Messages
import MessagesCore

// Deterministic, controllable test fakes for the four effect ports and store-facts source
// (build/l2-design-plan.md §3.3). Compiles and runs on macOS in `MessagesTests` with zero wall-clock
// sleeps. Every fake exposes knobs to defer/apply/reorder calls, drop/reorder events, delay a
// delivered list showing a ring, fail adds or starts, and simulate a process crash.

/// Deterministic clock fake implementing `CountdownClockLike` (G2 unsampled/sampled per boot).
final class FakeClock: CountdownClockLike, @unchecked Sendable {
    private let lock = NSLock()
    private var trueServerNowMs: UInt64
    private var sampled: Bool
    private var skewMs: Int64
    private var highWaterMarkMs: UInt64
    private var wallOffsetMs: Int64
    private var boot: Int64
    private var _badClockDetected = false

    var badClockDetected: Bool {
        lock.withLock { _badClockDetected }
    }

    init(
        serverNowMs: UInt64 = 10_000_000,
        wallOffsetMs: Int64 = 0,
        sampled: Bool = true,
        skewMs: Int64 = 0,
        bootSession: Int64 = 1
    ) {
        self.trueServerNowMs = serverNowMs
        self.sampled = sampled
        self.skewMs = skewMs
        self.highWaterMarkMs = sampled ? Self.shifted(serverNowMs, by: skewMs) : 0
        self.wallOffsetMs = wallOffsetMs
        self.boot = bootSession
    }

    var bootSession: Int64 {
        lock.withLock { boot }
    }

    func wallNowMs() -> UInt64 {
        lock.withLock { Self.shifted(trueServerNowMs, by: wallOffsetMs) }
    }

    func sampledServerNowMs() -> UInt64? {
        lock.withLock {
            guard sampled else { return nil }
            let raw = Self.shifted(trueServerNowMs, by: skewMs)
            let mono = max(raw, highWaterMarkMs)
            if mono < highWaterMarkMs { _badClockDetected = true }
            highWaterMarkMs = mono
            return mono
        }
    }

    func serverMinusWallMs() -> Int64? {
        lock.withLock {
            guard sampled else { return nil }
            let raw = Self.shifted(trueServerNowMs, by: skewMs)
            let server = max(raw, highWaterMarkMs)
            highWaterMarkMs = server
            let wall = Self.shifted(trueServerNowMs, by: wallOffsetMs)
            return Int64(clamping: server) &- Int64(clamping: wall)
        }
    }

    func advanceServer(byMs delta: UInt64) {
        lock.withLock {
            let (next, overflow) = trueServerNowMs.addingReportingOverflow(delta)
            trueServerNowMs = overflow ? UInt64.max : next
        }
    }

    func sample(skewMs newSkew: Int64 = 0) {
        lock.withLock {
            skewMs = newSkew
            sampled = true
            let raw = Self.shifted(trueServerNowMs, by: newSkew)
            if raw > highWaterMarkMs { highWaterMarkMs = raw }
        }
    }

    func jumpWall(byMs delta: Int64) {
        lock.withLock { wallOffsetMs &+= delta }
    }

    func reboot() {
        lock.withLock {
            boot &+= 1
            sampled = false
            skewMs = 0
            highWaterMarkMs = 0
        }
    }

    private static func shifted(_ base: UInt64, by delta: Int64) -> UInt64 {
        if delta >= 0 {
            let (sum, overflow) = base.addingReportingOverflow(UInt64(delta))
            return overflow ? UInt64.max : sum
        }
        let mag = UInt64(bitPattern: 0 &- delta)
        return base > mag ? base - mag : 0
    }
}

/// Deterministic App Group record store fake implementing `CountdownRecordStoreLike`.
final class FakeRecordStore: CountdownRecordStoreLike, @unchecked Sendable {
    private let lock = NSLock()
    private var revCounter = 0
    private var records: [String: CountdownRecordContent] = [:]
    private var unlocked = true
    private var _writeCount = 0

    var writeCount: Int {
        lock.withLock { _writeCount }
    }

    func readAll() async -> (revCounter: Int, records: [String: CountdownRecordContent]) {
        lock.withLock { (revCounter, records) }
    }

    func write(revCounter newRev: Int, records newRecords: [String: CountdownRecordContent]) async {
        lock.withLock {
            revCounter = newRev
            records = newRecords
            _writeCount += 1
        }
    }

    func isUnlocked() async -> Bool {
        lock.withLock { unlocked }
    }

    func setUnlocked(_ value: Bool) {
        lock.withLock { unlocked = value }
    }

    func snapshot() -> (revCounter: Int, records: [String: CountdownRecordContent]) {
        lock.withLock { (revCounter, records) }
    }

    func record(for key: String) -> CountdownRecordContent? {
        lock.withLock { records[key] }
    }

    func renderCard(for key: String, wallNowMs: UInt64, staleWallMs: UInt64?) -> CountdownRecordContent? {
        let (rec, isUnlocked) = lock.withLock { (records[key], unlocked) }
        return CountdownEffects.renderCard(record: rec, unlocked: isUnlocked, wallNowMs: wallNowMs, staleWallMs: staleWallMs)
    }
}

/// Deterministic notification center fake implementing `NotificationCenterLike`.
final class FakeNotificationCenter: NotificationCenterLike, @unchecked Sendable {
    enum FakeError: Error, Equatable, Sendable {
        case addFailed
        case orphaned
    }

    enum QueuedCallKind: Equatable, Sendable {
        case add(CountdownReminderPayload)
        case removePending([String])
        case removeDelivered([String])
    }

    private struct QueuedCall {
        var kind: QueuedCallKind
        var continuation: CheckedContinuation<Void, any Error>?
    }

    private let clock: FakeClock
    private let dueWindowMs: UInt64
    private let lock = NSLock()

    private var settingsState = CountdownNotificationSettings(authorizationAllowed: true, showPreviewsAlways: true)
    private var pendingByID: [String: CountdownRequestSnapshot] = [:]
    private var deliveredList: [CountdownDeliveredRowSnapshot] = []
    private var hiddenRings: [CountdownDeliveredRowSnapshot] = []
    private var pendingCalls: [QueuedCall] = []
    private var callWaiters: [(minCount: Int, continuation: CheckedContinuation<Void, Never>)] = []

    // Knobs
    private var _deferCalls = false
    private var _failNextAdd = false
    private var _delayListShowingRing = false

    // Counters
    private var _rings = 0
    private var _firedIDs: [String] = []
    private var _droppedIDs: [String] = []
    private var _addsSubmitted = 0
    private var _removalsSubmitted = 0

    var rings: Int { lock.withLock { _rings } }
    var firedIDs: [String] { lock.withLock { _firedIDs } }
    var droppedIDs: [String] { lock.withLock { _droppedIDs } }
    var addsSubmitted: Int { lock.withLock { _addsSubmitted } }
    var removalsSubmitted: Int { lock.withLock { _removalsSubmitted } }

    init(clock: FakeClock, dueWindowMs: UInt64 = CountdownChoices.dueWindowMs) {
        self.clock = clock
        self.dueWindowMs = dueWindowMs
    }

    var deferCalls: Bool {
        get { lock.withLock { _deferCalls } }
        set { lock.withLock { _deferCalls = newValue } }
    }

    var failNextAdd: Bool {
        get { lock.withLock { _failNextAdd } }
        set { lock.withLock { _failNextAdd = newValue } }
    }

    /// When true, `fire(id:)` rings and removes the pending request, but withholds the delivered
    /// row from `deliveredNotifications()` until `revealDelayedRings()` is called.
    var delayListShowingRing: Bool {
        get { lock.withLock { _delayListShowingRing } }
        set { lock.withLock { _delayListShowingRing = newValue } }
    }

    var queuedCallCount: Int {
        lock.withLock { pendingCalls.count }
    }

    func queuedCallKinds() -> [QueuedCallKind] {
        lock.withLock { pendingCalls.map(\.kind) }
    }

    func setSettings(_ newSettings: CountdownNotificationSettings) {
        lock.withLock { settingsState = newSettings }
    }

    // MARK: NotificationCenterLike

    func settings() async -> CountdownNotificationSettings {
        lock.withLock { settingsState }
    }

    func pendingRequests() async -> [CountdownRequestSnapshot] {
        lock.withLock { Array(pendingByID.values).sorted { $0.id < $1.id } }
    }

    func deliveredNotifications() async -> [CountdownDeliveredRowSnapshot] {
        lock.withLock { deliveredList }
    }

    func add(_ payload: CountdownReminderPayload) async throws {
        let shouldDefer = lock.withLock { () -> Bool in
            _addsSubmitted += 1
            return _deferCalls
        }
        if !shouldDefer {
            let error = lock.withLock { applyAddLocked(payload) }
            if let error { throw error }
            return
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                pendingCalls.append(QueuedCall(kind: .add(payload), continuation: continuation))
                return popReadyWaitersLocked()
            }
            for w in ready { w.resume() }
        }
    }

    func removePending(identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            _removalsSubmitted += 1
            if _deferCalls {
                pendingCalls.append(QueuedCall(kind: .removePending(identifiers), continuation: nil))
                return popReadyWaitersLocked()
            } else {
                for id in identifiers { pendingByID.removeValue(forKey: id) }
                return []
            }
        }
        for w in ready { w.resume() }
    }

    func removeDelivered(identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            if _deferCalls {
                pendingCalls.append(QueuedCall(kind: .removeDelivered(identifiers), continuation: nil))
                return popReadyWaitersLocked()
            } else {
                let idSet = Set(identifiers)
                deliveredList.removeAll { idSet.contains($0.id) }
                hiddenRings.removeAll { idSet.contains($0.id) }
                return []
            }
        }
        for w in ready { w.resume() }
    }

    func inFlightNotifications() async -> [String: CountdownInFlightNotifications] {
        lock.withLock {
            var perKey: [String: CountdownInFlightNotifications] = [:]
            for call in pendingCalls {
                switch call.kind {
                case .add(let payload):
                    var state = perKey[payload.key] ?? CountdownInFlightNotifications()
                    state.hasAddInFlight = true
                    if !payload.redacted { state.hasUnredactedAddInFlight = true }
                    state.lastCallIsRemoval = false
                    perKey[payload.key] = state
                case .removePending(let ids):
                    for id in ids {
                        guard let parsed = CountdownEffects.parseReminderID(id) else { continue }
                        var state = perKey[parsed.key] ?? CountdownInFlightNotifications()
                        state.hasRemovalInFlight = true
                        state.hasUnredactedAddInFlight = false
                        state.lastCallIsRemoval = true
                        perKey[parsed.key] = state
                    }
                case .removeDelivered:
                    break
                }
            }
            return perKey
        }
    }

    // MARK: Test Driver Knobs

    func waitForQueuedCalls(atLeast count: Int = 1) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let immediate = lock.withLock { () -> Bool in
                if pendingCalls.count >= count { return true }
                callWaiters.append((minCount: count, continuation: continuation))
                return false
            }
            if immediate { continuation.resume() }
        }
    }

    @discardableResult
    func applyNextCall() -> Bool {
        applyCall(at: 0)
    }

    @discardableResult
    func applyCall(at index: Int) -> Bool {
        enum Outcome {
            case none
            case resume(CheckedContinuation<Void, any Error>?, (any Error)?)
        }
        let outcome = lock.withLock { () -> Outcome in
            guard index >= 0, index < pendingCalls.count else { return .none }
            let call = pendingCalls.remove(at: index)
            switch call.kind {
            case .add(let payload):
                let err = applyAddLocked(payload)
                return .resume(call.continuation, err)
            case .removePending(let ids):
                for id in ids { pendingByID.removeValue(forKey: id) }
                return .resume(call.continuation, nil)
            case .removeDelivered(let ids):
                let idSet = Set(ids)
                deliveredList.removeAll { idSet.contains($0.id) }
                hiddenRings.removeAll { idSet.contains($0.id) }
                return .resume(call.continuation, nil)
            }
        }
        switch outcome {
        case .none:
            return false
        case .resume(let continuation, let error):
            if let error {
                continuation?.resume(throwing: error)
            } else {
                continuation?.resume()
            }
            return true
        }
    }

    @discardableResult
    func applyAllCalls() -> Int {
        var count = 0
        while applyNextCall() { count += 1 }
        return count
    }

    @discardableResult
    func reorderCall(from source: Int, to destination: Int) -> Bool {
        lock.withLock {
            guard source >= 0, source < pendingCalls.count,
                  destination >= 0, destination < pendingCalls.count,
                  source != destination
            else { return false }
            let item = pendingCalls.remove(at: source)
            pendingCalls.insert(item, at: destination)
            return true
        }
    }

    @discardableResult
    func reorderDelivered(from source: Int, to destination: Int) -> Bool {
        lock.withLock {
            guard source >= 0, source < deliveredList.count,
                  destination >= 0, destination < deliveredList.count,
                  source != destination
            else { return false }
            let item = deliveredList.remove(at: source)
            deliveredList.insert(item, at: destination)
            return true
        }
    }

    /// Simulates iOS firing a pending request. Honors `settings.authorizationAllowed` and
    /// `delayListShowingRing`.
    @discardableResult
    func fire(id: String) -> Bool {
        lock.withLock {
            guard let req = pendingByID.removeValue(forKey: id) else { return false }
            _firedIDs.append(id)
            guard settingsState.authorizationAllowed else { return true }
            _rings += 1
            let row = CountdownDeliveredRowSnapshot(
                id: req.id,
                key: req.key,
                accountTag: req.accountTag,
                words: req.redacted ? .redacted : .full,
                endServerMs: req.endServerMs,
                body: req.body
            )
            if _delayListShowingRing {
                hiddenRings.append(row)
            } else {
                deliveredList.removeAll { $0.id == row.id }
                deliveredList.append(row)
            }
            return true
        }
    }

    @discardableResult
    func revealDelayedRings() -> Int {
        lock.withLock {
            let count = hiddenRings.count
            for row in hiddenRings {
                deliveredList.removeAll { $0.id == row.id }
                deliveredList.append(row)
            }
            hiddenRings.removeAll()
            return count
        }
    }

    @discardableResult
    func revealDelayedRing(id: String) -> Bool {
        lock.withLock {
            guard let idx = hiddenRings.firstIndex(where: { $0.id == id }) else { return false }
            let row = hiddenRings.remove(at: idx)
            deliveredList.removeAll { $0.id == row.id }
            deliveredList.append(row)
            return true
        }
    }

    @discardableResult
    func dropPending(id: String) -> Bool {
        lock.withLock {
            guard pendingByID.removeValue(forKey: id) != nil else { return false }
            _droppedIDs.append(id)
            return true
        }
    }

    func setDueOpen(id: String, _ isDue: Bool) {
        lock.withLock { pendingByID[id]?.dueOpen = isDue }
    }

    func seedPending(_ request: CountdownRequestSnapshot) {
        lock.withLock { pendingByID[request.id] = request }
    }

    func seedDelivered(_ row: CountdownDeliveredRowSnapshot) {
        lock.withLock {
            deliveredList.removeAll { $0.id == row.id }
            deliveredList.append(row)
        }
    }

    func pendingSnapshot() -> [CountdownRequestSnapshot] {
        lock.withLock { Array(pendingByID.values).sorted { $0.id < $1.id } }
    }

    func deliveredSnapshot() -> [CountdownDeliveredRowSnapshot] {
        lock.withLock { deliveredList }
    }

    func hiddenRingsSnapshot() -> [CountdownDeliveredRowSnapshot] {
        lock.withLock { hiddenRings }
    }

    /// Simulates process death: resumes all waiting in-process continuations with `.orphaned` while
    /// keeping the queued calls in iOS's queue so they still land after restart.
    func orphanPendingContinuations() {
        let toFail = lock.withLock { () -> [CheckedContinuation<Void, any Error>] in
            var list: [CheckedContinuation<Void, any Error>] = []
            for idx in pendingCalls.indices {
                if let cont = pendingCalls[idx].continuation {
                    pendingCalls[idx].continuation = nil
                    list.append(cont)
                }
            }
            return list
        }
        for cont in toFail { cont.resume(throwing: FakeError.orphaned) }
    }

    // MARK: Private Helpers

    private func applyAddLocked(_ payload: CountdownReminderPayload) -> (any Error)? {
        if _failNextAdd {
            _failNextAdd = false
            return FakeError.addFailed
        }
        guard settingsState.authorizationAllowed else {
            return FakeError.addFailed
        }
        let wallNow = clock.wallNowMs()
        let intervalMs = UInt64(max(1_000.0, (payload.intervalSeconds * 1_000.0).rounded()))
        let (fireWall, overflow) = wallNow.addingReportingOverflow(intervalMs)
        let fireWallMs = overflow ? UInt64.max : fireWall
        let dueOpen = fireWallMs <= wallNow || fireWallMs - wallNow <= dueWindowMs
        let id = payload.accountTag.isEmpty
            ? payload.id
            : CountdownEffects.reminderID(accountTag: payload.accountTag, key: payload.key)
        let parsed = CountdownEffects.parseReminderID(id)
        pendingByID[id] = CountdownRequestSnapshot(
            id: id,
            key: payload.key,
            accountTag: parsed?.accountTag ?? (payload.accountTag.isEmpty ? nil : payload.accountTag),
            fireWallMs: fireWallMs,
            endServerMs: payload.endServerMs,
            redacted: payload.redacted,
            dueOpen: dueOpen,
            title: payload.title,
            subtitle: payload.subtitle,
            body: payload.body
        )
        return nil
    }

    private func popReadyWaitersLocked() -> [CheckedContinuation<Void, Never>] {
        var ready: [CheckedContinuation<Void, Never>] = []
        var remaining: [(minCount: Int, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in callWaiters {
            if pendingCalls.count >= waiter.minCount {
                ready.append(waiter.continuation)
            } else {
                remaining.append(waiter)
            }
        }
        callWaiters = remaining
        return ready
    }
}

/// Deterministic ActivityKit fake implementing `ActivityKitLike`.
final class FakeActivityKit: ActivityKitLike, @unchecked Sendable {
    enum FakeError: Error, Equatable, Sendable {
        case startFailed
        case updateFailed
        case endFailed
        case orphaned
    }

    enum QueuedCallKind: Equatable, Sendable {
        case start(CountdownActivityStartRequest)
        case update(cardID: String, content: CountdownCardContent, staleWallMs: UInt64?, timestampSeconds: Int64)
        case end(cardID: String, timestampSeconds: Int64)
    }

    private enum ContinuationBox {
        case start(CheckedContinuation<CountdownCardSnapshot, any Error>)
        case update(CheckedContinuation<CountdownCardSnapshot?, any Error>)
        case end(CheckedContinuation<Void, any Error>)
    }

    private struct QueuedCall {
        var kind: QueuedCallKind
        var continuation: ContinuationBox?
    }

    private let clock: FakeClock
    private let recordStore: FakeRecordStore
    private let lock = NSLock()

    private var enabled = true
    private var cardsByID: [String: CountdownCardSnapshot] = [:]
    private var nextCardSeq = 1
    private var pendingCalls: [QueuedCall] = []
    private var callWaiters: [(minCount: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var streamContinuations: [UUID: AsyncStream<CountdownActivityEvent>.Continuation] = [:]
    private var bufferedEvents: [CountdownActivityEvent] = []

    // Knobs
    private var _deferCalls = false
    private var _deferEvents = false
    private var _dropNextEvent = false
    private var _failNextStart = false
    private var _failNextCall = false
    private var _refuseStarts = false

    init(clock: FakeClock, recordStore: FakeRecordStore) {
        self.clock = clock
        self.recordStore = recordStore
    }

    var deferCalls: Bool {
        get { lock.withLock { _deferCalls } }
        set { lock.withLock { _deferCalls = newValue } }
    }

    var deferEvents: Bool {
        get { lock.withLock { _deferEvents } }
        set { lock.withLock { _deferEvents = newValue } }
    }

    var dropNextEvent: Bool {
        get { lock.withLock { _dropNextEvent } }
        set { lock.withLock { _dropNextEvent = newValue } }
    }

    var failNextStart: Bool {
        get { lock.withLock { _failNextStart } }
        set { lock.withLock { _failNextStart = newValue } }
    }

    var failNextCall: Bool {
        get { lock.withLock { _failNextCall } }
        set { lock.withLock { _failNextCall = newValue } }
    }

    var refuseStarts: Bool {
        get { lock.withLock { _refuseStarts } }
        set { lock.withLock { _refuseStarts = newValue } }
    }

    var queuedCallCount: Int {
        lock.withLock { pendingCalls.count }
    }

    var bufferedEventCount: Int {
        lock.withLock { bufferedEvents.count }
    }

    func queuedCallKinds() -> [QueuedCallKind] {
        lock.withLock { pendingCalls.map(\.kind) }
    }

    // MARK: ActivityKitLike

    func areActivitiesEnabled() async -> Bool {
        lock.withLock { enabled }
    }

    func liveActivities() async -> [CountdownCardSnapshot] {
        lock.withLock { Array(cardsByID.values).sorted { $0.id < $1.id } }
    }

    func start(_ request: CountdownActivityStartRequest) async throws -> CountdownCardSnapshot {
        let shouldDefer = lock.withLock { _deferCalls }
        if !shouldDefer {
            return try lock.withLock { try applyStartLocked(request) }
        }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CountdownCardSnapshot, any Error>) in
            let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                pendingCalls.append(QueuedCall(kind: .start(request), continuation: .start(continuation)))
                return popReadyWaitersLocked()
            }
            for w in ready { w.resume() }
        }
    }

    func update(
        cardID: String,
        content: CountdownCardContent,
        staleWallMs: UInt64?,
        timestampSeconds: Int64
    ) async throws -> CountdownCardSnapshot? {
        let shouldDefer = lock.withLock { _deferCalls }
        if !shouldDefer {
            return try lock.withLock {
                try applyUpdateLocked(cardID: cardID, content: content, staleWallMs: staleWallMs, timestampSeconds: timestampSeconds)
            }
        }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CountdownCardSnapshot?, any Error>) in
            let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                pendingCalls.append(
                    QueuedCall(
                        kind: .update(cardID: cardID, content: content, staleWallMs: staleWallMs, timestampSeconds: timestampSeconds),
                        continuation: .update(continuation)
                    )
                )
                return popReadyWaitersLocked()
            }
            for w in ready { w.resume() }
        }
    }

    func end(cardID: String, timestampSeconds: Int64) async throws {
        let shouldDefer = lock.withLock { _deferCalls }
        if !shouldDefer {
            try lock.withLock { try applyEndLocked(cardID: cardID, timestampSeconds: timestampSeconds) }
            return
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                pendingCalls.append(
                    QueuedCall(
                        kind: .end(cardID: cardID, timestampSeconds: timestampSeconds),
                        continuation: .end(continuation)
                    )
                )
                return popReadyWaitersLocked()
            }
            for w in ready { w.resume() }
        }
    }

    func events() -> AsyncStream<CountdownActivityEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            lock.withLock { streamContinuations[id] = continuation }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.withLock { _ = self.streamContinuations.removeValue(forKey: id) }
            }
        }
    }

    // MARK: Test Driver Knobs

    func waitForQueuedCalls(atLeast count: Int = 1) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let immediate = lock.withLock { () -> Bool in
                if pendingCalls.count >= count { return true }
                callWaiters.append((minCount: count, continuation: continuation))
                return false
            }
            if immediate { continuation.resume() }
        }
    }

    @discardableResult
    func applyNextCall() -> Bool {
        applyCall(at: 0)
    }

    @discardableResult
    func applyCall(at index: Int) -> Bool {
        enum Resume {
            case none
            case start(CheckedContinuation<CountdownCardSnapshot, any Error>?, Result<CountdownCardSnapshot, any Error>)
            case update(CheckedContinuation<CountdownCardSnapshot?, any Error>?, Result<CountdownCardSnapshot?, any Error>)
            case end(CheckedContinuation<Void, any Error>?, Result<Void, any Error>)
        }
        let resume = lock.withLock { () -> Resume in
            guard index >= 0, index < pendingCalls.count else { return .none }
            let call = pendingCalls.remove(at: index)
            switch call.kind {
            case .start(let request):
                let result = Result<CountdownCardSnapshot, any Error> { try applyStartLocked(request) }
                if case .start(let c)? = call.continuation { return .start(c, result) }
                return .start(nil, result)
            case .update(let cardID, let content, let staleWallMs, let timestampSeconds):
                let result = Result<CountdownCardSnapshot?, any Error> {
                    try applyUpdateLocked(cardID: cardID, content: content, staleWallMs: staleWallMs, timestampSeconds: timestampSeconds)
                }
                if case .update(let c)? = call.continuation { return .update(c, result) }
                return .update(nil, result)
            case .end(let cardID, let timestampSeconds):
                let result = Result<Void, any Error> { try applyEndLocked(cardID: cardID, timestampSeconds: timestampSeconds) }
                if case .end(let c)? = call.continuation { return .end(c, result) }
                return .end(nil, result)
            }
        }
        switch resume {
        case .none:
            return false
        case .start(let cont, let result):
            cont?.resume(with: result)
            return true
        case .update(let cont, let result):
            cont?.resume(with: result)
            return true
        case .end(let cont, let result):
            cont?.resume(with: result)
            return true
        }
    }

    @discardableResult
    func applyAllCalls() -> Int {
        var count = 0
        while applyNextCall() { count += 1 }
        return count
    }

    @discardableResult
    func reorderCall(from source: Int, to destination: Int) -> Bool {
        lock.withLock {
            guard source >= 0, source < pendingCalls.count,
                  destination >= 0, destination < pendingCalls.count,
                  source != destination
            else { return false }
            let item = pendingCalls.remove(at: source)
            pendingCalls.insert(item, at: destination)
            return true
        }
    }

    @discardableResult
    func reorderEvent(from source: Int, to destination: Int) -> Bool {
        lock.withLock {
            guard source >= 0, source < bufferedEvents.count,
                  destination >= 0, destination < bufferedEvents.count,
                  source != destination
            else { return false }
            let item = bufferedEvents.remove(at: source)
            bufferedEvents.insert(item, at: destination)
            return true
        }
    }

    @discardableResult
    func dropBufferedEvent(at index: Int) -> Bool {
        lock.withLock {
            guard index >= 0, index < bufferedEvents.count else { return false }
            bufferedEvents.remove(at: index)
            return true
        }
    }

    @discardableResult
    func deliverNextEvent() -> Bool {
        let (event, targets) = lock.withLock { () -> (CountdownActivityEvent?, [AsyncStream<CountdownActivityEvent>.Continuation]) in
            guard !bufferedEvents.isEmpty else { return (nil, []) }
            let next = bufferedEvents.removeFirst()
            if _dropNextEvent {
                _dropNextEvent = false
                return (nil, [])
            }
            return (next, Array(streamContinuations.values))
        }
        guard let event else { return false }
        for cont in targets { cont.yield(event) }
        return true
    }

    @discardableResult
    func deliverAllEvents() -> Int {
        var count = 0
        while lock.withLock({ !bufferedEvents.isEmpty }) {
            if deliverNextEvent() { count += 1 }
        }
        return count
    }

    @discardableResult
    func deliverPushToStart(
        accountTag: String?,
        key: String,
        content: CountdownCardContent,
        staleWallMs: UInt64?
    ) -> CountdownCardSnapshot {
        let wallNow = clock.wallNowMs()
        let drawn = recordStore.renderCard(for: key, wallNowMs: wallNow, staleWallMs: staleWallMs)
        let (card, targets) = lock.withLock { () -> (CountdownCardSnapshot, [AsyncStream<CountdownActivityEvent>.Continuation]) in
            let id = "push-\(nextCardSeq)"
            nextCardSeq += 1
            let card = CountdownCardSnapshot(
                id: id,
                key: key,
                accountTag: accountTag,
                isPushed: true,
                content: content,
                appliedStamp: content.stamp,
                staleWallMs: staleWallMs,
                drawn: drawn,
                drawnWallMs: wallNow,
                isStaleAtDraw: staleWallMs.map { wallNow >= $0 } ?? false
            )
            cardsByID[id] = card
            return (card, emitOrBufferLocked(.started(card)))
        }
        for cont in targets { cont.yield(.started(card)) }
        return card
    }

    func deliverChannelContent(
        key: String,
        content: CountdownCardContent,
        staleWallMs: UInt64?,
        end: Bool = false
    ) {
        let wallNow = clock.wallNowMs()
        let drawn = recordStore.renderCard(for: key, wallNowMs: wallNow, staleWallMs: staleWallMs)
        let toYield = lock.withLock { () -> [(CountdownActivityEvent, [AsyncStream<CountdownActivityEvent>.Continuation])] in
            var emitted: [(CountdownActivityEvent, [AsyncStream<CountdownActivityEvent>.Continuation])] = []
            for (id, existing) in cardsByID where existing.isPushed && existing.key == key {
                guard content.stamp >= existing.appliedStamp else { continue }
                if end {
                    cardsByID.removeValue(forKey: id)
                    let event = CountdownActivityEvent.stateChanged(cardID: id, key: key, dismissedOrEnded: true)
                    let targets = emitOrBufferLocked(event)
                    if !targets.isEmpty { emitted.append((event, targets)) }
                } else {
                    var updated = existing
                    updated.content = content
                    updated.appliedStamp = content.stamp
                    updated.staleWallMs = staleWallMs
                    updated.drawn = drawn
                    updated.drawnWallMs = wallNow
                    updated.isStaleAtDraw = staleWallMs.map { wallNow >= $0 } ?? false
                    cardsByID[id] = updated
                    let event = CountdownActivityEvent.contentUpdated(updated)
                    let targets = emitOrBufferLocked(event)
                    if !targets.isEmpty { emitted.append((event, targets)) }
                }
            }
            return emitted
        }
        for (event, targets) in toYield {
            for cont in targets { cont.yield(event) }
        }
    }

    @discardableResult
    func swipe(cardID: String) -> Bool {
        let (event, targets) = lock.withLock { () -> (CountdownActivityEvent?, [AsyncStream<CountdownActivityEvent>.Continuation]) in
            guard let removed = cardsByID.removeValue(forKey: cardID) else { return (nil, []) }
            let ev = CountdownActivityEvent.stateChanged(cardID: cardID, key: removed.key, dismissedOrEnded: true)
            return (ev, emitOrBufferLocked(ev))
        }
        guard let event else { return false }
        for cont in targets { cont.yield(event) }
        return true
    }

    func setActivitiesEnabled(_ value: Bool) {
        let toYield = lock.withLock { () -> [(CountdownActivityEvent, [AsyncStream<CountdownActivityEvent>.Continuation])] in
            enabled = value
            var emitted: [(CountdownActivityEvent, [AsyncStream<CountdownActivityEvent>.Continuation])] = []
            if !value {
                let removed = Array(cardsByID.values)
                cardsByID.removeAll()
                for card in removed {
                    let ev = CountdownActivityEvent.stateChanged(cardID: card.id, key: card.key, dismissedOrEnded: true)
                    let targets = emitOrBufferLocked(ev)
                    if !targets.isEmpty { emitted.append((ev, targets)) }
                }
            }
            let ev = CountdownActivityEvent.enablementChanged(value)
            let targets = emitOrBufferLocked(ev)
            if !targets.isEmpty { emitted.append((ev, targets)) }
            return emitted
        }
        for (event, targets) in toYield {
            for cont in targets { cont.yield(event) }
        }
    }

    func seedCard(_ card: CountdownCardSnapshot) {
        lock.withLock { cardsByID[card.id] = card }
    }

    func liveSnapshot() -> [CountdownCardSnapshot] {
        lock.withLock { Array(cardsByID.values).sorted { $0.id < $1.id } }
    }

    func reboot() {
        let orphaned = lock.withLock { () -> [ContinuationBox] in
            cardsByID.removeAll()
            let boxes = pendingCalls.compactMap(\.continuation)
            pendingCalls.removeAll()
            return boxes
        }
        for box in orphaned { Self.fail(box, with: FakeError.orphaned) }
    }

    /// Simulates process death: resumes all suspended in-process continuations with `.orphaned`
    /// while leaving queued ActivityKit calls intact so they still land after restart.
    func orphanPendingContinuations() {
        let orphaned = lock.withLock { () -> [ContinuationBox] in
            var boxes: [ContinuationBox] = []
            for idx in pendingCalls.indices {
                if let box = pendingCalls[idx].continuation {
                    pendingCalls[idx].continuation = nil
                    boxes.append(box)
                }
            }
            return boxes
        }
        for box in orphaned { Self.fail(box, with: FakeError.orphaned) }
    }

    // MARK: Private Helpers

    private func applyStartLocked(_ request: CountdownActivityStartRequest) throws -> CountdownCardSnapshot {
        if _failNextStart {
            _failNextStart = false
            throw FakeError.startFailed
        }
        if _failNextCall {
            _failNextCall = false
            throw FakeError.startFailed
        }
        guard enabled, !_refuseStarts else {
            throw FakeError.startFailed
        }
        let wallNow = clock.wallNowMs()
        let wallSec = Int64(clamping: wallNow / 1_000)
        let id = "local-\(nextCardSeq)"
        nextCardSeq += 1
        let drawn = recordStore.renderCard(for: request.key, wallNowMs: wallNow, staleWallMs: request.staleWallMs)
        let card = CountdownCardSnapshot(
            id: id,
            key: request.key,
            accountTag: request.accountTag,
            isPushed: false,
            content: CountdownCardContent(endServerMs: request.endServerMs, zero: false, stamp: request.initialStamp),
            appliedStamp: wallSec,
            staleWallMs: request.staleWallMs,
            drawn: drawn,
            drawnWallMs: wallNow,
            isStaleAtDraw: wallNow >= request.staleWallMs
        )
        cardsByID[id] = card
        return card
    }

    private func applyUpdateLocked(
        cardID: String,
        content: CountdownCardContent,
        staleWallMs: UInt64?,
        timestampSeconds: Int64
    ) throws -> CountdownCardSnapshot? {
        if _failNextCall {
            _failNextCall = false
            throw FakeError.updateFailed
        }
        guard var card = cardsByID[cardID] else { return nil }
        if timestampSeconds >= card.appliedStamp {
            if !card.isPushed {
                card.content = content
            }
            card.appliedStamp = timestampSeconds
            if let staleWallMs { card.staleWallMs = staleWallMs }
            let wallNow = clock.wallNowMs()
            card.drawn = recordStore.renderCard(for: card.key, wallNowMs: wallNow, staleWallMs: card.staleWallMs)
            card.drawnWallMs = wallNow
            card.isStaleAtDraw = card.staleWallMs.map { wallNow >= $0 } ?? false
            cardsByID[cardID] = card
        }
        return card
    }

    private func applyEndLocked(cardID: String, timestampSeconds: Int64) throws {
        if _failNextCall {
            _failNextCall = false
            throw FakeError.endFailed
        }
        _ = timestampSeconds
        cardsByID.removeValue(forKey: cardID)
    }

    private func emitOrBufferLocked(_ event: CountdownActivityEvent) -> [AsyncStream<CountdownActivityEvent>.Continuation] {
        if _deferEvents {
            bufferedEvents.append(event)
            return []
        }
        if _dropNextEvent {
            _dropNextEvent = false
            return []
        }
        return Array(streamContinuations.values)
    }

    private func popReadyWaitersLocked() -> [CheckedContinuation<Void, Never>] {
        var ready: [CheckedContinuation<Void, Never>] = []
        var remaining: [(minCount: Int, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in callWaiters {
            if pendingCalls.count >= waiter.minCount {
                ready.append(waiter.continuation)
            } else {
                remaining.append(waiter)
            }
        }
        callWaiters = remaining
        return ready
    }

    private static func fail(_ box: ContinuationBox, with error: any Error) {
        switch box {
        case .start(let c): c.resume(throwing: error)
        case .update(let c): c.resume(throwing: error)
        case .end(let c): c.resume(throwing: error)
        }
    }
}

/// Deterministic store-facts fake implementing `CountdownFactsSource`.
final class FakeFactsSource: CountdownFactsSource, @unchecked Sendable {
    typealias AnswerHandler = @Sendable (CountdownAnswer?, String, Bool, inout CountdownFactsSnapshot) -> CountdownAnswerOutcome

    private let lock = NSLock()
    private var state: CountdownFactsSnapshot
    private var customAnswerHandler: AnswerHandler?
    private var _recordedAnswers: [(answer: CountdownAnswer?, key: String, fromRow: Bool)] = []
    private var _catchUpRequests = 0
    private var _signOutCompletions: [String] = []

    var recordedAnswers: [(answer: CountdownAnswer?, key: String, fromRow: Bool)] { lock.withLock { _recordedAnswers } }
    var catchUpRequests: Int { lock.withLock { _catchUpRequests } }
    var signOutCompletions: [String] { lock.withLock { _signOutCompletions } }

    init(initial: CountdownFactsSnapshot = CountdownFactsSnapshot()) {
        self.state = initial
    }

    func snapshot() async -> CountdownFactsSnapshot {
        lock.withLock { state }
    }

    func saveLocalState(_ local: CountdownLocalState, for key: String, accountTag: String?) async {
        _ = accountTag
        lock.withLock { state.localByKey[key] = local }
    }

    func setSignOutOpen(for accountTag: String) async {
        lock.withLock {
            state.signOutOpenForAccountTag = accountTag
            if state.signedInAccountTag == accountTag {
                state.signedInAccountTag = nil
            }
        }
    }

    func completeSignOut(for accountTag: String) async {
        lock.withLock {
            if state.signOutOpenForAccountTag == accountTag {
                state.signOutOpenForAccountTag = nil
            }
            _signOutCompletions.append(accountTag)
        }
    }

    func recordAnswer(_ answer: CountdownAnswer?, for key: String, fromRow: Bool) async -> CountdownAnswerOutcome {
        lock.withLock {
            _recordedAnswers.append((answer: answer, key: key, fromRow: fromRow))
            if let handler = customAnswerHandler {
                return handler(answer, key, fromRow, &state)
            }
            guard var fold = state.foldsByKey[key], fold.held, fold.state == .running,
                  !fold.senderBlocked, fold.member, !fold.deleted, !fold.void
            else {
                return .ignoredNotAnswerable
            }
            fold.effectiveAnswer = answer
            fold.selectionAnswer = answer
            if answer?.asksForReminder == true {
                fold.isSuppressed = false
            }
            state.foldsByKey[key] = fold
            return .accepted
        }
    }

    func requestCatchUp() async {
        lock.withLock { _catchUpRequests += 1 }
    }

    // MARK: Synchronous Test Helpers

    func mutate(_ body: (inout CountdownFactsSnapshot) -> Void) {
        lock.withLock { body(&state) }
    }

    func setAnswerHandler(_ handler: AnswerHandler?) {
        lock.withLock { customAnswerHandler = handler }
    }

    func currentSnapshot() -> CountdownFactsSnapshot {
        lock.withLock { state }
    }

    func localState(for key: String) -> CountdownLocalState {
        lock.withLock { state.localByKey[key] ?? CountdownLocalState() }
    }

    func setFold(_ fold: CountdownFoldSnapshot) {
        lock.withLock { state.foldsByKey[fold.key] = fold }
    }

    func removeFold(for key: String) {
        lock.withLock { state.foldsByKey.removeValue(forKey: key) }
    }

    func setLocalState(_ local: CountdownLocalState, for key: String) {
        lock.withLock { state.localByKey[key] = local }
    }

    func incrementDrains() {
        lock.withLock { state.drainsCompleted += 1 }
    }
}

/// Complete deterministic test harness wiring `CountdownEffectsRunner` to all 5 fakes and
/// supporting simulated process crash + relaunch.
final class FakeCountdownEnvironment: @unchecked Sendable {
    let clock: FakeClock
    let recordStore: FakeRecordStore
    let notifications: FakeNotificationCenter
    let activityKit: FakeActivityKit
    let facts: FakeFactsSource
    let config: CountdownEffectsConfig

    private let rulesLock = NSLock()
    private var _rulesHit: [String] = []

    private(set) var lock: CountdownEffectLock
    private(set) var runner: CountdownEffectsRunner

    init(
        accountTag: String? = "acctA",
        serverNowMs: UInt64 = 10_000_000,
        sampled: Bool = true,
        config: CountdownEffectsConfig = .default,
        lockDirectory: URL? = nil
    ) {
        let clock = FakeClock(serverNowMs: serverNowMs, sampled: sampled)
        let recordStore = FakeRecordStore()
        let notifications = FakeNotificationCenter(clock: clock, dueWindowMs: config.dueWindowMs)
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let facts = FakeFactsSource(
            initial: CountdownFactsSnapshot(
                signedInAccountTag: accountTag,
                isForeground: true,
                drainsCompleted: 1
            )
        )
        let effectLock = CountdownEffectLock(lockDirectory: lockDirectory)

        self.clock = clock
        self.recordStore = recordStore
        self.notifications = notifications
        self.activityKit = activityKit
        self.facts = facts
        self.config = config
        self.lock = effectLock
        self.runner = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: recordStore,
            clock: clock,
            lock: effectLock,
            facts: facts,
            config: config,
            scheduleBoundaryTimer: false
        )
        // Re-bind runner with rule recorder now that `self` is fully initialized.
        self.runner = makeRunner(lock: effectLock)
    }

    var rulesHit: [String] {
        rulesLock.withLock { _rulesHit }
    }

    func clearRulesHit() {
        rulesLock.withLock { _rulesHit.removeAll() }
    }

    /// Simulates an abrupt process crash: stops the running actor (dropping all in-memory runner
    /// state), orphans in-flight port continuations while leaving OS queues intact, replaces the
    /// in-process lock, and returns a fresh `CountdownEffectsRunner` over the same durable state.
    @discardableResult
    func simulateProcessCrash(lockDirectory: URL? = nil) async -> CountdownEffectsRunner {
        await runner.stop()
        notifications.orphanPendingContinuations()
        activityKit.orphanPendingContinuations()
        let freshLock = CountdownEffectLock(lockDirectory: lockDirectory)
        let freshRunner = makeRunner(lock: freshLock)
        lock = freshLock
        runner = freshRunner
        return freshRunner
    }

    private func makeRunner(lock: CountdownEffectLock) -> CountdownEffectsRunner {
        CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: recordStore,
            clock: clock,
            lock: lock,
            facts: facts,
            config: config,
            scheduleBoundaryTimer: false,
            onRuleHit: { [weak self] rule in
                guard let self else { return }
                self.rulesLock.withLock { self._rulesHit.append(rule) }
            }
        )
    }
}
