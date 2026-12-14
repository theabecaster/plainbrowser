import Foundation
import MessagesCore
import os
import PerfSignposts
import PlainShared

// Serial countdown effects runner and store-facts port (plan §5.2, §5.5; §13.3, §13.4, §13.7,
// §13.9; R5 design (b)). Runs one non-reentrant pass loop driven by a dirty flag (no fixed sleeps;
// ruling #7), while lock-free at-once removals and Can't/tap fast paths act immediately.

/// Result of recording a countdown answer tap in the store / engine (§13.2, §13.7).
public enum CountdownAnswerOutcome: Hashable, Sendable {
    case accepted, ignoredLate, ignoredNotAnswerable
}

/// Snapshot of store-backed countdown facts read at the start of each pass or fast path.
public struct CountdownFactsSnapshot: Hashable, Sendable {
    public var signedInAccountTag: String?, signOutOpenForAccountTag: String?
    public var isForeground: Bool, drainsCompleted: Int, drainStartGeneration: Int, openConversationID: String?
    public var foldsByKey: [String: CountdownFoldSnapshot], localByKey: [String: CountdownLocalState]
    /// Countdown keys whose conversation the signed-in account has left, even when no fold is held
    /// on this phone (§13.4 row 8left, lead ruling 2026-12-13).
    public var leftKeys: Set<String>
    /// Countdown keys whose conversation or message was deleted in durable state, even when no
    /// fold is held on this phone (`13.4#7`, model `Derived.answerable` `!f.deleted`).
    public var deletedKeys: Set<String>
    /// Conversation server IDs currently in `.deleted` state, so artifacts carrying `conversationID`
    /// (such as App Group records) identify deleted conversations even without a fold.
    public var deletedConversationIDs: Set<String>
    /// Countdown keys whose sender is blocked in durable state, even when no fold is held
    /// (`13.4#7`, model `Derived.answerable` `!blocked`).
    public var blockedKeys: Set<String>
    /// Engine session/store/token epoch at snapshot time so mutating ops drop or undo across
    /// account switches and re-enrollments (B2).
    public var sessionEpoch: Int
    /// Per-account generation read from `CountdownAccountEffectsStore` when this snapshot was
    /// built so saves started before Sign Out cannot recreate erased history afterwards (L2 r2 F3).
    public var effectsGeneration: UInt64

    /// Alias for `drainsCompleted` emphasizing completed drain start generations (§13.4 row 8).
    public var completedDrainStartGeneration: Int {
        get { drainsCompleted }
        set { drainsCompleted = newValue }
    }

    /// Step-2 bridge mapping the engine's drain counters into L3b `lc` watermarks until Step 3/4
    /// persist `read_lc` / `full_read_lc` / `next_lc` durably: `fullReadLc = completed - 1` and
    /// `nextLc = max(startGen, completed)` preserve exact row 8 semantics (`fullReadLc >= seenLc`
    /// iff `completed > seenDrain`).
    var mappedReadLc: Int64 { Int64(drainsCompleted) - 1 }
    var mappedFullReadLc: Int64 { Int64(drainsCompleted) - 1 }
    var mappedNextLc: Int64 { Int64(max(drainStartGeneration, drainsCompleted)) }

    public init(
        signedInAccountTag: String? = nil, signOutOpenForAccountTag: String? = nil,
        isForeground: Bool = true, drainsCompleted: Int = 0, openConversationID: String? = nil,
        foldsByKey: [String: CountdownFoldSnapshot] = [:], localByKey: [String: CountdownLocalState] = [:],
        leftKeys: Set<String> = [], deletedKeys: Set<String> = [],
        deletedConversationIDs: Set<String> = [], blockedKeys: Set<String> = [],
        sessionEpoch: Int = 0, drainStartGeneration: Int? = nil,
        effectsGeneration: UInt64 = 0
    ) {
        self.signedInAccountTag = signedInAccountTag; self.signOutOpenForAccountTag = signOutOpenForAccountTag
        self.isForeground = isForeground; self.drainsCompleted = drainsCompleted
        self.drainStartGeneration = drainStartGeneration ?? drainsCompleted
        self.openConversationID = openConversationID
        self.foldsByKey = foldsByKey; self.localByKey = localByKey; self.leftKeys = leftKeys
        self.deletedKeys = deletedKeys; self.deletedConversationIDs = deletedConversationIDs
        self.blockedKeys = blockedKeys
        self.sessionEpoch = sessionEpoch
        self.effectsGeneration = effectsGeneration
    }
}

/// Account tag and session epoch captured at tap/op decision time so in-flight mutations never
/// execute under a different account or session (B1, B2).
public struct CountdownOpOwnership: Hashable, Sendable {
    public var accountTag: String?
    public var sessionEpoch: Int

    public init(accountTag: String? = nil, sessionEpoch: Int = 0) {
        self.accountTag = accountTag
        self.sessionEpoch = sessionEpoch
    }

    public init(_ ctx: CountdownPhoneContext) {
        self.accountTag = ctx.signedInAccountTag
        self.sessionEpoch = ctx.sessionEpoch
    }

    public init(_ facts: CountdownFactsSnapshot) {
        self.accountTag = facts.signedInAccountTag
        self.sessionEpoch = facts.sessionEpoch
    }

    public var hasAccount: Bool {
        guard let accountTag else { return false }
        return !accountTag.isEmpty && !CountdownAccountEffectsStore.isWildcardSignOutTag(accountTag)
    }

    public func matches(_ ctx: CountdownPhoneContext) -> Bool {
        ctx.signedInAccountTag == accountTag && ctx.sessionEpoch == sessionEpoch
    }

    public func matches(_ facts: CountdownFactsSnapshot) -> Bool {
        facts.signedInAccountTag == accountTag && facts.sessionEpoch == sessionEpoch
    }

    public func matchesSignedIn(_ ctx: CountdownPhoneContext) -> Bool {
        hasAccount && matches(ctx) && CountdownEffects.signedIn(ctx)
    }

    public func matchesSignedIn(_ facts: CountdownFactsSnapshot) -> Bool {
        hasAccount && matches(facts) && facts.signOutOpenForAccountTag != accountTag
    }
}

/// Store/engine boundary consumed by `CountdownEffectsRunner`. Real conformance lands in step D.
public protocol CountdownFactsSource: Sendable {
    func snapshot() async -> CountdownFactsSnapshot
    func saveLocalState(
        _ state: CountdownLocalState,
        for key: String,
        accountTag: String?,
        expectedGeneration: UInt64?
    ) async
    func setSignOutOpen(for accountTag: String, keepingAccountTag: String?) async throws
    func completeSignOut(for accountTag: String) async throws
    func completeSignOut(for accountTag: String, keepingAccountTag: String?) async throws
    func recordAnswer(
        _ answer: CountdownAnswer?,
        for key: String,
        fromRow: Bool,
        expectedOwnership: CountdownOpOwnership?,
        answerSeq: Int?
    ) async -> CountdownAnswerOutcome
    /// Requests a queue drain; returns `true` only when a drain that started after this request
    /// completed by reaching the queue's head (§13.4 row 8).
    @discardableResult
    func requestCatchUp() async -> Bool
    /// Synchronous, non-blocking check of whether `key`'s current fold is hidden (never performs
    /// disk I/O). Re-read inside atomic `recordStore.update(_:)` transforms so a stale unredacted
    /// write never lands after Hide (L2 r2 F6 / #13).
    func isFoldHiddenSync(for key: String) -> Bool
}

public extension CountdownFactsSource {
    func saveLocalState(_ state: CountdownLocalState, for key: String, accountTag: String?) async {
        await saveLocalState(state, for: key, accountTag: accountTag, expectedGeneration: nil)
    }

    func setSignOutOpen(for accountTag: String) async throws {
        try await setSignOutOpen(for: accountTag, keepingAccountTag: nil)
    }

    func completeSignOut(for accountTag: String, keepingAccountTag: String?) async throws {
        try await completeSignOut(for: accountTag)
    }

    func recordAnswer(
        _ answer: CountdownAnswer?,
        for key: String,
        fromRow: Bool,
        expectedOwnership: CountdownOpOwnership?
    ) async -> CountdownAnswerOutcome {
        await recordAnswer(
            answer, for: key, fromRow: fromRow, expectedOwnership: expectedOwnership, answerSeq: nil
        )
    }

    func recordAnswer(_ answer: CountdownAnswer?, for key: String, fromRow: Bool) async -> CountdownAnswerOutcome {
        await recordAnswer(answer, for: key, fromRow: fromRow, expectedOwnership: nil, answerSeq: nil)
    }

    func isFoldHiddenSync(for key: String) -> Bool { false }
}

/// Drives the pure `CountdownEffects` decision core against the four effect ports and the per-key
/// effect lock (plan §5.2).
public actor CountdownEffectsRunner {
    private typealias OpOwnership = CountdownOpOwnership

    private struct WaitingTap: Sendable {
        enum Kind: Sendable { case cant, answer(CountdownAnswer?), plainReaction }
        enum StopPhaseState: Sendable { case pending, running, done(OpOwnership?) }
        var id: Int
        var kind: Kind, fromRow: Bool
        var notificationID: String? = nil
        var fired: Bool, rang: Bool
        var expectedAccountTag: String? = nil
        var ownership: OpOwnership? = nil
        var ready: Bool = false
        var stopPhase: StopPhaseState = .pending
    }

    private struct LastDrawnKey: Equatable, Sendable {
        var recordRev: Int?
        var stamp: Int64
    }

    private enum FailedOpKey: Hashable, Sendable {
        case remAdd(String), cardStart(String), cardEnd(String), cardRedraw(String), writeRecord(String), deleteRecord(String)
    }

    private enum RecordWriteOutcome: Sendable {
        case wrote
        case retryRevisionChanged
        case droppedHidden
        case writeFailed
    }

    /// Pass execution phases: card ends and reminder/row removals run across all keys BEFORE
    /// record writes, reminder adds, redraws, and local card starts so a failing record write can
    /// never starve an end or removal (L2 r2 G4).
    private enum PassWorkPhase {
        case endsAndRemovals
        case normalNonStart
        case cardStarts
    }

    /// Lock-backed nonisolated mirror of known-hidden countdown keys so atomic `recordStore.update`
    /// transforms can synchronously drop stale unredacted writes without disk I/O (L2 r2 F6 / #13).
    /// Carries a monotonic generation bumped by explicit `handleHide` updates so an older snapshot
    /// finishing afterwards never clears a newer Hide mark.
    private final class HiddenKeysBox: @unchecked Sendable {
        private let lock = NSLock()
        private var hiddenKeys: Set<String> = []
        private var generation: UInt64 = 0

        func currentGeneration() -> UInt64 {
            lock.lock(); defer { lock.unlock() }
            return generation
        }

        func isHidden(_ key: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return hiddenKeys.contains(key)
        }

        func noteHideChange(_ hidden: Bool, for key: String) {
            lock.lock(); defer { lock.unlock() }
            generation &+= 1
            if hidden { hiddenKeys.insert(key) } else { hiddenKeys.remove(key) }
        }

        func markHidden(_ key: String) {
            lock.lock(); defer { lock.unlock() }
            hiddenKeys.insert(key)
        }

        func replaceIfUnchanged(from foldsByKey: [String: CountdownFoldSnapshot], expectedGeneration: UInt64) {
            lock.lock(); defer { lock.unlock() }
            guard generation == expectedGeneration else { return }
            hiddenKeys = Set(foldsByKey.compactMap { $0.value.isHidden ? $0.key : nil })
        }

        func clear() {
            lock.lock(); defer { lock.unlock() }
            generation &+= 1
            hiddenKeys.removeAll()
        }
    }

    private let hiddenKeysBox = HiddenKeysBox()

    /// Process-wide strictly monotonic sequence for tap intake and answer write ordering (B3,
    /// L2 r2 G2). Process-wide so relaunching a runner in the same process never reuses an older
    /// sequence number against an already-recorded answer.
    private final class MonotonicTapSequence: @unchecked Sendable {
        static let shared = MonotonicTapSequence()
        private let lock = NSLock()
        private var nextValue: Int = 1

        func next() -> Int {
            lock.lock(); defer { lock.unlock() }
            let value = nextValue
            nextValue += 1
            return value
        }
    }

    private struct PassSnapshot: Sendable {
        var ctx: CountdownPhoneContext, keys: [String], inputsByKey: [String: CountdownKeyInput]
        var revCounter: Int, records: [String: CountdownRecordContent], liveCards: [CountdownCardSnapshot]
        /// Per-key active stop token observed when this snapshot began (or negative recovered token
        /// for a pre-existing durable stop), so stop-intent closes and reconciliation never touch a
        /// newer stop opened concurrently (L2 r2 G2).
        var stopTokenByKey: [String: Int] = [:]
        var allInputs: [CountdownKeyInput] { keys.compactMap { inputsByKey[$0] } }
        var totalLiveCards: Int { Set(liveCards.map(\.id)).count }
        func input(for key: String) -> CountdownKeyInput { inputsByKey[key] ?? CountdownKeyInput(key: key) }
    }

    private let notifications: any NotificationCenterLike, activityKit: any ActivityKitLike
    private let recordStore: any CountdownRecordStoreLike, clock: any CountdownClockLike
    private let lock: CountdownEffectLock, facts: any CountdownFactsSource
    private let config: CountdownEffectsConfig, scheduleBoundaryTimer: Bool
    private let onRuleHit: (@Sendable (String) -> Void)?

    private var dirty = false, isLoopRunning = false, isStopped = false, startRefused = false
    private var loopTask: Task<Void, Never>?, boundaryTask: Task<Void, Never>?, eventsTask: Task<Void, Never>?
    private var scheduledBoundary: UInt64?
    private var redrawPendingCardIDs = Set<String>(), everArmedKeys = Set<String>(), catchUpSatisfiedCardIDs = Set<String>()
    private var lastDrawnByCardID: [String: LastDrawnKey] = [:]
    private var inFlightRedrawByCardID: [String: LastDrawnKey] = [:]
    private var attemptedCatchUpThisPass = false
    /// R5: keys with an in-flight local Live Activity start, and FIFO taps queued behind it.
    private var localStartInFlightKeys = Set<String>()
    private var waitingTaps: [String: [WaitingTap]] = [:]
    private var drainingWaitingTapKeys = Set<String>()
    /// Runner-tracked awaiting `notifications.add` calls and per-pass anti-spin guards.
    private var inFlightAdds: [String: (total: Int, unredacted: Int)] = [:]
    private var removedPendingIDsThisPass = Set<String>(), removedDeliveredIDsThisPass = Set<String>()
    private var failedOpCountsThisPass: [FailedOpKey: Int] = [:]
    private var lockDeferredKeysThisPass = Set<String>()
    private var signOutInterval: OSSignpostIntervalState?
    /// Negative monotonic token counter for pre-existing durable stops recovered from disk, always
    /// strictly less than every live tap sequence (`>= 1`) so live taps supersede them cleanly (L2 r2 G2).
    private var nextRecoveredStopToken: Int = -1
    /// Per-key monotonic tap sequence of the active Can't stop (mirrors model `stopLc == e.lc`, B3, L2 r2 G2).
    private var stopTokenByKey: [String: Int] = [:]
    /// Per-key highest tap sequence of an accepted In/Late answer that cleared/preempted older stops.
    private var latestPositiveAnswerSeqByKey: [String: Int] = [:]
    /// Per-key highest tap sequence submitted to `facts.recordAnswer` or plain reaction (L2 r2 G2).
    private var latestSubmittedAnswerSeqByKey: [String: Int] = [:]
    /// Per-key FIFO async fence serializing durable local-state read-modify-writes (L2 r1 #6).
    private var keyStateFenceHeld = Set<String>()
    private var keyStateFenceWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    /// Sign-out account tags whose durable open/close write failed and must be retried on the next
    /// trigger without dropping recovery work (L2 r1 #5).
    private var pendingSignOutRecoveryTags = Set<String>()
    #if DEBUG
    /// Test-only gate pausing scheduled background passes so tests can observe lock-free triggers
    /// (`hide.atOnce`, leave's `removeFirst`) before any pass runs (L2 r1 F5).
    private var passesHeld = false
    #endif
    private(set) var passesRunCount = 0

    private var passesAreHeld: Bool {
        #if DEBUG
        passesHeld
        #else
        false
        #endif
    }

    public init(
        notifications: any NotificationCenterLike, activityKit: any ActivityKitLike,
        recordStore: any CountdownRecordStoreLike, clock: any CountdownClockLike,
        lock: CountdownEffectLock, facts: any CountdownFactsSource,
        config: CountdownEffectsConfig = .default, scheduleBoundaryTimer: Bool = true,
        onRuleHit: (@Sendable (String) -> Void)? = nil
    ) {
        self.notifications = notifications; self.activityKit = activityKit; self.recordStore = recordStore
        self.clock = clock; self.lock = lock; self.facts = facts
        self.config = config; self.scheduleBoundaryTimer = scheduleBoundaryTimer; self.onRuleHit = onRuleHit
    }

    // MARK: Inspection & Lifecycle

    public var waitingTapCount: Int { waitingTaps.values.reduce(0) { $0 + $1.count } }
    public func waitingTapCount(for key: String) -> Int { waitingTaps[key]?.count ?? 0 }
    public func isLocalStartInFlight(for key: String) -> Bool { localStartInFlightKeys.contains(key) }
    public var scheduledBoundaryServerMs: UInt64? { scheduledBoundary }
    public var isStartRefused: Bool { startRefused }
    #if DEBUG
    var pendingSignOutRecoveryCount: Int { pendingSignOutRecoveryTags.count }

    /// Test-only gate: holds or resumes scheduled background passes without blocking lock-free
    /// triggers (`handleHide`, `handleLeave`, `handleCant`; L2 r1 F5).
    func setPassesHeld(_ held: Bool) {
        passesHeld = held
        if !held, dirty, !isLoopRunning, !isStopped {
            isLoopRunning = true
            loopTask = Task { await self.runLoop() }
        }
    }
    #endif

    public func startObservingActivityEvents() {
        eventsTask?.cancel()
        nonisolated(unsafe) let stream = activityKit.events()
        eventsTask = Task { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { return }
                await self.handleActivityEvent(event)
            }
        }
    }

    /// Registers this runner to react to server-time samples from the runner's actor executor,
    /// keeping `ServerTime`'s lock off the main thread, then handles any sample already taken
    /// before registration (L2 r1 #15).
    public func observeServerTime(_ serverTime: ServerTime = .shared) async {
        serverTime.onSample = { [weak self] in
            guard let self else { return }
            Task { await self.handleTimeChange() }
        }
        await handleTimeChange()
    }

    public func stop() {
        isStopped = true
        boundaryTask?.cancel(); boundaryTask = nil
        eventsTask?.cancel(); eventsTask = nil
        loopTask?.cancel(); loopTask = nil
        isLoopRunning = false; dirty = false
        endSignOutInterval(emitFallback: false)
    }

    public func schedulePass() {
        guard !isStopped else { return }
        dirty = true
        guard !passesAreHeld, !isLoopRunning else { return }
        isLoopRunning = true
        loopTask = Task { await self.runLoop() }
    }

    public func runPassAndWait() async { schedulePass(); await waitUntilIdle() }
    public func waitUntilIdle() async { while let task = loopTask { await task.value } }

    // MARK: Trigger Entry Points (plan §5.2 items 1–14)

    public func handleLaunch() async {
        for card in await activityKit.liveActivities() { redrawPendingCardIDs.insert(card.id) }
        triggerPass("launch")
    }
    public func handleForeground() async { startRefused = false; triggerPass("foreground") }
    public func handleDrained(keys: [String]? = nil) async {
        resetPassGuards(); await removeFirst(keys: keys, reach: .pending)
        emitEvent(Signposts.messagesCountdownPass, "drained"); schedulePass()
    }
    public func handleBoundary() async { triggerPass("boundary") }

    /// Live Activity card button tap (§13.4, §13.7): drops the tap unless `cardAccountTag`
    /// (`attributes.a`) is non-empty and matches the currently signed-in account tag.
    public func handleCardAnswer(_ answer: CountdownAnswer, for key: String, cardAccountTag: String?) async {
        guard let cardAccountTag, !cardAccountTag.isEmpty else { return }
        if answer == .out {
            await handleCant(key: key, fromRow: false, expectedAccountTag: cardAccountTag)
        } else {
            await handleAnswer(answer, for: key, fromRow: false, expectedAccountTag: cardAccountTag)
        }
    }

    public func handleCant(
        key: String, fromRow: Bool = false, notificationID: String? = nil, expectedAccountTag: String? = nil
    ) async {
        let tapSeq = MonotonicTapSequence.shared.next()
        // Reserve FIFO position synchronously BEFORE any await when a local start or earlier
        // waiting tap is active on this key (L2 r1 #6).
        if isKeyDeferredForWaitingTap(key) {
            waitingTaps[key, default: []].append(WaitingTap(
                id: tapSeq, kind: .cant, fromRow: fromRow, notificationID: notificationID,
                fired: false, rang: false, expectedAccountTag: expectedAccountTag, ownership: nil, ready: false
            ))
            dirty = true
            let initialFacts = await facts.snapshot()
            let ownership = OpOwnership(initialFacts)
            if let expectedAccountTag {
                guard ownership.matchesSignedIn(initialFacts),
                      CountdownActivityRecord.matchesAccountTag(initialFacts.signedInAccountTag, cardAccountTag: expectedAccountTag)
                else {
                    removeWaitingTap(id: tapSeq, for: key)
                    if !localStartInFlightKeys.contains(key), hasReadyWaitingTaps() { schedulePass() }
                    return
                }
            }
            resetPassGuards()
            let first = await cantFirstRemoval(for: key, ownership: ownership)
            updateWaitingTap(id: tapSeq, for: key) { tap in
                tap.fired = first.fired
                tap.rang = first.rang
                tap.ownership = ownership
                tap.ready = true
            }
            emit(Signposts.messagesCountdownStop, rule: CountdownEffectsRule.tapWaitsForStart)
            dirty = true
            if !localStartInFlightKeys.contains(key) {
                await drainPendingCantStopPhases(for: key)
                schedulePass()
            }
            return
        }
        let initialFacts = await facts.snapshot()
        let ownership = OpOwnership(initialFacts)
        if let expectedAccountTag {
            guard ownership.matchesSignedIn(initialFacts),
                  CountdownActivityRecord.matchesAccountTag(initialFacts.signedInAccountTag, cardAccountTag: expectedAccountTag)
            else { return }
        }
        resetPassGuards()
        let first = await cantFirstRemoval(for: key, ownership: ownership)
        if isKeyDeferredForWaitingTap(key) {
            queueWaitingTap(
                WaitingTap(
                    id: tapSeq, kind: .cant, fromRow: fromRow, notificationID: notificationID,
                    fired: first.fired, rang: first.rang, expectedAccountTag: expectedAccountTag,
                    ownership: ownership, ready: true
                ),
                for: key
            )
            if !localStartInFlightKeys.contains(key) {
                await drainPendingCantStopPhases(for: key)
                schedulePass()
            }
            return
        }
        await takeCant(
            key: key, tapSeq: tapSeq, fromRow: fromRow, notificationID: notificationID,
            priorFired: first.fired, priorRang: first.rang,
            expectedAccountTag: expectedAccountTag, expectedOwnership: ownership
        )
        schedulePass()
    }

    public func handleAnswer(
        _ answer: CountdownAnswer?, for key: String, fromRow: Bool = false,
        notificationID: String? = nil, expectedAccountTag: String? = nil
    ) async {
        if answer == .out {
            await handleCant(key: key, fromRow: fromRow, notificationID: notificationID, expectedAccountTag: expectedAccountTag)
            return
        }
        let tapSeq = MonotonicTapSequence.shared.next()
        // Reserve FIFO position synchronously BEFORE any await when waiting taps already exist (L2 r1 #6).
        if !(waitingTaps[key]?.isEmpty ?? true) {
            waitingTaps[key, default: []].append(WaitingTap(
                id: tapSeq, kind: .answer(answer), fromRow: fromRow, notificationID: notificationID,
                fired: false, rang: false, expectedAccountTag: expectedAccountTag, ownership: nil, ready: false
            ))
            dirty = true
            let initialFacts = await facts.snapshot()
            let ownership = OpOwnership(initialFacts)
            if let expectedAccountTag {
                guard ownership.matchesSignedIn(initialFacts),
                      CountdownActivityRecord.matchesAccountTag(initialFacts.signedInAccountTag, cardAccountTag: expectedAccountTag)
                else {
                    removeWaitingTap(id: tapSeq, for: key)
                    if !localStartInFlightKeys.contains(key), hasReadyWaitingTaps() { schedulePass() }
                    return
                }
            }
            resetPassGuards()
            updateWaitingTap(id: tapSeq, for: key) { tap in
                tap.ownership = ownership
                tap.ready = true
            }
            emit(Signposts.messagesCountdownStop, rule: CountdownEffectsRule.tapWaitsForStart)
            dirty = true
            if !localStartInFlightKeys.contains(key) { schedulePass() }
            return
        }
        let initialFacts = await facts.snapshot()
        let ownership = OpOwnership(initialFacts)
        if let expectedAccountTag {
            guard ownership.matchesSignedIn(initialFacts),
                  CountdownActivityRecord.matchesAccountTag(initialFacts.signedInAccountTag, cardAccountTag: expectedAccountTag)
            else { return }
        }
        resetPassGuards()
        if !(waitingTaps[key]?.isEmpty ?? true) {
            queueWaitingTap(
                WaitingTap(
                    id: tapSeq, kind: .answer(answer), fromRow: fromRow, notificationID: notificationID,
                    fired: false, rang: false, expectedAccountTag: expectedAccountTag,
                    ownership: ownership, ready: true
                ),
                for: key
            )
            if !localStartInFlightKeys.contains(key) { schedulePass() }
            return
        }
        await takeAnswer(
            answer, for: key, tapSeq: tapSeq, fromRow: fromRow, notificationID: notificationID,
            expectedAccountTag: expectedAccountTag, expectedOwnership: ownership
        )
        schedulePass()
    }

    /// A plain emoji reaction replaced any prior In/Late answer on this countdown (plan §5.2 item 6).
    public func handlePlainReaction(key: String) async {
        let tapSeq = MonotonicTapSequence.shared.next()
        if !(waitingTaps[key]?.isEmpty ?? true) {
            waitingTaps[key, default: []].append(WaitingTap(
                id: tapSeq, kind: .plainReaction, fromRow: false, notificationID: nil,
                fired: false, rang: false, ownership: nil, ready: false
            ))
            dirty = true
            let initialFacts = await facts.snapshot()
            let ownership = OpOwnership(initialFacts)
            resetPassGuards()
            updateWaitingTap(id: tapSeq, for: key) { tap in
                tap.ownership = ownership
                tap.ready = true
            }
            emit(Signposts.messagesCountdownStop, rule: CountdownEffectsRule.tapWaitsForStart)
            dirty = true
            if !localStartInFlightKeys.contains(key) { schedulePass() }
            return
        }
        let initialFacts = await facts.snapshot()
        let ownership = OpOwnership(initialFacts)
        resetPassGuards()
        if !(waitingTaps[key]?.isEmpty ?? true) {
            queueWaitingTap(
                WaitingTap(
                    id: tapSeq, kind: .plainReaction, fromRow: false, notificationID: nil,
                    fired: false, rang: false, ownership: ownership, ready: true
                ),
                for: key
            )
            if !localStartInFlightKeys.contains(key) { schedulePass() }
            return
        }
        await takePlainReaction(for: key, tapSeq: tapSeq, expectedOwnership: ownership)
        schedulePass()
    }

    public func handleHide(key: String) async {
        resetPassGuards()
        let hideFacts = await facts.snapshot()
        let isHiddenNow = hideFacts.foldsByKey[key]?.isHidden == true
        hiddenKeysBox.noteHideChange(isHiddenNow, for: key)
        if isHiddenNow {
            // Atomically redact any existing record for `key` AND advance `revCounter` even when no
            // record exists yet so any in-flight stale `.full` write built before Hide is rejected
            // inside `recordStore.update(_:)` (L2 r2 F6 / #13).
            try? await recordStore.update { revCounter, records in
                revCounter += 1
                if var existing = records[key], existing.words != .redacted {
                    existing.words = .redacted
                    existing.label = nil
                    existing.senderName = nil
                    existing.goingNames = []
                    existing.rev = revCounter
                    records[key] = existing
                }
            }
        }
        await removeFirst(keys: [key], reach: .hide)
        await syncRecordAndFastRedraw(for: key)
        schedulePass()
    }

    /// Reconciles armed countdown records against what rang while Plain was away while the account
    /// store is still open, BEFORE destructive sign-out steps remove it (L2 r1 #5).
    public func reconcileArmedBeforeSignOut(accountTag: String) async {
        guard !isStopped, !accountTag.isEmpty else { return }
        let snap = await captureSnapshot()
        guard !isStopped, snap.ctx.signedInAccountTag == accountTag else { return }
        _ = await reconcileAll(snap)
    }

    public func handleSignOut(accountTag: String) async {
        let targetTag = accountTag.isEmpty ? CountdownAccountEffectsStore.anyAccountSignOutTag : accountTag
        resetPassGuards()
        if signOutInterval == nil { signOutInterval = Signposts.signposter.beginInterval(Signposts.messagesCountdownSignOut) }
        // Reconcile any still-readable armed records against what rang while Plain was away
        // BEFORE deleting App Group records or removing notifications (L2 r1 #5).
        let preSnap = await captureSnapshot()
        if !isStopped, !CountdownAccountEffectsStore.isWildcardSignOutTag(targetTag),
           preSnap.ctx.signedInAccountTag == targetTag {
            _ = await reconcileAll(preSnap)
        }
        let beforeOpenFacts = await facts.snapshot()
        let keepTagForOpen = CountdownAccountEffectsStore.isWildcardSignOutTag(targetTag)
            ? beforeOpenFacts.signedInAccountTag
            : nil
        do {
            try await facts.setSignOutOpen(for: targetTag, keepingAccountTag: keepTagForOpen)
            pendingSignOutRecoveryTags.remove(targetTag)
        } catch {
            // Persistence failed: keep recovery work queued for retry rather than dropping it (L2 r1 #5).
            pendingSignOutRecoveryTags.insert(targetTag)
            return
        }
        let afterOpenFacts = await facts.snapshot()
        let keepTag = CountdownAccountEffectsStore.isWildcardSignOutTag(targetTag)
            ? afterOpenFacts.signedInAccountTag
            : nil
        // Best-effort fast record delete here; `closeSignOutIfClean` enforces verified deletion
        // before completing sign-out and keeps the intent open on failure (L2 r2 F4b).
        try? await recordStore.removeRecordsForSignOut(signOutTag: targetTag, keepingAccountTag: keepTag)
        await removeFirst(keys: nil, reach: .owned)
        schedulePass()
    }

    public func handleBlock(keys: [String]? = nil) async { await removeOwnedAndSchedule(keys: keys) }
    public func handleLeave(keys: [String]? = nil) async { await removeOwnedAndSchedule(keys: keys) }
    public func handleDeleteConversation(keys: [String]? = nil) async { await removeOwnedAndSchedule(keys: keys) }
    public func handleTimeChange() async { triggerPass("timeChange") }

    /// Runs one full reconcile pass from durable state over every key the phone holds any artifact
    /// for (every live card, pending reminder, delivered reminder row, App Group record, local state
    /// row) as well as every held fold, ending cards and cancelling/removing reminders and rows
    /// that durable state no longer justifies (left chats `13.4#8left`, blocked senders `13.4#7`,
    /// deleted conversations with no fold held `13.4#7`, hidden chats `hide.atOnce` / redaction,
    /// and signed-out account artifacts `13.4#8a`). Returns `true` only once the reconcile pass
    /// completes on this runner (`false` if stopped, cancelled, or while passes are held; L2 r2
    /// part G follow-up 2).
    @discardableResult
    public func handleFullReconcile() async -> Bool {
        guard !isStopped, !Task.isCancelled else { return false }
        resetPassGuards()

        let preSnap = await captureSnapshot()
        guard !isStopped, !Task.isCancelled else { return false }

        // Apply the Hide rule at once across all currently hidden folds: redact any unredacted
        // App Group records atomically and remove unredacted pending/delivered notifications via
        // `.hide` reach before the serial pass runs (model §13.3, §13.4, §13.9, R17).
        let hiddenKeys = preSnap.keys.filter { preSnap.inputsByKey[$0]?.fold?.isHidden == true }
        if !hiddenKeys.isEmpty {
            for key in hiddenKeys {
                hiddenKeysBox.noteHideChange(true, for: key)
            }
            let hiddenSet = Set(hiddenKeys)
            try? await recordStore.update { revCounter, records in
                revCounter += 1
                for key in hiddenSet {
                    if var existing = records[key], existing.words != .redacted {
                        existing.words = .redacted
                        existing.label = nil
                        existing.senderName = nil
                        existing.goingNames = []
                        existing.rev = revCounter
                        records[key] = existing
                    }
                }
            }
            await removeFirst(keys: hiddenKeys, reach: .hide)
        }

        // Remove any pending/delivered notifications immediately owed by stops (leave, block,
        // deleted conversation, sign-out) without waiting for the lock, and mark all live cards
        // for redraw so every surviving card matches current durable state.
        await removeFirst(keys: nil, reach: .owned)
        guard !isStopped, !Task.isCancelled else { return false }
        for card in await activityKit.liveActivities() {
            redrawPendingCardIDs.insert(card.id)
        }

        emitEvent(Signposts.messagesCountdownPass, "fullReconcile")
        #if DEBUG
        guard !passesHeld else {
            schedulePass()
            return false
        }
        #endif
        let passesBefore = passesRunCount
        schedulePass()
        await waitUntilIdle()
        return !isStopped && !Task.isCancelled && !passesAreHeld && passesRunCount > passesBefore
    }

    public func handleActivityEvent(_ event: CountdownActivityEvent) async {
        switch event {
        case .started(let card):
            resetPassGuards()
            // Sighting is persisted and unconditional ends (8a/stop/8left) run inside the pass
            // BEFORE any unmatched-push catch-up is requested (L2 r1 #7, #8).
            emitEvent(Signposts.messagesCountdownActivityStart, card.isPushed ? "push" : "local")
        case .stateChanged:
            resetPassGuards()
        case .contentUpdated(let card):
            // Ignore echoes of Plain's own update (completed or currently in flight) matching
            // `(recordRev, w)` before resetting pass guards so an echo arriving during
            // `activityKit.update` never triggers a repeat redraw or clears failure caps (L2 r1 #12).
            let (_, records) = await recordStore.readAll()
            let currentRecordRev: Int? = records[card.key].flatMap {
                CountdownActivityRecord.matchesAccountTag($0.accountTag, cardAccountTag: card.accountTag) ? $0.rev : nil
            }
            let eventKey = LastDrawnKey(recordRev: currentRecordRev, stamp: card.content.stamp)
            if lastDrawnByCardID[card.id] == eventKey || inFlightRedrawByCardID[card.id] == eventKey {
                return
            }
            resetPassGuards()
            redrawPendingCardIDs.insert(card.id)
        case .enablementChanged(let enabled):
            resetPassGuards()
            if enabled { startRefused = false }
        }
        schedulePass()
    }

    public func handleChatOpen(conversationID: String) async {
        resetPassGuards()
        let snap = await captureSnapshot()
        let ownership = OpOwnership(snap.ctx)
        for key in snap.keys {
            guard let input = snap.inputsByKey[key], let fold = input.fold, fold.conversationID == conversationID,
                  let row = input.deliveredRow, row.accountTag == nil || row.accountTag == snap.ctx.signedInAccountTag,
                  !input.local.chatOpened
            else { continue }
            await mutateLocalState(for: key, ownership: ownership, onlyIfChanged: true) { $0.chatOpened = true }
        }
        emitEvent(Signposts.messagesCountdownPass, "chatOpen")
        schedulePass()
    }

    // MARK: Serial Non-Reentrant Pass Loop (plan §5.2 steps 1–6)

    private func runLoop() async {
        defer {
            failedOpCountsThisPass.removeAll()
            lockDeferredKeysThisPass.removeAll()
            isLoopRunning = false
            loopTask = nil
        }
        while dirty && !passesAreHeld {
            if Task.isCancelled || isStopped { break }
            dirty = false
            passesRunCount += 1
            await runOnePass()
            if dirty && !passesAreHeld && !Task.isCancelled && !isStopped {
                await Task.yield()
            }
        }
    }

    private func runOnePass() async {
        defer {
            attemptedCatchUpThisPass = false
        }

        // Retry persisting any queued sign-out recovery intents that previously hit a write failure
        // (L2 r1 #5); failures stay queued for the next trigger without spinning in this pass.
        if !pendingSignOutRecoveryTags.isEmpty {
            let recoveryFacts = await facts.snapshot()
            for tag in pendingSignOutRecoveryTags.sorted() {
                let keepTag = CountdownAccountEffectsStore.isWildcardSignOutTag(tag)
                    ? recoveryFacts.signedInAccountTag
                    : nil
                do {
                    try await facts.setSignOutOpen(for: tag, keepingAccountTag: keepTag)
                    pendingSignOutRecoveryTags.remove(tag)
                } catch {}
            }
        }

        // Step 1: drain R5 waiting taps first (never overtaken by a queue step).
        await drainReadyWaitingTaps()

        // Step 2: snapshot phone context, system lists, records, and durable facts.
        var snap = await captureSnapshot()
        let passInterval = Signposts.signposter.beginInterval(Signposts.messagesCountdownPass, "\(snap.keys.count, privacy: .public)")
        defer { Signposts.signposter.endInterval(Signposts.messagesCountdownPass, passInterval) }

        // Step 3: reconcile every key against system lists and persist before any call (also
        // persists unmatched pushed card first sightings BEFORE any catch-up is requested; L2 r1 #8).
        snap = await reconcileAll(snap)

        // Step 4: run scope .first across all keys, then close signOutOpen when clean.
        let maxSteps = max(config.minPassSteps, snap.keys.count * config.passStepsPerKey)
        var stepCount = 0
        while stepCount < maxSteps {
            if shouldAbortPass() { return }
            let ranFirst = await runNextStep(in: snap.keys, snap: &snap, scope: .first, allowedReminders: nil)
            guard ranFirst else { break }
            stepCount += 1
        }
        if shouldAbortPass() { return }
        snap = await closeSignOutIfClean(snap)

        // Step 5: multi-countdown budget/room + scope .pass until quiescent. Card ends and
        // reminder/row removals run across all keys BEFORE record writes/adds/redraws/starts so a
        // failing record write can never starve an end or removal (L2 r1 #7, L2 r2 G4).
        while stepCount < maxSteps {
            if shouldAbortPass() { return }
            let allInputs = snap.allInputs
            let allowedReminders = CountdownEffects.reminderBudgetAllowedKeys(allInputs, snap.ctx, config)
            if let evict = CountdownEffects.cardRoomEviction(allInputs, snap.ctx, config), !isKeyDeferredForWaitingTap(evict.key) {
                let work: CountdownWork = .begin(.cardEnd(key: evict.key, cardID: evict.cardID, stop: false), rule: evict.rule)
                if !isWorkFailedThisPass(work) { await performStep(work, key: evict.key, snap: &snap); stepCount += 1; continue }
            }
            let ranUrgent = await runNextStep(
                in: snap.keys, snap: &snap, scope: .pass, phase: .endsAndRemovals, allowedReminders: allowedReminders
            )
            if ranUrgent {
                stepCount += 1
                continue
            }
            let ranNormal = await runNextStep(
                in: snap.keys, snap: &snap, scope: .pass, phase: .normalNonStart, allowedReminders: allowedReminders
            )
            if ranNormal {
                stepCount += 1
                continue
            }
            let ranCardStart = await runNextStep(
                in: CountdownEffects.cardStartOrder(allInputs, snap.ctx, config),
                snap: &snap, scope: .pass, phase: .cardStarts, allowedReminders: allowedReminders
            )
            if ranCardStart {
                stepCount += 1
                continue
            }
            break
        }
        if shouldAbortPass() { return }
        if snap.ctx.signOutOpenForAccountTag != nil {
            snap = await closeSignOutIfClean(snap)
        }

        // If the pass hit its per-pass step limit while non-failed, non-lock-deferred work still
        // remains runnable, schedule a continuation pass so remaining keys finish; ops that hit
        // `maxOpFailuresPerPass` or deferred locks wait for the next trigger (L2 r1 #16, L2 r2 G4).
        if stepCount >= maxSteps, hasRunnableWork(in: snap), !Task.isCancelled, !isStopped {
            dirty = true
        } else if !attemptedCatchUpThisPass, !Task.isCancelled, !isStopped {
            // Unmatched pushed cards of the signed-in account (after sighting and after all
            // unconditional 8a/stop/8left ends): request catch-up and mark satisfied only once
            // a qualifying drain (started after sighting) actually completed (L2 r1 #7, #8).
            let outstandingCards = Self.outstandingUnmatchedCards(in: snap, satisfied: catchUpSatisfiedCardIDs)
            if !outstandingCards.isEmpty {
                attemptedCatchUpThisPass = true
                let succeeded = await facts.requestCatchUp()
                if !Task.isCancelled, !isStopped {
                    let postSnap = await captureSnapshot()
                    var shouldContinue = false
                    for item in outstandingCards {
                        let liveCard = postSnap.liveCards.first { $0.id == item.cardID }
                        if succeeded && postSnap.ctx.fullReadLc >= item.seenLc {
                            catchUpSatisfiedCardIDs.insert(item.cardID)
                            shouldContinue = true
                        } else if liveCard == nil {
                            shouldContinue = true
                        } else if let liveCard, postSnap.inputsByKey[liveCard.key]?.fold?.held == true {
                            catchUpSatisfiedCardIDs.insert(item.cardID)
                            shouldContinue = true
                        }
                    }
                    snap = postSnap
                    if shouldContinue { dirty = true }
                }
            }
        }

        // Step 6: reschedule single boundary task for the earliest future boundary.
        rescheduleBoundary(nextServerMs: CountdownEffects.nextBoundaryMs(snap.allInputs, snap.ctx, config), currentServerMs: snap.ctx.serverNowMs)
    }

    private static func outstandingUnmatchedCards(
        in snap: PassSnapshot, satisfied: Set<String>
    ) -> [(cardID: String, seenLc: Int64)] {
        guard let signedIn = snap.ctx.signedInAccountTag, !signedIn.isEmpty,
              snap.ctx.signOutOpenForAccountTag == nil
        else { return [] }
        var out: [(cardID: String, seenLc: Int64)] = []
        for input in snap.allInputs {
            guard input.fold?.held != true,
                  !CountdownOrder.stopActive(local: input.local),
                  !CountdownEffects.conversationLeft(input),
                  !CountdownEffects.isFoldGoneStop(input)
            else { continue }
            for card in input.liveCards where card.isPushed && card.accountTag == signedIn {
                guard !satisfied.contains(card.id),
                      let seenLc = input.local.seenLcByCardID[card.id],
                      snap.ctx.fullReadLc < seenLc
                else { continue }
                out.append((card.id, seenLc))
            }
        }
        return out
    }

    private func shouldAbortPass() -> Bool {
        if Task.isCancelled { return true }
        #if DEBUG
        if passesHeld { dirty = true; return true }
        #endif
        if hasReadyWaitingTaps() { dirty = true; return true }
        return false
    }

    private func runNextStep(
        in keys: [String], snap: inout PassSnapshot, scope: CountdownScope,
        phase: PassWorkPhase = .normalNonStart, allowedReminders: Set<String>?
    ) async -> Bool {
        let totalLive = snap.totalLiveCards
        for key in keys {
            guard !isKeyDeferredForWaitingTap(key), let input = snap.inputsByKey[key] else { continue }
            let inBudget = allowedReminders?.contains(key) ?? true
            guard let work = nextRunnableWork(
                for: input, ctx: snap.ctx, totalLive: totalLive,
                scope: scope, phase: phase, inBudget: inBudget
            ) else { continue }
            await performStep(work, key: key, snap: &snap)
            return true
        }
        return false
    }

    private func hasRunnableWork(in snap: PassSnapshot) -> Bool {
        let allInputs = snap.allInputs
        let totalLive = snap.totalLiveCards
        let allowedReminders = CountdownEffects.reminderBudgetAllowedKeys(allInputs, snap.ctx, config)
        if let evict = CountdownEffects.cardRoomEviction(allInputs, snap.ctx, config),
           !isKeyDeferredForWaitingTap(evict.key) {
            let work: CountdownWork = .begin(.cardEnd(key: evict.key, cardID: evict.cardID, stop: false), rule: evict.rule)
            if !isWorkFailedThisPass(work) { return true }
        }
        for key in snap.keys {
            guard !isKeyDeferredForWaitingTap(key), let input = snap.inputsByKey[key] else { continue }
            let inBudget = allowedReminders.contains(key)
            if nextRunnableWork(
                for: input, ctx: snap.ctx, totalLive: totalLive,
                scope: .pass, phase: .endsAndRemovals, inBudget: inBudget
            ) != nil {
                return true
            }
            if nextRunnableWork(
                for: input, ctx: snap.ctx, totalLive: totalLive,
                scope: .pass, phase: .normalNonStart, inBudget: inBudget
            ) != nil {
                return true
            }
        }
        for key in CountdownEffects.cardStartOrder(allInputs, snap.ctx, config) {
            guard !isKeyDeferredForWaitingTap(key), let input = snap.inputsByKey[key] else { continue }
            let inBudget = allowedReminders.contains(key)
            if nextRunnableWork(
                for: input, ctx: snap.ctx, totalLive: totalLive,
                scope: .pass, phase: .cardStarts, inBudget: inBudget
            ) != nil {
                return true
            }
        }
        return false
    }

    private static func isReminderOrRowRemoval(_ work: CountdownWork) -> Bool {
        switch work {
        case .begin(.remRemove, _), .begin(.rowRemove, _):
            return true
        default:
            return false
        }
    }

    /// Selects the next runnable work for `key` in `phase`, skipping ops that already hit
    /// `CountdownChoices.maxOpFailuresPerPass` in this pass without letting a failed reminder op
    /// (`remAdd`) starve independent `cardStep` work or letting a failing record write starve card
    /// ends and reminder removals (§13.6, L2 r2 G4).
    private func nextRunnableWork(
        for input: CountdownKeyInput, ctx: CountdownPhoneContext, totalLive: Int,
        scope: CountdownScope, phase: PassWorkPhase, inBudget: Bool
    ) -> CountdownWork? {
        if let firstWork = CountdownEffects.effectWork(
            input, ctx, totalLiveCards: totalLive, config, scope: .first, inReminderBudget: inBudget
        ) {
            return isWorkFailedThisPass(firstWork) ? nil : firstWork
        }
        guard scope == .pass else { return nil }
        let desired = CountdownEffects.desired(
            input, ctx, totalLiveCards: totalLive, config, inReminderBudget: inBudget
        )
        let remWork = CountdownEffects.reminderStep(
            input, desired, ctx, config, inReminderBudget: inBudget
        )
        let cardWork = CountdownEffects.cardStep(input, desired, ctx, config)
        switch phase {
        case .endsAndRemovals:
            if let remWork, Self.isReminderOrRowRemoval(remWork), !isWorkFailedThisPass(remWork) {
                return remWork
            }
            if let cardWork, case .begin(.cardEnd, _) = cardWork, !isWorkFailedThisPass(cardWork) {
                return cardWork
            }
            return nil
        case .normalNonStart:
            if let remWork, !isWorkFailedThisPass(remWork) {
                return remWork
            }
            if let cardWork, !isWorkFailedThisPass(cardWork) {
                if case .begin(.cardStart, _) = cardWork { return nil }
                return cardWork
            }
            return nil
        case .cardStarts:
            if let cardWork, case .begin(.cardStart, _) = cardWork, !isWorkFailedThisPass(cardWork) {
                return cardWork
            }
            return nil
        }
    }

    private func performStep(_ work: CountdownWork, key: String, snap: inout PassSnapshot) async {
        await executeWork(work, key: key, snapshot: snap)
        #if DEBUG
        guard !passesHeld else { dirty = true; return }
        #endif
        let nextSnap = await captureSnapshot()
        snap = await reconcileAll(nextSnap)
    }

    // MARK: Step Helpers (Snapshot, Reconcile, Sign-Out Close, Boundary)

    private func captureSnapshot() async -> PassSnapshot {
        let tokensAtStart = stopTokenByKey
        let hiddenGenBefore = hiddenKeysBox.currentGeneration()
        let factsSnap = await facts.snapshot()
        if factsSnap.signedInAccountTag == nil {
            hiddenKeysBox.clear()
        } else {
            hiddenKeysBox.replaceIfUnchanged(from: factsSnap.foldsByKey, expectedGeneration: hiddenGenBefore)
        }
        let notifSettings = await notifications.settings()
        let pendingList = await notifications.pendingRequests()
        let deliveredList = await notifications.deliveredNotifications()
        let livePendingIDs = Set(pendingList.map(\.id))
        let liveDeliveredIDs = Set(deliveredList.map(\.id))
        removedPendingIDsThisPass.formIntersection(livePendingIDs)
        removedDeliveredIDsThisPass.formIntersection(liveDeliveredIDs)
        let portInFlight = await notifications.inFlightNotifications()
        let laEnabled = await activityKit.areActivitiesEnabled()
        let liveCards = await activityKit.liveActivities()
        let (revCounter, records) = await recordStore.readAll()
        let unlocked = await recordStore.isUnlocked()

        let effectiveSignOutOpen = factsSnap.signOutOpenForAccountTag ?? pendingSignOutRecoveryTags.sorted().first
        let ctx = CountdownPhoneContext(
            signedInAccountTag: factsSnap.signedInAccountTag, signOutOpenForAccountTag: effectiveSignOutOpen,
            serverNowMs: clock.sampledServerNowMs(), wallNowMs: clock.wallNowMs(), bootSession: clock.bootSession,
            isForeground: factsSnap.isForeground, unlocked: unlocked, notifAuth: notifSettings.authorizationAllowed,
            laAuth: laEnabled, showPreviewsAlways: notifSettings.showPreviewsAlways, startRefused: startRefused,
            readLc: factsSnap.mappedReadLc, fullReadLc: factsSnap.mappedFullReadLc, nextLc: factsSnap.mappedNextLc,
            openConversationID: factsSnap.openConversationID, sessionEpoch: factsSnap.sessionEpoch
        )

        var keySet = Set(factsSnap.foldsByKey.keys)
        keySet.formUnion(factsSnap.localByKey.keys); keySet.formUnion(records.keys)
        keySet.formUnion(portInFlight.keys); keySet.formUnion(inFlightAdds.keys)
        keySet.formUnion(pendingList.map(\.key)); keySet.formUnion(deliveredList.map(\.key)); keySet.formUnion(liveCards.map(\.key))

        let sortedKeys = keySet.sorted()
        let pendingByKey = Dictionary(grouping: pendingList, by: \.key)
        let deliveredByKey = Dictionary(grouping: deliveredList, by: \.key)
        let cardsByKey = Dictionary(grouping: liveCards, by: \.key)

        var inputsByKey: [String: CountdownKeyInput] = [:]
        inputsByKey.reserveCapacity(sortedKeys.count)
        for key in sortedKeys {
            let pending = Self.pickForeignFirst(pendingByKey[key], signedIn: ctx.signedInAccountTag, accountTag: \.accountTag, id: \.id)
            let delivered = Self.pickForeignFirst(
                deliveredByKey[key]?.filter { !removedDeliveredIDsThisPass.contains($0.id) },
                signedIn: ctx.signedInAccountTag, accountTag: \.accountTag, id: \.id
            )
            var inFlight = portInFlight[key] ?? CountdownInFlightNotifications()
            if let addCounts = inFlightAdds[key], addCounts.total > 0 {
                inFlight.hasAddInFlight = true
                if addCounts.unredacted > 0 { inFlight.hasUnredactedAddInFlight = true }
            }
            if let pending, removedPendingIDsThisPass.contains(pending.id) {
                inFlight.hasRemovalInFlight = true
                if !inFlight.hasAddInFlight { inFlight.lastCallIsRemoval = true }
            }
            let keyCards = cardsByKey[key] ?? []
            let ownRecordDeleted = records[key].map {
                CountdownActivityRecord.matchesAccountTag($0.accountTag, cardAccountTag: ctx.signedInAccountTag)
                    && factsSnap.deletedConversationIDs.contains($0.conversationID)
            } ?? false
            inputsByKey[key] = CountdownKeyInput(
                key: key, fold: factsSnap.foldsByKey[key], local: factsSnap.localByKey[key] ?? CountdownLocalState(),
                pendingRequest: pending, deliveredRow: delivered, liveCards: keyCards, record: records[key],
                inFlightNotifications: inFlight, addCallbackPending: false,
                redrawPendingCardIDs: redrawPendingCardIDs.intersection(Set(keyCards.map(\.id))),
                conversationLeft: factsSnap.leftKeys.contains(key),
                conversationDeleted: factsSnap.deletedKeys.contains(key) || ownRecordDeleted,
                senderBlocked: factsSnap.blockedKeys.contains(key)
            )
        }
        var snapStopTokens: [String: Int] = [:]
        snapStopTokens.reserveCapacity(sortedKeys.count)
        for key in sortedKeys {
            let local = factsSnap.localByKey[key] ?? CountdownLocalState()
            let hadDurableStop = local.stopMark || local.stopRemoveOpen || !local.stopEndOpen.isEmpty
            if let startToken = tokensAtStart[key] {
                snapStopTokens[key] = startToken
            } else if hadDurableStop {
                if stopTokenByKey[key] == nil {
                    let recovered = nextRecoveredStopToken
                    nextRecoveredStopToken -= 1
                    stopTokenByKey[key] = recovered
                    snapStopTokens[key] = recovered
                }
            }
        }
        let allLiveIDs = Set(liveCards.map(\.id))
        redrawPendingCardIDs.formIntersection(allLiveIDs)
        catchUpSatisfiedCardIDs.formIntersection(allLiveIDs)
        lastDrawnByCardID = lastDrawnByCardID.filter { allLiveIDs.contains($0.key) }
        return PassSnapshot(
            ctx: ctx, keys: sortedKeys, inputsByKey: inputsByKey, revCounter: revCounter,
            records: records, liveCards: liveCards, stopTokenByKey: snapStopTokens
        )
    }

    private static func pickForeignFirst<T>(_ items: [T]?, signedIn: String?, accountTag: (T) -> String?, id: (T) -> String) -> T? {
        items?.min { lhs, rhs in
            let lhsOwn = signedIn != nil && accountTag(lhs) == signedIn
            let rhsOwn = signedIn != nil && accountTag(rhs) == signedIn
            return lhsOwn != rhsOwn ? !lhsOwn : id(lhs) < id(rhs)
        }
    }

    private func reconcileAll(_ initial: PassSnapshot) async -> PassSnapshot {
        var snap = initial
        let ownership = OpOwnership(snap.ctx)
        for key in snap.keys {
            guard !isKeyDeferredForWaitingTap(key), let input = snap.inputsByKey[key] else { continue }
            let preview = CountdownEffects.reconciled(input, snap.ctx)
            guard preview.changed else { continue }
            var savedLocal: CountdownLocalState?
            var savedRules: [String] = []
            do {
                await acquireKeyStateFence(for: key)
                defer { releaseKeyStateFence(for: key) }
                let latestFacts = await facts.snapshot()
                if stopTokenByKey[key] != snap.stopTokenByKey[key] {
                    // A stop opened or lifted concurrently while this snapshot was in flight: do
                    // not apply stale system lists over the newer stop state; let a fresh pass run.
                    dirty = true
                } else if ownership.matches(latestFacts) {
                    var currentInput = input
                    currentInput.local = latestFacts.localByKey[key] ?? CountdownLocalState()
                    var currentCtx = snap.ctx
                    currentCtx.readLc = latestFacts.mappedReadLc
                    currentCtx.fullReadLc = latestFacts.mappedFullReadLc
                    currentCtx.nextLc = latestFacts.mappedNextLc
                    currentCtx.signOutOpenForAccountTag = latestFacts.signOutOpenForAccountTag
                    let rec = CountdownEffects.reconciled(currentInput, currentCtx)
                    if rec.changed {
                        if !Self.shouldSkipCreatingLocalState(
                            for: key, latestFacts: latestFacts, ctx: currentCtx, reconciled: rec
                        ) {
                            await facts.saveLocalState(
                                rec.local, for: key, accountTag: latestFacts.signedInAccountTag,
                                expectedGeneration: latestFacts.effectsGeneration
                            )
                            savedLocal = rec.local
                            savedRules = rec.rulesHit
                        }
                    } else {
                        savedLocal = currentInput.local
                    }
                }
            }
            if let savedLocal {
                var updatedInput = input
                updatedInput.local = savedLocal
                snap.inputsByKey[key] = updatedInput
                for rule in savedRules {
                    if rule == CountdownEffectsRule.consumedReadback { emit(Signposts.messagesCountdownReminder, rule: rule) }
                    else if rule == CountdownEffectsRule.cardGoneForBoot { emit(Signposts.messagesCountdownActivityEnd, rule: rule) }
                    else { onRuleHit?(rule) }
                }
            }
        }
        return snap
    }

    /// True when `reconcileAll` must not create a brand-new durable `CountdownLocalState` row for
    /// `key`: no row exists yet and either nobody is signed in or this account holds no fold for
    /// `key` and reconciliation recorded nothing beyond bumping `seenBoot` from 0 (e.g., another
    /// account's leftover card, pending reminder, delivered row, or App Group record; G12,
    /// L2 r1 F2, L2 r2 part G follow-up 5).
    private static func shouldSkipCreatingLocalState(
        for key: String,
        latestFacts: CountdownFactsSnapshot,
        ctx: CountdownPhoneContext,
        reconciled: CountdownReconcileOutput
    ) -> Bool {
        guard latestFacts.localByKey[key] == nil else { return false }
        guard let signedIn = latestFacts.signedInAccountTag, !signedIn.isEmpty else { return true }
        if latestFacts.foldsByKey[key] != nil { return false }
        return reconciled.local == CountdownLocalState(seenBoot: ctx.bootSession)
    }

    private func closeSignOutIfClean(_ initial: PassSnapshot) async -> PassSnapshot {
        guard let signOutTag = initial.ctx.signOutOpenForAccountTag, !signOutTag.isEmpty else { return initial }
        let signedInTag = initial.ctx.signedInAccountTag

        guard !initial.allInputs.contains(where: { input in
            (input.pendingRequest.map {
                CountdownEffects.isPending(input)
                    && CountdownEffects.matchesSignOutTarget(
                        artifactAccountTag: $0.accountTag, signOutTag: signOutTag, signedInAccountTag: signedInTag
                    )
            } ?? false)
                || (input.deliveredRow.map {
                    CountdownEffects.matchesSignOutTarget(
                        artifactAccountTag: $0.accountTag, signOutTag: signOutTag, signedInAccountTag: signedInTag
                    )
                } ?? false)
                || input.liveCards.contains(where: {
                    CountdownEffects.matchesSignOutTarget(
                        artifactAccountTag: $0.accountTag, signOutTag: signOutTag, signedInAccountTag: signedInTag
                    )
                })
        }) else { return initial }

        let keepTag = CountdownAccountEffectsStore.isWildcardSignOutTag(signOutTag) ? signedInTag : nil
        do {
            try await recordStore.removeRecordsForSignOut(signOutTag: signOutTag, keepingAccountTag: keepTag)
        } catch {
            // Failed App Group record delete must NOT complete sign-out: keep the durable intent
            // open and retry on the next pass/launch (L2 r2 F4b / #5).
            return initial
        }
        if !CountdownAccountEffectsStore.isWildcardSignOutTag(signOutTag),
           initial.ctx.signedInAccountTag == nil || initial.ctx.signedInAccountTag == signOutTag {
            for key in initial.keys {
                guard let input = initial.inputsByKey[key], input.local.rem == .armed else { continue }
                let fired = CountdownEffects.firedEvidence(input, initial.ctx)
                await mutateLocalState(for: key, accountTagOverride: signOutTag, onlyIfChanged: true) { current in
                    guard current.rem == .armed else { return }
                    CountdownEffects.recordResult(&current, result: .removed(.fired, fired: fired, rang: false), byOp: false)
                }
            }
        }
        guard !pendingSignOutRecoveryTags.contains(signOutTag) else { return initial }
        do {
            try await facts.completeSignOut(for: signOutTag, keepingAccountTag: keepTag)
            pendingSignOutRecoveryTags.remove(signOutTag)
        } catch {
            // Keep recovery work queued if durable completion fails (L2 r1 #5).
            pendingSignOutRecoveryTags.insert(signOutTag)
            return initial
        }
        endSignOutInterval(emitFallback: true)
        onRuleHit?("signOut")
        let fresh = await captureSnapshot()
        return await reconcileAll(fresh)
    }

    private func rescheduleBoundary(nextServerMs: UInt64?, currentServerMs: UInt64?) {
        boundaryTask?.cancel(); boundaryTask = nil
        scheduledBoundary = nextServerMs
        guard scheduleBoundaryTimer, let nextServerMs, let currentServerMs, nextServerMs > currentServerMs else { return }
        let delayMs = nextServerMs - currentServerMs
        boundaryTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int64(clamping: delayMs)))
            guard !Task.isCancelled, let self else { return }
            await self.handleBoundary()
        }
    }

    // MARK: R5 Waiting Taps & Fast Paths (§13.7, §13.9, R5)

    private func hasReadyWaitingTaps() -> Bool {
        waitingTaps.contains { key, queue in
            !localStartInFlightKeys.contains(key)
                && !drainingWaitingTapKeys.contains(key)
                && queue.first?.ready == true
        }
    }
    private func isKeyDeferredForWaitingTap(_ key: String) -> Bool { localStartInFlightKeys.contains(key) || !(waitingTaps[key]?.isEmpty ?? true) }

    private func queueWaitingTap(_ tap: WaitingTap, for key: String) {
        waitingTaps[key, default: []].append(tap)
        emit(Signposts.messagesCountdownStop, rule: CountdownEffectsRule.tapWaitsForStart)
        dirty = true
    }

    private func updateWaitingTap(id: Int, for key: String, _ mutate: (inout WaitingTap) -> Void) {
        guard var queue = waitingTaps[key], let idx = queue.firstIndex(where: { $0.id == id }) else { return }
        mutate(&queue[idx])
        waitingTaps[key] = queue
    }

    private func removeWaitingTap(id: Int, for key: String) {
        guard var queue = waitingTaps[key] else { return }
        queue.removeAll { $0.id == id }
        waitingTaps[key] = queue.isEmpty ? nil : queue
    }

    /// Runs the stop part (stop mark and stop intents under the state fence, lock-free `13.4#8a`
    /// card ends, and stop fast path) of every ready queued `.cant` tap for `key` at once before
    /// any queued answer write runs, so a card end never waits behind an earlier answer (L2 r1 #6, I1 #1).
    private func drainPendingCantStopPhases(for key: String) async {
        while !isStopped, !localStartInFlightKeys.contains(key) {
            guard let queue = waitingTaps[key],
                  let tap = queue.first(where: { entry in
                      if case .cant = entry.kind, entry.ready, case .pending = entry.stopPhase {
                          return true
                      }
                      return false
                  })
            else { return }
            updateWaitingTap(id: tap.id, for: key) { entry in
                entry.stopPhase = .running
            }
            let stopOwnership = await runCantStopPhase(
                key: key, tapSeq: tap.id, fromRow: tap.fromRow,
                priorFired: tap.fired, priorRang: tap.rang,
                expectedAccountTag: tap.expectedAccountTag, expectedOwnership: tap.ownership
            )
            updateWaitingTap(id: tap.id, for: key) { entry in
                entry.stopPhase = .done(stopOwnership)
            }
        }
    }

    private func drainReadyWaitingTaps() async {
        while !isStopped {
            let readyKeys = waitingTaps.keys.sorted().filter { key in
                !localStartInFlightKeys.contains(key)
                    && !drainingWaitingTapKeys.contains(key)
                    && waitingTaps[key]?.first?.ready == true
            }
            guard !readyKeys.isEmpty else { return }
            for key in readyKeys {
                guard !isStopped, !localStartInFlightKeys.contains(key), !drainingWaitingTapKeys.contains(key) else { continue }
                drainingWaitingTapKeys.insert(key)
                defer { drainingWaitingTapKeys.remove(key) }
                // Peek head and remove ONLY AFTER processing finishes so concurrent taps never
                // jump ahead of an entry being processed (L2 r1 #6).
                while !isStopped, !localStartInFlightKeys.contains(key), let tap = waitingTaps[key]?.first, tap.ready {
                    // Run the stop phase of every ready queued Can't at once BEFORE any queued
                    // answer write, then execute answer writes in tap order (I1 #1).
                    await drainPendingCantStopPhases(for: key)
                    guard !isStopped, !localStartInFlightKeys.contains(key),
                          let currentTap = waitingTaps[key]?.first, currentTap.id == tap.id
                    else { break }
                    switch currentTap.kind {
                    case .cant:
                        switch currentTap.stopPhase {
                        case .done(let stopOwnership):
                            if let stopOwnership {
                                await finishCantAnswer(
                                    key: key, tapSeq: currentTap.id, fromRow: currentTap.fromRow,
                                    notificationID: currentTap.notificationID, ownership: stopOwnership
                                )
                            }
                        case .pending:
                            await takeCant(
                                key: key, tapSeq: currentTap.id, fromRow: currentTap.fromRow,
                                notificationID: currentTap.notificationID,
                                priorFired: currentTap.fired, priorRang: currentTap.rang,
                                expectedAccountTag: currentTap.expectedAccountTag, expectedOwnership: currentTap.ownership
                            )
                        case .running:
                            await Task.yield()
                            continue
                        }
                    case .answer(let answer):
                        await takeAnswer(
                            answer, for: key, tapSeq: currentTap.id, fromRow: currentTap.fromRow,
                            notificationID: currentTap.notificationID,
                            expectedAccountTag: currentTap.expectedAccountTag, expectedOwnership: currentTap.ownership
                        )
                    case .plainReaction:
                        await takePlainReaction(for: key, tapSeq: currentTap.id, expectedOwnership: currentTap.ownership)
                    }
                    removeWaitingTap(id: currentTap.id, for: key)
                }
            }
        }
    }

    /// Can't first removal without the lock (`13.7.firstRemoval`, `record: false`; R1b/G8).
    private func cantFirstRemoval(for key: String, ownership: OpOwnership) async -> (fired: Bool, rang: Bool) {
        let snap = await captureSnapshot()
        guard ownership.matchesSignedIn(snap.ctx), let input = snap.inputsByKey[key] else { return (false, false) }
        var stopped = input; stopped.local.stopMark = true
        let rang = input.deliveredRow.map { $0.accountTag == nil || $0.accountTag == snap.ctx.signedInAccountTag } ?? false
        let fired = CountdownEffects.firedEvidence(input, snap.ctx)
        if case .now(let atOnce)? = CountdownEffects.effectWork(
            stopped, snap.ctx, totalLiveCards: 0, config, scope: .atOnce, reach: .owned
        ) {
            await removeAtOnce(atOnce, input: input, ctx: snap.ctx, record: false, emitSignpost: false)
            emit(Signposts.messagesCountdownStop, rule: CountdownEffectsRule.cantFirstRemoval)
        }
        return (fired, rang)
    }

    private func takeCant(
        key: String, tapSeq: Int, fromRow: Bool, notificationID: String?, priorFired: Bool, priorRang: Bool,
        expectedAccountTag: String? = nil, expectedOwnership: OpOwnership? = nil
    ) async {
        guard let ownership = await runCantStopPhase(
            key: key, tapSeq: tapSeq, fromRow: fromRow,
            priorFired: priorFired, priorRang: priorRang,
            expectedAccountTag: expectedAccountTag, expectedOwnership: expectedOwnership
        ) else { return }
        await finishCantAnswer(
            key: key, tapSeq: tapSeq, fromRow: fromRow, notificationID: notificationID, ownership: ownership
        )
    }

    private func runCantStopPhase(
        key: String, tapSeq: Int, fromRow: Bool, priorFired: Bool, priorRang: Bool,
        expectedAccountTag: String? = nil, expectedOwnership: OpOwnership? = nil
    ) async -> OpOwnership? {
        let snap = await captureSnapshot()
        guard CountdownEffects.signedIn(snap.ctx) else { return nil }
        let ownership = expectedOwnership ?? OpOwnership(snap.ctx)
        guard ownership.matchesSignedIn(snap.ctx) else { return nil }
        if let expectedAccountTag {
            guard CountdownActivityRecord.matchesAccountTag(snap.ctx.signedInAccountTag, cardAccountTag: expectedAccountTag) else { return nil }
        }
        let input = snap.input(for: key)
        let second = await cantFirstRemoval(for: key, ownership: ownership)
        guard !isStopped else { return nil }

        let freshSnap = await captureSnapshot()
        guard !isStopped, ownership.matchesSignedIn(freshSnap.ctx) else { return nil }
        let freshInput = freshSnap.inputsByKey[key] ?? input
        let ownCardIDs = CountdownEffects.cardsForSignedInAccount(freshInput, freshSnap.ctx).map(\.id)
        let ownDeliveredRow = freshInput.deliveredRow.map {
            $0.accountTag == nil || $0.accountTag == freshSnap.ctx.signedInAccountTag
        } ?? false
        let firedNow = priorFired || second.fired || CountdownEffects.firedEvidence(freshInput, freshSnap.ctx)
        // `fromRow` / `rang` applies only to the countdown reminder's own row, never to the
        // incoming countdown message notification (L2 r1 #11).
        let rangNow = fromRow || priorRang || second.rang || ownDeliveredRow

        // 1. Durably persist the stop mark and open stop intents under the per-key state fence
        //    before card ends or answer wait (R5 / B3 / L2 r1 #6 / L2 r2 G2).
        var persistedLocal: CountdownLocalState?
        do {
            await acquireKeyStateFence(for: key)
            defer { releaseKeyStateFence(for: key) }
            let latestFacts = await facts.snapshot()
            if !isStopped, ownership.matchesSignedIn(latestFacts),
               (latestPositiveAnswerSeqByKey[key] ?? 0) <= tapSeq,
               (latestSubmittedAnswerSeqByKey[key] ?? 0) <= tapSeq,
               (stopTokenByKey[key] ?? Int.min) <= tapSeq {
                stopTokenByKey[key] = tapSeq
                var local = latestFacts.localByKey[key] ?? freshInput.local
                local.stopMark = true
                local.stopRemoveOpen = true
                for id in ownCardIDs {
                    if !local.stopEndOpen.contains(id) { local.stopEndOpen.append(id) }
                    if !local.endingCardIDs.contains(id) { local.endingCardIDs.append(id) }
                }
                CountdownEffects.recordResult(&local, result: .removed(.fired, fired: firedNow, rang: rangNow), byOp: false)
                await facts.saveLocalState(
                    local, for: key, accountTag: latestFacts.signedInAccountTag,
                    expectedGeneration: latestFacts.effectsGeneration
                )
                persistedLocal = local
            }
        }
        guard !isStopped, let persistedLocal else { return nil }

        // 2. R5 design (b): immediately issue every lock-free 13.4#8a end for `key` at once so a
        //    stalled end never delays the others, then close stop intents BEFORE answer validation,
        //    catch-up/network wait, or redraw (L2 r2 G1).
        var stoppedInput = freshInput; stoppedInput.local = persistedLocal
        let stopEnds = CountdownEffects.desired(
            stoppedInput, freshSnap.ctx, totalLiveCards: freshSnap.totalLiveCards, config
        ).ends.filter { $0.rule == CountdownEffectsRule.cardWrongAccountOrStop }
        if !stopEnds.isEmpty {
            emit(Signposts.messagesCountdownActivityEnd, rule: CountdownEffectsRule.cantEndsCardsFirst)
            let targets: [(id: String, stamp: Int64)] = stopEnds.map {
                ($0.id, endStamp(for: $0.id, in: freshSnap.liveCards))
            }
            let kit = activityKit
            await withTaskGroup(of: Void.self) { group in
                for target in targets {
                    group.addTask {
                        try? await kit.end(cardID: target.id, timestampSeconds: target.stamp)
                    }
                }
                await group.waitForAll()
            }
            guard !isStopped else { return nil }
        }
        await runStopFastPath(key: key, stopToken: tapSeq, ownership: ownership)
        guard !isStopped else { return nil }
        return ownership
    }

    private func finishCantAnswer(
        key: String, tapSeq: Int, fromRow: Bool, notificationID: String?, ownership: OpOwnership
    ) async {
        // 3. Validate and record the answer (may await DB lookup / network catch-up), fenced by
        //    decision-time `OpOwnership` and per-key `tapSeq` so stale writes drop (L2 r2 F1, G2).
        //    A queued Can't whose stop phase already ran still submits `.out` in tap order even
        //    when a later queued Can't already advanced `stopTokenByKey[key]` (I1 #1).
        let preAnswerFacts = await facts.snapshot()
        guard !isStopped, ownership.matchesSignedIn(preAnswerFacts) else { return }
        guard (latestSubmittedAnswerSeqByKey[key] ?? 0) < tapSeq,
              (latestPositiveAnswerSeqByKey[key] ?? 0) < tapSeq
        else { return }
        latestSubmittedAnswerSeqByKey[key] = tapSeq
        let fromNotification = fromRow || (notificationID != nil)
        let outcome = await facts.recordAnswer(
            .out, for: key, fromRow: fromNotification, expectedOwnership: ownership, answerSeq: tapSeq
        )
        guard !isStopped else { return }

        let supersededBeforeFence = (latestSubmittedAnswerSeqByKey[key] ?? 0) > tapSeq
            || (stopTokenByKey[key] ?? Int.min) > tapSeq
            || (latestPositiveAnswerSeqByKey[key] ?? 0) > tapSeq
        // A rejected tap on the incoming countdown message notification removes that row by its real ID (L2 r1 #11).
        if let notificationID, !notificationID.isEmpty, outcome != .accepted, !supersededBeforeFence {
            markAndRemoveNotifications(pendingID: nil, deliveredID: notificationID)
        }

        // Model lift rule (`Reducer.swift:1525-1539`): only an unanswerable Can't lifts its own
        // stop (carrying `tapSeq` == active `stopTokenByKey[key]`); a late Can't keeps the stop.
        let markRowNothing = fromRow && !supersededBeforeFence && (outcome == .ignoredNotAnswerable || outcome == .ignoredLate)
        do {
            await acquireKeyStateFence(for: key)
            defer { releaseKeyStateFence(for: key) }
            let postFacts = await facts.snapshot()
            if !isStopped, ownership.matchesSignedIn(postFacts) {
                let activeStopToken = stopTokenByKey[key]
                let supersededNow = (latestSubmittedAnswerSeqByKey[key] ?? 0) > tapSeq
                    || (activeStopToken ?? Int.min) > tapSeq
                    || (latestPositiveAnswerSeqByKey[key] ?? 0) > tapSeq
                let shouldLiftStop = !supersededNow && outcome == .ignoredNotAnswerable && activeStopToken == tapSeq
                let shouldMarkRow = markRowNothing && !supersededNow
                if shouldLiftStop || shouldMarkRow {
                    if shouldLiftStop { stopTokenByKey[key] = nil }
                    var updated = postFacts.localByKey[key] ?? CountdownLocalState()
                    let before = updated
                    if shouldLiftStop { Self.clearStop(in: &updated, clearMark: true) }
                    if shouldMarkRow { updated.rowAnsweredNothing = true }
                    if updated != before {
                        await facts.saveLocalState(
                            updated, for: key, accountTag: postFacts.signedInAccountTag,
                            expectedGeneration: postFacts.effectsGeneration
                        )
                    }
                }
            }
        }

        // 4. Redraw the App Group record only after stop ends and answer settlement.
        guard (latestSubmittedAnswerSeqByKey[key] ?? 0) <= tapSeq,
              (stopTokenByKey[key] ?? Int.min) <= tapSeq,
              (latestPositiveAnswerSeqByKey[key] ?? 0) <= tapSeq
        else { return }
        await rewriteRecordIfPresent(for: key, ownership: ownership)
    }

    private func takeAnswer(
        _ answer: CountdownAnswer?, for key: String, tapSeq: Int, fromRow: Bool, notificationID: String?,
        expectedAccountTag: String? = nil, expectedOwnership: OpOwnership? = nil
    ) async {
        let preSnap = await captureSnapshot()
        let ownership = expectedOwnership ?? OpOwnership(preSnap.ctx)
        guard ownership.matchesSignedIn(preSnap.ctx) else { return }
        if let expectedAccountTag {
            guard CountdownEffects.signedIn(preSnap.ctx),
                  CountdownActivityRecord.matchesAccountTag(preSnap.ctx.signedInAccountTag, cardAccountTag: expectedAccountTag)
            else { return }
        }
        guard (latestSubmittedAnswerSeqByKey[key] ?? 0) < tapSeq,
              (stopTokenByKey[key] ?? Int.min) < tapSeq
        else { return }
        latestSubmittedAnswerSeqByKey[key] = tapSeq
        let fromNotification = fromRow || (notificationID != nil)
        emitEvent(Signposts.messagesCountdownAnswer, fromNotification ? "notification" : "app")
        let outcome = await facts.recordAnswer(
            answer, for: key, fromRow: fromNotification, expectedOwnership: ownership, answerSeq: tapSeq
        )
        guard !isStopped else { return }

        let supersededBeforeFence = (latestSubmittedAnswerSeqByKey[key] ?? 0) > tapSeq
            || (stopTokenByKey[key] ?? Int.min) > tapSeq
        if let notificationID, !notificationID.isEmpty, outcome != .accepted, !supersededBeforeFence {
            markAndRemoveNotifications(pendingID: nil, deliveredID: notificationID)
        }

        // Serialize same-key acceptance and stop lifting under the per-key fence so an earlier
        // In resuming after a newer Can't never clears the newer Can't's stop (L2 r1 #6, L2 r2 G2).
        var overtakenByNewerTap = true
        do {
            await acquireKeyStateFence(for: key)
            defer { releaseKeyStateFence(for: key) }
            let freshFacts = await facts.snapshot()
            if !isStopped, ownership.matchesSignedIn(freshFacts) {
                let activeStopToken = stopTokenByKey[key]
                let newerCantExists = (activeStopToken ?? Int.min) > tapSeq
                let newerTapExists = (latestSubmittedAnswerSeqByKey[key] ?? 0) > tapSeq || newerCantExists
                let canLiftStop = answer?.asksForReminder == true && outcome == .accepted && !newerTapExists
                if canLiftStop {
                    if let active = activeStopToken, active < tapSeq {
                        stopTokenByKey[key] = nil
                    }
                    if tapSeq > (latestPositiveAnswerSeqByKey[key] ?? 0) {
                        latestPositiveAnswerSeqByKey[key] = tapSeq
                    }
                }
                var local = freshFacts.localByKey[key] ?? CountdownLocalState()
                let before = local
                if canLiftStop, local.stopMark || local.stopRemoveOpen || !local.stopEndOpen.isEmpty {
                    Self.clearStop(in: &local, clearMark: true)
                }
                if outcome != .accepted, !newerTapExists, fromRow {
                    local.rowAnsweredNothing = true
                }
                if local != before {
                    await facts.saveLocalState(
                        local, for: key, accountTag: freshFacts.signedInAccountTag,
                        expectedGeneration: freshFacts.effectsGeneration
                    )
                }
                overtakenByNewerTap = newerTapExists
            }
        }
        guard !overtakenByNewerTap else { return }
        await syncRecordAndFastRedraw(for: key, ownership: ownership)
    }

    private func takePlainReaction(for key: String, tapSeq: Int, expectedOwnership: OpOwnership? = nil) async {
        if let expectedOwnership {
            let checkFacts = await facts.snapshot()
            guard expectedOwnership.matchesSignedIn(checkFacts) else { return }
        }
        if (latestSubmittedAnswerSeqByKey[key] ?? 0) < tapSeq {
            latestSubmittedAnswerSeqByKey[key] = tapSeq
        }
        await removeFirst(keys: [key], reach: .pending)
        await syncRecordAndFastRedraw(for: key, ownership: expectedOwnership)
    }

    private func runStopFastPath(key: String, stopToken: Int, ownership: OpOwnership) async {
        guard !isStopped, stopTokenByKey[key] == stopToken else { return }
        let lockKey = CountdownEffectLock.lockKey(accountTag: ownership.accountTag ?? "", key: key)
        do {
            try await lock.withLock(key: lockKey, deadlineMs: config.stopFastPathDeadlineMs) {
                await self.closeStopIntentsUnderLock(key: key, stopToken: stopToken, ownership: ownership)
            }
        } catch CountdownEffectLock.Failure.timedOut, CountdownEffectLock.Failure.lockUnavailable {
            await stopWithoutLock(key: key, stopToken: stopToken, ownership: ownership)
        } catch {}
    }

    private func closeStopIntentsUnderLock(key: String, stopToken: Int, ownership: OpOwnership) async {
        // Clear same-key pass-guard IDs from lock-free `cantFirstRemoval` so a racing add landing
        // with the same identifier before lock acquisition is never masked during the locked §13.7
        // second check; genuinely queued removals remain visible via `portInFlight`.
        removedPendingIDsThisPass = removedPendingIDsThisPass.filter { CountdownEffects.parseReminderID($0)?.key != key }
        removedDeliveredIDsThisPass = removedDeliveredIDsThisPass.filter { CountdownEffects.parseReminderID($0)?.key != key }
        for _ in 0..<CountdownChoices.maxStopFastPathSteps {
            guard !isStopped, stopTokenByKey[key] == stopToken else { return }
            let snap = await captureSnapshot()
            guard !isStopped, stopTokenByKey[key] == stopToken,
                  ownership.matchesSignedIn(snap.ctx),
                  let input = snap.inputsByKey[key]
            else { return }
            if let work = CountdownEffects.effectWork(input, snap.ctx, totalLiveCards: snap.totalLiveCards, config, scope: .stop, reach: .pending) {
                switch work {
                case .begin(let op, let rule):
                    await executeOpBodyUnderLock(
                        op, rule: rule, key: key, snapshot: snap, ownership: ownership, stopToken: stopToken
                    )
                case .now(let atOnce):
                    await removeAtOnce(atOnce, input: input, ctx: snap.ctx, record: true, emitSignpost: true)
                case .writeRecord, .deleteRecord:
                    break
                }
                continue
            }
            if input.local.stopRemoveOpen || !input.local.stopEndOpen.isEmpty {
                let liveIDs = Set(input.liveCards.map(\.id))
                await mutateLocalState(for: key, ownership: ownership, requiredStopToken: stopToken, onlyIfChanged: true) { current in
                    current.stopRemoveOpen = false
                    current.stopEndOpen.removeAll { !liveIDs.contains($0) }
                }
            }
            return
        }
    }

    /// Stop fast path at its lock deadline (§13.7): removes and ends without the lock (`13.7.stopDeadline`).
    private func stopWithoutLock(key: String, stopToken: Int, ownership: OpOwnership) async {
        // Clear same-key pass-guard IDs from earlier lock-free removals so a racing add with the
        // same identifier is never masked on the §13.7 deadline path (`portInFlight` still guards
        // queued removals).
        removedPendingIDsThisPass = removedPendingIDsThisPass.filter { CountdownEffects.parseReminderID($0)?.key != key }
        removedDeliveredIDsThisPass = removedDeliveredIDsThisPass.filter { CountdownEffects.parseReminderID($0)?.key != key }
        stopLoop: for _ in 0..<CountdownChoices.maxStopFastPathSteps {
            guard !isStopped, stopTokenByKey[key] == stopToken else { return }
            let snap = await captureSnapshot()
            guard !isStopped, stopTokenByKey[key] == stopToken,
                  ownership.matchesSignedIn(snap.ctx),
                  let input = snap.inputsByKey[key],
                  let work = CountdownEffects.effectWork(input, snap.ctx, totalLiveCards: snap.totalLiveCards, config, scope: .stop, reach: .owned)
            else { break }
            switch work {
            case .now(let atOnce):
                await removeAtOnce(atOnce, input: input, ctx: snap.ctx, record: true, emitSignpost: true)
                await mutateLocalState(for: key, ownership: ownership, requiredStopToken: stopToken, onlyIfChanged: true) { current in
                    current.stopRemoveOpen = false
                }
            case .begin(.cardEnd(_, let cardID, _), _):
                guard stopTokenByKey[key] == stopToken else { return }
                let endSucceeded: Bool
                do {
                    try await activityKit.end(cardID: cardID, timestampSeconds: endStamp(for: cardID, in: snap.liveCards))
                    endSucceeded = true
                } catch {
                    endSucceeded = false
                }
                if endSucceeded {
                    await mutateLocalState(for: key, ownership: ownership, requiredStopToken: stopToken, onlyIfChanged: true) { current in
                        Self.clearCardTracking(cardID, in: &current, clearStopEnd: true)
                    }
                } else {
                    break stopLoop
                }
            default: break stopLoop
            }
        }
        guard !isStopped, stopTokenByKey[key] == stopToken else { return }
        let finalSnap = await captureSnapshot()
        guard !isStopped, stopTokenByKey[key] == stopToken, ownership.matchesSignedIn(finalSnap.ctx) else { return }
        if let input = finalSnap.inputsByKey[key], input.local.stopRemoveOpen || !input.local.stopEndOpen.isEmpty {
            let liveIDs = Set(input.liveCards.map(\.id))
            let hasRemToRemove = CountdownEffects.removalWouldTake(input) || input.deliveredRow != nil
            await mutateLocalState(for: key, ownership: ownership, requiredStopToken: stopToken, onlyIfChanged: true) { current in
                if !hasRemToRemove { current.stopRemoveOpen = false }
                current.stopEndOpen.removeAll { !liveIDs.contains($0) }
            }
        }
        emit(Signposts.messagesCountdownStop, rule: CountdownEffectsRule.stopDeadline)
    }

    private func removeFirst(keys: [String]?, reach: CountdownReach) async {
        let snap = await captureSnapshot()
        for key in (keys ?? snap.keys) {
            var currentSnap = snap
            for _ in 0..<CountdownChoices.maxAtOnceStepsPerKey {
                guard let input = currentSnap.inputsByKey[key],
                      case .now(let atOnce)? = CountdownEffects.effectWork(
                        input, currentSnap.ctx, totalLiveCards: 0, config, scope: .atOnce, reach: reach
                      )
                else { break }
                await removeAtOnce(atOnce, input: input, ctx: currentSnap.ctx, record: true, emitSignpost: true)
                currentSnap = await captureSnapshot()
            }
        }
    }

    private func removeAtOnce(
        _ atOnce: CountdownAtOnce, input: CountdownKeyInput, ctx: CountdownPhoneContext, record: Bool, emitSignpost: Bool
    ) async {
        let fired = CountdownEffects.firedEvidence(input, ctx)
        let rang = input.deliveredRow.map { $0.accountTag == nil || $0.accountTag == ctx.signedInAccountTag } ?? false
        let targetID = input.pendingRequest?.id
            ?? input.deliveredRow?.id
            ?? ctx.signedInAccountTag.map { CountdownEffects.reminderID(accountTag: $0, key: atOnce.key) }

        markAndRemoveNotifications(
            pendingID: atOnce.request ? targetID : nil,
            deliveredID: atOnce.row ? (input.deliveredRow?.id ?? targetID) : nil
        )
        let pendingForeign = input.pendingRequest.map { CountdownEffects.isForeignAccount($0.accountTag, ctx) } ?? false
        let deliveredForeign = input.deliveredRow.map { CountdownEffects.isForeignAccount($0.accountTag, ctx) } ?? false
        let touchesOnlyForeign = (atOnce.request || atOnce.row)
            && (!atOnce.request || pendingForeign)
            && (!atOnce.row || deliveredForeign)
        if record, !touchesOnlyForeign, !(atOnce.why == .notSignedIn && ctx.signedInAccountTag != nil) {
            let ownership: OpOwnership? = ctx.signedInAccountTag != nil ? OpOwnership(ctx) : nil
            await mutateLocalState(for: atOnce.key, ownership: ownership, accountTagOverride: ctx.signedInAccountTag, onlyIfChanged: true) { current in
                CountdownEffects.recordResult(&current, result: .removed(atOnce.why.readback, fired: fired, rang: rang), byOp: false)
            }
        }
        if emitSignpost {
            let lockKey = CountdownEffectLock.lockKey(accountTag: ctx.signedInAccountTag ?? "", key: atOnce.key)
            let rule = atOnce.why == .early
                ? (lock.isLocked(key: lockKey) ? CountdownEffectsRule.obsoleteRemovedNoLock : CountdownEffectsRule.obsoleteRemoved)
                : atOnce.why.rule
            emit(Signposts.messagesCountdownAtOnce, rule: rule)
        }
    }

    private func writeRecordAtomically(
        for key: String,
        desired: CountdownRecordContent,
        expectedRev: Int,
        builtHidden: Bool,
        builtRecordRev: Int?,
        builtRecordWasRedacted: Bool,
        ownership: OpOwnership
    ) async -> RecordWriteOutcome {
        let latestFacts = await facts.snapshot()
        guard ownership.matchesSignedIn(latestFacts),
              let latestFold = latestFacts.foldsByKey[key],
              latestFold.held
        else { return .droppedHidden }
        if latestFold.isHidden {
            hiddenKeysBox.markHidden(key)
        }
        // Drop immediately if the fold became hidden after an unredacted record was built (L2 r2 F6).
        if desired.words == .full && (builtHidden || latestFold.isHidden) {
            return .droppedHidden
        }
        let factsRef = self.facts
        let hiddenBox = self.hiddenKeysBox
        // Atomic read-modify-write checking hidden state, prior redaction, and `revCounter` inside
        // the transform so a stale fold write never overwrites Hide or leaks words (L2 r2 F6 / #13),
        // surfacing disk errors so the pass counts failures and defers (L2 r2 G4).
        do {
            return try await recordStore.update { revCounter, records -> RecordWriteOutcome in
                if desired.words == .full {
                    if builtHidden || factsRef.isFoldHiddenSync(for: key) || hiddenBox.isHidden(key) {
                        return .droppedHidden
                    }
                    if let existing = records[key], existing.words == .redacted {
                        guard builtRecordWasRedacted, builtRecordRev == existing.rev else {
                            return .droppedHidden
                        }
                    }
                }
                guard revCounter == expectedRev else { return .retryRevisionChanged }
                let nextRev = revCounter + 1
                var stamped = desired
                stamped.rev = nextRev
                revCounter = nextRev
                records[key] = stamped
                return .wrote
            }
        } catch {
            return .writeFailed
        }
    }

    private func rewriteRecordIfPresent(for key: String, ownership: OpOwnership? = nil) async {
        for _ in 0..<2 {
            let snap = await captureSnapshot()
            let expected = ownership ?? OpOwnership(snap.ctx)
            guard expected.matchesSignedIn(snap.ctx),
                  let input = snap.inputsByKey[key], let fold = input.fold, fold.held,
                  input.record != nil || !CountdownEffects.cardsForSignedInAccount(input, snap.ctx).isEmpty
            else { return }
            let expectedRev = snap.revCounter
            let desired = CountdownEffects.computeRecord(fold, snap.ctx, rev: expectedRev + 1)
            let outcome = await writeRecordAtomically(
                for: key,
                desired: desired,
                expectedRev: expectedRev,
                builtHidden: fold.isHidden,
                builtRecordRev: input.record?.rev,
                builtRecordWasRedacted: input.record?.words == .redacted,
                ownership: expected
            )
            switch outcome {
            case .wrote, .droppedHidden, .writeFailed: return
            case .retryRevisionChanged: continue
            }
        }
    }

    private func syncRecordAndFastRedraw(for key: String, ownership: OpOwnership? = nil) async {
        await rewriteRecordIfPresent(for: key, ownership: ownership)
        let snap = await captureSnapshot()
        let expected = ownership ?? OpOwnership(snap.ctx)
        guard expected.matchesSignedIn(snap.ctx),
              let input = snap.inputsByKey[key], !CountdownEffects.cardsForSignedInAccount(input, snap.ctx).isEmpty
        else { return }
        let lockKey = CountdownEffectLock.lockKey(accountTag: snap.ctx.signedInAccountTag ?? "", key: key)
        try? await lock.withLock(key: lockKey, deadlineMs: config.stopFastPathDeadlineMs) {
            for _ in 0..<CountdownChoices.maxFastRedrawSteps {
                let fresh = await self.captureSnapshot()
                guard expected.matchesSignedIn(fresh.ctx),
                      let freshInput = fresh.inputsByKey[key],
                      let work = CountdownEffects.effectWork(
                        freshInput, fresh.ctx, totalLiveCards: fresh.totalLiveCards, self.config, scope: .redraw
                      ),
                      case .begin(let op, let rule) = work
                else { return }
                let failed = await self.isWorkFailedThisPass(work)
                guard !failed else { return }
                await self.executeOpBodyUnderLock(op, rule: rule, key: key, snapshot: fresh, ownership: expected)
            }
        }
    }

    // MARK: Work Execution & Unified Locked-Op Scaffold (G13)

    private func executeWork(_ work: CountdownWork, key: String, snapshot: PassSnapshot) async {
        let ownership = OpOwnership(snapshot.ctx)
        switch work {
        case .now(let atOnce):
            if let input = snapshot.inputsByKey[key] {
                await removeAtOnce(atOnce, input: input, ctx: snapshot.ctx, record: true, emitSignpost: true)
            }
        case .writeRecord(let recordKey, let content):
            guard ownership.hasAccount, content.accountTag == ownership.accountTag else { return }
            var currentSnap = snapshot
            var desiredContent = content
            var failedWrite = false
            for attempt in 0..<2 {
                if attempt > 0 {
                    currentSnap = await captureSnapshot()
                    guard ownership.matchesSignedIn(currentSnap.ctx),
                          let input = currentSnap.inputsByKey[recordKey],
                          let fold = input.fold, fold.held
                    else { return }
                    desiredContent = CountdownEffects.computeRecord(fold, currentSnap.ctx, rev: currentSnap.revCounter + 1)
                }
                guard let currentInput = currentSnap.inputsByKey[recordKey],
                      let currentFold = currentInput.fold, currentFold.held
                else { return }
                let outcome = await writeRecordAtomically(
                    for: recordKey,
                    desired: desiredContent,
                    expectedRev: currentSnap.revCounter,
                    builtHidden: currentFold.isHidden,
                    builtRecordRev: currentInput.record?.rev,
                    builtRecordWasRedacted: currentInput.record?.words == .redacted,
                    ownership: ownership
                )
                switch outcome {
                case .wrote, .droppedHidden:
                    failedOpCountsThisPass.removeValue(forKey: .writeRecord(recordKey))
                    return
                case .retryRevisionChanged:
                    continue
                case .writeFailed:
                    failedWrite = true
                    break
                }
                if failedWrite { break }
            }
            // Count failed record writes toward `CountdownChoices.maxOpFailuresPerPass` so a
            // persistently failing record store defers to the next trigger instead of spinning (L2 r2 G4).
            failedOpCountsThisPass[.writeRecord(recordKey), default: 0] += 1
        case .deleteRecord(let recordKey):
            let expectedRev = snapshot.revCounter
            let latestFacts = await facts.snapshot()
            guard ownership.matches(latestFacts) else { return }
            let removed: Bool
            do {
                removed = try await recordStore.update { revCounter, records -> Bool in
                    guard revCounter == expectedRev else { return false }
                    guard records.removeValue(forKey: recordKey) != nil else { return false }
                    revCounter += 1
                    return true
                }
            } catch {
                failedOpCountsThisPass[.deleteRecord(recordKey), default: 0] += 1
                return
            }
            let (_, afterRecords) = await recordStore.readAll()
            if removed && afterRecords[recordKey] == nil {
                failedOpCountsThisPass.removeValue(forKey: .deleteRecord(recordKey))
            } else if afterRecords[recordKey] != nil {
                failedOpCountsThisPass[.deleteRecord(recordKey), default: 0] += 1
            }
        case .begin(let op, let rule):
            let lockAccount = snapshot.ctx.signedInAccountTag ?? snapshot.ctx.signOutOpenForAccountTag ?? ""
            let lockKey = CountdownEffectLock.lockKey(accountTag: lockAccount, key: key)
            let snapStopToken = snapshot.stopTokenByKey[key]
            do {
                try await lock.withLock(key: lockKey) {
                    await self.executeOpBodyUnderLock(
                        op, rule: rule, key: key, snapshot: snapshot, ownership: ownership, stopToken: snapStopToken
                    )
                }
            } catch CountdownEffectLock.Failure.lockUnavailable, CountdownEffectLock.Failure.timedOut {
                // Ordinary ops defer when the lock file cannot be opened or acquired (retry next pass; L2 r1 #14).
                lockDeferredKeysThisPass.insert(key)
            } catch {}
        }
    }

    private func executeOpBodyUnderLock(
        _ op: CountdownOpKind, rule: String, key: String, snapshot: PassSnapshot,
        ownership: OpOwnership, stopToken: Int? = nil
    ) async {
        switch op {
        case .remAdd(let payload):
            await executeRemAddUnderLock(payload, rule: rule, key: key, ownership: ownership, isReplace: false)
        case .remRemove(_, let id, let rb, let stop, let delivered, let andThen):
            await executeRemRemoveUnderLock(
                key: key, id: id, readback: rb, stop: stop, delivered: delivered, andThen: andThen,
                rule: rule, ownership: ownership, stopToken: stopToken
            )
        case .rowRemove(_, let id):
            let freshFacts = await facts.snapshot()
            guard ownership.matches(freshFacts) else { return }
            markAndRemoveNotifications(pendingID: nil, deliveredID: id)
            emit(Signposts.messagesCountdownRowRemove, rule: rule)
        case .cardEnd(_, let cardID, let stop):
            await executeCardEndUnderLock(
                key: key, cardID: cardID, stop: stop, rule: rule, fallbackCards: snapshot.liveCards,
                ownership: ownership, stopToken: stopToken
            )
        case .cardStart:
            await executeCardStartUnderLock(key: key, rule: rule, ownership: ownership)
        case .cardRedraw(_, let cardID, _, _, let fallbackStaleWallMs):
            await executeCardRedrawUnderLock(
                key: key, cardID: cardID, rule: rule, fallbackStaleWallMs: fallbackStaleWallMs, ownership: ownership
            )
        }
    }

    /// Locked Live Activity redraw (§13.4 "The redraw rule", L2 r1 #12): every update sends
    /// content and timestamp of the SAME stamp, retries when the read-back `w` advances, and
    /// records the last successfully drawn `(recordRev, stamp)` to ignore self-echoes.
    private func executeCardRedrawUnderLock(
        key: String, cardID: String, rule: String, fallbackStaleWallMs: UInt64, ownership: OpOwnership
    ) async {
        defer { inFlightRedrawByCardID.removeValue(forKey: cardID) }
        var attempts = 0
        while attempts < CountdownChoices.maxRedrawRetries {
            attempts += 1
            let freshSnap = await captureSnapshot()
            guard !isStopped, ownership.matchesSignedIn(freshSnap.ctx),
                  let card = freshSnap.liveCards.first(where: { $0.id == cardID && $0.accountTag == ownership.accountTag })
            else { return }
            var freshContent = card.content
            if !card.isPushed, let fold = freshSnap.inputsByKey[key]?.fold {
                freshContent.endServerMs = fold.endServerMs
                if let now = freshSnap.ctx.serverNowMs { freshContent.zero = now >= fold.endServerMs }
            }
            // Content and timestamp always carry the exact same stamp (§13.4 Stamps).
            let sentStamp = freshContent.stamp
            let freshStale = CountdownEffects.staleWallMs(freshSnap.ctx, endServerMs: freshContent.endServerMs)
                ?? card.staleWallMs ?? fallbackStaleWallMs
            let matchedRecordRev: Int? = freshSnap.records[key].flatMap {
                CountdownActivityRecord.matchesAccountTag($0.accountTag, cardAccountTag: card.accountTag) ? $0.rev : nil
            }
            redrawPendingCardIDs.remove(cardID)
            inFlightRedrawByCardID[cardID] = LastDrawnKey(recordRev: matchedRecordRev, stamp: sentStamp)
            if attempts == 1 { emit(Signposts.messagesCountdownActivityUpdate, rule: rule) }
            let readback: CountdownCardSnapshot?
            do {
                readback = try await activityKit.update(
                    cardID: cardID, content: freshContent, staleWallMs: freshStale, timestampSeconds: sentStamp
                )
            } catch {
                inFlightRedrawByCardID.removeValue(forKey: cardID)
                redrawPendingCardIDs.insert(cardID)
                failedOpCountsThisPass[.cardRedraw(cardID), default: 0] += 1
                return
            }
            guard let readback else {
                inFlightRedrawByCardID.removeValue(forKey: cardID)
                lastDrawnByCardID.removeValue(forKey: cardID)
                failedOpCountsThisPass.removeValue(forKey: .cardRedraw(cardID))
                return
            }
            // If read-back `w` advanced while our update was in flight, retry at the new `w`.
            if readback.content.stamp != sentStamp {
                inFlightRedrawByCardID.removeValue(forKey: cardID)
                continue
            }
            let drawnRev = readback.drawn?.rev ?? matchedRecordRev
            lastDrawnByCardID[cardID] = LastDrawnKey(recordRev: drawnRev, stamp: sentStamp)
            inFlightRedrawByCardID.removeValue(forKey: cardID)
            let freshInput = freshSnap.input(for: key)
            let drawnConverged = CountdownEffects.cardDrawsCurrentRecord(readback, freshInput, freshSnap.ctx)
            let contentConverged = readback.isPushed
                || (readback.content.endServerMs == freshContent.endServerMs && readback.content.zero == freshContent.zero)
            let staleConverged: Bool
            if !readback.content.zero,
               let expectedStale = CountdownEffects.staleWallMs(freshSnap.ctx, endServerMs: readback.content.endServerMs)
            {
                let diff = readback.staleWallMs.map { expectedStale >= $0 ? expectedStale - $0 : $0 - expectedStale } ?? UInt64.max
                staleConverged = diff <= config.dueWindowMs
            } else {
                staleConverged = true
            }
            if drawnConverged && contentConverged && staleConverged {
                failedOpCountsThisPass.removeValue(forKey: .cardRedraw(cardID))
            } else {
                // Non-converging update (e.g. ActivityKit dropped/clamped the update or could not
                // read the App Group record): count toward `maxOpFailuresPerPass` so the pass
                // settles cleanly instead of spinning forever, and retries on the next trigger.
                failedOpCountsThisPass[.cardRedraw(cardID), default: 0] += 1
            }
            return
        }
        redrawPendingCardIDs.insert(cardID)
        failedOpCountsThisPass[.cardRedraw(cardID), default: 0] += 1
    }

    /// Locked reminder add (G13, B2): fresh snapshot & ownership check -> re-derive payload ->
    /// intent write -> outside call -> post-await ownership re-check & undo if switched ->
    /// read-back & persist -> post-add second check (§13.3).
    private func executeRemAddUnderLock(
        _ initialPayload: CountdownReminderPayload, rule: String, key: String, ownership: OpOwnership, isReplace: Bool
    ) async {
        let freshSnap = await captureSnapshot()
        guard ownership.matchesSignedIn(freshSnap.ctx),
              let freshInput = freshSnap.inputsByKey[key],
              let freshFold = freshInput.fold,
              freshFold.held
        else { return }
        guard !freshInput.local.stopMark, !freshInput.local.nseMark, freshInput.local.rem != .consumed,
              freshSnap.ctx.notifAuth,
              CountdownEffects.wants(freshFold, freshInput.local, freshSnap.ctx)
        else { return }
        guard let payload = recomputeAddPayload(initialPayload, input: freshInput, ctx: freshSnap.ctx, isReplace: isReplace) else {
            return
        }
        var intentSaved = false
        do {
            await acquireKeyStateFence(for: key)
            defer { releaseKeyStateFence(for: key) }
            let latestFacts = await facts.snapshot()
            if ownership.matchesSignedIn(latestFacts) {
                var current = latestFacts.localByKey[key] ?? CountdownLocalState()
                if !current.stopMark, !current.nseMark, current.rem != .consumed {
                    CountdownEffects.recordIntent(&current, op: .remAdd(payload), fold: freshFold)
                    await facts.saveLocalState(
                        current, for: key, accountTag: latestFacts.signedInAccountTag,
                        expectedGeneration: latestFacts.effectsGeneration
                    )
                    intentSaved = true
                }
            }
        }
        guard intentSaved else { return }
        // Re-check ownership right after the intent write and immediately before `notifications.add`,
        // in the same actor turn as the call (zero `await` between check and call; L2 r2 F2 / B2).
        let preAddFacts = await facts.snapshot()
        guard !isStopped, ownership.matchesSignedIn(preAddFacts) else { return }
        removedPendingIDsThisPass.remove(payload.id)
        adjustInFlightAdd(key: key, unredacted: !payload.redacted, delta: 1)
        let failed: Bool
        do { try await notifications.add(payload); failed = false } catch { failed = true }
        adjustInFlightAdd(key: key, unredacted: !payload.redacted, delta: -1)
        removedPendingIDsThisPass.remove(payload.id)
        guard !isStopped else { return }

        let postSnap = await captureSnapshot()
        guard !isStopped else { return }
        guard ownership.matchesSignedIn(postSnap.ctx) else {
            // Ownership changed while `notifications.add` was in flight: undo any landed request at
            // once without mutating the new account's local state (B2).
            let landedForOldOwner = !failed || (postSnap.inputsByKey[key]?.pendingRequest?.id == payload.id)
            if landedForOldOwner {
                markAndRemoveNotifications(pendingID: payload.id, deliveredID: nil)
                emit(Signposts.messagesCountdownAtOnce, rule: CountdownEffectsRule.signOutLateAddRemoved)
            }
            return
        }
        var postInput = postSnap.inputsByKey[key] ?? CountdownKeyInput(key: key)
        let landed = CountdownEffects.isPending(postInput)
        let fired = CountdownEffects.firedEvidence(postInput, postSnap.ctx)
        let savedLocal: CountdownLocalState? = await mutateLocalState(for: key, ownership: ownership) { current in
            CountdownEffects.recordResult(&current, result: .added(pending: landed, failed: failed, fired: fired), byOp: true)
            return current
        }
        guard let savedLocal else { return }
        postInput.local = savedLocal

        if CountdownEffects.isPending(postInput) {
            failedOpCountsThisPass.removeValue(forKey: .remAdd(key))
            let tag = everArmedKeys.insert(key).inserted ? CountdownEffectsRule.armed : CountdownEffectsRule.rearmed
            emit(Signposts.messagesCountdownReminder, rule: tag)
        } else if failed {
            failedOpCountsThisPass[.remAdd(key), default: 0] += 1
        } else {
            emit(Signposts.messagesCountdownReminder, rule: rule)
        }
        // Post-add second check (§13.3).
        if case .now(let atOnce)? = CountdownEffects.effectWork(postInput, postSnap.ctx, totalLiveCards: 0, config, scope: .atOnce, reach: .pending) {
            emit(Signposts.messagesCountdownAtOnce, rule: atOnce.why.afterAddRule)
            await removeAtOnce(atOnce, input: postInput, ctx: postSnap.ctx, record: true, emitSignpost: false)
        }
    }

    private func executeRemRemoveUnderLock(
        key: String, id: String, readback: CountdownReadback, stop: Bool, delivered: Bool,
        andThen: CountdownReminderPayload?, rule: String, ownership: OpOwnership, stopToken: Int? = nil
    ) async {
        if stop {
            guard let stopToken, stopTokenByKey[key] == stopToken else { return }
        }
        let op: CountdownOpKind = .remRemove(key: key, id: id, readback: readback, stop: stop, delivered: delivered, andThen: andThen)
        let freshSnap = await captureSnapshot()
        guard ownership.matches(freshSnap.ctx) else { return }
        if stop {
            guard let stopToken, stopTokenByKey[key] == stopToken else { return }
        }
        let freshInput = freshSnap.input(for: key)
        let sawFire = CountdownEffects.firedEvidence(freshInput, freshSnap.ctx)
        let remTag = CountdownEffects.parseReminderID(id)?.accountTag
        let isForeignArtifact = CountdownEffects.isForeignAccount(remTag, freshSnap.ctx)
        if !isForeignArtifact {
            let recorded: Bool? = await mutateLocalState(
                for: key, ownership: ownership, requiredStopToken: stop ? stopToken : nil
            ) { current in
                CountdownEffects.recordIntent(&current, op: op, fold: freshInput.fold)
                return true
            }
            if stop, recorded == nil { return }
        }
        if stop {
            guard let stopToken, stopTokenByKey[key] == stopToken else { return }
        }
        markAndRemoveNotifications(pendingID: id, deliveredID: delivered ? id : nil)
        emit(Signposts.messagesCountdownReminder, rule: rule)
        guard !isForeignArtifact else { return }

        let deliveredList = await notifications.deliveredNotifications()
        let postDelivered = deliveredList.contains {
            $0.key == key && !removedDeliveredIDsThisPass.contains($0.id)
                && ($0.accountTag == nil || $0.accountTag == ownership.accountTag)
        }
        // Merge ONLY the removal result fields into CURRENT durable local state under the fence
        // and close `stopRemoveOpen` ONLY when this op's stop token is still the key's active
        // token (`stopLc == e.lc`; L2 r1 #6, L2 r2 G2).
        let postState: (rem: CountdownRemState, stopMark: Bool)? = await mutateLocalStateCheckingStopToken(
            for: key, ownership: ownership
        ) { current, activeStopToken in
            CountdownEffects.recordResult(&current, result: .removed(readback, fired: sawFire, rang: postDelivered), byOp: true)
            if stop, let stopToken, activeStopToken == stopToken {
                current.stopRemoveOpen = false
            }
            return (current.rem, current.stopMark)
        }
        if let nextPayload = andThen, let postState, postState.rem == .none, !postState.stopMark {
            await executeRemAddUnderLock(nextPayload, rule: CountdownEffectsRule.add, key: key, ownership: ownership, isReplace: true)
        }
    }

    private func executeCardEndUnderLock(
        key: String, cardID: String, stop: Bool, rule: String, fallbackCards: [CountdownCardSnapshot],
        ownership: OpOwnership, stopToken: Int? = nil
    ) async {
        if stop {
            guard let stopToken, stopTokenByKey[key] == stopToken else { return }
        }
        let freshSnap = await captureSnapshot()
        guard ownership.matches(freshSnap.ctx) else { return }
        if stop {
            guard let stopToken, stopTokenByKey[key] == stopToken else { return }
        }
        let stamp = endStamp(for: cardID, in: freshSnap.liveCards, fallback: fallbackCards)
        let targetCard = freshSnap.liveCards.first(where: { $0.id == cardID })
            ?? fallbackCards.first(where: { $0.id == cardID })
        let isForeignCard = targetCard.map { CountdownEffects.isForeignAccount($0.accountTag, freshSnap.ctx) } ?? false
        if !isForeignCard {
            let recorded: Bool? = await mutateLocalState(
                for: key, ownership: ownership, requiredStopToken: stop ? stopToken : nil, onlyIfChanged: true
            ) { current in
                if !current.endingCardIDs.contains(cardID) { current.endingCardIDs.append(cardID) }
                return true
            }
            if stop, recorded == nil { return }
        }
        if stop {
            guard let stopToken, stopTokenByKey[key] == stopToken else { return }
        }
        emit(Signposts.messagesCountdownActivityEnd, rule: rule)
        do {
            try await activityKit.end(cardID: cardID, timestampSeconds: stamp)
            failedOpCountsThisPass.removeValue(forKey: .cardEnd(cardID))
            lastDrawnByCardID.removeValue(forKey: cardID)
        } catch {
            failedOpCountsThisPass[.cardEnd(cardID), default: 0] += 1
            return
        }
        guard !isForeignCard else { return }
        await mutateLocalStateCheckingStopToken(for: key, ownership: ownership, onlyIfChanged: true) { current, activeStopToken in
            let shouldClearStopEnd = stop && stopToken != nil && activeStopToken == stopToken
            Self.clearCardTracking(cardID, in: &current, clearStopEnd: shouldClearStopEnd)
        }
    }

    private func executeCardStartUnderLock(key: String, rule: String, ownership: OpOwnership) async {
        defer {
            if localStartInFlightKeys.remove(key) != nil, !(waitingTaps[key]?.isEmpty ?? true) {
                dirty = true
            }
        }
        let freshSnap = await captureSnapshot()
        guard ownership.matchesSignedIn(freshSnap.ctx),
              let freshInput = freshSnap.inputsByKey[key],
              let freshFold = freshInput.fold,
              freshFold.held,
              let accountTag = freshSnap.ctx.signedInAccountTag,
              !accountTag.isEmpty,
              !freshInput.local.stopMark,
              CountdownEffects.cardStartable(freshInput, totalLiveCards: freshSnap.totalLiveCards, freshSnap.ctx, config)
        else { return }

        let endServerMs = freshFold.endServerMs
        let staleWallMs = CountdownEffects.staleWallMs(freshSnap.ctx, endServerMs: endServerMs) ?? endServerMs
        let wallPlus = freshSnap.ctx.wallNowMs.addingReportingOverflow(999)
        let wallSecCeil = Int64(clamping: (wallPlus.overflow ? UInt64.max : wallPlus.partialValue) / 1_000)
        let stampAdd = wallSecCeil.addingReportingOverflow(config.stampMarginSeconds)
        let verificationStamp = stampAdd.overflow ? Int64.max : stampAdd.partialValue

        let startIntentID = UUID().uuidString
        localStartInFlightKeys.insert(key)
        let req = CountdownActivityStartRequest(
            accountTag: accountTag, key: key, endServerMs: endServerMs, staleWallMs: staleWallMs,
            initialStamp: verificationStamp - 1, startIntentID: startIntentID
        )
        var intentSaved = false
        do {
            await acquireKeyStateFence(for: key)
            defer { releaseKeyStateFence(for: key) }
            let latestFacts = await facts.snapshot()
            if ownership.matchesSignedIn(latestFacts) {
                var current = latestFacts.localByKey[key] ?? CountdownLocalState()
                if !current.stopMark {
                    current.startIntentCardID = startIntentID
                    await facts.saveLocalState(
                        current, for: key, accountTag: accountTag,
                        expectedGeneration: latestFacts.effectsGeneration
                    )
                    intentSaved = true
                }
            }
        }
        guard intentSaved else { return }
        // Re-check ownership right after the intent write and immediately before `activityKit.start`,
        // in the same actor turn as the call (zero `await` between check and call; L2 r2 F2 / B2).
        let preStartFacts = await facts.snapshot()
        guard !isStopped, ownership.matchesSignedIn(preStartFacts) else { return }

        guard let started = try? await activityKit.start(req) else {
            guard !isStopped else { return }
            let failFacts = await facts.snapshot()
            if !isStopped, ownership.matchesSignedIn(failFacts) {
                startRefused = true
                failedOpCountsThisPass[.cardStart(key)] = CountdownChoices.maxOpFailuresPerPass
                await mutateLocalState(for: key, ownership: ownership, onlyIfChanged: true) { current in
                    if current.startIntentCardID == startIntentID { current.startIntentCardID = nil }
                }
            }
            return
        }
        guard !isStopped else { return }
        let afterStartSnap = await captureSnapshot()
        guard !isStopped else { return }
        guard ownership.matchesSignedIn(afterStartSnap.ctx) else {
            // Ownership changed while `activityKit.start` was in flight: end the landed card at
            // once without mutating the new account's local state (Model/Effects.swift:195-196, row 8a).
            emit(Signposts.messagesCountdownActivityEnd, rule: CountdownEffectsRule.cardWrongAccountOrStop)
            try? await activityKit.end(cardID: started.id, timestampSeconds: CountdownEffects.endStampSeconds(for: started, config))
            return
        }
        emit(Signposts.messagesCountdownActivityStart, rule: rule)
        let preVerifyRecordRev: Int? = afterStartSnap.records[key].flatMap {
            CountdownActivityRecord.matchesAccountTag($0.accountTag, cardAccountTag: started.accountTag) ? $0.rev : nil
        }
        inFlightRedrawByCardID[started.id] = LastDrawnKey(recordRev: preVerifyRecordRev, stamp: verificationStamp)
        defer { inFlightRedrawByCardID.removeValue(forKey: started.id) }
        let verify = CountdownCardContent(endServerMs: endServerMs, zero: false, stamp: verificationStamp)
        let readback = try? await activityKit.update(cardID: started.id, content: verify, staleWallMs: staleWallMs, timestampSeconds: verificationStamp)

        let postSnap = await captureSnapshot()
        guard ownership.matchesSignedIn(postSnap.ctx) else {
            // Ownership changed while verification update was in flight: end the landed card at
            // once without mutating the new account's local state (Model/Effects.swift:195-196, row 8a).
            emit(Signposts.messagesCountdownActivityEnd, rule: CountdownEffectsRule.cardWrongAccountOrStop)
            try? await activityKit.end(cardID: started.id, timestampSeconds: CountdownEffects.endStampSeconds(for: readback ?? started, config))
            return
        }
        let id = started.id, verified = readback?.content.stamp == verificationStamp
        if verified {
            let drawnRev = readback?.drawn?.rev ?? postSnap.records[key].flatMap {
                CountdownActivityRecord.matchesAccountTag($0.accountTag, cardAccountTag: started.accountTag) ? $0.rev : nil
            }
            lastDrawnByCardID[id] = LastDrawnKey(recordRev: drawnRev, stamp: verificationStamp)
        }
        inFlightRedrawByCardID.removeValue(forKey: started.id)
        emit(Signposts.messagesCountdownActivityStart, rule: verified ? CountdownEffectsRule.cardVerified : CountdownEffectsRule.cardUnverified)
        let bootSession = postSnap.ctx.bootSession
        let seenLc = postSnap.ctx.nextLc
        let mergedLocal: CountdownLocalState? = await mutateLocalState(for: key, ownership: ownership) { current in
            if verified, !current.verifiedCardIDs.contains(id) { current.verifiedCardIDs.append(id) }
            if current.seenBoot != bootSession { current.seenCardIDs = []; current.seenBoot = bootSession }
            if !current.seenCardIDs.contains(id) { current.seenCardIDs.append(id) }
            current.seenLcByCardID[id] = seenLc
            if current.startIntentCardID == startIntentID { current.startIntentCardID = nil }
            return current
        }
        guard let mergedLocal else { return }
        var postInput = postSnap.inputsByKey[key] ?? CountdownKeyInput(key: key)
        postInput.local = mergedLocal

        // Post-start check under the SAME lock (R5 / §13.3).
        let d = CountdownEffects.desired(postInput, postSnap.ctx, totalLiveCards: postSnap.totalLiveCards, config)
        guard d.ends.contains(where: { $0.id == started.id && $0.rule == CountdownEffectsRule.cardWrongAccountOrStop }) else { return }
        await mutateLocalState(for: key, ownership: ownership, onlyIfChanged: true) { current in
            if !current.endingCardIDs.contains(started.id) { current.endingCardIDs.append(started.id) }
        }
        emit(Signposts.messagesCountdownActivityEnd, rule: CountdownEffectsRule.cardWrongAccountOrStop)
        try? await activityKit.end(cardID: started.id, timestampSeconds: CountdownEffects.endStampSeconds(for: readback ?? started, config))
        lastDrawnByCardID.removeValue(forKey: started.id)
        await mutateLocalState(for: key, ownership: ownership, onlyIfChanged: true) { current in
            Self.clearCardTracking(started.id, in: &current, clearStopEnd: false)
        }
    }

    private func recomputeAddPayload(
        _ initial: CountdownReminderPayload, input: CountdownKeyInput, ctx: CountdownPhoneContext, isReplace: Bool
    ) -> CountdownReminderPayload? {
        guard let n = ctx.serverNowMs,
              let fold = input.fold,
              fold.held,
              let accountTag = ctx.signedInAccountTag,
              !accountTag.isEmpty,
              ctx.notifAuth,
              !input.local.stopMark,
              !input.local.nseMark,
              input.local.rem != .consumed,
              CountdownEffects.wants(fold, input.local, ctx)
        else { return nil }
        if !isReplace, !CountdownEffects.armable(input, ctx, config) { return nil }

        let nextStepMs: UInt64 = max(1, config.lateGraceStepMs)
        let intervalMs: UInt64, fireServerMs: UInt64
        if n < fold.endServerMs {
            intervalMs = fold.endServerMs - n; fireServerMs = fold.endServerMs
        } else {
            let grace = fold.endServerMs.addingReportingOverflow(config.lateReminderGraceMs)
            let next = n.addingReportingOverflow(nextStepMs)
            let nextFire = next.overflow ? UInt64.max : next.partialValue
            guard nextFire < (grace.overflow ? UInt64.max : grace.partialValue) else { return nil }
            intervalMs = nextStepMs; fireServerMs = nextFire
        }
        let redacted = initial.redacted || fold.isHidden
        return CountdownReminderPayload(
            id: CountdownEffects.reminderID(accountTag: accountTag, key: fold.key),
            key: fold.key,
            accountTag: accountTag,
            fireServerMs: fireServerMs,
            intervalSeconds: Double(intervalMs) / 1_000.0,
            redacted: redacted,
            endServerMs: fold.endServerMs,
            title: fold.title,
            subtitle: CountdownEffects.reminderSubtitle(fold, redacted: redacted),
            body: CountdownEffects.reminderBody(fold, redacted: redacted),
            isMine: fold.isMine,
            conversationID: fold.conversationID,
            thread: fold.thread,
            senderAccountID: fold.senderAccountID,
            seq: fold.seq
        )
    }

    // MARK: Small Bookkeeping & Signposts

    private func triggerPass(_ label: String) { emitEvent(Signposts.messagesCountdownPass, label); resetPassGuards(); schedulePass() }
    private func removeOwnedAndSchedule(keys: [String]?) async { resetPassGuards(); await removeFirst(keys: keys, reach: .owned); schedulePass() }

    private func acquireKeyStateFence(for key: String) async {
        if keyStateFenceHeld.insert(key).inserted { return }
        await withCheckedContinuation { cont in
            keyStateFenceWaiters[key, default: []].append(cont)
        }
    }

    private func releaseKeyStateFence(for key: String) {
        if var queue = keyStateFenceWaiters[key], !queue.isEmpty {
            let next = queue.removeFirst()
            keyStateFenceWaiters[key] = queue.isEmpty ? nil : queue
            next.resume()
        } else {
            keyStateFenceWaiters[key] = nil
            keyStateFenceHeld.remove(key)
        }
    }

    /// Re-reads the CURRENT durable local state under the per-key state fence, verifies ownership,
    /// applies a field-level mutation, and persists only if changed (never writes back an old
    /// whole-state snapshot; L2 r1 #6).
    @discardableResult
    private func mutateLocalState<T>(
        for key: String,
        ownership: OpOwnership? = nil,
        accountTagOverride: String? = nil,
        requiredStopToken: Int? = nil,
        onlyIfChanged: Bool = false,
        _ mutate: (inout CountdownLocalState) -> T
    ) async -> T? {
        await acquireKeyStateFence(for: key)
        defer { releaseKeyStateFence(for: key) }
        let latestFacts = await facts.snapshot()
        if let ownership, !ownership.matches(latestFacts) { return nil }
        if let requiredStopToken, stopTokenByKey[key] != requiredStopToken {
            return nil
        }
        let before = latestFacts.localByKey[key] ?? CountdownLocalState()
        var next = before
        let result = mutate(&next)
        if !onlyIfChanged || next != before {
            let targetTag = accountTagOverride ?? latestFacts.signedInAccountTag
            await facts.saveLocalState(
                next, for: key, accountTag: targetTag,
                expectedGeneration: latestFacts.effectsGeneration
            )
        }
        return result
    }

    /// Variant of `mutateLocalState` passing the live `stopTokenByKey[key]` observed under the
    /// per-key state fence so completions can record ordinary removal/card fields while closing
    /// stop intents strictly when their stop token still matches (L2 r2 G2).
    @discardableResult
    private func mutateLocalStateCheckingStopToken<T>(
        for key: String,
        ownership: OpOwnership? = nil,
        onlyIfChanged: Bool = false,
        _ mutate: (inout CountdownLocalState, _ activeStopToken: Int?) -> T
    ) async -> T? {
        await acquireKeyStateFence(for: key)
        defer { releaseKeyStateFence(for: key) }
        let latestFacts = await facts.snapshot()
        if let ownership, !ownership.matches(latestFacts) { return nil }
        let activeStopToken = stopTokenByKey[key]
        let before = latestFacts.localByKey[key] ?? CountdownLocalState()
        var next = before
        let result = mutate(&next, activeStopToken)
        if !onlyIfChanged || next != before {
            await facts.saveLocalState(
                next, for: key, accountTag: latestFacts.signedInAccountTag,
                expectedGeneration: latestFacts.effectsGeneration
            )
        }
        return result
    }

    private func markAndRemoveNotifications(pendingID: String?, deliveredID: String?) {
        if let id = pendingID, !id.isEmpty { removedPendingIDsThisPass.insert(id); notifications.removePending(identifiers: [id]) }
        if let id = deliveredID, !id.isEmpty { removedDeliveredIDsThisPass.insert(id); notifications.removeDelivered(identifiers: [id]) }
    }

    private static func clearStop(in local: inout CountdownLocalState, clearMark: Bool) {
        if clearMark { local.stopLc = nil }
        local.stopRemoveOpen = false
        local.stopEndOpen = []
    }

    private static func clearCardTracking(_ cardID: String, in local: inout CountdownLocalState, clearStopEnd: Bool) {
        local.endingCardIDs.removeAll { $0 == cardID }
        local.seenCardIDs.removeAll { $0 == cardID }
        if clearStopEnd { local.stopEndOpen.removeAll { $0 == cardID } }
    }

    private func endStamp(for cardID: String, in cards: [CountdownCardSnapshot], fallback: [CountdownCardSnapshot] = []) -> Int64 {
        let card = cards.first { $0.id == cardID } ?? fallback.first { $0.id == cardID }
        return card.map { CountdownEffects.endStampSeconds(for: $0, config) } ?? Int64.max
    }

    private func resetPassGuards() {
        failedOpCountsThisPass.removeAll()
        lockDeferredKeysThisPass.removeAll()
        removedPendingIDsThisPass.removeAll()
        removedDeliveredIDsThisPass.removeAll()
    }

    private static func workKey(for op: CountdownOpKind) -> String {
        switch op {
        case .remAdd(let p): p.key
        case .remRemove(let key, _, _, _, _, _),
             .rowRemove(let key, _),
             .cardEnd(let key, _, _),
             .cardStart(let key, _, _, _),
             .cardRedraw(let key, _, _, _, _): key
        }
    }

    private func isWorkFailedThisPass(_ work: CountdownWork) -> Bool {
        if case .begin(let op, _) = work, lockDeferredKeysThisPass.contains(Self.workKey(for: op)) {
            return true
        }
        let opKey: FailedOpKey
        switch work {
        case .begin(.remAdd(let p), _): opKey = .remAdd(p.key)
        case .begin(.cardStart(let key, _, _, _), _): opKey = .cardStart(key)
        case .begin(.cardEnd(_, let id, _), _): opKey = .cardEnd(id)
        case .begin(.cardRedraw(_, let id, _, _, _), _): opKey = .cardRedraw(id)
        case .writeRecord(let key, _): opKey = .writeRecord(key)
        case .deleteRecord(let key): opKey = .deleteRecord(key)
        default: return false
        }
        return (failedOpCountsThisPass[opKey] ?? 0) >= CountdownChoices.maxOpFailuresPerPass
    }

    private func adjustInFlightAdd(key: String, unredacted: Bool, delta: Int) {
        var entry = inFlightAdds[key] ?? (0, 0)
        entry.total = max(0, entry.total + delta)
        if unredacted { entry.unredacted = max(0, entry.unredacted + delta) }
        inFlightAdds[key] = entry.total == 0 ? nil : entry
    }

    private func endSignOutInterval(emitFallback: Bool) {
        if let interval = signOutInterval {
            Signposts.signposter.endInterval(Signposts.messagesCountdownSignOut, interval); signOutInterval = nil
        } else if emitFallback {
            emitEvent(Signposts.messagesCountdownSignOut, "signOut")
        }
    }

    private func emit(_ signpost: StaticString, rule: String) { Self.emitSignpost(signpost, rule: rule, onRuleHit: onRuleHit) }
    private func emitEvent(_ signpost: StaticString, _ label: String) { Signposts.signposter.emitEvent(signpost, "\(label, privacy: .public)") }

    private nonisolated static func emitSignpost(_ signpost: StaticString, rule: String, onRuleHit: (@Sendable (String) -> Void)?) {
        Signposts.signposter.emitEvent(signpost, "\(rule, privacy: .public)")
        onRuleHit?(rule)
    }
}
