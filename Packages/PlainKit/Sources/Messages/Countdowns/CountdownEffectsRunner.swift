import Foundation
import MessagesCore
import os
import PerfSignposts
import PlainShared

// Serial countdown effects runner and its store-facts port. One non-reentrant pass loop driven by a
// dirty flag, with no fixed sleeps; lock-free at-once removals and the Can't and tap fast paths act
// immediately.

public enum CountdownAnswerOutcome: Hashable, Sendable {
    case accepted, ignoredLate, ignoredNotAnswerable
}

/// `.unavailable` (a Keychain read failure or an incomplete session) must never sweep journal
/// buckets.
public enum CountdownAccountIdentityState: Equatable, Hashable, Sendable {
    case signedIn(accountTag: String)
    case signedOut
    case unavailable
}

/// Store-backed countdown facts, read at the start of each pass or fast path.
public struct CountdownFactsSnapshot: Hashable, Sendable {
    public var signedInAccountTag: String?, signOutOpenForAccountTag: String?
    public var isForeground: Bool, readLc: Int64, fullReadLc: Int64, nextLc: Int64, openConversationID: String?
    public var foldsByKey: [String: CountdownFoldSnapshot], localByKey: [String: CountdownLocalState]
    /// Countdowns whose conversation this account has left, held here or not.
    public var leftKeys: Set<String>
    /// Countdowns whose conversation or message was deleted, held here or not.
    public var deletedKeys: Set<String>
    /// So artifacts that carry a conversation id show their conversation is deleted even without a
    /// fold.
    public var deletedConversationIDs: Set<String>
    /// Conversations left, accounts blocked, and messages hidden ("conversation/message"), by ID:
    /// the stops a record with no fold is checked against (`CountdownEffects.keepsUnreadRecord`).
    public var leftConversationIDs: Set<String> = []
    public var blockedAccountIDs: Set<String> = []
    public var hiddenMessages: Set<String> = []
    /// Countdowns whose sender is blocked, held here or not.
    public var blockedKeys: Set<String>
    /// Session epoch at snapshot time: mutating ops drop or undo when it has moved on.
    public var sessionEpoch: Int
    /// `CountdownAccountEffectsStore`'s generation at snapshot time, so a save started before Sign
    /// Out cannot recreate erased history.
    public var effectsGeneration: UInt64
    public var accountIdentity: CountdownAccountIdentityState
    /// The earliest future retention expiry (ms, strictly greater than `serverNowMs`).
    public var nextRetentionBoundaryMs: UInt64?
    /// Can't removals recorded in undrained `.tap(.out)` journal entries, replayed before
    /// `reconciled` on relaunch.
    public var pendingCantRemovals: [CountdownPendingCantRemoval]
    /// Keys with durable local state rows, which the extension files' sweep keeps. `nil` falls back
    /// to `localByKey.keys`, unless `storeReadFailed`: then the set is unknown and the sweep is
    /// skipped.
    public var localStateRowKeys: Set<String>?
    /// Which rows exist is unknown: skip the destructive sweep of the extension's files.
    public var storeReadFailed: Bool
    /// The source already applied the extension's removal marks to `localByKey`.
    public var nseMarksLoaded: Bool

    public init(
        signedInAccountTag: String? = nil, signOutOpenForAccountTag: String? = nil,
        isForeground: Bool = true, readLc: Int64 = -1, fullReadLc: Int64 = -1,
        nextLc: Int64 = CountdownChoices.initialLc, openConversationID: String? = nil,
        foldsByKey: [String: CountdownFoldSnapshot] = [:], localByKey: [String: CountdownLocalState] = [:],
        leftKeys: Set<String> = [], deletedKeys: Set<String> = [],
        deletedConversationIDs: Set<String> = [], blockedKeys: Set<String> = [],
        sessionEpoch: Int = 0,
        effectsGeneration: UInt64 = 0,
        accountIdentity: CountdownAccountIdentityState? = nil,
        nextRetentionBoundaryMs: UInt64? = nil,
        pendingCantRemovals: [CountdownPendingCantRemoval] = [],
        localStateRowKeys: Set<String>? = nil,
        storeReadFailed: Bool = false,
        nseMarksLoaded: Bool = false
    ) {
        self.signedInAccountTag = signedInAccountTag; self.signOutOpenForAccountTag = signOutOpenForAccountTag
        self.isForeground = isForeground; self.readLc = readLc; self.fullReadLc = fullReadLc; self.nextLc = nextLc
        self.openConversationID = openConversationID
        self.foldsByKey = foldsByKey; self.localByKey = localByKey; self.leftKeys = leftKeys
        self.deletedKeys = deletedKeys; self.deletedConversationIDs = deletedConversationIDs
        self.blockedKeys = blockedKeys
        self.sessionEpoch = sessionEpoch
        self.effectsGeneration = effectsGeneration
        if let accountIdentity {
            self.accountIdentity = accountIdentity
        } else if let signedInAccountTag, !signedInAccountTag.isEmpty {
            self.accountIdentity = .signedIn(accountTag: signedInAccountTag)
        } else {
            self.accountIdentity = .signedOut
        }
        self.nextRetentionBoundaryMs = nextRetentionBoundaryMs
        self.pendingCantRemovals = pendingCantRemovals
        self.localStateRowKeys = localStateRowKeys
        self.storeReadFailed = storeReadFailed
        self.nseMarksLoaded = nseMarksLoaded
    }
}

/// The account and session captured when a tap or op was decided, so it never runs under another.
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
    /// Drops every journal bucket of another account, fenced under the journal lock. Never sweeps
    /// when `expectedIdentity == .unavailable`; `false` when stale.
    @discardableResult
    func sweepOrphanJournalBuckets(
        expectedIdentity: CountdownAccountIdentityState,
        expectedSessionEpoch: Int
    ) async -> Bool
    /// The next strictly increasing `lc`, fenced by `expectedOwnership` inside the journal lock.
    func allocateTapLc(
        for accountTag: String,
        expectedOwnership: CountdownOpOwnership?
    ) async -> Int64?
    /// Appends a `.tap` entry (at `preallocatedLc` when set), fenced by `expectedOwnership` inside
    /// the journal lock.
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
    ) async -> CountdownJournalEntry?
    /// `accountTag`'s oldest pending entry, never another account's.
    func headJournalEntry(for accountTag: String) async -> CountdownJournalEntry?
    /// Removes a drained entry. `true` when it is gone, `false` on an I/O failure, so the runner
    /// can stop instead of spinning.
    @discardableResult
    func removeJournalEntry(accountTag: String, lc: Int64) async -> Bool
    /// One atomic transaction.
    func drainJournalEntry(
        _ entry: CountdownJournalEntry,
        accountTag: String,
        expectedOwnership: CountdownOpOwnership?,
        hasOwnDeliveredRow: Bool
    ) async -> CountdownJournalDrainOutcome
    /// Promotes unread actions whose countdown is now held, each key in one transaction in
    /// ascending `lc` order.
    @discardableResult
    func promotePendingUnread(for accountTag: String) async -> Bool
    /// Repairs any `leaves_seen > leaves_cut`.
    @discardableResult
    func processPendingLeaveCuts(for accountTag: String) async -> Bool
    /// A bounded queue read for a journal tap that waits at `throughLc`: raises `read_lc`, and
    /// `full_read_lc` only when it reached the head.
    @discardableResult
    func catchUpForTap(throughLc: Int64) async -> Bool
    /// Requests a queue drain for unmatched pushed cards; `true` only when a drain that started
    /// after this request reached the queue's head.
    @discardableResult
    func requestCatchUp() async -> Bool
    /// Never blocks and reads no disk: checked again inside `recordStore.update(_:)`, so a stale
    /// unredacted write never lands after Hide.
    func isFoldHiddenSync(for key: String) -> Bool
    /// In memory only: never reads SQLite or opens the journal.
    func isCountdownWorkLive() async -> Bool
    /// Called when a tap, card or external artifact wakes an idle session.
    func markCountdownWorkLive() async
    /// An open sign-out intent or an existing `journal.json`, checked without opening the journal.
    func hasDurableCountdownWorkOnDisk() async -> Bool
    /// Retention maintenance at sampled server time; wakes the outbox if an expired unread tap was
    /// holding it back.
    @discardableResult
    func runRetentionMaintenance(sampledNowMs: UInt64?) async -> CountdownRetentionResult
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

    func allocateTapLc(for accountTag: String) async -> Int64? {
        await allocateTapLc(for: accountTag, expectedOwnership: nil)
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
        preallocatedLc: Int64?
    ) async -> CountdownJournalEntry? {
        await appendJournalTap(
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
            plainReaction: nil,
            cantReminderRemoval: nil,
            expectedOwnership: nil
        )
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
        expectedOwnership: CountdownOpOwnership?
    ) async -> CountdownJournalEntry? {
        await appendJournalTap(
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
            cantReminderRemoval: nil,
            expectedOwnership: expectedOwnership
        )
    }

    func isFoldHiddenSync(for key: String) -> Bool { false }
    func isCountdownWorkLive() async -> Bool { true }
    func markCountdownWorkLive() async {}
    func hasDurableCountdownWorkOnDisk() async -> Bool { false }
    @discardableResult
    func runRetentionMaintenance(sampledNowMs: UInt64?) async -> CountdownRetentionResult { CountdownRetentionResult() }
}

/// Drives the pure `CountdownEffects` core against the effect ports and the per-key effect lock.
public actor CountdownEffectsRunner {
    private typealias OpOwnership = CountdownOpOwnership

    private struct WaitingTap: Sendable {
        enum Kind: Sendable {
            case cant
            case answer(CountdownAnswer?)
            case plainReaction(CountdownPlainReactionPayload?)
        }
        var id: Int
        var kind: Kind, fromRow: Bool
        var notificationID: String? = nil
        var fired: Bool = false, rang: Bool = false
        var expectedAccountTag: String? = nil
        var unreadTarget: CountdownUnreadTarget? = nil
        var momentServerMs: UInt64? = nil
        var tappedWallMs: UInt64 = 0
        var preallocatedLc: Int64? = nil
        var lcAllocationDone: Bool = false
        var publishedToJournal: Bool = false
        var ownership: OpOwnership? = nil
        var ready: Bool = false
    }

    private struct CantPostPublishWork: Sendable {
        struct CardEndTarget: Sendable {
            var id: String
            var stamp: Int64
        }
        var tapID: Int
        var key: String
        var stopLc: Int64
        var ownership: OpOwnership
        var stopEndTargets: [CardEndTarget]
    }

    private struct LastDrawnKey: Equatable, Sendable {
        var recordRev: Int?
        var stamp: Int64
    }

    private enum FailedOpKey: Hashable, Sendable {
        case remAdd(String), cardStart(String), cardEnd(String), cardRedraw(String), cardRetarget(String), writeRecord(String), deleteRecord(String)
    }

    private enum RecordWriteOutcome: Sendable {
        case wrote
        case retryRevisionChanged
        case droppedHidden
        case writeFailed
        case lockTimedOut
    }

    /// Card ends and reminder and row removals run across all keys before record writes, adds,
    /// redraws and starts, so a failing record write can never starve an end or removal.
    private enum PassWorkPhase {
        case endsAndRemovals
        case normalNonStart
        case cardStarts
    }

    /// The known-hidden countdowns, readable synchronously inside a record write. The generation,
    /// bumped by `handleHide`, keeps an older snapshot that finishes later from clearing a newer
    /// Hide.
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

    private struct PassSnapshot: Sendable {
        var ctx: CountdownPhoneContext, accountIdentity: CountdownAccountIdentityState
        var keys: [String], inputsByKey: [String: CountdownKeyInput]
        var revCounter: Int, records: [String: CountdownRecordContent], liveCards: [CountdownCardSnapshot]
        /// Each key's durable `stop_lc` when this snapshot began, so nothing touches a newer stop
        /// opened since.
        var stopLcByKey: [String: Int64] = [:]
        var nextRetentionBoundaryMs: UInt64? = nil
        var pendingCantRemovals: [CountdownPendingCantRemoval] = []
        /// `nil` when the store read failed: the sweep of the extension's files then skips.
        var durableLocalRowKeys: Set<String>? = nil
        var allInputs: [CountdownKeyInput] { keys.compactMap { inputsByKey[$0] } }
        var totalLiveCards: Int { Set(liveCards.map(\.id)).count }
        func input(for key: String) -> CountdownKeyInput { inputsByKey[key] ?? CountdownKeyInput(key: key) }
    }

    private let notifications: any NotificationCenterLike, activityKit: any ActivityKitLike
    private let recordStore: any CountdownRecordStoreLike, clock: any CountdownClockLike
    private let lock: CountdownEffectLock, facts: any CountdownFactsSource
    private let nseFiles: (any CountdownNSEFilesLike)?
    private let config: CountdownEffectsConfig, scheduleBoundaryTimer: Bool
    private let onRuleHit: (@Sendable (String) -> Void)?

    private var dirty = false, isLoopRunning = false, isStopped = false, startRefused = false
    private var loopTask: Task<Void, Never>?, boundaryTask: Task<Void, Never>?, eventsTask: Task<Void, Never>?
    private var tapCatchUpTask: Task<Void, Never>?
    private var tapCatchUpTargetLc: Int64?
    private var tapCatchUpExhaustedLc: Int64?
    private var tapCatchUpResetGeneration: UInt64 = 0
    private var scheduledBoundary: UInt64?
    private var hasSweptOrphans = false
    private var lastSweptAccountTag: String? = nil
    private var lastSweptSessionEpoch: Int? = nil
    private var redrawPendingCardIDs = Set<String>(), everArmedKeys = Set<String>(), catchUpSatisfiedCardIDs = Set<String>()
    private var lastDrawnByCardID: [String: LastDrawnKey] = [:]
    private var inFlightRedrawByCardID: [String: LastDrawnKey] = [:]
    private var attemptedCatchUpThisPass = false
    /// The `nextLc` when each key's extension record without a fold was first seen
    /// (`CountdownKeyInput.recordSeenLc`; memory only).
    private var recordSeenLcByKey: [String: Int64] = [:]
    /// Keys with a local Live Activity start in flight, and the taps queued behind it.
    private var localStartInFlightKeys = Set<String>()
    private var waitingTaps: [String: [WaitingTap]] = [:]
    private var drainingWaitingTapKeys = Set<String>()
    private var inFlightCantStopTasks: [Int: Task<Void, Never>] = [:]
    private var nextWaitingTapID: Int = 1
    /// Incoming message notifications by journal `lc`, removed if that tap drains as `.ignored`.
    /// Best effort.
    private var incomingNotificationIDByLc: [Int64: String] = [:]
    /// `notifications.add` calls still awaited, and per-pass guards against spinning.
    private var inFlightAdds: [String: (total: Int, unredacted: Int)] = [:]
    private var removedPendingIDsThisPass = Set<String>(), removedDeliveredIDsThisPass = Set<String>()
    private var failedOpCountsThisPass: [FailedOpKey: Int] = [:]
    private var lockDeferredKeysThisPass = Set<String>()
    /// Keys whose verification record is known to be on disk, so each file is read once, not every
    /// pass. Cleared at Sign Out and account change.
    private var nseRecordKnownKeys = Set<String>()
    private var nseRecordKnownTag: String?
    private var lockRetryTask: Task<Void, Never>?
    private var lockRetryAttempt: Int = 0
    private var deferredLockTimeoutThisPass = false
    private var signOutInterval: OSSignpostIntervalState?
    /// Per-key FIFO fence over durable local-state read-modify-writes.
    private var keyStateFenceHeld = Set<String>()
    private var keyStateFenceWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    /// Runner-wide FIFO fence over `lc` allocation, so a later tap never overtakes an earlier one.
    private var lcAllocationFenceHeld = false
    private var lcAllocationFenceWaiters: [CheckedContinuation<Void, Never>] = []
    /// Sign-outs whose durable open or close failed: tried again on the next trigger.
    private var pendingSignOutRecoveryTags = Set<String>()
    /// FIFO barrier: an account's delivered rows are removed (within a bounded wait) before any
    /// later effect reads or writes notifications.
    private var deliveredCleanupActive = false
    private var deliveredCleanupQueueWaiters: [CheckedContinuation<Void, Never>] = []
    private var deliveredCleanupDrainWaiters: [CheckedContinuation<Void, Never>] = []
    private var activeDeliveredCleanupGates: [UUID: CountdownBoundedVoidGate] = [:]
    #if DEBUG
    /// Test-only gate that pauses scheduled passes.
    private var passesHeld = false
    private var deliveredNotificationCleanupTimeoutSeconds: TimeInterval = CountdownChoices.deliveredNotificationCleanupTimeoutSeconds
    /// Test hook: a notification reader waits behind the cleanup barrier.
    private var onDeliveredCleanupWaiterHook: (@Sendable () -> Void)?
    /// Test hook: inside `cantFirstRemoval`, while its FIFO slot is reserved.
    private var beforeCantFirstRemovalHook: (@Sendable (String) async -> Void)?
    /// Test hook: after Can't's durable stop, before its journal append.
    private var beforeCantJournalAppendHook: (@Sendable (String, Int64) async -> Void)?
    /// Test hook: after Can't's journal append, before its reminder result is saved.
    private var beforeCantReminderResultHook: (@Sendable (String, Int64) async -> Void)?
    /// Test hook: right after a pass's first `captureSnapshot()`.
    private var afterPassCaptureSnapshotHook: (@Sendable () async -> Void)?
    private var ordinaryEffectLockDeadlineMsOverride: UInt64?
    #endif
    private(set) var passesRunCount = 0

    private var currentOrdinaryEffectLockDeadlineMs: UInt64 {
        #if DEBUG
        ordinaryEffectLockDeadlineMsOverride ?? config.ordinaryEffectLockDeadlineMs
        #else
        config.ordinaryEffectLockDeadlineMs
        #endif
    }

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
        nseFiles: (any CountdownNSEFilesLike)? = nil,
        config: CountdownEffectsConfig = .default, scheduleBoundaryTimer: Bool = true,
        onRuleHit: (@Sendable (String) -> Void)? = nil
    ) {
        self.notifications = notifications; self.activityKit = activityKit; self.recordStore = recordStore
        self.clock = clock; self.lock = lock; self.facts = facts; self.nseFiles = nseFiles
        self.config = config; self.scheduleBoundaryTimer = scheduleBoundaryTimer; self.onRuleHit = onRuleHit
    }

    // MARK: Inspection & Lifecycle

    public var waitingTapCount: Int { waitingTaps.values.reduce(0) { $0 + $1.count } }
    public func waitingTapCount(for key: String) -> Int { waitingTaps[key]?.count ?? 0 }
    public func isLocalStartInFlight(for key: String) -> Bool { localStartInFlightKeys.contains(key) }
    public var scheduledBoundaryServerMs: UInt64? { scheduledBoundary }
    public var isStartRefused: Bool { startRefused }
    #if DEBUG
    public var debugPassesRunCount: Int { passesRunCount }
    var pendingSignOutRecoveryCount: Int { pendingSignOutRecoveryTags.count }

    func setPassesHeld(_ held: Bool) {
        passesHeld = held
        if !held, dirty, !isLoopRunning, !isStopped {
            isLoopRunning = true
            loopTask = Task { await self.runLoop() }
        }
    }

    func setBeforeCantFirstRemovalHook(_ hook: (@Sendable (String) async -> Void)?) {
        beforeCantFirstRemovalHook = hook
    }

    func setBeforeCantJournalAppendHook(_ hook: (@Sendable (String, Int64) async -> Void)?) {
        beforeCantJournalAppendHook = hook
    }

    func setBeforeCantReminderResultHook(_ hook: (@Sendable (String, Int64) async -> Void)?) {
        beforeCantReminderResultHook = hook
    }

    func setAfterPassCaptureSnapshotHook(_ hook: (@Sendable () async -> Void)?) {
        afterPassCaptureSnapshotHook = hook
    }

    public func setOrdinaryEffectLockDeadlineMs(_ ms: UInt64?) {
        ordinaryEffectLockDeadlineMsOverride = ms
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

    /// Registers from the runner's executor, so `ServerTime`'s lock is never taken on the main
    /// thread, then handles a sample already taken.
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
        tapCatchUpTask?.cancel(); tapCatchUpTask = nil; tapCatchUpTargetLc = nil; tapCatchUpExhaustedLc = nil
        tapCatchUpResetGeneration &+= 1
        loopTask?.cancel(); loopTask = nil
        cancelLockTimeoutRetry(resetAttempts: true)
        deferredLockTimeoutThisPass = false
        for stopTask in inFlightCantStopTasks.values {
            stopTask.cancel()
        }
        inFlightCantStopTasks.removeAll()
        let activeGates = Array(activeDeliveredCleanupGates.values)
        activeDeliveredCleanupGates.removeAll()
        for gate in activeGates {
            gate.finish(byWork: false)
        }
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
    public func waitUntilIdle() async {
        while !isStopped, !Task.isCancelled, let task = loopTask { await task.value }
    }

    /// Waits for the pass loop and any queue catch-up, with the pass it schedules.
    public func waitUntilSettled() async {
        while !isStopped, !Task.isCancelled {
            if let task = loopTask {
                await task.value
                continue
            }
            if let catchUp = tapCatchUpTask {
                await catchUp.value
                continue
            }
            if let stopTask = inFlightCantStopTasks.values.first {
                await stopTask.value
                continue
            }
            break
        }
    }

    /// As above, and Can't's stop tasks, for at most `seconds`. `false` when the time ran out; the
    /// work goes on.
    @discardableResult
    public func waitUntilSettled(within seconds: TimeInterval) async -> Bool {
        let clampedSeconds = max(0, seconds)
        if !hasPendingSettlementWork { return true }
        guard clampedSeconds > 0 else { return false }
        let deadline = ContinuousClock.now + .seconds(clampedSeconds)
        let gate = CountdownBoundedVoidGate()
        let waiter = Task { [weak self] in
            await self?.waitUntilSettled()
            gate.finish(byWork: true)
        }
        let timer = Task {
            let remaining = ContinuousClock.now.duration(to: deadline)
            if remaining > .zero {
                try? await Task.sleep(for: remaining)
            }
            gate.finish(byWork: false)
        }
        await withTaskCancellationHandler {
            await gate.wait()
        } onCancel: {
            waiter.cancel()
            timer.cancel()
            gate.finish(byWork: false)
        }
        waiter.cancel()
        timer.cancel()
        return gate.completedByWork
    }

    private var hasPendingSettlementWork: Bool {
        loopTask != nil
            || tapCatchUpTask != nil
            || !inFlightCantStopTasks.isEmpty
            || !waitingTaps.isEmpty
    }

    // MARK: Trigger Entry Points (plan §5.2 items 1–14)

    /// Reads no SQLite and opens no absent journal.
    private func hasExternalCountdownArtifacts() async -> Bool {
        if !pendingSignOutRecoveryTags.isEmpty { return true }
        let durableOnDisk = await facts.hasDurableCountdownWorkOnDisk()
        if durableOnDisk { return true }
        let liveCards = await activityKit.liveActivities()
        if !liveCards.isEmpty { return true }
        let pending = await notifications.pendingRequests()
        if !pending.isEmpty { return true }
        let delivered = await notifications.deliveredNotifications()
        if !delivered.isEmpty { return true }
        let (_, records) = await recordStore.readAll()
        if !records.isEmpty { return true }
        return false
    }

    public func handleLaunch() async {
        let liveCards = await activityKit.liveActivities()
        let workLive = await facts.isCountdownWorkLive()
        if !workLive, liveCards.isEmpty {
            let hasExternal = await hasExternalCountdownArtifacts()
            guard hasExternal else { return }
        }
        if !liveCards.isEmpty || !workLive {
            await facts.markCountdownWorkLive()
        }
        let launchFacts = await facts.snapshot()
        await sweepOrphansIfNeeded(
            for: launchFacts.accountIdentity,
            sessionEpoch: launchFacts.sessionEpoch,
            force: true
        )
        for card in liveCards { redrawPendingCardIDs.insert(card.id) }
        triggerPass("launch")
    }

    /// The cards' look changed outside their records (another app icon, whose colors the card
    /// wears): every card Plain started draws once more, with its own content and stamp. A card the
    /// server started is left alone: ActivityKit does not draw an update at the same stamp on it,
    /// so it takes the new colors at its next push.
    public func redrawLiveCards() async {
        guard !isStopped else { return }
        let localCards = await activityKit.liveActivities().filter { !$0.isPushed }
        guard !localCards.isEmpty else { return }
        for card in localCards { redrawPendingCardIDs.insert(card.id) }
        triggerPass("look")
    }

    public func handleForeground() async {
        startRefused = false
        let workLive = await facts.isCountdownWorkLive()
        if !workLive {
            let hasExternal = await hasExternalCountdownArtifacts()
            guard hasExternal else { return }
            await facts.markCountdownWorkLive()
        }
        triggerPass("foreground")
    }

    /// The account became ready: stays idle when there is no countdown work.
    public func handleReady() async {
        let workLive = await facts.isCountdownWorkLive()
        if !workLive {
            let hasExternal = await hasExternalCountdownArtifacts()
            guard hasExternal else { return }
            await facts.markCountdownWorkLive()
        }
        schedulePass()
    }
    public func handleDrained(keys: [String]? = nil) async {
        resetPassGuards(); await removeFirst(keys: keys, reach: .pending)
        emitEvent(Signposts.messagesCountdownPass, "drained"); schedulePass()
    }
    public func handleBoundary() async { triggerPass("boundary") }

    /// A Live Activity button's tap, dropped unless `cardAccountTag` (`attributes.a`) is the
    /// signed-in account's.
    @discardableResult
    public func handleCardAnswer(_ answer: CountdownAnswer, for key: String, cardAccountTag: String?) async -> Bool {
        guard let cardAccountTag,
              !cardAccountTag.isEmpty,
              !CountdownAccountEffectsStore.isWildcardSignOutTag(cardAccountTag)
        else { return false }
        if answer == .out {
            return await handleCant(
                key: key,
                fromRow: false,
                expectedAccountTag: cardAccountTag,
                requireAccountTag: true
            )
        } else {
            return await handleAnswer(
                answer,
                for: key,
                fromRow: false,
                expectedAccountTag: cardAccountTag,
                requireAccountTag: true
            )
        }
    }

    @discardableResult
    public func handleCant(
        key: String,
        fromRow: Bool = false,
        notificationID: String? = nil,
        expectedAccountTag: String? = nil,
        unreadTarget: CountdownUnreadTarget? = nil,
        requireAccountTag: Bool = false
    ) async -> Bool {
        if requireAccountTag {
            guard let expectedAccountTag,
                  !expectedAccountTag.isEmpty,
                  !CountdownAccountEffectsStore.isWildcardSignOutTag(expectedAccountTag)
            else { return false }
        } else if let expectedAccountTag {
            guard !expectedAccountTag.isEmpty,
                  !CountdownAccountEffectsStore.isWildcardSignOutTag(expectedAccountTag)
            else { return false }
        }
        let momentServerMs = clock.sampledServerNowMs()
        let tappedWallMs = clock.wallNowMs()
        // Reserve the arrival position before the first await.
        let wasDeferredAtArrival = localStartInFlightKeys.contains(key) || !(waitingTaps[key]?.isEmpty ?? true)
        let waitID = allocateWaitingTapID()
        waitingTaps[key, default: []].append(WaitingTap(
            id: waitID, kind: .cant, fromRow: fromRow, notificationID: notificationID,
            fired: false, rang: false, expectedAccountTag: expectedAccountTag,
            unreadTarget: unreadTarget, momentServerMs: momentServerMs, tappedWallMs: tappedWallMs,
            preallocatedLc: nil, lcAllocationDone: false, publishedToJournal: false,
            ownership: nil, ready: false
        ))
        let initialFacts = await facts.snapshot()
        let ownership = OpOwnership(initialFacts)
        guard ownership.matchesSignedIn(initialFacts),
              let accountTag = initialFacts.signedInAccountTag, !accountTag.isEmpty
        else {
            removeWaitingTap(id: waitID, for: key)
            await allocateWaitingTapLcsInFIFOOrder()
            await drainReadyWaitingTaps()
            if hasReadyWaitingTaps() { schedulePass() }
            return false
        }
        if let expectedAccountTag {
            guard CountdownActivityRecord.matchesAccountTag(accountTag, cardAccountTag: expectedAccountTag) else {
                removeWaitingTap(id: waitID, for: key)
                await allocateWaitingTapLcsInFIFOOrder()
                await drainReadyWaitingTaps()
                if hasReadyWaitingTaps() { schedulePass() }
                return false
            }
        }
        await facts.markCountdownWorkLive()
        resetPassGuards()
        // Can't's first removal is immediate and lock-free.
        let first = await cantFirstRemoval(for: key, ownership: ownership, invokeDebugHook: true)
        updateWaitingTap(id: waitID, for: key) { tap in
            tap.fired = first.fired
            tap.rang = first.rang
            tap.ownership = ownership
            tap.ready = true
        }
        if wasDeferredAtArrival || localStartInFlightKeys.contains(key) {
            emit(Signposts.messagesCountdownStop, rule: CountdownEffectsRule.tapWaitsForStart)
        }
        if !localStartInFlightKeys.contains(key) {
            let spawned = await drainReadyWaitingTaps(awaitCantStopEffects: false)
            if let stopTask = spawned[waitID] ?? inFlightCantStopTasks[waitID] {
                await withTaskCancellationHandler {
                    await stopTask.value
                } onCancel: {
                    stopTask.cancel()
                }
            } else if !isStopped {
                let deferredForLock = deferredLockTimeoutThisPass
                    && (waitingTaps[key]?.contains(where: { $0.id == waitID }) == true)
                if !deferredForLock {
                    schedulePass()
                }
            }
        } else {
            await allocateWaitingTapLcsInFIFOOrder()
            dirty = true
        }
        return true
    }

    @discardableResult
    public func handleAnswer(
        _ answer: CountdownAnswer?,
        for key: String,
        fromRow: Bool = false,
        notificationID: String? = nil,
        expectedAccountTag: String? = nil,
        unreadTarget: CountdownUnreadTarget? = nil,
        requireAccountTag: Bool = false
    ) async -> Bool {
        if answer == .out {
            return await handleCant(
                key: key, fromRow: fromRow, notificationID: notificationID,
                expectedAccountTag: expectedAccountTag, unreadTarget: unreadTarget,
                requireAccountTag: requireAccountTag
            )
        }
        if requireAccountTag {
            guard let expectedAccountTag,
                  !expectedAccountTag.isEmpty,
                  !CountdownAccountEffectsStore.isWildcardSignOutTag(expectedAccountTag)
            else { return false }
        } else if let expectedAccountTag {
            guard !expectedAccountTag.isEmpty,
                  !CountdownAccountEffectsStore.isWildcardSignOutTag(expectedAccountTag)
            else { return false }
        }
        let momentServerMs = clock.sampledServerNowMs()
        let tappedWallMs = clock.wallNowMs()
        // Reserve the arrival position before the first await.
        let wasDeferredAtArrival = !(waitingTaps[key]?.isEmpty ?? true)
        let waitID = allocateWaitingTapID()
        waitingTaps[key, default: []].append(WaitingTap(
            id: waitID, kind: .answer(answer), fromRow: fromRow, notificationID: notificationID,
            fired: false, rang: false, expectedAccountTag: expectedAccountTag,
            unreadTarget: unreadTarget, momentServerMs: momentServerMs, tappedWallMs: tappedWallMs,
            preallocatedLc: nil, lcAllocationDone: false, publishedToJournal: false,
            ownership: nil, ready: false
        ))
        let initialFacts = await facts.snapshot()
        let ownership = OpOwnership(initialFacts)
        guard ownership.matchesSignedIn(initialFacts),
              let accountTag = initialFacts.signedInAccountTag, !accountTag.isEmpty
        else {
            removeWaitingTap(id: waitID, for: key)
            await allocateWaitingTapLcsInFIFOOrder()
            await drainReadyWaitingTaps()
            if hasReadyWaitingTaps() { schedulePass() }
            return false
        }
        if let expectedAccountTag {
            guard CountdownActivityRecord.matchesAccountTag(accountTag, cardAccountTag: expectedAccountTag) else {
                removeWaitingTap(id: waitID, for: key)
                await allocateWaitingTapLcsInFIFOOrder()
                await drainReadyWaitingTaps()
                if hasReadyWaitingTaps() { schedulePass() }
                return false
            }
        }
        await facts.markCountdownWorkLive()
        resetPassGuards()
        updateWaitingTap(id: waitID, for: key) { tap in
            tap.ownership = ownership
            tap.ready = true
        }
        if wasDeferredAtArrival {
            emit(Signposts.messagesCountdownStop, rule: CountdownEffectsRule.tapWaitsForStart)
        }
        if !localStartInFlightKeys.contains(key) {
            let spawned = await drainReadyWaitingTaps(awaitCantStopEffects: false)
            if let stopTask = spawned[waitID] ?? inFlightCantStopTasks[waitID] {
                await withTaskCancellationHandler {
                    await stopTask.value
                } onCancel: {
                    stopTask.cancel()
                }
            } else if !isStopped {
                let deferredForLock = deferredLockTimeoutThisPass
                    && (waitingTaps[key]?.contains(where: { $0.id == waitID }) == true)
                if !deferredForLock {
                    schedulePass()
                }
            }
        } else {
            await allocateWaitingTapLcsInFIFOOrder()
            dirty = true
        }
        return true
    }

    /// A plain emoji reaction (or removal) on a countdown. With `payload` it goes through the same
    /// ordered intake as an answer; without, it only refreshes effects behind any waiting taps.
    @discardableResult
    public func handlePlainReaction(
        key: String,
        payload: CountdownPlainReactionPayload? = nil
    ) async -> Bool {
        let momentServerMs = clock.sampledServerNowMs()
        let tappedWallMs = clock.wallNowMs()
        // Reserve the arrival position before the first await.
        let wasDeferredAtArrival = !(waitingTaps[key]?.isEmpty ?? true)
        let waitID = allocateWaitingTapID()
        waitingTaps[key, default: []].append(WaitingTap(
            id: waitID, kind: .plainReaction(payload), fromRow: false, notificationID: nil,
            fired: false, rang: false, momentServerMs: momentServerMs, tappedWallMs: tappedWallMs,
            preallocatedLc: nil, lcAllocationDone: false, publishedToJournal: false,
            ownership: nil, ready: false
        ))
        let initialFacts = await facts.snapshot()
        let ownership = OpOwnership(initialFacts)
        if payload != nil {
            guard ownership.matchesSignedIn(initialFacts),
                  let accountTag = initialFacts.signedInAccountTag, !accountTag.isEmpty
            else {
                removeWaitingTap(id: waitID, for: key)
                await allocateWaitingTapLcsInFIFOOrder()
                await drainReadyWaitingTaps()
                if hasReadyWaitingTaps() { schedulePass() }
                return false
            }
            await facts.markCountdownWorkLive()
        }
        resetPassGuards()
        updateWaitingTap(id: waitID, for: key) { tap in
            tap.ownership = ownership
            tap.ready = true
        }
        if wasDeferredAtArrival {
            emit(Signposts.messagesCountdownStop, rule: CountdownEffectsRule.tapWaitsForStart)
        }
        if !localStartInFlightKeys.contains(key) {
            let spawned = await drainReadyWaitingTaps(awaitCantStopEffects: false)
            if let stopTask = spawned[waitID] ?? inFlightCantStopTasks[waitID] {
                await withTaskCancellationHandler {
                    await stopTask.value
                } onCancel: {
                    stopTask.cancel()
                }
            } else if !isStopped {
                let deferredForLock = deferredLockTimeoutThisPass
                    && (waitingTaps[key]?.contains(where: { $0.id == waitID }) == true)
                if !deferredForLock {
                    schedulePass()
                }
            }
        } else {
            await allocateWaitingTapLcsInFIFOOrder()
            dirty = true
        }
        return true
    }

    public func handleHide(key: String) async {
        resetPassGuards()
        let hideFacts = await facts.snapshot()
        let isHiddenNow = hideFacts.foldsByKey[key]?.isHidden == true
        hiddenKeysBox.noteHideChange(isHiddenNow, for: key)
        var showing: [String] = []
        if isHiddenNow {
            // Redact every record that shows `key`, and advance `revCounter` even when there is
            // none yet, so an unredacted write built before Hide is rejected inside
            // `recordStore.update(_:)`.
            showing = await redactRecordsShowing([key], alwaysBumpRev: true)
        }
        await removeFirst(keys: [key], reach: .hide)
        await syncRecordAndFastRedraw(for: key)
        for other in showing where other != key { await syncRecordAndFastRedraw(for: other) }
        schedulePass()
    }

    /// Redacts, in one step, every record that shows one of `keys`: the countdown's own, and a
    /// replaced countdown's while its card waits for its server's move. Returns those record keys.
    @discardableResult
    private func redactRecordsShowing(_ keys: Set<String>, alwaysBumpRev: Bool = false) async -> [String] {
        guard !keys.isEmpty else { return [] }
        let result = try? await recordStore.update { revCounter, records -> [String] in
            let showing = records.filter { keys.contains($0.key) || keys.contains($0.value.key) }.map(\.key).sorted()
            let leaky = showing.filter { k in records[k].map { $0.words != .redacted || $0.face != nil } ?? false }
            if alwaysBumpRev || !leaky.isEmpty { revCounter += 1 }
            for k in leaky {
                guard let existing = records[k] else { continue }
                var redacted = CountdownEffects.redacted(existing)
                redacted.rev = revCounter
                records[k] = redacted
            }
            return showing
        }
        return result ?? []
    }

    /// Records what rang while Plain was away, while the account's store is still open: before Sign
    /// Out removes it.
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
        // What rang while Plain was away, before records or notifications go.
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
            // Not persisted: tried again later, never dropped.
            pendingSignOutRecoveryTags.insert(targetTag)
            if Self.isLockTimeoutError(error) {
                deferredLockTimeoutThisPass = true
                scheduleLockTimeoutRetry()
            }
            return
        }
        let afterOpenFacts = await facts.snapshot()
        let keepTag = CountdownAccountEffectsStore.isWildcardSignOutTag(targetTag)
            ? afterOpenFacts.signedInAccountTag
            : nil
        // Best effort: `closeSignOutIfClean` verifies the deletion and keeps the intent open on
        // failure.
        try? await recordStore.removeRecordsForSignOut(signOutTag: targetTag, keepingAccountTag: keepTag)
        await deleteNSEFilesForSignOut(signOutTag: targetTag, keepingAccountTag: keepTag)
        // Bounded, and off the main thread.
        await removeDeliveredCountdownNotificationsBounded(forAccountTag: targetTag)
        await removeFirst(keys: nil, reach: .owned)
        schedulePass()
    }

    /// Removes that account's delivered countdown rows, with a bounded wait. Called when a session
    /// replaces another.
    public func handleRemoveDeliveredCountdownNotifications(forAccountTag accountTag: String) async {
        await removeDeliveredCountdownNotificationsBounded(forAccountTag: accountTag)
    }

    #if DEBUG
    func setDeliveredNotificationCleanupTimeoutSeconds(_ seconds: TimeInterval) {
        deliveredNotificationCleanupTimeoutSeconds = seconds
    }

    func setOnDeliveredCleanupWaiterHook(_ hook: (@Sendable () -> Void)?) {
        onDeliveredCleanupWaiterHook = hook
    }
    #endif

    private func registerDeliveredCleanupGate(_ gate: CountdownBoundedVoidGate, id: UUID) -> Bool {
        guard !isStopped else { return false }
        activeDeliveredCleanupGates[id] = gate
        return true
    }

    private func unregisterDeliveredCleanupGate(id: UUID) {
        activeDeliveredCleanupGates.removeValue(forKey: id)
    }

    private nonisolated static func milliseconds(from duration: Duration) -> UInt64 {
        let (seconds, attoseconds) = duration.components
        guard seconds >= 0, attoseconds >= 0 else { return 0 }
        let secMs = UInt64(clamping: seconds).multipliedReportingOverflow(by: 1_000)
        let attoMs = UInt64(clamping: attoseconds) / 1_000_000_000_000_000
        if secMs.overflow { return UInt64.max }
        let total = secMs.partialValue.addingReportingOverflow(attoMs)
        return max(1, total.overflow ? UInt64.max : total.partialValue)
    }

    private func removeDeliveredCountdownNotificationsBounded(forAccountTag accountTag: String) async {
        guard !accountTag.isEmpty, !CountdownAccountEffectsStore.isWildcardSignOutTag(accountTag) else { return }
        #if DEBUG
        let timeoutSeconds = max(0.01, deliveredNotificationCleanupTimeoutSeconds)
        #else
        let timeoutSeconds = max(0.01, CountdownChoices.deliveredNotificationCleanupTimeoutSeconds)
        #endif
        let deadline = ContinuousClock.now + .seconds(timeoutSeconds)
        let lockKey = CountdownEffectLock.deliveredCleanupLockKey(accountTag: accountTag)
        await acquireDeliveredCleanupBarrier()
        defer { releaseDeliveredCleanupBarrier() }
        guard !isStopped, !Task.isCancelled else { return }

        let notifications = self.notifications
        let runBounded: @Sendable () async -> Void = { [weak self] in
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { return }
            let gateID = UUID()
            let gate = CountdownBoundedVoidGate()
            if let self {
                let registered = await self.registerDeliveredCleanupGate(gate, id: gateID)
                guard registered else { return }
            }
            let cleanupTask = Task.detached(priority: .utility) {
                await notifications.removeDeliveredCountdownNotifications(forAccountTag: accountTag)
                gate.finish(byWork: true)
            }
            let timerTask = Task.detached(priority: .utility) {
                try? await Task.sleep(for: remaining)
                gate.finish(byWork: false)
            }
            await withTaskCancellationHandler {
                await gate.wait()
            } onCancel: {
                cleanupTask.cancel()
                timerTask.cancel()
                gate.finish(byWork: false)
            }
            timerTask.cancel()
            if !gate.completedByWork {
                cleanupTask.cancel()
            }
            if let self {
                await self.unregisterDeliveredCleanupGate(id: gateID)
            }
        }

        let lockRemaining = ContinuousClock.now.duration(to: deadline)
        guard lockRemaining > .zero else { return }
        let lockDeadlineMs = Self.milliseconds(from: lockRemaining)
        do {
            try await lock.withLock(key: lockKey, deadlineMs: lockDeadlineMs) {
                await runBounded()
            }
        } catch CountdownEffectLock.Failure.timedOut {
            return
        } catch CountdownEffectLock.Failure.lockUnavailable {
            await runBounded()
        } catch {}
    }

    public func handleBlock(keys: [String]? = nil) async { await removeOwnedAndSchedule(keys: keys) }
    public func handleLeave(keys: [String]? = nil) async { await removeOwnedAndSchedule(keys: keys) }
    public func handleDeleteConversation(keys: [String]? = nil) async { await removeOwnedAndSchedule(keys: keys) }
    public func handleTimeChange() async {
        let workLive = await facts.isCountdownWorkLive()
        guard workLive else { return }
        triggerPass("timeChange")
    }

    /// Runs one full pass from durable state over every key the phone holds any artifact or fold
    /// for. Returns `true` only once the pass completes on this runner (`false` if stopped,
    /// cancelled, or while passes are held).
    @discardableResult
    public func handleFullReconcile() async -> Bool {
        guard !isStopped, !Task.isCancelled else { return false }
        resetPassGuards()

        let preSnap = await captureSnapshot()
        guard !isStopped, !Task.isCancelled else { return false }

        // Hide applies at once, before the serial pass.
        let hiddenKeys = preSnap.keys.filter { preSnap.inputsByKey[$0]?.fold?.isHidden == true }
        if !hiddenKeys.isEmpty {
            for key in hiddenKeys {
                hiddenKeysBox.noteHideChange(true, for: key)
            }
            await redactRecordsShowing(Set(hiddenKeys), alwaysBumpRev: true)
            await removeFirst(keys: hiddenKeys, reach: .hide)
        }

        // Removals owed by stops do not wait for the lock, and every surviving card is redrawn from
        // durable state.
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
            await facts.markCountdownWorkLive()
            resetPassGuards()
            // The pass persists the sighting and runs unconditional ends before it asks for any
            // catch-up.
            emitEvent(Signposts.messagesCountdownActivityStart, card.isPushed ? "push" : "local")
        case .stateChanged:
            await facts.markCountdownWorkLive()
            resetPassGuards()
        case .contentUpdated(let card):
            // Plain's own update echoed back, matched by `(recordRev, w)`: it must not trigger
            // another redraw or clear the failure caps.
            let (_, records) = await recordStore.readAll()
            let currentRecordRev: Int? = records[card.key].flatMap {
                CountdownActivityRecord.matchesAccountTag($0.accountTag, cardAccountTag: card.accountTag) ? $0.rev : nil
            }
            let eventKey = LastDrawnKey(recordRev: currentRecordRev, stamp: card.content.stamp)
            if lastDrawnByCardID[card.id] == eventKey || inFlightRedrawByCardID[card.id] == eventKey {
                return
            }
            await facts.markCountdownWorkLive()
            resetPassGuards()
            redrawPendingCardIDs.insert(card.id)
        case .enablementChanged(let enabled):
            if enabled { startRefused = false }
            let workLive = await facts.isCountdownWorkLive()
            if !workLive {
                let hasExternal = await hasExternalCountdownArtifacts()
                guard hasExternal else { return }
                await facts.markCountdownWorkLive()
            }
            resetPassGuards()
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
            let shouldRetryLock = deferredLockTimeoutThisPass && !isStopped && !passesAreHeld
            let hasDeferredWork = !waitingTaps.isEmpty || !lockDeferredKeysThisPass.isEmpty
            failedOpCountsThisPass.removeAll()
            lockDeferredKeysThisPass.removeAll()
            deferredLockTimeoutThisPass = false
            isLoopRunning = false
            loopTask = nil
            if shouldRetryLock {
                scheduleLockTimeoutRetry()
            } else if !hasDeferredWork {
                cancelLockTimeoutRetry(resetAttempts: true)
            }
        }
        while dirty && !passesAreHeld {
            if Task.isCancelled || isStopped { break }
            dirty = false
            deferredLockTimeoutThisPass = false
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

        // Sign-out intents whose write failed are tried again; a failure waits for the next
        // trigger.
        if !pendingSignOutRecoveryTags.isEmpty {
            let recoveryFacts = await facts.snapshot()
            for tag in pendingSignOutRecoveryTags.sorted() {
                let keepTag = CountdownAccountEffectsStore.isWildcardSignOutTag(tag)
                    ? recoveryFacts.signedInAccountTag
                    : nil
                do {
                    try await facts.setSignOutOpen(for: tag, keepingAccountTag: keepTag)
                    pendingSignOutRecoveryTags.remove(tag)
                } catch {
                    if Self.isLockTimeoutError(error) {
                        deferredLockTimeoutThisPass = true
                    }
                }
            }
        }

        // Step 1: waiting taps first, never overtaken by a queue step.
        await drainReadyWaitingTaps(awaitCantStopEffects: true)

        // Step 2: snapshot. Other accounts' journal buckets are swept on the first pass and when
        // the signed-in account changes, fenced by `(accountIdentity, sessionEpoch)`, so a stale
        // snapshot or a Keychain failure never drops one.
        var snap = await captureSnapshot()
        if await sweepOrphansIfNeeded(for: snap.accountIdentity, sessionEpoch: snap.ctx.sessionEpoch) {
            snap = await captureSnapshot()
        }
        // Retention runs at launch, at the first clock sample and at expiry boundaries.
        if let sampledNow = snap.ctx.serverNowMs, CountdownEffects.signedIn(snap.ctx) {
            let retention = await facts.runRetentionMaintenance(sampledNowMs: sampledNow)
            if retention.didMutate {
                snap = await captureSnapshot()
            }
            if let signedInTag = snap.ctx.signedInAccountTag, !signedInTag.isEmpty,
               let keeping = snap.durableLocalRowKeys {
                await sweepNSEFiles(accountTag: signedInTag, keeping: keeping)
            }
        }
        #if DEBUG
        if let hook = afterPassCaptureSnapshotHook {
            await hook()
            guard !isStopped, !Task.isCancelled else { return }
        }
        #endif
        let passInterval = Signposts.signposter.beginInterval(Signposts.messagesCountdownPass, "\(snap.keys.count, privacy: .public)")
        defer { Signposts.signposter.endInterval(Signposts.messagesCountdownPass, passInterval) }

        // Step 3: reconcile every key against the system's lists and persist, before any call.
        snap = await reconcileAll(snap)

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

        // Step 5: repair leaves not yet cut.
        if let signedInTag = snap.ctx.signedInAccountTag,
           !signedInTag.isEmpty,
           CountdownEffects.signedIn(snap.ctx),
           await facts.processPendingLeaveCuts(for: signedInTag)
        {
            if shouldAbortPass() { return }
            let afterLeaveCut = await captureSnapshot()
            snap = await reconcileAll(afterLeaveCut)
        }

        // Step 6: drain only the signed-in account's journal, in `lc` order. A head tap that waits
        // for a read triggers a bounded one without blocking the pass.
        var journalRemovalFailedThisPass = false
        if let signedInTag = snap.ctx.signedInAccountTag, !signedInTag.isEmpty {
            drainLoop: while stepCount < maxSteps {
                if shouldAbortPass() { return }
                guard let head = await facts.headJournalEntry(for: signedInTag) else { break drainLoop }
                // Never past an earlier reservation that is still unpublished.
                if hasUnpublishedEarlierReservation(beforeLc: head.lc, for: snap.ctx) {
                    break drainLoop
                }
                let hasOwnDeliveredRow: Bool
                if case .tap(let tap) = head.kind {
                    hasOwnDeliveredRow = snap.inputsByKey[tap.key].map {
                        CountdownEffects.hasOwnDeliveredRow($0, snap.ctx)
                    } ?? false
                } else {
                    hasOwnDeliveredRow = false
                }
                let drainOwnership = OpOwnership(snap.ctx)
                let drainOutcome = await facts.drainJournalEntry(
                    head,
                    accountTag: signedInTag,
                    expectedOwnership: drainOwnership,
                    hasOwnDeliveredRow: hasOwnDeliveredRow
                )
                switch drainOutcome {
                case .blockedWaitingForRead(let entryLc):
                    startTapCatchUpIfNeeded(throughLc: entryLc)
                    break drainLoop
                case .drained(let affectedKey, let answerAccepted, _, _):
                    if tapCatchUpExhaustedLc == head.lc {
                        tapCatchUpExhaustedLc = nil
                    }
                    let removed = await facts.removeJournalEntry(accountTag: signedInTag, lc: head.lc)
                    if let notifID = incomingNotificationIDByLc.removeValue(forKey: head.lc), !answerAccepted {
                        markAndRemoveNotifications(pendingID: nil, deliveredID: notifID)
                    }
                    if let key = affectedKey {
                        await rewriteRecordIfPresent(for: key, ownership: drainOwnership)
                    }
                    let afterDrain = await captureSnapshot()
                    snap = await reconcileAll(afterDrain)
                    if !removed {
                        // Stop draining, and do not mark work as runnable, so a lasting I/O failure
                        // cannot spin; the drain and trim are idempotent and run again at the next
                        // trigger.
                        journalRemovalFailedThisPass = true
                        break drainLoop
                    }
                    stepCount += 1
                case .ownershipMismatch:
                    let latestFacts = await facts.snapshot()
                    if !drainOwnership.matches(latestFacts) {
                        dirty = true
                    }
                    break drainLoop
                }
            }
        }
        if shouldAbortPass() { return }

        // Step 7: promote unread actions whose countdown is now held.
        if let signedInTag = snap.ctx.signedInAccountTag,
           !signedInTag.isEmpty,
           CountdownEffects.signedIn(snap.ctx),
           await facts.promotePendingUnread(for: signedInTag)
        {
            if shouldAbortPass() { return }
            let afterPromote = await captureSnapshot()
            snap = await reconcileAll(afterPromote)
        }

        // Step 8: the pass proper, until quiescent (`PassWorkPhase` gives the order).
        while stepCount < maxSteps {
            if shouldAbortPass() { return }
            let allInputs = snap.allInputs
            let allowedReminders = CountdownEffects.reminderBudgetAllowedKeys(allInputs, snap.ctx, config)
            if let evict = CountdownEffects.cardRoomEviction(allInputs, snap.ctx, config),
               !isKeyDeferredForWaitingTap(evict.key, for: snap.ctx) {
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
        if !shouldAbortPass() {
            await backfillMissingVerificationRecords(in: &snap)
        }

        // The step limit was hit with runnable work left: schedule another pass. Failed ops,
        // deferred locks and a failed journal removal wait for the next trigger.
        let stillHasRunnableWork: Bool
        if stepCount >= maxSteps, !Task.isCancelled, !isStopped {
            stillHasRunnableWork = await hasRunnableWork(
                in: snap,
                journalRemovalFailed: journalRemovalFailedThisPass
            )
        } else {
            stillHasRunnableWork = false
        }
        if stillHasRunnableWork {
            dirty = true
        } else if !attemptedCatchUpThisPass, !Task.isCancelled, !isStopped {
            // Unmatched pushed cards: satisfied only once a drain that started after the sighting
            // completed.
            let outstandingCards = Self.outstandingUnmatchedCards(in: snap, satisfied: catchUpSatisfiedCardIDs)
            if !outstandingCards.isEmpty {
                attemptedCatchUpThisPass = true
                _ = await facts.requestCatchUp()
                if !Task.isCancelled, !isStopped {
                    let postSnap = await captureSnapshot()
                    var shouldContinue = false
                    for item in outstandingCards {
                        let liveCard = postSnap.liveCards.first { $0.id == item.cardID }
                        // An overlapping drain may have reached the head even when
                        // `requestCatchUp()` returned `false`.
                        if postSnap.ctx.fullReadLc >= item.seenLc {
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

        // An extension record Plain has not read yet: one catch-up read matches it with its message
        // or lets it go.
        if !attemptedCatchUpThisPass, !Task.isCancelled, !isStopped,
           snap.allInputs.contains(where: { CountdownEffects.keepsUnreadRecord($0, snap.ctx) }) {
            attemptedCatchUpThisPass = true
            let readBefore = snap.ctx.fullReadLc
            _ = await facts.requestCatchUp()
            if !Task.isCancelled, !isStopped {
                let postSnap = await captureSnapshot()
                if postSnap.ctx.fullReadLc > readBefore { dirty = true }
                snap = postSnap
            }
        }

        // One task, for the earliest future boundary.
        let effectBoundary = CountdownEffects.nextBoundaryMs(snap.allInputs, snap.ctx, config)
        // A kept unread extension record goes once it is over.
        let unreadOver = snap.allInputs.compactMap {
            CountdownEffects.keepsUnreadRecord($0, snap.ctx) ? $0.record?.effectiveOverServerMs : nil
        }.min()
        let nextBoundary = [effectBoundary, snap.nextRetentionBoundaryMs, unreadOver].compactMap { $0 }.min()
        rescheduleBoundary(nextServerMs: nextBoundary, currentServerMs: snap.ctx.serverNowMs)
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
            guard !isKeyDeferredForWaitingTap(key, for: snap.ctx), let input = snap.inputsByKey[key] else { continue }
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

    private func hasDrainableJournalWork(
        in snap: PassSnapshot,
        journalRemovalFailed: Bool
    ) async -> Bool {
        guard !journalRemovalFailed,
              let signedInTag = snap.ctx.signedInAccountTag, !signedInTag.isEmpty
        else { return false }
        guard let head = await facts.headJournalEntry(for: signedInTag) else { return false }
        if hasUnpublishedEarlierReservation(beforeLc: head.lc, for: snap.ctx) {
            return false
        }
        switch head.kind {
        case .cut:
            return true
        case .tap:
            if !CountdownEffects.signedIn(snap.ctx) || snap.ctx.readLc > head.lc {
                return true
            }
            // The head tap waits for a read: catch up instead of scheduling a pass that would only
            // see `.blockedWaitingForRead`.
            startTapCatchUpIfNeeded(throughLc: head.lc)
            return false
        }
    }

    private func hasRunnableWork(
        in snap: PassSnapshot,
        journalRemovalFailed: Bool
    ) async -> Bool {
        let hasJournal = await hasDrainableJournalWork(in: snap, journalRemovalFailed: journalRemovalFailed)
        if hasJournal { return true }
        let allInputs = snap.allInputs
        let totalLive = snap.totalLiveCards
        let allowedReminders = CountdownEffects.reminderBudgetAllowedKeys(allInputs, snap.ctx, config)
        if let evict = CountdownEffects.cardRoomEviction(allInputs, snap.ctx, config),
           !isKeyDeferredForWaitingTap(evict.key, for: snap.ctx) {
            let work: CountdownWork = .begin(.cardEnd(key: evict.key, cardID: evict.cardID, stop: false), rule: evict.rule)
            if !isWorkFailedThisPass(work) { return true }
        }
        for key in snap.keys {
            guard !isKeyDeferredForWaitingTap(key, for: snap.ctx), let input = snap.inputsByKey[key] else { continue }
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
            guard !isKeyDeferredForWaitingTap(key, for: snap.ctx), let input = snap.inputsByKey[key] else { continue }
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

    /// Skips ops that already hit `CountdownChoices.maxOpFailuresPerPass` in this pass, without
    /// letting a failed reminder op starve the card work.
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

    @discardableResult
    private func sweepOrphansIfNeeded(
        for identity: CountdownAccountIdentityState,
        sessionEpoch: Int,
        force: Bool = false
    ) async -> Bool {
        // An unreadable identity must never sweep buckets.
        guard identity != .unavailable else { return false }
        let targetTag: String? = switch identity {
        case .signedIn(let tag): tag
        case .signedOut: nil
        case .unavailable: nil
        }
        let accountChanged = lastSweptAccountTag != targetTag || lastSweptSessionEpoch != sessionEpoch
        guard force || !hasSweptOrphans || accountChanged else { return false }
        let swept = await facts.sweepOrphanJournalBuckets(
            expectedIdentity: identity,
            expectedSessionEpoch: sessionEpoch
        )
        guard swept else {
            // Stale snapshot, or the identity became unavailable: a fresh pass tries again.
            dirty = true
            return false
        }
        hasSweptOrphans = true
        if lastSweptAccountTag != targetTag {
            tapCatchUpExhaustedLc = nil
            tapCatchUpResetGeneration &+= 1
        }
        lastSweptAccountTag = targetTag
        lastSweptSessionEpoch = sessionEpoch
        return true
    }

    private func startTapCatchUpIfNeeded(throughLc: Int64) {
        if tapCatchUpTask != nil {
            return
        }
        if tapCatchUpExhaustedLc == throughLc {
            return
        }
        tapCatchUpTargetLc = throughLc
        let generation = tapCatchUpResetGeneration
        let factsRef = self.facts
        let task = Task { [weak self] in
            _ = await factsRef.catchUpForTap(throughLc: throughLc)
            await self?.finishTapCatchUp(targetLc: throughLc, generation: generation)
        }
        tapCatchUpTask = task
    }

    private func finishTapCatchUp(targetLc: Int64, generation: UInt64) async {
        defer {
            if tapCatchUpTargetLc == targetLc {
                tapCatchUpTask = nil
                tapCatchUpTargetLc = nil
            }
        }
        guard !isStopped, !Task.isCancelled else { return }
        let postSnap = await facts.snapshot()
        guard !isStopped, !Task.isCancelled else { return }
        let readAdvanced = postSnap.readLc > targetLc
        let headStillBlocked: Bool
        if let tag = postSnap.signedInAccountTag, !tag.isEmpty,
           let head = await facts.headJournalEntry(for: tag),
           case .tap = head.kind,
           head.lc == targetLc,
           !readAdvanced
        {
            headStillBlocked = true
        } else {
            headStillBlocked = false
        }
        if headStillBlocked && generation == tapCatchUpResetGeneration {
            // The catch-up did not advance `read_lc` past `targetLc` (offline): wait for the next
            // external trigger instead of spinning.
            tapCatchUpExhaustedLc = targetLc
            return
        }
        if tapCatchUpExhaustedLc == targetLc {
            tapCatchUpExhaustedLc = nil
        }
        schedulePass()
    }

    private func captureSnapshot() async -> PassSnapshot {
        var hiddenGenBefore = hiddenKeysBox.currentGeneration()
        var factsSnap: CountdownFactsSnapshot
        while true {
            await waitForDeliveredCleanup()
            hiddenGenBefore = hiddenKeysBox.currentGeneration()
            factsSnap = await facts.snapshot()
            if !deliveredCleanupActive || isStopped { break }
        }
        if factsSnap.signedInAccountTag == nil {
            hiddenKeysBox.clear()
        } else {
            hiddenKeysBox.replaceIfUnchanged(from: factsSnap.foldsByKey, expectedGeneration: hiddenGenBefore)
        }
        await recordStore.repairOwedPhotos()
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
        let overlaidMarkedKeys: Set<String>
        if !factsSnap.nseMarksLoaded, let nseFiles, let tag = factsSnap.signedInAccountTag, !tag.isEmpty {
            overlaidMarkedKeys = await CountdownNSEFiles.offMain {
                nseFiles.markedKeys(accountTag: tag)
            }
        } else {
            overlaidMarkedKeys = []
        }

        let effectiveSignOutOpen = factsSnap.signOutOpenForAccountTag ?? pendingSignOutRecoveryTags.sorted().first
        let ctx = CountdownPhoneContext(
            signedInAccountTag: factsSnap.signedInAccountTag, signOutOpenForAccountTag: effectiveSignOutOpen,
            serverNowMs: clock.sampledServerNowMs(), wallNowMs: clock.wallNowMs(), bootSession: clock.bootSession,
            isForeground: factsSnap.isForeground, unlocked: unlocked, notifAuth: notifSettings.authorizationAllowed,
            laAuth: laEnabled, showPreviewsAlways: notifSettings.showPreviewsAlways,
            showPreviewsWhenUnlocked: notifSettings.showPreviewsWhenUnlocked, startRefused: startRefused,
            readLc: factsSnap.readLc, fullReadLc: factsSnap.fullReadLc, nextLc: factsSnap.nextLc,
            openConversationID: factsSnap.openConversationID, sessionEpoch: factsSnap.sessionEpoch
        )

        var keySet = Set(factsSnap.foldsByKey.keys)
        keySet.formUnion(factsSnap.localByKey.keys); keySet.formUnion(records.keys)
        keySet.formUnion(portInFlight.keys); keySet.formUnion(inFlightAdds.keys)
        keySet.formUnion(pendingList.map(\.key)); keySet.formUnion(deliveredList.map(\.key)); keySet.formUnion(liveCards.map(\.key))
        keySet.formUnion(factsSnap.pendingCantRemovals.map(\.key))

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
            var localState = factsSnap.localByKey[key] ?? CountdownLocalState()
            if overlaidMarkedKeys.contains(key) {
                localState.nseMark = true
            }
            inputsByKey[key] = CountdownKeyInput(
                key: key, fold: factsSnap.foldsByKey[key], local: localState,
                pendingRequest: pending, deliveredRow: delivered, liveCards: keyCards, record: records[key],
                inFlightNotifications: inFlight, addCallbackPending: false,
                redrawPendingCardIDs: redrawPendingCardIDs.intersection(Set(keyCards.map(\.id))),
                conversationLeft: factsSnap.leftKeys.contains(key),
                conversationDeleted: factsSnap.deletedKeys.contains(key) || ownRecordDeleted,
                senderBlocked: factsSnap.blockedKeys.contains(key)
            )
            if let record = records[key], record.fromExtension, factsSnap.foldsByKey[key] == nil {
                // Its stops by ID: it has no fold, and maybe no countdown row.
                if factsSnap.leftConversationIDs.contains(record.conversationID) { inputsByKey[key]?.conversationLeft = true }
                if let sender = record.senderID, factsSnap.blockedAccountIDs.contains(where: { $0.lowercased() == sender.lowercased() }) {
                    inputsByKey[key]?.senderBlocked = true
                }
                if factsSnap.hiddenMessages.contains("\(record.conversationID.lowercased())/\(record.messageID.lowercased())") {
                    inputsByKey[key]?.conversationDeleted = true
                }
                if recordSeenLcByKey[key] == nil { recordSeenLcByKey[key] = ctx.nextLc }
                inputsByKey[key]?.recordSeenLc = recordSeenLcByKey[key]
            } else {
                recordSeenLcByKey[key] = nil
            }
        }
        recordSeenLcByKey = recordSeenLcByKey.filter { keySet.contains($0.key) }
        // A replaced countdown's card that changes in place to the one that replaced it: marked on
        // both inputs from this one snapshot, so the first never ends it and the second never
        // starts another. In a chain (A by B by C) the card goes to the last; when several still
        // have one, the nearest wins, since its channel is the one a server moves.
        var offers: [(depth: Int, from: String, to: String)] = []
        var laterByKey: [String: [String]] = [:]
        for key in sortedKeys {
            guard var to = inputsByKey[key]?.fold?.replacedByKey else { continue }
            var visited: Set<String> = [key]
            var later = [to]
            while !visited.contains(to), let f = inputsByKey[to]?.fold, let next = f.replacedByKey {
                visited.insert(to)
                to = next
                later.append(to)
            }
            guard !visited.contains(to) else { continue }
            offers.append((later.count, key, to))
            laterByKey[key] = later
        }
        for offer in offers.sorted(by: { ($0.depth, $0.from) < ($1.depth, $1.from) }) {
            guard let a = inputsByKey[offer.from], let b = inputsByKey[offer.to], b.inheritedCard == nil,
                  let card = CountdownEffects.handoff(from: a, to: b, ctx, config)
            else { continue }
            inputsByKey[offer.from]?.handoffCardID = card.id
            if card.isPushed { inputsByKey[offer.from]?.recordFold = b.fold }
            inputsByKey[offer.to]?.inheritedCard = card
        }
        // A card past zero ends at once when its sender's later countdown in the chat shows a card
        // now: one its own rules keep, or a local card Plain is moving there. A pushed card that
        // only waits for its server's move does not count: the server may move another card or end
        // that one.
        for (key, later) in laterByKey where inputsByKey[key]?.handoffCardID == nil {
            let shown = later.contains { k in
                guard let b = inputsByKey[k] else { return false }
                if let inherited = b.inheritedCard, !inherited.isPushed { return true }
                return CountdownEffects.cardsForSignedInAccount(b, ctx).contains { c in
                    (!c.isPushed && c.id == b.handoffCardID)
                        || (CountdownEffects.cardKept(b, pushed: c.isPushed, ctx, config)
                            && (c.isPushed || b.local.verifiedCardIDs.contains(c.id)))
                }
            }
            if shown { inputsByKey[key]?.successorHasCard = true }
        }
        var snapStopLcs: [String: Int64] = [:]
        snapStopLcs.reserveCapacity(sortedKeys.count)
        for key in sortedKeys {
            if let stopLc = factsSnap.localByKey[key]?.stopLc {
                snapStopLcs[key] = stopLc
            }
        }
        let allLiveIDs = Set(liveCards.map(\.id))
        redrawPendingCardIDs.formIntersection(allLiveIDs)
        catchUpSatisfiedCardIDs.formIntersection(allLiveIDs)
        lastDrawnByCardID = lastDrawnByCardID.filter { allLiveIDs.contains($0.key) }
        return PassSnapshot(
            ctx: ctx, accountIdentity: factsSnap.accountIdentity, keys: sortedKeys, inputsByKey: inputsByKey, revCounter: revCounter,
            records: records, liveCards: liveCards, stopLcByKey: snapStopLcs,
            nextRetentionBoundaryMs: factsSnap.nextRetentionBoundaryMs,
            pendingCantRemovals: factsSnap.pendingCantRemovals,
            durableLocalRowKeys: factsSnap.storeReadFailed
                ? nil
                : (factsSnap.localStateRowKeys ?? Set(factsSnap.localByKey.keys))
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
        // Replay Can't removals from the journal before a missing request is reconciled;
        // `cantRemAppliedLc` marks those already applied.
        if !snap.pendingCantRemovals.isEmpty, ownership.hasAccount {
            let sortedPending = snap.pendingCantRemovals.sorted { $0.lc < $1.lc }
            for pending in sortedPending {
                let currentApplied = snap.inputsByKey[pending.key]?.local.cantRemAppliedLc ?? Int64.min
                guard currentApplied < pending.lc else { continue }
                var updatedLocal: CountdownLocalState?
                do {
                    await acquireKeyStateFence(for: pending.key)
                    defer { releaseKeyStateFence(for: pending.key) }
                    let latestFacts = await facts.snapshot()
                    if ownership.matches(latestFacts) {
                        var local = latestFacts.localByKey[pending.key] ?? CountdownLocalState()
                        if (local.cantRemAppliedLc ?? Int64.min) < pending.lc {
                            CountdownEffects.recordResult(
                                &local,
                                result: .removed(.fired, fired: pending.removal.fired, rang: pending.removal.rang),
                                byOp: false
                            )
                            local.cantRemAppliedLc = pending.lc
                            await facts.saveLocalState(
                                local,
                                for: pending.key,
                                accountTag: latestFacts.signedInAccountTag,
                                expectedGeneration: latestFacts.effectsGeneration
                            )
                            updatedLocal = local
                        }
                    }
                }
                if let updatedLocal {
                    var updatedInput = snap.inputsByKey[pending.key] ?? CountdownKeyInput(key: pending.key)
                    updatedInput.local = updatedLocal
                    snap.inputsByKey[pending.key] = updatedInput
                }
            }
        }
        for key in snap.keys {
            guard !isKeyDeferredForWaitingTap(key, for: snap.ctx), let input = snap.inputsByKey[key] else { continue }
            let preview = CountdownEffects.reconciled(input, snap.ctx)
            guard preview.changed else { continue }
            var savedLocal: CountdownLocalState?
            var savedRules: [String] = []
            do {
                await acquireKeyStateFence(for: key)
                defer { releaseKeyStateFence(for: key) }
                let latestFacts = await facts.snapshot()
                if latestFacts.localByKey[key]?.stopLc != snap.stopLcByKey[key] {
                    // A stop opened or lifted meanwhile: stale system lists must not overwrite it.
                    dirty = true
                } else if ownership.matches(latestFacts) {
                    var currentInput = input
                    currentInput.local = latestFacts.localByKey[key] ?? CountdownLocalState()
                    if !latestFacts.nseMarksLoaded, input.local.nseMark {
                        currentInput.local.nseMark = true
                    }
                    let oldVerificationEnd = currentInput.local.verificationEndServerMs
                    var currentCtx = snap.ctx
                    currentCtx.readLc = max(currentCtx.readLc, latestFacts.readLc)
                    currentCtx.fullReadLc = max(currentCtx.fullReadLc, latestFacts.fullReadLc)
                    currentCtx.nextLc = max(currentCtx.nextLc, latestFacts.nextLc)
                    currentCtx.signOutOpenForAccountTag = latestFacts.signOutOpenForAccountTag
                    snap.ctx.readLc = currentCtx.readLc
                    snap.ctx.fullReadLc = currentCtx.fullReadLc
                    snap.ctx.nextLc = currentCtx.nextLc
                    var rec = CountdownEffects.reconciled(currentInput, currentCtx)
                    if rec.changed {
                        if !Self.shouldSkipCreatingLocalState(
                            for: key, latestFacts: latestFacts, ctx: currentCtx, reconciled: rec
                        ) {
                            if let oldV = oldVerificationEnd,
                               let newV = rec.local.verificationEndServerMs,
                               newV > oldV,
                               let nseFiles,
                               let tag = latestFacts.signedInAccountTag,
                               !tag.isEmpty
                            {
                                let updated = await rewriteVerificationEnd(
                                    nseFiles: nseFiles,
                                    accountTag: tag,
                                    key: key,
                                    newEndServerMs: newV,
                                    fold: currentInput.fold,
                                    remFireServerMs: rec.local.remFireServerMs,
                                    serverMinusWallMs: CountdownEffects.serverMinusWallMs(currentCtx)
                                )
                                if !updated {
                                    rec.local.verificationEndServerMs = oldV
                                }
                            }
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

    /// True when `reconcileAll` must not create a local state row for `key`: there is none, and
    /// either nobody is signed in or this account holds no fold and nothing but `seenBoot` changed
    /// (another account's leftovers).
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
            // A failed record delete must not complete sign-out: the intent stays open for the next
            // pass or launch.
            return initial
        }
        await deleteNSEFilesForSignOut(signOutTag: signOutTag, keepingAccountTag: keepTag)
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
            pendingSignOutRecoveryTags.insert(signOutTag)
            if Self.isLockTimeoutError(error) {
                deferredLockTimeoutThisPass = true
            }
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
        let delayMs = min(nextServerMs - currentServerMs, CountdownChoices.maxBoundarySleepMs)
        boundaryTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int64(clamping: delayMs)))
            guard !Task.isCancelled, let self else { return }
            await self.handleBoundary()
        }
    }

    // MARK: R5 Waiting Taps & Fast Paths (§13.7, §13.9, R5)

    private func allocateWaitingTapID() -> Int {
        let id = nextWaitingTapID
        nextWaitingTapID += 1
        return id
    }

    private func hasReadyWaitingTaps() -> Bool {
        waitingTaps.contains { key, queue in
            !localStartInFlightKeys.contains(key)
                && !drainingWaitingTapKeys.contains(key)
                && queue.first?.ready == true
                && queue.first?.lcAllocationDone == true
        }
    }

    private func hasUnpublishedEarlierReservation(beforeLc: Int64, for ctx: CountdownPhoneContext) -> Bool {
        guard CountdownEffects.signedIn(ctx) else { return false }
        for queue in waitingTaps.values {
            for tap in queue where !tap.publishedToJournal {
                if case .plainReaction(nil) = tap.kind { continue }
                if let ownership = tap.ownership, !ownership.matchesSignedIn(ctx) {
                    continue
                }
                if let lc = tap.preallocatedLc {
                    if lc < beforeLc { return true }
                } else {
                    return true
                }
            }
        }
        return false
    }

    private func isKeyDeferredForWaitingTap(_ key: String, for ctx: CountdownPhoneContext? = nil) -> Bool {
        if localStartInFlightKeys.contains(key) { return true }
        guard let queue = waitingTaps[key], !queue.isEmpty else { return false }
        guard let ctx else { return true }
        guard CountdownEffects.signedIn(ctx) else { return false }
        return queue.contains { tap in
            guard let ownership = tap.ownership else { return true }
            return ownership.matchesSignedIn(ctx)
        }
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

    /// Allocates `lc` values across all waiting taps in runner-wide arrival order, stopping at the
    /// first unready one, so a later tap never gets a lower `lc` than one still in intake. `false`
    /// when a journal lock timeout deferred it while ownership stayed valid.
    @discardableResult
    private func allocateWaitingTapLcsInFIFOOrder() async -> Bool {
        await acquireLcAllocationFence()
        defer { releaseLcAllocationFence() }
        while !isStopped {
            var earliest: (key: String, tap: WaitingTap)?
            for (key, queue) in waitingTaps {
                for tap in queue where !tap.lcAllocationDone {
                    if earliest == nil || tap.id < earliest!.tap.id {
                        earliest = (key, tap)
                    }
                    break
                }
            }
            guard let target = earliest else { return true }
            guard target.tap.ready else { return true }
            switch target.tap.kind {
            case .plainReaction(nil):
                updateWaitingTap(id: target.tap.id, for: target.key) { tap in
                    tap.lcAllocationDone = true
                }
            case .cant, .answer, .plainReaction(.some):
                if let ownership = target.tap.ownership,
                   let accountTag = ownership.accountTag,
                   !accountTag.isEmpty
                {
                    let lc = await facts.allocateTapLc(for: accountTag, expectedOwnership: ownership)
                    if let lc {
                        updateWaitingTap(id: target.tap.id, for: target.key) { tap in
                            tap.preallocatedLc = lc
                            tap.lcAllocationDone = true
                        }
                    } else {
                        // Still this account (a lock timeout, say): the tap stays queued for retry
                        // instead of being dropped.
                        let latestFacts = await facts.snapshot()
                        if ownership.matchesSignedIn(latestFacts) {
                            deferredLockTimeoutThisPass = true
                            scheduleLockTimeoutRetry()
                            return false
                        }
                        updateWaitingTap(id: target.tap.id, for: target.key) { tap in
                            tap.lcAllocationDone = true
                        }
                    }
                } else {
                    updateWaitingTap(id: target.tap.id, for: target.key) { tap in
                        tap.lcAllocationDone = true
                    }
                }
            }
        }
        return true
    }

    private enum CantPublishResult {
        case published(CantPostPublishWork)
        case dropped
        case retryLater
    }

    private enum TapPublishResult {
        case published
        case dropped
        case retryLater
    }

    @discardableResult
    private func drainReadyWaitingTaps(awaitCantStopEffects: Bool = false) async -> [Int: Task<Void, Never>] {
        var allSpawnedCantTasks: [Int: Task<Void, Never>] = [:]
        var deferredKeysThisDrain: Set<String> = []
        var lcAllocationDeferredThisDrain = false
        while !isStopped {
            if !lcAllocationDeferredThisDrain {
                let allocated = await allocateWaitingTapLcsInFIFOOrder()
                if !allocated {
                    lcAllocationDeferredThisDrain = true
                }
            }
            let readyKeys = waitingTaps.keys.sorted().filter { key in
                !deferredKeysThisDrain.contains(key)
                    && !localStartInFlightKeys.contains(key)
                    && !drainingWaitingTapKeys.contains(key)
                    && waitingTaps[key]?.first?.ready == true
                    && waitingTaps[key]?.first?.lcAllocationDone == true
            }
            guard !readyKeys.isEmpty else { return allSpawnedCantTasks }
            for key in readyKeys {
                guard !isStopped, !deferredKeysThisDrain.contains(key), !localStartInFlightKeys.contains(key), !drainingWaitingTapKeys.contains(key) else { continue }
                var pendingFastRedrawOwnership: OpOwnership? = nil
                var needsPlainReactionRemoveFirst = false
                var keyCantTasksToAwait: [Task<Void, Never>] = []
                do {
                    drainingWaitingTapKeys.insert(key)
                    defer { drainingWaitingTapKeys.remove(key) }
                    // The head leaves the queue only after its journal publication, so no tap jumps
                    // ahead of an unpublished one. Can't's stop effects run after that, and after
                    // `drainingWaitingTapKeys` is released, so a stalled one never blocks a newer
                    // Can't.
                    drainKeyLoop: while !isStopped, !localStartInFlightKeys.contains(key) {
                        if !lcAllocationDeferredThisDrain {
                            let allocated = await allocateWaitingTapLcsInFIFOOrder()
                            if !allocated {
                                lcAllocationDeferredThisDrain = true
                            }
                        }
                        guard !isStopped, !localStartInFlightKeys.contains(key),
                              let currentTap = waitingTaps[key]?.first,
                              currentTap.ready,
                              currentTap.lcAllocationDone
                        else { break drainKeyLoop }
                        switch currentTap.kind {
                        case .cant:
                            pendingFastRedrawOwnership = nil
                            var postPublishWork: CantPostPublishWork? = nil
                            if let tapLc = currentTap.preallocatedLc {
                                let result = await publishCant(
                                    tapID: currentTap.id,
                                    key: key, fromRow: currentTap.fromRow, notificationID: currentTap.notificationID,
                                    priorFired: currentTap.fired, priorRang: currentTap.rang,
                                    momentServerMs: currentTap.momentServerMs, tappedWallMs: currentTap.tappedWallMs,
                                    preallocatedLc: tapLc,
                                    expectedAccountTag: currentTap.expectedAccountTag,
                                    unreadTarget: currentTap.unreadTarget,
                                    expectedOwnership: currentTap.ownership
                                )
                                switch result {
                                case .published(let work):
                                    postPublishWork = work
                                case .dropped:
                                    postPublishWork = nil
                                case .retryLater:
                                    deferredKeysThisDrain.insert(key)
                                    deferredLockTimeoutThisPass = true
                                    scheduleLockTimeoutRetry()
                                    break drainKeyLoop
                                }
                            }
                            removeWaitingTap(id: currentTap.id, for: key)
                            if let postPublishWork {
                                let stopTask = spawnCantStopEffectsTask(
                                    postPublishWork,
                                    schedulePassOnFinish: !awaitCantStopEffects
                                )
                                allSpawnedCantTasks[postPublishWork.tapID] = stopTask
                                if awaitCantStopEffects {
                                    keyCantTasksToAwait.append(stopTask)
                                    break drainKeyLoop
                                }
                            }
                        case .answer(let answer):
                            if let tapLc = currentTap.preallocatedLc {
                                let outcome = await takeAnswerAppend(
                                    answer, for: key, fromRow: currentTap.fromRow, notificationID: currentTap.notificationID,
                                    momentServerMs: currentTap.momentServerMs, tappedWallMs: currentTap.tappedWallMs,
                                    preallocatedLc: tapLc,
                                    expectedAccountTag: currentTap.expectedAccountTag,
                                    unreadTarget: currentTap.unreadTarget,
                                    expectedOwnership: currentTap.ownership
                                )
                                switch outcome {
                                case .published:
                                    updateWaitingTap(id: currentTap.id, for: key) { $0.publishedToJournal = true }
                                    pendingFastRedrawOwnership = currentTap.ownership
                                case .dropped:
                                    break
                                case .retryLater:
                                    deferredKeysThisDrain.insert(key)
                                    deferredLockTimeoutThisPass = true
                                    scheduleLockTimeoutRetry()
                                    break drainKeyLoop
                                }
                            }
                            removeWaitingTap(id: currentTap.id, for: key)
                        case .plainReaction(let payload):
                            if let payload {
                                if let tapLc = currentTap.preallocatedLc {
                                    let outcome = await takePlainReactionAppend(
                                        payload, for: key,
                                        momentServerMs: currentTap.momentServerMs, tappedWallMs: currentTap.tappedWallMs,
                                        preallocatedLc: tapLc,
                                        expectedOwnership: currentTap.ownership
                                    )
                                    switch outcome {
                                    case .published:
                                        updateWaitingTap(id: currentTap.id, for: key) { $0.publishedToJournal = true }
                                        needsPlainReactionRemoveFirst = true
                                        pendingFastRedrawOwnership = currentTap.ownership
                                    case .dropped:
                                        break
                                    case .retryLater:
                                        deferredKeysThisDrain.insert(key)
                                        deferredLockTimeoutThisPass = true
                                        scheduleLockTimeoutRetry()
                                        break drainKeyLoop
                                    }
                                }
                                removeWaitingTap(id: currentTap.id, for: key)
                            } else {
                                pendingFastRedrawOwnership = nil
                                removeWaitingTap(id: currentTap.id, for: key)
                                await takeLegacyPlainReaction(for: key, expectedOwnership: currentTap.ownership)
                            }
                        }
                    }
                }
                for stopTask in keyCantTasksToAwait {
                    await withTaskCancellationHandler {
                        await stopTask.value
                    } onCancel: {
                        stopTask.cancel()
                    }
                }
                if needsPlainReactionRemoveFirst, !isStopped {
                    await removeFirst(keys: [key], reach: .pending)
                }
                // Cosmetic, so only after `drainingWaitingTapKeys` is released and with no newer
                // tap: a later Can't never waits behind it.
                if let redrawOwnership = pendingFastRedrawOwnership, !isStopped, (waitingTaps[key]?.isEmpty ?? true) {
                    await syncRecordAndFastRedraw(for: key, ownership: redrawOwnership)
                }
            }
        }
        return allSpawnedCantTasks
    }

    private func spawnCantStopEffectsTask(
        _ work: CantPostPublishWork,
        schedulePassOnFinish: Bool
    ) -> Task<Void, Never> {
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.runCantStopEffectsTask(work, schedulePassOnFinish: schedulePassOnFinish)
        }
        inFlightCantStopTasks[work.tapID] = task
        return task
    }

    private func runCantStopEffectsTask(_ work: CantPostPublishWork, schedulePassOnFinish: Bool) async {
        defer {
            inFlightCantStopTasks.removeValue(forKey: work.tapID)
        }
        guard !isStopped, !Task.isCancelled else { return }
        await finishCantStopEffects(work)
        if schedulePassOnFinish, !isStopped, !Task.isCancelled {
            schedulePass()
        }
    }

    /// Can't's stop effects: every lock-free card end at once, then the stop's intents under the
    /// lock or its deadline, then the record. Runs outside `drainingWaitingTapKeys`, so a stalled
    /// end never blocks a later Can't.
    private func finishCantStopEffects(_ work: CantPostPublishWork) async {
        guard !isStopped else { return }
        if !work.stopEndTargets.isEmpty {
            emit(Signposts.messagesCountdownActivityEnd, rule: CountdownEffectsRule.cantEndsCardsFirst)
            let kit = activityKit
            await withTaskGroup(of: Void.self) { group in
                for target in work.stopEndTargets {
                    group.addTask {
                        try? await kit.end(cardID: target.id, timestampSeconds: target.stamp)
                    }
                }
                await group.waitForAll()
            }
            guard !isStopped else { return }
        }
        await runStopFastPath(key: work.key, stopLc: work.stopLc, ownership: work.ownership)
        guard !isStopped else { return }
        await rewriteRecordIfPresent(for: work.key, ownership: work.ownership)
    }

    private func cantFirstRemoval(
        for key: String,
        ownership: OpOwnership,
        invokeDebugHook: Bool = false
    ) async -> (fired: Bool, rang: Bool) {
        let snap = await captureSnapshot()
        guard ownership.matchesSignedIn(snap.ctx) else { return (false, false) }
        #if DEBUG
        if invokeDebugHook, let hook = beforeCantFirstRemovalHook {
            await hook(key)
        }
        #endif
        guard let input = snap.inputsByKey[key] else { return (false, false) }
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

    /// Can't, in order: the lock-free first removal; the durable stop (`stop_lc` and `stop_mark`,
    /// leaving `rem`, so a crash before the append consumes an armed reminder on relaunch); the
    /// `.tap(.out)` journal entry; the reminder's result. Returns the stop work to run once the
    /// FIFO queue is released.
    private func publishCant(
        tapID: Int,
        key: String,
        fromRow: Bool,
        notificationID: String?,
        priorFired: Bool,
        priorRang: Bool,
        momentServerMs: UInt64?,
        tappedWallMs: UInt64,
        preallocatedLc: Int64,
        expectedAccountTag: String? = nil,
        unreadTarget: CountdownUnreadTarget? = nil,
        expectedOwnership: OpOwnership? = nil
    ) async -> CantPublishResult {
        let snap = await captureSnapshot()
        guard CountdownEffects.signedIn(snap.ctx),
              let accountTag = snap.ctx.signedInAccountTag, !accountTag.isEmpty
        else { return .dropped }
        let ownership = expectedOwnership ?? OpOwnership(snap.ctx)
        guard ownership.matchesSignedIn(snap.ctx) else { return .dropped }
        if let expectedAccountTag {
            guard CountdownActivityRecord.matchesAccountTag(accountTag, cardAccountTag: expectedAccountTag) else { return .dropped }
        }
        let input = snap.input(for: key)
        let second = await cantFirstRemoval(for: key, ownership: ownership)
        guard !isStopped else { return .dropped }

        let freshSnap = await captureSnapshot()
        guard !isStopped, ownership.matchesSignedIn(freshSnap.ctx) else { return .dropped }
        let freshInput = freshSnap.inputsByKey[key] ?? input
        let ownCardIDs = CountdownEffects.cardsForSignedInAccount(freshInput, freshSnap.ctx).map(\.id)
        let ownDeliveredRow = freshInput.deliveredRow.map {
            $0.accountTag == nil || $0.accountTag == freshSnap.ctx.signedInAccountTag
        } ?? false
        let firedNow = priorFired || second.fired || CountdownEffects.firedEvidence(freshInput, freshSnap.ctx)
        // Only the countdown reminder's own row counts as having rung, never the incoming message's
        // notification.
        let rangNow = fromRow || priorRang || second.rang || ownDeliveredRow

        let tapLc = preallocatedLc
        guard !isStopped else { return .dropped }

        // 1. The durable stop, before the journal append. `local.rem` stays as it is until the
        //    append succeeds.
        var persistedLocal: CountdownLocalState?
        do {
            await acquireKeyStateFence(for: key)
            defer { releaseKeyStateFence(for: key) }
            let latestFacts = await facts.snapshot()
            if !isStopped, ownership.matchesSignedIn(latestFacts) {
                var local = latestFacts.localByKey[key] ?? freshInput.local
                if (local.stopLc ?? Int64.min) <= tapLc {
                    local.stopLc = tapLc
                    local.stopMark = true
                    local.stopRemoveOpen = true
                    for id in ownCardIDs {
                        if !local.stopEndOpen.contains(id) { local.stopEndOpen.append(id) }
                        if !local.endingCardIDs.contains(id) { local.endingCardIDs.append(id) }
                    }
                    await facts.saveLocalState(
                        local, for: key, accountTag: latestFacts.signedInAccountTag,
                        expectedGeneration: latestFacts.effectsGeneration
                    )
                    persistedLocal = local
                }
            }
        }
        guard !isStopped, let persistedLocal else { return .dropped }

        #if DEBUG
        if let hook = beforeCantJournalAppendHook {
            await hook(key, tapLc)
        }
        guard !isStopped else { return .dropped }
        #endif

        // Ownership again, right before the append: a sign-out or switch meanwhile must not
        // recreate the old account's bucket.
        let preAppendFacts = await facts.snapshot()
        guard !isStopped, ownership.matchesSignedIn(preAppendFacts) else { return .dropped }

        // 2. The journal entry carries the removal evidence in the same publish; then the
        //    completion marker and the result go to SQLite.
        let foldHeld = freshInput.fold?.held == true
        let removalEvidence = CountdownCantReminderRemoval(fired: firedNow, rang: rangNow)
        guard let appended = await facts.appendJournalTap(
            accountTag: accountTag,
            key: key,
            answer: .out,
            momentServerMs: momentServerMs,
            fromRow: fromRow,
            postEnd: false,
            unread: !foldHeld,
            unreadTarget: foldHeld ? nil : unreadTarget,
            tappedWallMs: tappedWallMs,
            preallocatedLc: tapLc,
            plainReaction: nil,
            cantReminderRemoval: removalEvidence,
            expectedOwnership: ownership
        ) else {
            let postFailFacts = await facts.snapshot()
            return (!isStopped && ownership.matchesSignedIn(postFailFacts)) ? .retryLater : .dropped
        }
        updateWaitingTap(id: tapID, for: key) { $0.publishedToJournal = true }
        if let notificationID, !notificationID.isEmpty {
            incomingNotificationIDByLc[appended.lc] = notificationID
        }
        guard !isStopped else { return .dropped }

        #if DEBUG
        if let hook = beforeCantReminderResultHook {
            await hook(key, appended.lc)
        }
        guard !isStopped else { return .dropped }
        #endif

        await mutateLocalState(for: key, ownership: ownership, onlyIfChanged: true) { current in
            guard (current.cantRemAppliedLc ?? Int64.min) < appended.lc else { return }
            CountdownEffects.recordResult(&current, result: .removed(.fired, fired: firedNow, rang: rangNow), byOp: false)
            current.cantRemAppliedLc = appended.lc
        }
        guard !isStopped else { return .dropped }

        var stoppedInput = freshInput; stoppedInput.local = persistedLocal
        let stopEnds = CountdownEffects.desired(
            stoppedInput, freshSnap.ctx, totalLiveCards: freshSnap.totalLiveCards, config
        ).ends.filter { $0.rule == CountdownEffectsRule.cardWrongAccountOrStop }
        let targets: [CantPostPublishWork.CardEndTarget] = stopEnds.map {
            CantPostPublishWork.CardEndTarget(id: $0.id, stamp: endStamp(for: $0.id, in: freshSnap.liveCards))
        }
        return .published(CantPostPublishWork(
            tapID: tapID,
            key: key,
            stopLc: appended.lc,
            ownership: ownership,
            stopEndTargets: targets
        ))
    }

    private func takeAnswerAppend(
        _ answer: CountdownAnswer?,
        for key: String,
        fromRow: Bool,
        notificationID: String?,
        momentServerMs: UInt64?,
        tappedWallMs: UInt64,
        preallocatedLc: Int64,
        expectedAccountTag: String? = nil,
        unreadTarget: CountdownUnreadTarget? = nil,
        expectedOwnership: OpOwnership? = nil
    ) async -> TapPublishResult {
        let preSnap = await captureSnapshot()
        let ownership = expectedOwnership ?? OpOwnership(preSnap.ctx)
        guard ownership.matchesSignedIn(preSnap.ctx),
              let accountTag = preSnap.ctx.signedInAccountTag, !accountTag.isEmpty
        else { return .dropped }
        if let expectedAccountTag {
            guard CountdownActivityRecord.matchesAccountTag(accountTag, cardAccountTag: expectedAccountTag) else { return .dropped }
        }
        let fromNotification = fromRow || (notificationID != nil)
        emitEvent(Signposts.messagesCountdownAnswer, fromNotification ? "notification" : "app")
        let fold = preSnap.inputsByKey[key]?.fold
        let foldHeld = fold?.held == true
        let postEnd = answer == nil
            && foldHeld
            && fold?.state == .running
            && (momentServerMs.map { $0 >= (fold?.endServerMs ?? UInt64.max) } ?? false)
        guard let appended = await facts.appendJournalTap(
            accountTag: accountTag,
            key: key,
            answer: CountdownJournalAnswer(answer),
            momentServerMs: momentServerMs,
            fromRow: fromRow,
            postEnd: postEnd,
            unread: !foldHeld,
            unreadTarget: foldHeld ? nil : unreadTarget,
            tappedWallMs: tappedWallMs,
            preallocatedLc: preallocatedLc,
            plainReaction: nil,
            expectedOwnership: ownership
        ) else {
            let postFailFacts = await facts.snapshot()
            return (!isStopped && ownership.matchesSignedIn(postFailFacts)) ? .retryLater : .dropped
        }
        if let notificationID, !notificationID.isEmpty {
            incomingNotificationIDByLc[appended.lc] = notificationID
        }
        return .published
    }

    private func takePlainReactionAppend(
        _ payload: CountdownPlainReactionPayload,
        for key: String,
        momentServerMs: UInt64?,
        tappedWallMs: UInt64,
        preallocatedLc: Int64,
        expectedOwnership: OpOwnership? = nil
    ) async -> TapPublishResult {
        let preSnap = await captureSnapshot()
        let ownership = expectedOwnership ?? OpOwnership(preSnap.ctx)
        guard ownership.matchesSignedIn(preSnap.ctx),
              let accountTag = preSnap.ctx.signedInAccountTag, !accountTag.isEmpty
        else { return .dropped }
        let fold = preSnap.inputsByKey[key]?.fold
        let foldHeld = fold?.held == true
        let postEnd = foldHeld
            && fold?.state == .running
            && (momentServerMs.map { $0 >= (fold?.endServerMs ?? UInt64.max) } ?? false)
        let appended = await facts.appendJournalTap(
            accountTag: accountTag,
            key: key,
            answer: .none,
            momentServerMs: momentServerMs,
            fromRow: false,
            postEnd: postEnd,
            unread: !foldHeld,
            unreadTarget: nil,
            tappedWallMs: tappedWallMs,
            preallocatedLc: preallocatedLc,
            plainReaction: payload,
            expectedOwnership: ownership
        )
        if appended != nil {
            return .published
        }
        let postFailFacts = await facts.snapshot()
        return (!isStopped && ownership.matchesSignedIn(postFailFacts)) ? .retryLater : .dropped
    }

    private func takeLegacyPlainReaction(for key: String, expectedOwnership: OpOwnership? = nil) async {
        if let expectedOwnership {
            let checkFacts = await facts.snapshot()
            guard expectedOwnership.matchesSignedIn(checkFacts) else { return }
        }
        await removeFirst(keys: [key], reach: .pending)
        await syncRecordAndFastRedraw(for: key, ownership: expectedOwnership)
    }

    private func runStopFastPath(key: String, stopLc: Int64, ownership: OpOwnership) async {
        guard !isStopped else { return }
        let checkFacts = await facts.snapshot()
        guard checkFacts.localByKey[key]?.stopLc == stopLc else { return }
        let lockKey = CountdownEffectLock.lockKey(accountTag: ownership.accountTag ?? "", key: key)
        do {
            try await lock.withLock(key: lockKey, deadlineMs: config.stopFastPathDeadlineMs) {
                await self.closeStopIntentsUnderLock(key: key, stopLc: stopLc, ownership: ownership)
            }
        } catch CountdownEffectLock.Failure.timedOut, CountdownEffectLock.Failure.lockUnavailable {
            await stopWithoutLock(key: key, stopLc: stopLc, ownership: ownership)
        } catch {}
    }

    private func closeStopIntentsUnderLock(key: String, stopLc: Int64, ownership: OpOwnership) async {
        // Clear this key's guard ids from the lock-free removal, so an add that lands with the same
        // id before the lock is taken is not masked.
        removedPendingIDsThisPass = removedPendingIDsThisPass.filter { CountdownEffects.parseReminderID($0)?.key != key }
        removedDeliveredIDsThisPass = removedDeliveredIDsThisPass.filter { CountdownEffects.parseReminderID($0)?.key != key }
        for _ in 0..<CountdownChoices.maxStopFastPathSteps {
            guard !isStopped else { return }
            let snap = await captureSnapshot()
            guard !isStopped,
                  ownership.matchesSignedIn(snap.ctx),
                  let input = snap.inputsByKey[key],
                  input.local.stopLc == stopLc
            else { return }
            if let work = CountdownEffects.effectWork(input, snap.ctx, totalLiveCards: snap.totalLiveCards, config, scope: .stop, reach: .pending) {
                switch work {
                case .begin(let op, let rule):
                    await executeOpBodyUnderLock(
                        op, rule: rule, key: key, snapshot: snap, ownership: ownership, stopLc: stopLc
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
                await mutateLocalState(for: key, ownership: ownership, requiredStopLc: stopLc, onlyIfChanged: true) { current in
                    current.stopRemoveOpen = false
                    current.stopEndOpen.removeAll { !liveIDs.contains($0) }
                }
            }
            return
        }
    }

    /// The stop at its lock deadline: removes and ends without the lock.
    private func stopWithoutLock(key: String, stopLc: Int64, ownership: OpOwnership) async {
        // Clear this key's guard ids from earlier lock-free removals, so a racing add with the same
        // id is not masked.
        removedPendingIDsThisPass = removedPendingIDsThisPass.filter { CountdownEffects.parseReminderID($0)?.key != key }
        removedDeliveredIDsThisPass = removedDeliveredIDsThisPass.filter { CountdownEffects.parseReminderID($0)?.key != key }
        stopLoop: for _ in 0..<CountdownChoices.maxStopFastPathSteps {
            guard !isStopped else { return }
            let snap = await captureSnapshot()
            guard !isStopped,
                  ownership.matchesSignedIn(snap.ctx),
                  let input = snap.inputsByKey[key],
                  input.local.stopLc == stopLc,
                  let work = CountdownEffects.effectWork(input, snap.ctx, totalLiveCards: snap.totalLiveCards, config, scope: .stop, reach: .owned)
            else { break }
            switch work {
            case .now(let atOnce):
                let removed = await removeAtOnce(atOnce, input: input, ctx: snap.ctx, record: true, emitSignpost: true)
                if removed {
                    await mutateLocalState(for: key, ownership: ownership, requiredStopLc: stopLc, onlyIfChanged: true) { current in
                        current.stopRemoveOpen = false
                    }
                }
            case .begin(.cardEnd(_, let cardID, _), _):
                let endSucceeded: Bool
                do {
                    try await activityKit.end(cardID: cardID, timestampSeconds: endStamp(for: cardID, in: snap.liveCards))
                    endSucceeded = true
                } catch {
                    endSucceeded = false
                }
                if endSucceeded {
                    await mutateLocalState(for: key, ownership: ownership, requiredStopLc: stopLc, onlyIfChanged: true) { current in
                        Self.clearCardTracking(cardID, in: &current, clearStopEnd: true)
                    }
                } else {
                    break stopLoop
                }
            default: break stopLoop
            }
        }
        guard !isStopped else { return }
        let finalSnap = await captureSnapshot()
        guard !isStopped, ownership.matchesSignedIn(finalSnap.ctx),
              let input = finalSnap.inputsByKey[key], input.local.stopLc == stopLc
        else { return }
        if input.local.stopRemoveOpen || !input.local.stopEndOpen.isEmpty {
            let liveIDs = Set(input.liveCards.map(\.id))
            let hasRemToRemove = CountdownEffects.removalWouldTake(input) || input.deliveredRow != nil
            await mutateLocalState(for: key, ownership: ownership, requiredStopLc: stopLc, onlyIfChanged: true) { current in
                if !hasRemToRemove { current.stopRemoveOpen = false }
                current.stopEndOpen.removeAll { !liveIDs.contains($0) }
            }
        }
        emit(Signposts.messagesCountdownStop, rule: CountdownEffectsRule.stopDeadline)
    }

    private func removeFirst(keys: [String]?, reach: CountdownReach) async {
        var currentSnap = await captureSnapshot()
        let targetKeys = keys ?? currentSnap.keys
        for key in targetKeys {
            for _ in 0..<CountdownChoices.maxAtOnceStepsPerKey {
                guard let input = currentSnap.inputsByKey[key],
                      case .now(let atOnce)? = CountdownEffects.effectWork(
                        input, currentSnap.ctx, totalLiveCards: 0, config, scope: .atOnce, reach: reach
                      )
                else { break }
                _ = await removeAtOnce(atOnce, input: input, ctx: currentSnap.ctx, record: true, emitSignpost: true)
                currentSnap = await captureSnapshot()
            }
        }
    }

    @discardableResult
    private func removeAtOnce(
        _ atOnce: CountdownAtOnce, input: CountdownKeyInput, ctx: CountdownPhoneContext, record: Bool, emitSignpost: Bool
    ) async -> Bool {
        let fired = CountdownEffects.firedEvidence(input, ctx)
        let rang = input.deliveredRow.map { $0.accountTag == nil || $0.accountTag == ctx.signedInAccountTag } ?? false
        let targetID = input.pendingRequest?.id
            ?? input.deliveredRow?.id
            ?? ctx.signedInAccountTag.map { CountdownEffects.reminderID(accountTag: $0, key: atOnce.key) }

        let pendingForeign = input.pendingRequest.map { CountdownEffects.isForeignAccount($0.accountTag, ctx) } ?? false
        let deliveredForeign = input.deliveredRow.map { CountdownEffects.isForeignAccount($0.accountTag, ctx) } ?? false
        let touchesOnlyForeign = (atOnce.request || atOnce.row)
            && (!atOnce.request || pendingForeign)
            && (!atOnce.row || deliveredForeign)
        let shouldRecord = record && !touchesOnlyForeign && !(atOnce.why == .notSignedIn && ctx.signedInAccountTag != nil)
        if shouldRecord {
            let ownership = OpOwnership(ctx)
            await waitForDeliveredCleanup()
            await acquireKeyStateFence(for: atOnce.key)
            defer { releaseKeyStateFence(for: atOnce.key) }
            let latestFacts = await facts.snapshot()
            guard ownership.matches(latestFacts), !deliveredCleanupActive else {
                // Ownership moved on, or a delivered-row cleanup started: do not remove a request
                // without recording the result, or the next reconcile could read the missing
                // request as `.consumed`.
                dirty = true
                return false
            }
            markAndRemoveNotifications(
                pendingID: atOnce.request ? targetID : nil,
                deliveredID: atOnce.row ? (input.deliveredRow?.id ?? targetID) : nil
            )
            let before = latestFacts.localByKey[atOnce.key] ?? CountdownLocalState()
            var next = before
            CountdownEffects.recordResult(&next, result: .removed(atOnce.why.readback, fired: fired, rang: rang), byOp: false)
            if next != before {
                let targetTag = ctx.signedInAccountTag ?? latestFacts.signedInAccountTag
                await facts.saveLocalState(
                    next, for: atOnce.key, accountTag: targetTag,
                    expectedGeneration: latestFacts.effectsGeneration
                )
            }
        } else {
            markAndRemoveNotifications(
                pendingID: atOnce.request ? targetID : nil,
                deliveredID: atOnce.row ? (input.deliveredRow?.id ?? targetID) : nil
            )
        }
        if emitSignpost {
            let lockKey = CountdownEffectLock.lockKey(accountTag: ctx.signedInAccountTag ?? "", key: atOnce.key)
            let rule = atOnce.why == .early
                ? (lock.isLocked(key: lockKey) ? CountdownEffectsRule.obsoleteRemovedNoLock : CountdownEffectsRule.obsoleteRemoved)
                : atOnce.why.rule
            emit(Signposts.messagesCountdownAtOnce, rule: rule)
        }
        return true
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
        // Words are checked against the countdown the record shows: its own, or the replacing one
        // while this key's pushed card waits.
        let shownKey = desired.key
        guard ownership.matchesSignedIn(latestFacts),
              let ownFold = latestFacts.foldsByKey[key], ownFold.held,
              let latestFold = latestFacts.foldsByKey[shownKey]
        else { return .droppedHidden }
        if latestFold.isHidden {
            hiddenKeysBox.markHidden(shownKey)
        }
        // Hidden after an unredacted record was built.
        if desired.words == .full && (builtHidden || latestFold.isHidden) {
            return .droppedHidden
        }
        let factsRef = self.facts
        let hiddenBox = self.hiddenKeysBox
        // Hidden state, earlier redaction and `revCounter` are checked inside the transform, so a
        // stale write never overwrites Hide. Disk errors surface, so the pass counts them.
        do {
            // Show Previews is read right before the write and right after it, never with the
            // record lock held (`SharedFileLock` allows no wait on the system). A switch before the
            // write lands nothing; one during it gets the next pass at once, which takes the words
            // off.
            let allows: @Sendable (CountdownNotificationSettings) -> Bool = { now in
                guard desired.words == .full else { return true }
                guard now.showPreviewsAlways || now.showPreviewsWhenUnlocked else { return false }
                return desired.face.map { $0.sensitive == !now.showPreviewsAlways } ?? true
            }
            guard allows(await notifications.settings()) else { return .retryRevisionChanged }
            defer {
                if desired.words == .full {
                    Task { [weak self] in
                        guard let self else { return }
                        if !allows(await self.notifications.settings()) { await self.schedulePass() }
                    }
                }
            }
            guard let written = try await recordStore.updateChecked(precheck: { true }, { revCounter, records -> RecordWriteOutcome in
                if desired.words == .full {
                    if builtHidden || factsRef.isFoldHiddenSync(for: shownKey) || hiddenBox.isHidden(shownKey) {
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
            }) else {
                return .retryRevisionChanged
            }
            return written
        } catch SystemCountdownRecordStore.WriteError.lockTimedOut {
            return .lockTimedOut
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
            guard let desired = CountdownEffects.recordContent(input, snap.ctx, rev: expectedRev + 1) else { return }
            let outcome = await writeRecordAtomically(
                for: key,
                desired: desired,
                expectedRev: expectedRev,
                builtHidden: (input.recordFold ?? fold).isHidden,
                builtRecordRev: input.record?.rev,
                builtRecordWasRedacted: input.record?.words == .redacted,
                ownership: expected
            )
            switch outcome {
            case .wrote, .droppedHidden, .writeFailed: return
            case .lockTimedOut:
                deferredLockTimeoutThisPass = true
                scheduleLockTimeoutRetry()
                return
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
            // A redaction with no held fold to compute from: the stored record loses its words and
            // face in place. It only removes words, so no revision or hidden check can make it
            // wrong.
            if content.words == .redacted, snapshot.inputsByKey[recordKey]?.fold.map({ !$0.held }) ?? true {
                do {
                    try await recordStore.update { revCounter, records in
                        guard let existing = records[recordKey], existing.accountTag == content.accountTag,
                              existing.words == .full
                        else { return }
                        revCounter += 1
                        var redacted = CountdownEffects.redacted(existing)
                        redacted.rev = revCounter
                        records[recordKey] = redacted
                    }
                    failedOpCountsThisPass.removeValue(forKey: .writeRecord(recordKey))
                } catch {
                    failedOpCountsThisPass[.writeRecord(recordKey), default: 0] += 1
                }
                return
            }
            var currentSnap = snapshot
            var desiredContent = content
            var failedWrite = false
            for attempt in 0..<2 {
                if attempt > 0 {
                    currentSnap = await captureSnapshot()
                    guard ownership.matchesSignedIn(currentSnap.ctx),
                          let input = currentSnap.inputsByKey[recordKey],
                          let fold = input.fold, fold.held,
                          let content = CountdownEffects.recordContent(input, currentSnap.ctx, rev: currentSnap.revCounter + 1)
                    else { return }
                    desiredContent = content
                }
                guard let currentInput = currentSnap.inputsByKey[recordKey],
                      let currentFold = currentInput.fold, currentFold.held
                else { return }
                let outcome = await writeRecordAtomically(
                    for: recordKey,
                    desired: desiredContent,
                    expectedRev: currentSnap.revCounter,
                    builtHidden: (currentInput.recordFold ?? currentFold).isHidden,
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
                case .lockTimedOut:
                    deferredLockTimeoutThisPass = true
                    failedOpCountsThisPass[.writeRecord(recordKey)] = CountdownChoices.maxOpFailuresPerPass
                    return
                case .writeFailed:
                    failedWrite = true
                    break
                }
                if failedWrite { break }
            }
            // Counted, so a record store that keeps failing defers to the next trigger instead of
            // spinning.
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
            } catch SystemCountdownRecordStore.WriteError.lockTimedOut {
                deferredLockTimeoutThisPass = true
                failedOpCountsThisPass[.deleteRecord(recordKey)] = CountdownChoices.maxOpFailuresPerPass
                return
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
            let snapStopLc = snapshot.stopLcByKey[key]
            do {
                try await lock.withLock(key: lockKey, deadlineMs: currentOrdinaryEffectLockDeadlineMs) {
                    await self.executeOpBodyUnderLock(
                        op, rule: rule, key: key, snapshot: snapshot, ownership: ownership, stopLc: snapStopLc
                    )
                }
            } catch CountdownEffectLock.Failure.timedOut {
                // Tried again once the other holder lets go.
                lockDeferredKeysThisPass.insert(key)
                deferredLockTimeoutThisPass = true
            } catch CountdownEffectLock.Failure.lockUnavailable {
                lockDeferredKeysThisPass.insert(key)
            } catch {}
        }
    }

    private func executeOpBodyUnderLock(
        _ op: CountdownOpKind, rule: String, key: String, snapshot: PassSnapshot,
        ownership: OpOwnership, stopLc: Int64? = nil
    ) async {
        switch op {
        case .remAdd(let payload):
            await executeRemAddUnderLock(payload, rule: rule, key: key, ownership: ownership, isReplace: false)
        case .remRemove(_, let id, let rb, let stop, let delivered, let andThen):
            await executeRemRemoveUnderLock(
                key: key, id: id, readback: rb, stop: stop, delivered: delivered, andThen: andThen,
                rule: rule, ownership: ownership, stopLc: stopLc
            )
        case .rowRemove(_, let id):
            var freshFacts: CountdownFactsSnapshot
            while true {
                await waitForDeliveredCleanup()
                freshFacts = await facts.snapshot()
                if !deliveredCleanupActive || isStopped { break }
            }
            guard !isStopped, ownership.matches(freshFacts) else { return }
            markAndRemoveNotifications(pendingID: nil, deliveredID: id)
            emit(Signposts.messagesCountdownRowRemove, rule: rule)
        case .cardEnd(_, let cardID, let stop):
            await executeCardEndUnderLock(
                key: key, cardID: cardID, stop: stop, rule: rule, fallbackCards: snapshot.liveCards,
                ownership: ownership, stopLc: stopLc
            )
        case .cardStart:
            await executeCardStartUnderLock(key: key, rule: rule, ownership: ownership)
        case .cardRedraw(_, let cardID, _, _, let fallbackStaleWallMs):
            await executeCardRedrawUnderLock(
                key: key, cardID: cardID, rule: rule, fallbackStaleWallMs: fallbackStaleWallMs, ownership: ownership
            )
        case .cardRetarget(_, let fromKey, let cardID):
            await executeCardRetargetUnderLock(key: key, fromKey: fromKey, cardID: cardID, rule: rule, ownership: ownership)
        }
    }

    /// Moves a replaced countdown's local card to `key`, the one that replaced it: one update of
    /// the same activity (new end, zero off, the pointer `k`), at a fresh verified stamp, never an
    /// end and a start. The card's tracking then moves from `fromKey` to `key`. Pushed cards are
    /// moved by their server (`CountdownEffects.handoff`).
    private func executeCardRetargetUnderLock(
        key: String, fromKey: String, cardID: String, rule: String, ownership: OpOwnership
    ) async {
        defer { inFlightRedrawByCardID.removeValue(forKey: cardID) }
        let freshSnap = await captureSnapshot()
        guard !isStopped, ownership.matchesSignedIn(freshSnap.ctx),
              let input = freshSnap.inputsByKey[key], let card = input.inheritedCard,
              card.id == cardID, card.key == fromKey, card.accountTag == ownership.accountTag, !card.isPushed,
              let fold = input.fold
        else { return }
        let ctx = freshSnap.ctx
        let wallPlus = ctx.wallNowMs.addingReportingOverflow(999)
        let wallSecCeil = Int64(clamping: (wallPlus.overflow ? UInt64.max : wallPlus.partialValue) / 1_000)
        let fresh = wallSecCeil.addingReportingOverflow(config.stampMarginSeconds)
        let verification = fresh.overflow ? Int64.max : fresh.partialValue
        let stamp = max(verification, card.content.stamp == Int64.max ? Int64.max : card.content.stamp + 1)
        let content = CountdownCardContent(
            endServerMs: fold.endServerMs, zero: false, stamp: stamp, shownKey: key == card.startKey ? nil : key
        )
        let stale = CountdownEffects.staleWallMs(ctx, endServerMs: fold.endServerMs) ?? fold.endServerMs
        let recordRev: Int? = freshSnap.records[key].flatMap {
            CountdownActivityRecord.matchesAccountTag($0.accountTag, cardAccountTag: card.accountTag) ? $0.rev : nil
        }
        inFlightRedrawByCardID[cardID] = LastDrawnKey(recordRev: recordRev, stamp: stamp)
        emit(Signposts.messagesCountdownActivityUpdate, rule: rule)
        let readback: CountdownCardSnapshot?
        do {
            readback = try await activityKit.update(cardID: cardID, content: content, staleWallMs: stale, timestampSeconds: stamp)
        } catch {
            failedOpCountsThisPass[.cardRetarget(cardID), default: 0] += 1
            return
        }
        guard !isStopped else { return }
        guard let readback, readback.key == key else {
            // Gone: the ordinary rules take it from here.
            failedOpCountsThisPass[.cardRetarget(cardID), default: 0] += 1
            return
        }
        failedOpCountsThisPass.removeValue(forKey: .cardRetarget(cardID))
        let verified = readback.content.stamp == stamp
        lastDrawnByCardID[cardID] = LastDrawnKey(recordRev: readback.drawn?.rev ?? recordRev, stamp: readback.content.stamp)
        let postSnap = await captureSnapshot()
        guard ownership.matchesSignedIn(postSnap.ctx) else { return }
        let bootSession = postSnap.ctx.bootSession
        let seenLc = postSnap.ctx.nextLc
        // The replaced countdown lets the card go as its own (never "gone"), then the new one takes
        // it as seen and verified.
        await mutateLocalState(for: fromKey, ownership: ownership, onlyIfChanged: true) { current in
            Self.clearCardTracking(cardID, in: &current, clearStopEnd: false)
            current.verifiedCardIDs.removeAll { $0 == cardID }
            current.seenLcByCardID.removeValue(forKey: cardID)
        }
        await mutateLocalState(for: key, ownership: ownership, onlyIfChanged: true) { current in
            if verified, !current.verifiedCardIDs.contains(cardID) { current.verifiedCardIDs.append(cardID) }
            if current.seenBoot != bootSession { current.seenCardIDs = []; current.seenBoot = bootSession }
            if !current.seenCardIDs.contains(cardID) { current.seenCardIDs.append(cardID) }
            if current.seenLcByCardID[cardID] == nil { current.seenLcByCardID[cardID] = seenLc }
        }
    }

    /// Sends content and timestamp of the same stamp, retries when the read-back `w` advances, and
    /// records the last drawn `(recordRev, stamp)` to ignore self-echoes.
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
                // Not converging (ActivityKit dropped the update, or the record could not be read):
                // counted, so the pass settles instead of spinning.
                failedOpCountsThisPass[.cardRedraw(cardID), default: 0] += 1
            }
            return
        }
        redrawPendingCardIDs.insert(cardID)
        failedOpCountsThisPass[.cardRedraw(cardID), default: 0] += 1
    }

    /// Reminder add: fresh snapshot and ownership check, payload, durable intent, the call,
    /// ownership again (undo if switched), read-back, second check.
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
                let markedNow: Bool
                if latestFacts.nseMarksLoaded {
                    markedNow = current.nseMark
                } else if !current.nseMark, let nseFiles, let tag = latestFacts.signedInAccountTag, !tag.isEmpty {
                    let hasMarkOnDisk = await CountdownNSEFiles.offMain {
                        nseFiles.hasMark(accountTag: tag, key: key)
                    }
                    markedNow = hasMarkOnDisk
                } else {
                    markedNow = current.nseMark
                }
                if !current.stopMark, !markedNow, current.rem != .consumed {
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
        if let nseFiles {
            let record = CountdownVerificationRecord(
                accountTag: payload.accountTag,
                key: payload.key,
                conversationID: payload.conversationID,
                senderID: payload.senderAccountID,
                seq: payload.seq,
                fireServerMs: payload.fireServerMs,
                endServerMs: freshFold.endServerMs,
                serverMinusWallMs: CountdownEffects.serverMinusWallMs(freshSnap.ctx) ?? 0
            )
            let wroteVerification = await CountdownNSEFiles.offMain {
                do {
                    try nseFiles.writeVerification(record)
                    return true
                } catch {
                    return false
                }
            }
            guard !isStopped else { return }
            if !wroteVerification {
                _ = await mutateLocalState(for: key, ownership: ownership) { current in
                    CountdownEffects.recordResult(
                        &current,
                        result: .added(pending: false, failed: true, fired: false),
                        byOp: true
                    )
                }
                failedOpCountsThisPass[.remAdd(key), default: 0] += 1
                return
            }
        }
        // The extension writes its removal mark before it takes the lock, so the mark is read under
        // the lock, right before `notifications.add`.
        if let nseFiles {
            let markTag = payload.accountTag
            let markedBeforeAdd = await CountdownNSEFiles.offMain {
                nseFiles.hasMark(accountTag: markTag, key: key)
            }
            guard !isStopped else { return }
            if markedBeforeAdd {
                _ = await mutateLocalState(for: key, ownership: ownership) { current in
                    current.rem = .consumed
                    current.nseMark = true
                }
                emit(Signposts.messagesCountdownAtOnce, rule: CountdownEffectsRule.nseMarkRemoves)
                return
            }
        }
        // Ownership in the same actor turn as the call: no `await` between check and call.
        let preAddFacts = await facts.snapshot()
        guard !isStopped, ownership.matchesSignedIn(preAddFacts) else { return }
        if preAddFacts.localByKey[key]?.nseMark == true {
            _ = await mutateLocalState(for: key, ownership: ownership) { current in
                current.rem = .consumed
                current.nseMark = true
            }
            emit(Signposts.messagesCountdownAtOnce, rule: CountdownEffectsRule.nseMarkRemoves)
            return
        }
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
            // Ownership changed during `notifications.add`: undo a landed request without touching
            // the new account's local state.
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
        if postSnap.inputsByKey[key]?.local.nseMark == true {
            postInput.local.nseMark = true
        }

        if CountdownEffects.isPending(postInput) {
            failedOpCountsThisPass.removeValue(forKey: .remAdd(key))
            let tag = everArmedKeys.insert(key).inserted ? CountdownEffectsRule.armed : CountdownEffectsRule.rearmed
            emit(Signposts.messagesCountdownReminder, rule: tag)
        } else if failed {
            failedOpCountsThisPass[.remAdd(key), default: 0] += 1
        } else {
            emit(Signposts.messagesCountdownReminder, rule: rule)
        }
        if case .now(let atOnce)? = CountdownEffects.effectWork(postInput, postSnap.ctx, totalLiveCards: 0, config, scope: .atOnce, reach: .pending) {
            emit(Signposts.messagesCountdownAtOnce, rule: atOnce.why.afterAddRule)
            await removeAtOnce(atOnce, input: postInput, ctx: postSnap.ctx, record: true, emitSignpost: false)
        }
    }

    private func executeRemRemoveUnderLock(
        key: String, id: String, readback: CountdownReadback, stop: Bool, delivered: Bool,
        andThen: CountdownReminderPayload?, rule: String, ownership: OpOwnership, stopLc: Int64? = nil
    ) async {
        let op: CountdownOpKind = .remRemove(key: key, id: id, readback: readback, stop: stop, delivered: delivered, andThen: andThen)
        let freshSnap = await captureSnapshot()
        guard ownership.matches(freshSnap.ctx) else { return }
        let freshInput = freshSnap.input(for: key)
        if stop {
            guard let stopLc, freshInput.local.stopLc == stopLc else { return }
        }
        let sawFire = CountdownEffects.firedEvidence(freshInput, freshSnap.ctx)
        let remTag = CountdownEffects.parseReminderID(id)?.accountTag
        let isForeignArtifact = CountdownEffects.isForeignAccount(remTag, freshSnap.ctx)
        if !isForeignArtifact {
            let recorded: Bool? = await mutateLocalState(
                for: key, ownership: ownership, requiredStopLc: stop ? stopLc : nil
            ) { current in
                CountdownEffects.recordIntent(&current, op: op, fold: freshInput.fold)
                return true
            }
            guard recorded != nil else {
                dirty = true
                return
            }
        }
        await waitForDeliveredCleanup()
        markAndRemoveNotifications(pendingID: id, deliveredID: delivered ? id : nil)
        emit(Signposts.messagesCountdownReminder, rule: rule)
        guard !isForeignArtifact else { return }

        await waitForDeliveredCleanup()
        let deliveredList = await notifications.deliveredNotifications()
        let postDelivered = deliveredList.contains {
            $0.key == key && !removedDeliveredIDsThisPass.contains($0.id)
                && ($0.accountTag == nil || $0.accountTag == ownership.accountTag)
        }
        // Merge only the removal's result into the current durable state, and close
        // `stopRemoveOpen` only when this op's `stop_lc` still matches.
        let postState: (rem: CountdownRemState, stopMark: Bool)? = await mutateLocalState(
            for: key, ownership: ownership
        ) { current in
            CountdownEffects.recordResult(&current, result: .removed(readback, fired: sawFire, rang: postDelivered), byOp: true)
            if stop, let stopLc, current.stopLc == stopLc {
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
        ownership: OpOwnership, stopLc: Int64? = nil
    ) async {
        let freshSnap = await captureSnapshot()
        guard ownership.matches(freshSnap.ctx) else { return }
        if stop {
            guard let stopLc, freshSnap.input(for: key).local.stopLc == stopLc else { return }
        }
        // A card planned to end here that a move has since given to another countdown is not ended:
        // the next pass decides. Account-wide ends and stops go on.
        let accountWide: Set<String> = [
            CountdownEffectsRule.cardWrongAccountOrStop, CountdownEffectsRule.cardConversationLeft, CountdownEffectsRule.signOutEnd,
        ]
        if !stop, !accountWide.contains(rule),
           let fresh = freshSnap.liveCards.first(where: { $0.id == cardID }), fresh.key != key {
            return
        }
        // A card past zero ends for its sender's later card only while that card is still there.
        if rule == CountdownEffectsRule.cardSuperseded {
            guard let input = freshSnap.inputsByKey[key], input.successorHasCard, input.handoffCardID != cardID else { return }
        }
        let stamp = endStamp(for: cardID, in: freshSnap.liveCards, fallback: fallbackCards)
        let targetCard = freshSnap.liveCards.first(where: { $0.id == cardID })
            ?? fallbackCards.first(where: { $0.id == cardID })
        let isForeignCard = targetCard.map { CountdownEffects.isForeignAccount($0.accountTag, freshSnap.ctx) } ?? false
        if !isForeignCard {
            let recorded: Bool? = await mutateLocalState(
                for: key, ownership: ownership, requiredStopLc: stop ? stopLc : nil, onlyIfChanged: true
            ) { current in
                if !current.endingCardIDs.contains(cardID) { current.endingCardIDs.append(cardID) }
                return true
            }
            guard recorded != nil else {
                if !stop { dirty = true }
                return
            }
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
        await mutateLocalState(for: key, ownership: ownership, onlyIfChanged: true) { current in
            let shouldClearStopEnd = stop && stopLc != nil && current.stopLc == stopLc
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
        // Ownership in the same actor turn as the call: no `await` between check and call.
        let preStartFacts = await facts.snapshot()
        guard !isStopped, ownership.matchesSignedIn(preStartFacts) else { return }
        // The file lock was dropped mid-op: no card now; the saved start intent leaves it owed.
        guard CountdownEffectLock.holdIntact else { return }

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
            // Ownership changed during `activityKit.start`: end the landed card without touching
            // the new account's local state.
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
            // Ownership changed during the verification update: end the landed card without
            // touching the new account's local state.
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
        // The context of this very submission, by the same rule as `makeReminderPayload`, so the
        // pass sees no difference to replace.
        let neutral = CountdownEffects.previewsNever(ctx)
        let redacted = initial.redacted || CountdownEffects.reminderRedacted(fold, ctx)
        return CountdownReminderPayload(
            id: CountdownEffects.reminderID(accountTag: accountTag, key: fold.key),
            key: fold.key,
            accountTag: accountTag,
            fireServerMs: fireServerMs,
            intervalSeconds: Double(intervalMs) / 1_000.0,
            redacted: redacted,
            endServerMs: fold.endServerMs,
            title: neutral ? CountdownWords.countdown : fold.title,
            subtitle: CountdownEffects.reminderSubtitle(fold, redacted: redacted || neutral),
            body: CountdownEffects.reminderBody(fold, redacted: redacted || neutral, neutral: neutral),
            isMine: fold.isMine,
            conversationID: fold.conversationID,
            thread: fold.thread,
            senderAccountID: fold.senderAccountID,
            seq: fold.seq
        )
    }

    // MARK: Small Bookkeeping & Signposts

    private func triggerPass(_ label: String) { emitEvent(Signposts.messagesCountdownPass, label); resetPassGuards(); schedulePass() }
    private func removeOwnedAndSchedule(keys: [String]?) async {
        resetPassGuards()
        // A blocked sender's, or a left or deleted chat's, words leave every card at once, a
        // waiting handoff record included. Callers often name no keys: the facts then say which
        // countdowns are affected.
        if let keys {
            await redactRecordsShowing(Set(keys))
        } else {
            let f = await facts.snapshot()
            await redactRecordsShowing(f.deletedKeys.union(f.blockedKeys).union(f.leftKeys))
        }
        await removeFirst(keys: keys, reach: .owned)
        schedulePass()
    }

    private func acquireLcAllocationFence() async {
        if !lcAllocationFenceHeld {
            lcAllocationFenceHeld = true
            return
        }
        await withCheckedContinuation { cont in
            lcAllocationFenceWaiters.append(cont)
        }
    }

    private func releaseLcAllocationFence() {
        if !lcAllocationFenceWaiters.isEmpty {
            let next = lcAllocationFenceWaiters.removeFirst()
            next.resume()
        } else {
            lcAllocationFenceHeld = false
        }
    }

    private func acquireDeliveredCleanupBarrier() async {
        if !deliveredCleanupActive {
            deliveredCleanupActive = true
            return
        }
        await withCheckedContinuation { cont in
            if !deliveredCleanupActive {
                deliveredCleanupActive = true
                cont.resume()
                return
            }
            deliveredCleanupQueueWaiters.append(cont)
        }
    }

    private func releaseDeliveredCleanupBarrier() {
        if !deliveredCleanupQueueWaiters.isEmpty {
            let next = deliveredCleanupQueueWaiters.removeFirst()
            next.resume()
            return
        }
        deliveredCleanupActive = false
        guard !deliveredCleanupDrainWaiters.isEmpty else { return }
        let waiters = deliveredCleanupDrainWaiters
        deliveredCleanupDrainWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func waitForDeliveredCleanup() async {
        guard deliveredCleanupActive else { return }
        await withCheckedContinuation { cont in
            if !deliveredCleanupActive {
                cont.resume()
                return
            }
            deliveredCleanupDrainWaiters.append(cont)
            #if DEBUG
            onDeliveredCleanupWaiterHook?()
            #endif
        }
    }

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

    /// Re-reads the current durable state under the per-key fence, checks ownership and
    /// `requiredStopLc`, applies one mutation, and saves only if changed: never writes back an old
    /// whole-state snapshot.
    @discardableResult
    private func mutateLocalState<T>(
        for key: String,
        ownership: OpOwnership? = nil,
        accountTagOverride: String? = nil,
        requiredStopLc: Int64? = nil,
        onlyIfChanged: Bool = false,
        requireGoodRead: Bool = false,
        _ mutate: (inout CountdownLocalState) -> T
    ) async -> T? {
        await acquireKeyStateFence(for: key)
        defer { releaseKeyStateFence(for: key) }
        let latestFacts = await facts.snapshot()
        if let ownership, !ownership.matches(latestFacts) { return nil }
        // A failed store read shows no local rows: saving `before` would overwrite the key's real
        // state with a default one.
        if requireGoodRead, latestFacts.storeReadFailed { return nil }
        let before = latestFacts.localByKey[key] ?? CountdownLocalState()
        if let requiredStopLc, before.stopLc != requiredStopLc {
            return nil
        }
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

    private func markAndRemoveNotifications(pendingID: String?, deliveredID: String?) {
        if let id = pendingID, !id.isEmpty { removedPendingIDsThisPass.insert(id); notifications.removePending(identifiers: [id]) }
        if let id = deliveredID, !id.isEmpty { removedDeliveredIDsThisPass.insert(id); notifications.removeDelivered(identifiers: [id]) }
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
        deferredLockTimeoutThisPass = false
        removedPendingIDsThisPass.removeAll()
        removedDeliveredIDsThisPass.removeAll()
        tapCatchUpExhaustedLc = nil
        tapCatchUpResetGeneration &+= 1
        cancelLockTimeoutRetry(resetAttempts: true)
    }

    private func scheduleLockTimeoutRetry() {
        guard !isStopped, !passesAreHeld, lockRetryTask == nil else { return }
        let ladder = CountdownChoices.lockTimeoutRetryBackoff
        guard lockRetryAttempt < ladder.count else { return }
        let delay = ladder[lockRetryAttempt]
        lockRetryAttempt += 1
        lockRetryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            await self.fireLockTimeoutRetry()
        }
    }

    private func cancelLockTimeoutRetry(resetAttempts: Bool) {
        lockRetryTask?.cancel()
        lockRetryTask = nil
        if resetAttempts {
            lockRetryAttempt = 0
        }
    }

    private func fireLockTimeoutRetry() {
        lockRetryTask = nil
        guard !isStopped, !passesAreHeld else { return }
        schedulePass()
    }

    private nonisolated static func isLockTimeoutError(_ error: any Error) -> Bool {
        if let journalError = error as? CountdownIntakeJournal.Failure, journalError == .lockTimedOut {
            return true
        }
        if let effectsError = error as? CountdownAccountEffectsStore.PersistenceError, effectsError == .lockTimedOut {
            return true
        }
        if let recordError = error as? SystemCountdownRecordStore.WriteError, recordError == .lockTimedOut {
            return true
        }
        if let lockError = error as? CountdownEffectLock.Failure, lockError == .timedOut {
            return true
        }
        return false
    }

    private static func workKey(for op: CountdownOpKind) -> String {
        switch op {
        case .remAdd(let p): p.key
        case .remRemove(let key, _, _, _, _, _),
             .rowRemove(let key, _),
             .cardEnd(let key, _, _),
             .cardStart(let key, _, _, _),
             .cardRedraw(let key, _, _, _, _),
             .cardRetarget(let key, _, _): key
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
        case .begin(.cardRetarget(_, _, let id), _): opKey = .cardRetarget(id)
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

    private func deleteNSEFilesForSignOut(signOutTag: String, keepingAccountTag: String?) async {
        guard let nseFiles else { return }
        let isWildcard = CountdownAccountEffectsStore.isWildcardSignOutTag(signOutTag)
        await CountdownNSEFiles.offMain {
            if isWildcard {
                nseFiles.deleteAll(exceptAccountTag: keepingAccountTag)
            } else {
                nseFiles.deleteAll(accountTag: signOutTag)
            }
        }
        nseRecordKnownKeys.removeAll()
        nseRecordKnownTag = nil
    }

    private func sweepNSEFiles(accountTag: String, keeping: Set<String>) async {
        guard let nseFiles else { return }
        await CountdownNSEFiles.offMain {
            nseFiles.sweep(accountTag: accountTag, keeping: keeping)
        }
        // Another account's files, left by a Sign Out that raced the extension: deleted only while
        // this account is still signed in with a good read, and only when older than
        // `nseForeignFileMinAgeMs`, so an account that signed in during this pass never loses a
        // fresh record or mark.
        let latest = await facts.snapshot()
        guard !isStopped, !latest.storeReadFailed, latest.signedInAccountTag == accountTag else { return }
        await CountdownNSEFiles.offMain {
            nseFiles.deleteAll(exceptAccountTag: accountTag, olderThanMs: CountdownChoices.nseForeignFileMinAgeMs)
        }
    }

    private func backfillMissingVerificationRecords(in snap: inout PassSnapshot) async {
        guard let nseFiles,
              CountdownEffects.signedIn(snap.ctx),
              let signedInTag = snap.ctx.signedInAccountTag,
              !signedInTag.isEmpty
        else { return }
        if nseRecordKnownTag != signedInTag {
            nseRecordKnownKeys.removeAll()
            nseRecordKnownTag = signedInTag
        }
        let ownership = OpOwnership(snap.ctx)
        var candidates: [String] = []
        for key in snap.keys {
            guard !nseRecordKnownKeys.contains(key),
                  !isKeyDeferredForWaitingTap(key, for: snap.ctx),
                  !lockDeferredKeysThisPass.contains(key),
                  let input = snap.inputsByKey[key],
                  input.local.rem == .armed,
                  CountdownEffects.isPending(input),
                  let req = input.pendingRequest,
                  req.accountTag == signedInTag,
                  let fold = input.fold,
                  fold.held,
                  !input.local.stopMark,
                  !input.local.nseMark
            else { continue }
            candidates.append(key)
        }
        guard !candidates.isEmpty else { return }

        let candidateKeys = candidates
        let keysMissingRecord = await CountdownNSEFiles.offMain {
            candidateKeys.filter { key in
                nseFiles.verification(accountTag: signedInTag, key: key) == nil
            }
        }
        guard nseRecordKnownTag == signedInTag else { return }
        nseRecordKnownKeys.formUnion(Set(candidateKeys).subtracting(keysMissingRecord))
        guard !keysMissingRecord.isEmpty, !shouldAbortPass() else { return }

        let lockDeadlineMs = currentOrdinaryEffectLockDeadlineMs
        for key in keysMissingRecord {
            guard !shouldAbortPass() else { return }
            let lockKey = CountdownEffectLock.lockKey(accountTag: signedInTag, key: key)
            do {
                let updatedLocal: CountdownLocalState? = try await lock.withLock(
                    key: lockKey,
                    deadlineMs: lockDeadlineMs
                ) {
                    await self.backfillVerificationRecordUnderLock(
                        for: key,
                        accountTag: signedInTag,
                        ownership: ownership,
                        nseFiles: nseFiles
                    )
                }
                if let updatedLocal {
                    snap.inputsByKey[key]?.local = updatedLocal
                    if nseRecordKnownTag == signedInTag { nseRecordKnownKeys.insert(key) }
                }
            } catch CountdownEffectLock.Failure.timedOut {
                lockDeferredKeysThisPass.insert(key)
                deferredLockTimeoutThisPass = true
            } catch CountdownEffectLock.Failure.lockUnavailable {
                lockDeferredKeysThisPass.insert(key)
            } catch {}
        }
    }

    private func backfillVerificationRecordUnderLock(
        for key: String,
        accountTag: String,
        ownership: OpOwnership,
        nseFiles: any CountdownNSEFilesLike
    ) async -> CountdownLocalState? {
        guard !isStopped else { return nil }
        let freshSnap = await captureSnapshot()
        guard !isStopped,
              ownership.matchesSignedIn(freshSnap.ctx),
              let freshInput = freshSnap.inputsByKey[key],
              freshInput.local.rem == .armed,
              CountdownEffects.isPending(freshInput),
              let req = freshInput.pendingRequest,
              req.accountTag == accountTag,
              let freshFold = freshInput.fold,
              freshFold.held,
              !freshInput.local.stopMark,
              !freshInput.local.nseMark
        else { return nil }

        let fireServerMs = freshInput.local.remFireServerMs
            ?? CountdownEffects.fireViewServerMs(req, freshSnap.ctx)
            ?? freshFold.endServerMs
        let record = CountdownVerificationRecord(
            accountTag: accountTag,
            key: key,
            conversationID: freshFold.conversationID,
            senderID: freshFold.senderAccountID,
            seq: freshFold.seq,
            fireServerMs: fireServerMs,
            endServerMs: freshFold.endServerMs,
            serverMinusWallMs: CountdownEffects.serverMinusWallMs(freshSnap.ctx) ?? 0
        )
        let wroteRecord = await CountdownNSEFiles.offMain {
            guard nseFiles.verification(accountTag: accountTag, key: key) == nil,
                  !nseFiles.hasMark(accountTag: accountTag, key: key)
            else { return false }
            do {
                try nseFiles.writeVerification(record)
                return true
            } catch {
                return false
            }
        }
        guard wroteRecord, !isStopped else { return nil }
        return await mutateLocalState(for: key, ownership: ownership, onlyIfChanged: true, requireGoodRead: true) { current in
            if current.verificationEndServerMs == nil || (current.verificationEndServerMs ?? 0) < freshFold.endServerMs {
                current.verificationEndServerMs = freshFold.endServerMs
            }
            return current
        }
    }

    private func rewriteVerificationEnd(
        nseFiles: any CountdownNSEFilesLike,
        accountTag: String,
        key: String,
        newEndServerMs: UInt64,
        fold: CountdownFoldSnapshot?,
        remFireServerMs: UInt64?,
        serverMinusWallMs: Int64?
    ) async -> Bool {
        await CountdownNSEFiles.offMain {
            var record: CountdownVerificationRecord
            if let existing = nseFiles.verification(accountTag: accountTag, key: key) {
                record = existing
                record.endServerMs = newEndServerMs
                if let serverMinusWallMs {
                    record.serverMinusWallMs = serverMinusWallMs
                }
            } else if let fold, fold.held {
                record = CountdownVerificationRecord(
                    accountTag: accountTag,
                    key: key,
                    conversationID: fold.conversationID,
                    senderID: fold.senderAccountID,
                    seq: fold.seq,
                    fireServerMs: remFireServerMs ?? fold.endServerMs,
                    endServerMs: newEndServerMs,
                    serverMinusWallMs: serverMinusWallMs ?? 0
                )
            } else {
                return true
            }
            do {
                try nseFiles.writeVerification(record)
                return true
            } catch {
                return false
            }
        }
    }

    private func emit(_ signpost: StaticString, rule: String) { Self.emitSignpost(signpost, rule: rule, onRuleHit: onRuleHit) }
    private func emitEvent(_ signpost: StaticString, _ label: String) { Signposts.signposter.emitEvent(signpost, "\(label, privacy: .public)") }

    private nonisolated static func emitSignpost(_ signpost: StaticString, rule: String, onRuleHit: (@Sendable (String) -> Void)?) {
        Signposts.signposter.emitEvent(signpost, "\(rule, privacy: .public)")
        onRuleHit?(rule)
    }
}

private final class CountdownBoundedVoidGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var finished = false
    private var finishedByWork = false

    var completedByWork: Bool {
        lock.lock(); defer { lock.unlock() }
        return finishedByWork
    }

    func wait() async {
        await withCheckedContinuation { cont in
            let alreadyDone: Bool = {
                lock.lock(); defer { lock.unlock() }
                if finished { return true }
                continuation = cont
                return false
            }()
            if alreadyDone {
                cont.resume()
            }
        }
    }

    func finish(byWork: Bool) {
        let cont: CheckedContinuation<Void, Never>? = {
            lock.lock(); defer { lock.unlock() }
            guard !finished else { return nil }
            finished = true
            finishedByWork = byWork
            let existing = continuation
            continuation = nil
            return existing
        }()
        cont?.resume()
    }
}
