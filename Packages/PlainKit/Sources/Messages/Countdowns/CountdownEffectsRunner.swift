import Foundation
import MessagesCore
import os
import PerfSignposts

// Serial countdown effects runner and store-facts port (build/l2-design-plan.md §5.2, §5.5;
// docs/research/chat-timer-plan.md §13.3, §13.4, §13.7, §13.9; R5 design (b)).
//
// Runs one non-reentrant pass loop driven by a dirty flag (no fixed sleeps; lead ruling #7),
// while lock-free at-once removals and Can't/tap fast paths act immediately on user events.

/// Result of recording a countdown answer tap in the store / engine (§13.2, §13.7).
public enum CountdownAnswerOutcome: Hashable, Sendable {
    /// Answer was recorded (or queued for send); for In/Late, lifts any older local stop.
    case accepted
    /// Countdown had already passed zero: answer ignored, but a Can't keeps its stop mark (§13.7).
    case ignoredLate
    /// Countdown was not answerable (void, cancelled, left, blocked): ignored and clears a Can't stop.
    case ignoredNotAnswerable
}

/// Snapshot of store-backed countdown facts read at the start of each pass or fast path.
public struct CountdownFactsSnapshot: Hashable, Sendable {
    public var signedInAccountTag: String?
    public var signOutOpenForAccountTag: String?
    public var isForeground: Bool
    public var drainsCompleted: Int
    public var openConversationID: String?
    public var foldsByKey: [String: CountdownFoldSnapshot]
    public var localByKey: [String: CountdownLocalState]

    public init(
        signedInAccountTag: String? = nil,
        signOutOpenForAccountTag: String? = nil,
        isForeground: Bool = true,
        drainsCompleted: Int = 0,
        openConversationID: String? = nil,
        foldsByKey: [String: CountdownFoldSnapshot] = [:],
        localByKey: [String: CountdownLocalState] = [:]
    ) {
        self.signedInAccountTag = signedInAccountTag
        self.signOutOpenForAccountTag = signOutOpenForAccountTag
        self.isForeground = isForeground
        self.drainsCompleted = drainsCompleted
        self.openConversationID = openConversationID
        self.foldsByKey = foldsByKey
        self.localByKey = localByKey
    }
}

/// Store/engine boundary consumed by `CountdownEffectsRunner`. Real conformance lands in step D.
public protocol CountdownFactsSource: Sendable {
    func snapshot() async -> CountdownFactsSnapshot
    func saveLocalState(_ state: CountdownLocalState, for key: String, accountTag: String?) async
    func setSignOutOpen(for accountTag: String) async
    func completeSignOut(for accountTag: String) async
    func recordAnswer(_ answer: CountdownAnswer?, for key: String, fromRow: Bool) async -> CountdownAnswerOutcome
    /// Requests a full queue drain when an unmatched pushed Live Activity arrives (§13.4 row 8).
    func requestCatchUp() async
}

/// Drives the pure `CountdownEffects` decision core against the four effect ports and the per-key
/// effect lock (plan §5.2).
public actor CountdownEffectsRunner {
    private struct WaitingTap: Sendable {
        enum Kind: Sendable {
            case cant
            case answer(CountdownAnswer?)
        }

        var kind: Kind
        var fromRow: Bool
        var fired: Bool
        var rang: Bool
    }

    private enum FailedOpKey: Hashable, Sendable {
        case remAdd(String)
        case cardStart(String)
        case cardEnd(String)
        case cardRedraw(String)
    }

    private struct PassSnapshot: Sendable {
        var ctx: CountdownPhoneContext
        var keys: [String]
        var inputsByKey: [String: CountdownKeyInput]
        var revCounter: Int
        var records: [String: CountdownRecordContent]
        var liveCards: [CountdownCardSnapshot]

        var allInputs: [CountdownKeyInput] {
            keys.compactMap { inputsByKey[$0] }
        }

        var totalLiveCards: Int {
            Set(liveCards.map(\.id)).count
        }
    }

    private let notifications: any NotificationCenterLike
    private let activityKit: any ActivityKitLike
    private let recordStore: any CountdownRecordStoreLike
    private let clock: any CountdownClockLike
    private let lock: CountdownEffectLock
    private let facts: any CountdownFactsSource
    private let config: CountdownEffectsConfig
    private let scheduleBoundaryTimer: Bool
    private let onRuleHit: (@Sendable (String) -> Void)?

    private var dirty = false
    private var isLoopRunning = false
    private var loopTask: Task<Void, Never>?
    private var boundaryTask: Task<Void, Never>?
    private var eventsTask: Task<Void, Never>?

    private var scheduledBoundary: UInt64?
    private var startRefused = false
    private var redrawPendingCardIDs = Set<String>()
    private var everArmedKeys = Set<String>()
    private var catchUpRequestedCardIDs = Set<String>()

    /// R5: keys whose local Live Activity start is currently in flight (intent through verify).
    private var localStartInFlightKeys = Set<String>()
    /// R5: FIFO taps queued behind an in-flight local card start, drained before any queue step.
    private var waitingTaps: [String: [WaitingTap]] = [:]

    /// Runner-tracked awaiting `notifications.add` calls (merged with port queue state).
    private var inFlightAdds: [String: (total: Int, unredacted: Int)] = [:]
    /// Per-pass guards preventing spin loops when async system removals or failures repeat.
    private var removedPendingIDsThisPass = Set<String>()
    private var removedDeliveredIDsThisPass = Set<String>()
    private var failedOpsThisPass = Set<FailedOpKey>()

    private var signOutInterval: OSSignpostIntervalState?

    public init(
        notifications: any NotificationCenterLike,
        activityKit: any ActivityKitLike,
        recordStore: any CountdownRecordStoreLike,
        clock: any CountdownClockLike,
        lock: CountdownEffectLock,
        facts: any CountdownFactsSource,
        config: CountdownEffectsConfig = .default,
        scheduleBoundaryTimer: Bool = true,
        onRuleHit: (@Sendable (String) -> Void)? = nil
    ) {
        self.notifications = notifications
        self.activityKit = activityKit
        self.recordStore = recordStore
        self.clock = clock
        self.lock = lock
        self.facts = facts
        self.config = config
        self.scheduleBoundaryTimer = scheduleBoundaryTimer
        self.onRuleHit = onRuleHit
    }

    // MARK: Inspection Helpers

    public var waitingTapCount: Int {
        waitingTaps.values.reduce(0) { $0 + $1.count }
    }

    public func waitingTapCount(for key: String) -> Int {
        waitingTaps[key]?.count ?? 0
    }

    public func isLocalStartInFlight(for key: String) -> Bool {
        localStartInFlightKeys.contains(key)
    }

    public var scheduledBoundaryServerMs: UInt64? {
        scheduledBoundary
    }

    public var isStartRefused: Bool {
        startRefused
    }

    // MARK: Lifecycle & Loop Control

    /// Starts observing `activityKit.events()` and forwarding each event to `handleActivityEvent`.
    public func startObservingActivityEvents() {
        eventsTask?.cancel()
        let stream = activityKit.events()
        eventsTask = Task { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { return }
                await self.handleActivityEvent(event)
            }
        }
    }

    /// Cancels background tasks (boundary timer, event observer, active pass loop).
    public func stop() {
        boundaryTask?.cancel()
        boundaryTask = nil
        eventsTask?.cancel()
        eventsTask = nil
        loopTask?.cancel()
        loopTask = nil
        isLoopRunning = false
        dirty = false
        if let interval = signOutInterval {
            Signposts.signposter.endInterval(Signposts.messagesCountdownSignOut, interval)
            signOutInterval = nil
        }
    }

    /// Marks the pass dirty and starts the serial non-reentrant loop if idle.
    public func schedulePass() {
        dirty = true
        guard !isLoopRunning else { return }
        isLoopRunning = true
        loopTask = Task {
            await self.runLoop()
        }
    }

    /// Schedules a pass and awaits until the serial loop becomes idle.
    public func runPassAndWait() async {
        schedulePass()
        await waitUntilIdle()
    }

    /// Awaits completion of any currently running pass loop.
    public func waitUntilIdle() async {
        while let task = loopTask {
            await task.value
        }
    }

    // MARK: Trigger Entry Points (plan §5.2 items 1–14)

    /// 1. Launch: marks all live cards for one launch redraw (§13.4 row 4) and schedules recovery.
    public func handleLaunch() async {
        let live = await activityKit.liveActivities()
        for card in live {
            redrawPendingCardIDs.insert(card.id)
        }
        Signposts.signposter.emitEvent(Signposts.messagesCountdownPass, "launch")
        resetPassGuards()
        schedulePass()
    }

    /// 2. Foreground: clears `startRefused` and schedules a pass.
    public func handleForeground() async {
        startRefused = false
        Signposts.signposter.emitEvent(Signposts.messagesCountdownPass, "foreground")
        resetPassGuards()
        schedulePass()
    }

    /// 3. Drained queue / stream entry: runs lock-free at-once removals, then schedules a pass.
    public func handleDrained(keys: [String]? = nil) async {
        resetPassGuards()
        await removeFirst(keys: keys, reach: .pending)
        Signposts.signposter.emitEvent(Signposts.messagesCountdownPass, "drained")
        schedulePass()
    }

    /// 4. Boundary tick: runs a pass for the next zero, grace, settle, lead, or due boundary.
    public func handleBoundary() async {
        Signposts.signposter.emitEvent(Signposts.messagesCountdownPass, "boundary")
        resetPassGuards()
        schedulePass()
    }

    /// 5. Can't tap (bubble, Live Activity button, or delivered notification row; §13.7, R5):
    /// removes pending request and delivered row at once without the lock (`13.7.firstRemoval`,
    /// `record: false`); if a local start is in flight for `key`, buffers in FIFO `waitingTaps`
    /// (`R5.tapWaitsForStart`) and returns; otherwise records the stop, ends every `13.4#8a` card
    /// first (`R5.cantEndsCardsFirst`), runs the stop fast path with lock deadline, and schedules
    /// a pass.
    public func handleCant(key: String, fromRow: Bool = false) async {
        resetPassGuards()
        let first = await cantFirstRemoval(for: key)

        if localStartInFlightKeys.contains(key) || !(waitingTaps[key]?.isEmpty ?? true) {
            waitingTaps[key, default: []].append(
                WaitingTap(kind: .cant, fromRow: fromRow, fired: first.fired, rang: first.rang)
            )
            emitStop(CountdownEffectsRule.tapWaitsForStart)
            dirty = true
            return
        }

        await takeCant(key: key, fromRow: fromRow, priorFired: first.fired, priorRang: first.rang)
        schedulePass()
    }

    /// 6. In / Late / plain-reaction (`nil`) tap (delegates `.out` to `handleCant` to enforce R5).
    public func handleAnswer(_ answer: CountdownAnswer?, for key: String, fromRow: Bool = false) async {
        if answer == .out {
            await handleCant(key: key, fromRow: fromRow)
            return
        }
        resetPassGuards()
        if !(waitingTaps[key]?.isEmpty ?? true) {
            waitingTaps[key, default: []].append(
                WaitingTap(kind: .answer(answer), fromRow: fromRow, fired: false, rang: false)
            )
            emitStop(CountdownEffectsRule.tapWaitsForStart)
            dirty = true
            return
        }
        await takeAnswer(answer, for: key, fromRow: fromRow)
        schedulePass()
    }

    /// 7. Hide / Unhide: removes words at once without lock (`hide.atOnce`), rewrites App Group
    /// record, redraws live cards, and schedules a pass (§13.9, R4).
    public func handleHide(key: String) async {
        resetPassGuards()
        await removeFirst(keys: [key], reach: .hide)
        await syncRecordAndFastRedraw(for: key)
        schedulePass()
    }

    /// 8. Sign-out: durably opens `signOutOpen`, removes pending/delivered at once without lock,
    /// and schedules the cleanup pass (§13.3 Sign-out).
    public func handleSignOut(accountTag: String) async {
        resetPassGuards()
        if signOutInterval == nil {
            signOutInterval = Signposts.signposter.beginInterval(Signposts.messagesCountdownSignOut)
        }
        await facts.setSignOutOpen(for: accountTag)
        await removeFirst(keys: nil, reach: .owned)
        schedulePass()
    }

    /// 9. Block: removes owed reminders/rows at once without lock and schedules a pass (§13.9).
    public func handleBlock(keys: [String]? = nil) async {
        resetPassGuards()
        await removeFirst(keys: keys, reach: .owned)
        schedulePass()
    }

    /// 10. Leave / Removed: removes owed reminders/rows at once without lock and schedules a pass.
    public func handleLeave(keys: [String]? = nil) async {
        resetPassGuards()
        await removeFirst(keys: keys, reach: .owned)
        schedulePass()
    }

    /// 11. Delete Conversation: removes owed reminders/rows at once without lock and schedules a pass.
    public func handleDeleteConversation(keys: [String]? = nil) async {
        resetPassGuards()
        await removeFirst(keys: keys, reach: .owned)
        schedulePass()
    }

    /// 12. Time / server-clock sample change: schedules a pass to refresh offsets and stale dates.
    public func handleTimeChange() async {
        Signposts.signposter.emitEvent(Signposts.messagesCountdownPass, "timeChange")
        resetPassGuards()
        schedulePass()
    }

    /// 13. ActivityKit lifecycle or enablement event: triggers catch-up for unmatched pushed cards
    /// (§13.4 row 8) and schedules a pass (ensuring R5 pushed-card end on first finished pass).
    public func handleActivityEvent(_ event: CountdownActivityEvent) async {
        resetPassGuards()
        switch event {
        case .started(let card):
            let kind = card.isPushed ? "push" : "local"
            Signposts.signposter.emitEvent(Signposts.messagesCountdownActivityStart, "\(kind, privacy: .public)")
            if card.isPushed {
                let fSnap = await facts.snapshot()
                let held = fSnap.foldsByKey[card.key]?.held == true
                if !held, catchUpRequestedCardIDs.insert(card.id).inserted {
                    await facts.requestCatchUp()
                }
            }
        case .stateChanged:
            break
        case .contentUpdated(let card):
            redrawPendingCardIDs.insert(card.id)
        case .enablementChanged(let enabled):
            if enabled { startRefused = false }
        }
        schedulePass()
    }

    /// 14. Chat open: marks `chatOpened = true` for keys in `conversationID` with a delivered row
    /// belonging to the signed-in account, then schedules a pass (§13.3 Delivered rows).
    public func handleChatOpen(conversationID: String) async {
        resetPassGuards()
        let snap = await captureSnapshot()
        for key in snap.keys {
            guard let input = snap.inputsByKey[key],
                  let fold = input.fold,
                  fold.conversationID == conversationID,
                  let row = input.deliveredRow,
                  row.accountTag == nil || row.accountTag == snap.ctx.signedInAccountTag,
                  !input.local.chatOpened
            else { continue }
            var updated = input.local
            updated.chatOpened = true
            await facts.saveLocalState(updated, for: key, accountTag: snap.ctx.signedInAccountTag)
        }
        Signposts.signposter.emitEvent(Signposts.messagesCountdownPass, "chatOpen")
        schedulePass()
    }

    // MARK: Serial Non-Reentrant Pass Loop (plan §5.2 steps 1–6)

    private func runLoop() async {
        while dirty {
            if Task.isCancelled { break }
            dirty = false
            await runOnePass()
        }
        isLoopRunning = false
        loopTask = nil
    }

    private func runOnePass() async {
        // Step 1: drain R5 waiting taps first (never overtaken by a queue step).
        await drainReadyWaitingTaps()

        // Step 2: snapshot phone context, system lists, records, and durable facts.
        var snap = await captureSnapshot()
        let passInterval = Signposts.signposter.beginInterval(
            Signposts.messagesCountdownPass, "\(snap.keys.count, privacy: .public)"
        )
        defer { Signposts.signposter.endInterval(Signposts.messagesCountdownPass, passInterval) }

        // Step 3: reconcile every key against system lists and persist before any call.
        snap = await reconcileAll(snap)

        // Step 4: run scope .first across all keys, then close signOutOpen when clean.
        let maxSteps = max(64, snap.keys.count * 16)
        var stepCount = 0
        while stepCount < maxSteps {
            if Task.isCancelled { return }
            if hasReadyWaitingTaps() {
                dirty = true
                return
            }
            var didWork = false
            for key in snap.keys {
                guard !isKeyDeferredForWaitingTap(key), let input = snap.inputsByKey[key] else { continue }
                guard let work = CountdownEffects.effectWork(
                    input, snap.ctx, totalLiveCards: snap.totalLiveCards, config, scope: .first
                ) else { continue }
                guard !isWorkFailedThisPass(work) else { continue }
                await executeWork(work, key: key, snapshot: snap)
                stepCount += 1
                snap = await reconcileAll(await captureSnapshot())
                didWork = true
                break
            }
            if !didWork { break }
        }

        snap = await closeSignOutIfClean(snap)

        // Step 5: multi-countdown budget/room + scope .pass until quiescent.
        while stepCount < maxSteps {
            if Task.isCancelled { return }
            if hasReadyWaitingTaps() {
                dirty = true
                return
            }

            let allInputs = snap.allInputs
            let allowedReminderKeys = CountdownEffects.reminderBudgetAllowedKeys(allInputs, snap.ctx, config)
            let totalLive = snap.totalLiveCards

            // Room eviction (local cards only; pushed cards never evicted for room).
            if let evict = CountdownEffects.cardRoomEviction(allInputs, snap.ctx, config),
               !isKeyDeferredForWaitingTap(evict.key) {
                let evictWork: CountdownWork = .begin(
                    .cardEnd(key: evict.key, cardID: evict.cardID, stop: false),
                    rule: evict.rule
                )
                if !isWorkFailedThisPass(evictWork) {
                    await executeWork(evictWork, key: evict.key, snapshot: snap)
                    stepCount += 1
                    snap = await reconcileAll(await captureSnapshot())
                    continue
                }
            }

            // Non-start work in deterministic key order.
            var didWork = false
            for key in snap.keys {
                guard !isKeyDeferredForWaitingTap(key), let input = snap.inputsByKey[key] else { continue }
                let inBudget = allowedReminderKeys.contains(key)
                guard let work = CountdownEffects.effectWork(
                    input, snap.ctx, totalLiveCards: totalLive, config, scope: .pass, inReminderBudget: inBudget
                ) else { continue }
                if case .begin(.cardStart, _) = work { continue }
                guard !isWorkFailedThisPass(work) else { continue }
                await executeWork(work, key: key, snapshot: snap)
                stepCount += 1
                snap = await reconcileAll(await captureSnapshot())
                didWork = true
                break
            }
            if didWork { continue }

            // Local card starts in soonest-end order (§13.6 CardStartable).
            let startOrder = CountdownEffects.cardStartOrder(allInputs, snap.ctx, config)
            for key in startOrder {
                guard !isKeyDeferredForWaitingTap(key), let input = snap.inputsByKey[key] else { continue }
                let inBudget = allowedReminderKeys.contains(key)
                guard let work = CountdownEffects.effectWork(
                    input, snap.ctx, totalLiveCards: totalLive, config, scope: .pass, inReminderBudget: inBudget
                ) else { continue }
                guard !isWorkFailedThisPass(work) else { continue }
                await executeWork(work, key: key, snapshot: snap)
                stepCount += 1
                snap = await reconcileAll(await captureSnapshot())
                didWork = true
                break
            }
            if !didWork { break }
        }

        // Step 6: reschedule single boundary task for the earliest future boundary.
        let nextMs = CountdownEffects.nextBoundaryMs(snap.allInputs, snap.ctx, config)
        rescheduleBoundary(nextServerMs: nextMs, currentServerMs: snap.ctx.serverNowMs)
    }

    // MARK: Step Helpers (Snapshot, Reconcile, Sign-Out Close, Boundary)

    private func captureSnapshot() async -> PassSnapshot {
        let factsSnap = await facts.snapshot()
        let notifSettings = await notifications.settings()
        let pendingList = await notifications.pendingRequests()
        let deliveredList = await notifications.deliveredNotifications()
        let portInFlight = await notifications.inFlightNotifications()
        let laEnabled = await activityKit.areActivitiesEnabled()
        let liveCards = await activityKit.liveActivities()
        let (revCounter, records) = await recordStore.readAll()
        let unlocked = await recordStore.isUnlocked()

        let ctx = CountdownPhoneContext(
            signedInAccountTag: factsSnap.signedInAccountTag,
            signOutOpenForAccountTag: factsSnap.signOutOpenForAccountTag,
            serverNowMs: clock.sampledServerNowMs(),
            wallNowMs: clock.wallNowMs(),
            bootSession: clock.bootSession,
            isForeground: factsSnap.isForeground,
            unlocked: unlocked,
            notifAuth: notifSettings.authorizationAllowed,
            laAuth: laEnabled,
            showPreviewsAlways: notifSettings.showPreviewsAlways,
            startRefused: startRefused,
            drainsCompleted: factsSnap.drainsCompleted,
            openConversationID: factsSnap.openConversationID
        )

        var keySet = Set<String>()
        keySet.formUnion(factsSnap.foldsByKey.keys)
        keySet.formUnion(factsSnap.localByKey.keys)
        for req in pendingList { keySet.insert(req.key) }
        for row in deliveredList { keySet.insert(row.key) }
        for card in liveCards { keySet.insert(card.key) }
        keySet.formUnion(records.keys)
        keySet.formUnion(portInFlight.keys)
        keySet.formUnion(inFlightAdds.keys)

        let sortedKeys = keySet.sorted()
        let pendingByKey = Dictionary(grouping: pendingList, by: \.key)
        let deliveredByKey = Dictionary(grouping: deliveredList, by: \.key)
        let cardsByKey = Dictionary(grouping: liveCards, by: \.key)

        var inputsByKey: [String: CountdownKeyInput] = [:]
        inputsByKey.reserveCapacity(sortedKeys.count)

        for key in sortedKeys {
            // Prioritize foreign/legacy requests and rows first so cleanup runs before arming.
            let pending = (pendingByKey[key] ?? []).sorted { lhs, rhs in
                let lhsOwn = lhs.accountTag == ctx.signedInAccountTag && ctx.signedInAccountTag != nil
                let rhsOwn = rhs.accountTag == ctx.signedInAccountTag && ctx.signedInAccountTag != nil
                if lhsOwn != rhsOwn { return !lhsOwn }
                return lhs.id < rhs.id
            }.first

            let delivered = (deliveredByKey[key] ?? [])
                .filter { !removedDeliveredIDsThisPass.contains($0.id) }
                .sorted { lhs, rhs in
                    let lhsOwn = lhs.accountTag == ctx.signedInAccountTag && ctx.signedInAccountTag != nil
                    let rhsOwn = rhs.accountTag == ctx.signedInAccountTag && ctx.signedInAccountTag != nil
                    if lhsOwn != rhsOwn { return !lhsOwn }
                    return lhs.id < rhs.id
                }.first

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
            let cardIDSet = Set(keyCards.map(\.id))
            let keyRedrawPending = redrawPendingCardIDs.intersection(cardIDSet)

            inputsByKey[key] = CountdownKeyInput(
                key: key,
                fold: factsSnap.foldsByKey[key],
                local: factsSnap.localByKey[key] ?? CountdownLocalState(),
                pendingRequest: pending,
                deliveredRow: delivered,
                liveCards: keyCards,
                record: records[key],
                inFlightNotifications: inFlight,
                addCallbackPending: false,
                redrawPendingCardIDs: keyRedrawPending
            )
        }

        // Prune launch-redraw pending IDs for cards no longer live.
        let allLiveIDs = Set(liveCards.map(\.id))
        redrawPendingCardIDs.formIntersection(allLiveIDs)
        catchUpRequestedCardIDs.formIntersection(allLiveIDs)

        return PassSnapshot(
            ctx: ctx,
            keys: sortedKeys,
            inputsByKey: inputsByKey,
            revCounter: revCounter,
            records: records,
            liveCards: liveCards
        )
    }

    private func reconcileAll(_ initial: PassSnapshot) async -> PassSnapshot {
        var snap = initial
        for key in snap.keys {
            guard !isKeyDeferredForWaitingTap(key), var input = snap.inputsByKey[key] else { continue }
            let rec = CountdownEffects.reconciled(input, snap.ctx)
            if rec.changed {
                input.local = rec.local
                snap.inputsByKey[key] = input
                await facts.saveLocalState(rec.local, for: key, accountTag: snap.ctx.signedInAccountTag)
                for rule in rec.rulesHit {
                    if rule == CountdownEffectsRule.consumedReadback {
                        emitReminder(rule)
                    } else if rule == CountdownEffectsRule.cardGoneForBoot {
                        emitActivityEnd(rule)
                    } else {
                        onRuleHit?(rule)
                    }
                }
            }
            // Row 8: trigger a catch-up read once per unmatched pushed card.
            if input.fold?.held != true {
                for card in input.liveCards where card.isPushed {
                    if catchUpRequestedCardIDs.insert(card.id).inserted {
                        await facts.requestCatchUp()
                    }
                }
            }
        }
        return snap
    }

    private func closeSignOutIfClean(_ initial: PassSnapshot) async -> PassSnapshot {
        guard let signOutTag = initial.ctx.signOutOpenForAccountTag, !signOutTag.isEmpty else {
            return initial
        }
        let ctx = initial.ctx
        guard ctx.signedInAccountTag == nil || ctx.signedInAccountTag == signOutTag else {
            return initial
        }

        for input in initial.allInputs {
            if let req = input.pendingRequest,
               CountdownEffects.isPending(input),
               req.accountTag == signOutTag || req.accountTag == nil {
                return initial
            }
            if let row = input.deliveredRow, row.accountTag == signOutTag || row.accountTag == nil {
                return initial
            }
            if input.liveCards.contains(where: { $0.accountTag == signOutTag || $0.accountTag == nil }) {
                return initial
            }
        }

        // Clean: clear App Group records for the signed-out account, close any armed local record,
        // and mark sign-out complete (Reducer.swift signOutFinish).
        let remainingRecords = initial.records.filter { $0.value.accountTag != signOutTag && !$0.value.accountTag.isEmpty }
        if remainingRecords != initial.records {
            await recordStore.write(revCounter: initial.revCounter, records: remainingRecords)
        }
        for key in initial.keys {
            guard let input = initial.inputsByKey[key], input.local.rem == .armed else { continue }
            var updated = input.local
            let fired = CountdownEffects.firedEvidence(input, ctx)
            CountdownEffects.recordResult(&updated, result: .removed(.fired, fired: fired, rang: false), byOp: false)
            if updated != input.local {
                await facts.saveLocalState(updated, for: key, accountTag: signOutTag)
            }
        }

        await facts.completeSignOut(for: signOutTag)
        if let interval = signOutInterval {
            Signposts.signposter.endInterval(Signposts.messagesCountdownSignOut, interval)
            signOutInterval = nil
        } else {
            Signposts.signposter.emitEvent(Signposts.messagesCountdownSignOut, "signOut")
        }
        onRuleHit?("signOut")
        return await reconcileAll(await captureSnapshot())
    }

    private func rescheduleBoundary(nextServerMs: UInt64?, currentServerMs: UInt64?) {
        boundaryTask?.cancel()
        boundaryTask = nil
        scheduledBoundary = nextServerMs
        guard scheduleBoundaryTimer, let nextServerMs, let currentServerMs, nextServerMs > currentServerMs else {
            return
        }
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
            !queue.isEmpty && !localStartInFlightKeys.contains(key)
        }
    }

    private func isKeyDeferredForWaitingTap(_ key: String) -> Bool {
        localStartInFlightKeys.contains(key) || !(waitingTaps[key]?.isEmpty ?? true)
    }

    private func drainReadyWaitingTaps() async {
        while true {
            let readyKeys = waitingTaps.keys.sorted().filter { key in
                !(waitingTaps[key]?.isEmpty ?? true) && !localStartInFlightKeys.contains(key)
            }
            guard !readyKeys.isEmpty else { return }
            for key in readyKeys {
                while !localStartInFlightKeys.contains(key),
                      var queue = waitingTaps[key],
                      !queue.isEmpty {
                    let tap = queue.removeFirst()
                    if queue.isEmpty {
                        waitingTaps.removeValue(forKey: key)
                    } else {
                        waitingTaps[key] = queue
                    }
                    switch tap.kind {
                    case .cant:
                        await takeCant(key: key, fromRow: tap.fromRow, priorFired: tap.fired, priorRang: tap.rang)
                    case .answer(let answer):
                        await takeAnswer(answer, for: key, fromRow: tap.fromRow)
                    }
                }
            }
        }
    }

    /// Can't first removal without the lock (`13.7.firstRemoval`, `record: false`; R1b/G8).
    private func cantFirstRemoval(for key: String) async -> (fired: Bool, rang: Bool) {
        let snap = await captureSnapshot()
        guard let input = snap.inputsByKey[key] else { return (false, false) }
        var stopped = input
        stopped.local.stopMark = true
        let rang = input.deliveredRow != nil
        let fired = CountdownEffects.firedEvidence(input, snap.ctx)
        if case .now(let atOnce)? = CountdownEffects.effectWork(
            stopped, snap.ctx, totalLiveCards: 0, config, scope: .atOnce, reach: .owned
        ) {
            await removeAtOnce(atOnce, input: input, ctx: snap.ctx, record: false, emitSignpost: false)
            emitStop(CountdownEffectsRule.cantFirstRemoval)
            return (fired, rang)
        }
        return (fired, rang)
    }

    private func takeCant(key: String, fromRow: Bool, priorFired: Bool, priorRang: Bool) async {
        let snap = await captureSnapshot()
        guard CountdownEffects.signedIn(snap.ctx) else { return }
        let input = snap.inputsByKey[key] ?? CountdownKeyInput(key: key)
        let second = await cantFirstRemoval(for: key)

        // Refresh after first removal so live cards and durable local state are current.
        let freshSnap = await captureSnapshot()
        let freshInput = freshSnap.inputsByKey[key] ?? input
        let ownCards = CountdownEffects.cardsForSignedInAccount(freshInput, freshSnap.ctx)
        let ownCardIDs = ownCards.map(\.id)

        var local = freshInput.local
        local.stopMark = true
        local.stopRemoveOpen = true
        local.stopEndOpen = ownCardIDs
        for id in ownCardIDs where !local.endingCardIDs.contains(id) {
            local.endingCardIDs.append(id)
        }
        let firedNow = priorFired || second.fired || CountdownEffects.firedEvidence(freshInput, freshSnap.ctx)
        let rangNow = fromRow || priorRang || second.rang || freshInput.deliveredRow != nil
        CountdownEffects.recordResult(&local, result: .removed(.fired, fired: firedNow, rang: rangNow), byOp: false)
        await facts.saveLocalState(local, for: key, accountTag: freshSnap.ctx.signedInAccountTag)

        // Record answer in store/outbox and honor §13.7 rule on ignored stops.
        let outcome = await facts.recordAnswer(.out, for: key, fromRow: fromRow)
        if outcome == .ignoredNotAnswerable {
            local.stopMark = false
            local.stopRemoveOpen = false
            local.stopEndOpen = []
            if fromRow { local.rowAnsweredNothing = true }
            await facts.saveLocalState(local, for: key, accountTag: freshSnap.ctx.signedInAccountTag)
        } else if outcome == .ignoredLate, fromRow {
            local.rowAnsweredNothing = true
            await facts.saveLocalState(local, for: key, accountTag: freshSnap.ctx.signedInAccountTag)
        }

        await rewriteRecordIfPresent(for: key)

        guard local.stopMark else { return }

        // R5 design (b): end every card marked 13.4#8a immediately without the lock.
        var stoppedInput = freshInput
        stoppedInput.local = local
        let d = CountdownEffects.desired(stoppedInput, freshSnap.ctx, totalLiveCards: freshSnap.totalLiveCards, config)
        let stopEnds = d.ends.filter { $0.rule == CountdownEffectsRule.cardWrongAccountOrStop }
        if !stopEnds.isEmpty {
            emitActivityEnd(CountdownEffectsRule.cantEndsCardsFirst)
            for endItem in stopEnds {
                let card = freshSnap.liveCards.first { $0.id == endItem.id }
                let endStamp = card.map { CountdownEffects.endStampSeconds(for: $0, config) } ?? Int64.max
                try? await activityKit.end(cardID: endItem.id, timestampSeconds: endStamp)
            }
        }

        // Fast path under lock with deadline (`stopFastPathDeadlineMs` -> `13.7.stopDeadline`).
        await runStopFastPath(key: key, accountTag: freshSnap.ctx.signedInAccountTag)
    }

    private func takeAnswer(_ answer: CountdownAnswer?, for key: String, fromRow: Bool) async {
        Signposts.signposter.emitEvent(Signposts.messagesCountdownAnswer, fromRow ? "notification" : "app")
        let outcome = await facts.recordAnswer(answer, for: key, fromRow: fromRow)
        let snap = await captureSnapshot()
        guard let input = snap.inputsByKey[key] else { return }
        var local = input.local
        var changed = false
        if answer?.asksForReminder == true, outcome == .accepted, local.stopMark {
            local.stopMark = false
            local.stopRemoveOpen = false
            local.stopEndOpen = []
            changed = true
        }
        if outcome != .accepted, fromRow, !local.rowAnsweredNothing {
            local.rowAnsweredNothing = true
            changed = true
        }
        if changed {
            await facts.saveLocalState(local, for: key, accountTag: snap.ctx.signedInAccountTag)
        }
        await syncRecordAndFastRedraw(for: key)
    }

    private func runStopFastPath(key: String, accountTag: String?) async {
        let lockKey = CountdownEffectLock.lockKey(accountTag: accountTag ?? "", key: key)
        do {
            try await lock.withLock(key: lockKey, deadlineMs: config.stopFastPathDeadlineMs) {
                await self.closeStopIntentsUnderLock(key: key)
            }
        } catch CountdownEffectLock.Failure.timedOut {
            await stopWithoutLock(key: key)
        } catch {
            // Cancelled while waiting; serial pass recovers open stop intents on next run.
        }
    }

    private func closeStopIntentsUnderLock(key: String) async {
        var safety = 0
        while safety < 16 {
            safety += 1
            let snap = await captureSnapshot()
            guard let input = snap.inputsByKey[key] else { return }
            if let work = CountdownEffects.effectWork(
                input, snap.ctx, totalLiveCards: snap.totalLiveCards, config, scope: .stop, reach: .pending
            ) {
                switch work {
                case .begin(let op, let rule):
                    await executeOpBodyUnderLock(op, rule: rule, key: key, snapshot: snap)
                case .now(let atOnce):
                    await removeAtOnce(atOnce, input: input, ctx: snap.ctx, record: true, emitSignpost: true)
                case .writeRecord, .deleteRecord:
                    break
                }
                continue
            }
            // Nothing remaining for stop; close stop intents if still marked open.
            if input.local.stopRemoveOpen || !input.local.stopEndOpen.isEmpty {
                var updated = input.local
                updated.stopRemoveOpen = false
                let liveIDs = Set(input.liveCards.map(\.id))
                updated.stopEndOpen.removeAll { !liveIDs.contains($0) }
                await facts.saveLocalState(updated, for: key, accountTag: snap.ctx.signedInAccountTag)
            }
            return
        }
    }

    /// Stop fast path at its lock deadline (§13.7): removes and ends without the lock (`13.7.stopDeadline`).
    private func stopWithoutLock(key: String) async {
        var safety = 0
        while safety < 16 {
            safety += 1
            let snap = await captureSnapshot()
            guard let input = snap.inputsByKey[key] else { break }
            guard let work = CountdownEffects.effectWork(
                input, snap.ctx, totalLiveCards: snap.totalLiveCards, config, scope: .stop, reach: .owned
            ) else { break }
            switch work {
            case .now(let atOnce):
                await removeAtOnce(atOnce, input: input, ctx: snap.ctx, record: true, emitSignpost: true)
                var updated = input.local
                updated.stopRemoveOpen = false
                await facts.saveLocalState(updated, for: key, accountTag: snap.ctx.signedInAccountTag)
            case .begin(.cardEnd(_, let cardID, _), _):
                let card = snap.liveCards.first { $0.id == cardID }
                let endStamp = card.map { CountdownEffects.endStampSeconds(for: $0, config) } ?? Int64.max
                try? await activityKit.end(cardID: cardID, timestampSeconds: endStamp)
                var updated = input.local
                updated.seenCardIDs.removeAll { $0 == cardID }
                updated.endingCardIDs.removeAll { $0 == cardID }
                updated.stopEndOpen.removeAll { $0 == cardID }
                await facts.saveLocalState(updated, for: key, accountTag: snap.ctx.signedInAccountTag)
            default:
                safety = 16
            }
        }
        let finalSnap = await captureSnapshot()
        if let input = finalSnap.inputsByKey[key], input.local.stopRemoveOpen || !input.local.stopEndOpen.isEmpty {
            var updated = input.local
            updated.stopRemoveOpen = false
            updated.stopEndOpen = []
            await facts.saveLocalState(updated, for: key, accountTag: finalSnap.ctx.signedInAccountTag)
        }
        emitStop(CountdownEffectsRule.stopDeadline)
    }

    private func removeFirst(keys: [String]?, reach: CountdownReach) async {
        let snap = await captureSnapshot()
        let targetKeys = keys ?? snap.keys
        for key in targetKeys {
            var currentSnap = snap
            var safety = 0
            while safety < 4 {
                safety += 1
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
        _ atOnce: CountdownAtOnce,
        input: CountdownKeyInput,
        ctx: CountdownPhoneContext,
        record: Bool,
        emitSignpost: Bool
    ) async {
        let fired = CountdownEffects.firedEvidence(input, ctx)
        let rang = input.deliveredRow != nil
        let targetID = input.pendingRequest?.id
            ?? input.deliveredRow?.id
            ?? ctx.signedInAccountTag.map { CountdownEffects.reminderID(accountTag: $0, key: atOnce.key) }

        if atOnce.request, let id = targetID, !id.isEmpty {
            removedPendingIDsThisPass.insert(id)
            notifications.removePending(identifiers: [id])
        }
        if atOnce.row, let rowID = input.deliveredRow?.id ?? targetID, !rowID.isEmpty {
            removedDeliveredIDsThisPass.insert(rowID)
            notifications.removeDelivered(identifiers: [rowID])
        }
        if record {
            var updated = input.local
            CountdownEffects.recordResult(
                &updated,
                result: .removed(atOnce.why.readback, fired: fired, rang: rang),
                byOp: false
            )
            if updated != input.local {
                await facts.saveLocalState(updated, for: atOnce.key, accountTag: ctx.signedInAccountTag)
            }
        }
        if emitSignpost {
            let lockKey = CountdownEffectLock.lockKey(accountTag: ctx.signedInAccountTag ?? "", key: atOnce.key)
            let rule: String
            if atOnce.why == .early {
                rule = lock.isLocked(key: lockKey)
                    ? CountdownEffectsRule.obsoleteRemovedNoLock
                    : CountdownEffectsRule.obsoleteRemoved
            } else {
                rule = atOnce.why.rule
            }
            emitAtOnce(rule)
        }
    }

    private func rewriteRecordIfPresent(for key: String) async {
        let snap = await captureSnapshot()
        guard let input = snap.inputsByKey[key], let fold = input.fold, fold.held else { return }
        let ownCards = CountdownEffects.cardsForSignedInAccount(input, snap.ctx)
        guard input.record != nil || !ownCards.isEmpty else { return }
        var records = snap.records
        let nextRev = snap.revCounter + 1
        records[key] = CountdownEffects.computeRecord(fold, snap.ctx, rev: nextRev)
        await recordStore.write(revCounter: nextRev, records: records)
    }

    private func syncRecordAndFastRedraw(for key: String) async {
        await rewriteRecordIfPresent(for: key)
        let snap = await captureSnapshot()
        guard let input = snap.inputsByKey[key] else { return }
        let ownCards = CountdownEffects.cardsForSignedInAccount(input, snap.ctx)
        guard !ownCards.isEmpty else { return }

        let lockKey = CountdownEffectLock.lockKey(accountTag: snap.ctx.signedInAccountTag ?? "", key: key)
        do {
            try await lock.withLock(key: lockKey, deadlineMs: config.stopFastPathDeadlineMs) {
                var safety = 0
                while safety < 8 {
                    safety += 1
                    let fresh = await self.captureSnapshot()
                    guard let freshInput = fresh.inputsByKey[key],
                          case .begin(let op, let rule)? = CountdownEffects.effectWork(
                            freshInput, fresh.ctx, totalLiveCards: fresh.totalLiveCards, self.config, scope: .redraw
                          )
                    else { return }
                    await self.executeOpBodyUnderLock(op, rule: rule, key: key, snapshot: fresh)
                }
            }
        } catch {
            // Lock timed out or cancelled: serial pass will redraw on its next iteration.
        }
    }

    // MARK: Work Execution (Lock-Free vs Locked G13 Ops)

    private func executeWork(_ work: CountdownWork, key: String, snapshot: PassSnapshot) async {
        switch work {
        case .now(let atOnce):
            if let input = snapshot.inputsByKey[key] {
                await removeAtOnce(atOnce, input: input, ctx: snapshot.ctx, record: true, emitSignpost: true)
            }
        case .writeRecord(let recordKey, let content):
            let (currentRev, currentRecords) = await recordStore.readAll()
            var nextRecords = currentRecords
            let nextRev = max(currentRev + 1, content.rev)
            var stamped = content
            stamped.rev = nextRev
            nextRecords[recordKey] = stamped
            await recordStore.write(revCounter: nextRev, records: nextRecords)
        case .deleteRecord(let recordKey):
            let (currentRev, currentRecords) = await recordStore.readAll()
            var nextRecords = currentRecords
            if nextRecords.removeValue(forKey: recordKey) != nil {
                await recordStore.write(revCounter: currentRev, records: nextRecords)
            }
        case .begin(let op, let rule):
            let lockAccount = snapshot.ctx.signedInAccountTag ?? snapshot.ctx.signOutOpenForAccountTag ?? ""
            let lockKey = CountdownEffectLock.lockKey(accountTag: lockAccount, key: key)
            do {
                try await lock.withLock(key: lockKey) {
                    await self.executeOpBodyUnderLock(op, rule: rule, key: key, snapshot: snapshot)
                }
            } catch {
                // Task cancelled while waiting for lock.
            }
        }
    }

    private func executeOpBodyUnderLock(
        _ op: CountdownOpKind,
        rule: String,
        key: String,
        snapshot: PassSnapshot
    ) async {
        switch op {
        case .remAdd(let payload):
            await executeRemAddUnderLock(payload, rule: rule, key: key)

        case .remRemove(_, let id, let readback, let stop, let delivered, let andThen):
            await executeRemRemoveUnderLock(
                key: key, id: id, readback: readback, stop: stop, delivered: delivered, andThen: andThen, rule: rule
            )

        case .rowRemove(_, let id):
            removedDeliveredIDsThisPass.insert(id)
            notifications.removeDelivered(identifiers: [id])
            emitRowRemove(rule)

        case .cardEnd(_, let cardID, let stop):
            await executeCardEndUnderLock(key: key, cardID: cardID, stop: stop, rule: rule, fallbackCards: snapshot.liveCards)

        case .cardStart(_, let endServerMs, let staleWallMs, let verificationStamp):
            await executeCardStartUnderLock(
                key: key, endServerMs: endServerMs, staleWallMs: staleWallMs, verificationStamp: verificationStamp, rule: rule
            )

        case .cardRedraw(_, let cardID, let content, let stamp, let staleWallMs):
            redrawPendingCardIDs.remove(cardID)
            emitActivityUpdate(rule)
            do {
                _ = try await activityKit.update(
                    cardID: cardID,
                    content: content,
                    staleWallMs: staleWallMs,
                    timestampSeconds: stamp
                )
            } catch {
                redrawPendingCardIDs.insert(cardID)
                failedOpsThisPass.insert(.cardRedraw(cardID))
            }
        }
    }

    private func executeRemAddUnderLock(_ initialPayload: CountdownReminderPayload, rule: String, key: String) async {
        let freshSnap = await captureSnapshot()
        guard let freshInput = freshSnap.inputsByKey[key] else { return }
        var local = freshInput.local

        // Fence (§13.3): check stop and NSE marks right before issuing add.
        if local.stopMark || local.nseMark { return }

        // Recompute fire interval and redaction right before the call (Reducer.swift:1604–1625).
        var payload = initialPayload
        if let n = freshSnap.ctx.serverNowMs, let fold = freshInput.fold {
            let nextStepMs: UInt64 = config.dueWindowMs > 0 ? config.dueWindowMs : 1
            let intervalMs: UInt64?
            let fireServerMs: UInt64
            if n < fold.endServerMs {
                intervalMs = fold.endServerMs - n
                fireServerMs = fold.endServerMs
            } else {
                let graceEnd = fold.endServerMs.addingReportingOverflow(config.lateReminderGraceMs)
                let graceLimit = graceEnd.overflow ? UInt64.max : graceEnd.partialValue
                let nextTarget = n.addingReportingOverflow(nextStepMs)
                let nextFire = nextTarget.overflow ? UInt64.max : nextTarget.partialValue
                if nextFire < graceLimit {
                    intervalMs = nextStepMs
                    fireServerMs = nextFire
                } else {
                    intervalMs = nil
                    fireServerMs = payload.fireServerMs
                }
            }
            guard let intervalMs else {
                failedOpsThisPass.insert(.remAdd(key))
                return
            }
            let redacted = payload.redacted || fold.isHidden
            payload.fireServerMs = fireServerMs
            payload.intervalSeconds = Double(intervalMs) / 1_000.0
            payload.redacted = redacted
            payload.endServerMs = fold.endServerMs
            payload.title = fold.title
            payload.subtitle = CountdownEffects.reminderSubtitle(fold, redacted: redacted)
            payload.body = CountdownEffects.reminderBody(fold, redacted: redacted)
        }

        // G13 intent write before the call.
        CountdownEffects.recordIntent(&local, op: .remAdd(payload), fold: freshInput.fold)
        await facts.saveLocalState(local, for: key, accountTag: freshSnap.ctx.signedInAccountTag)

        removedPendingIDsThisPass.remove(payload.id)
        incrementInFlightAdd(key: key, unredacted: !payload.redacted)
        var failed = false
        do {
            try await notifications.add(payload)
        } catch {
            failed = true
        }
        decrementInFlightAdd(key: key, unredacted: !payload.redacted)
        // Clear any earlier same-pass removal mark for this id so read-back and post-add check
        // see a request that just landed after a raced removal (port queue still reports any
        // removal still queued behind this add).
        removedPendingIDsThisPass.remove(payload.id)

        // Read-back against fresh system lists.
        let postSnap = await captureSnapshot()
        var postInput = postSnap.inputsByKey[key] ?? CountdownKeyInput(key: key, local: local)
        let landed = CountdownEffects.isPending(postInput)
        let fired = CountdownEffects.firedEvidence(postInput, postSnap.ctx)
        var postLocal = postInput.local
        CountdownEffects.recordResult(&postLocal, result: .added(pending: landed, failed: failed, fired: fired), byOp: true)
        await facts.saveLocalState(postLocal, for: key, accountTag: postSnap.ctx.signedInAccountTag)
        postInput.local = postLocal

        if landed {
            let tag = everArmedKeys.contains(key) ? CountdownEffectsRule.rearmed : CountdownEffectsRule.armed
            everArmedKeys.insert(key)
            emitReminder(tag)
        } else if failed {
            failedOpsThisPass.insert(.remAdd(key))
        } else {
            emitReminder(rule)
        }

        // Post-add second check (§13.3): immediately remove if a stop, NSE mark, +5, or Wants end arrived.
        if case .now(let atOnce)? = CountdownEffects.effectWork(
            postInput, postSnap.ctx, totalLiveCards: 0, config, scope: .atOnce, reach: .pending
        ) {
            emitAtOnce(atOnce.why.afterAddRule)
            await removeAtOnce(atOnce, input: postInput, ctx: postSnap.ctx, record: true, emitSignpost: false)
        }
    }

    private func executeRemRemoveUnderLock(
        key: String,
        id: String,
        readback: CountdownReadback,
        stop: Bool,
        delivered: Bool,
        andThen: CountdownReminderPayload?,
        rule: String
    ) async {
        let freshSnap = await captureSnapshot()
        let freshInput = freshSnap.inputsByKey[key] ?? CountdownKeyInput(key: key)
        var local = freshInput.local

        // G13 intent write before the call.
        let op: CountdownOpKind = .remRemove(
            key: key, id: id, readback: readback, stop: stop, delivered: delivered, andThen: andThen
        )
        CountdownEffects.recordIntent(&local, op: op, fold: freshInput.fold)
        await facts.saveLocalState(local, for: key, accountTag: freshSnap.ctx.signedInAccountTag)

        let sawFire = CountdownEffects.firedEvidence(freshInput, freshSnap.ctx)
        if !id.isEmpty {
            removedPendingIDsThisPass.insert(id)
            notifications.removePending(identifiers: [id])
            if delivered {
                removedDeliveredIDsThisPass.insert(id)
                notifications.removeDelivered(identifiers: [id])
            }
        }
        emitReminder(rule)

        let postDelivered = await notifications.deliveredNotifications()
            .contains { $0.key == key && !removedDeliveredIDsThisPass.contains($0.id) }
        CountdownEffects.recordResult(&local, result: .removed(readback, fired: sawFire, rang: postDelivered), byOp: true)
        if stop { local.stopRemoveOpen = false }
        await facts.saveLocalState(local, for: key, accountTag: freshSnap.ctx.signedInAccountTag)

        // Chained add for replace / graceReplace under the SAME lock (Reducer.swift:1738).
        if let nextPayload = andThen, local.rem == .none {
            await executeRemAddUnderLock(nextPayload, rule: CountdownEffectsRule.add, key: key)
        }
    }

    private func executeCardEndUnderLock(
        key: String,
        cardID: String,
        stop: Bool,
        rule: String,
        fallbackCards: [CountdownCardSnapshot]
    ) async {
        let freshSnap = await captureSnapshot()
        let freshInput = freshSnap.inputsByKey[key] ?? CountdownKeyInput(key: key)
        var local = freshInput.local

        // G13 intent write so read-back never treats Plain's own end as swiped/gone.
        if !local.endingCardIDs.contains(cardID) {
            local.endingCardIDs.append(cardID)
            await facts.saveLocalState(local, for: key, accountTag: freshSnap.ctx.signedInAccountTag)
        }

        let card = freshSnap.liveCards.first { $0.id == cardID } ?? fallbackCards.first { $0.id == cardID }
        let endStamp = card.map { CountdownEffects.endStampSeconds(for: $0, config) } ?? Int64.max
        emitActivityEnd(rule)
        do {
            try await activityKit.end(cardID: cardID, timestampSeconds: endStamp)
        } catch {
            failedOpsThisPass.insert(.cardEnd(cardID))
            return
        }

        let postSnap = await captureSnapshot()
        var postLocal = postSnap.inputsByKey[key]?.local ?? local
        postLocal.endingCardIDs.removeAll { $0 == cardID }
        postLocal.seenCardIDs.removeAll { $0 == cardID }
        if stop { postLocal.stopEndOpen.removeAll { $0 == cardID } }
        await facts.saveLocalState(postLocal, for: key, accountTag: postSnap.ctx.signedInAccountTag)
    }

    private func executeCardStartUnderLock(
        key: String,
        endServerMs: UInt64,
        staleWallMs: UInt64,
        verificationStamp: Int64,
        rule: String
    ) async {
        let freshSnap = await captureSnapshot()
        guard let freshInput = freshSnap.inputsByKey[key],
              let accountTag = freshSnap.ctx.signedInAccountTag, !accountTag.isEmpty
        else { return }
        var local = freshInput.local

        // Fence (§13.4): never start under a stop mark.
        if local.stopMark { return }

        localStartInFlightKeys.insert(key)
        defer {
            localStartInFlightKeys.remove(key)
            if !(waitingTaps[key]?.isEmpty ?? true) {
                dirty = true
            }
        }

        // G13 start intent.
        local.startIntentCardID = key
        await facts.saveLocalState(local, for: key, accountTag: accountTag)

        let request = CountdownActivityStartRequest(
            accountTag: accountTag,
            key: key,
            endServerMs: endServerMs,
            staleWallMs: staleWallMs,
            initialStamp: verificationStamp - 1
        )
        let startedCard: CountdownCardSnapshot
        do {
            startedCard = try await activityKit.start(request)
        } catch {
            startRefused = true
            failedOpsThisPass.insert(.cardStart(key))
            local.startIntentCardID = nil
            await facts.saveLocalState(local, for: key, accountTag: accountTag)
            return
        }
        Signposts.signposter.emitEvent(Signposts.messagesCountdownActivityStart, "\(rule, privacy: .public)")
        onRuleHit?(rule)

        // Verification write at `w` and read-back (§13.4 Stamps).
        let verifyContent = CountdownCardContent(endServerMs: endServerMs, zero: false, stamp: verificationStamp)
        let readback = try? await activityKit.update(
            cardID: startedCard.id,
            content: verifyContent,
            staleWallMs: staleWallMs,
            timestampSeconds: verificationStamp
        )

        let postSnap = await captureSnapshot()
        var postInput = postSnap.inputsByKey[key] ?? CountdownKeyInput(key: key, local: local)
        var postLocal = postInput.local
        let verified = readback?.content.stamp == verificationStamp
        if verified {
            if !postLocal.verifiedCardIDs.contains(startedCard.id) {
                postLocal.verifiedCardIDs.append(startedCard.id)
            }
            Signposts.signposter.emitEvent(Signposts.messagesCountdownActivityStart, "\(CountdownEffectsRule.cardVerified, privacy: .public)")
            onRuleHit?(CountdownEffectsRule.cardVerified)
        } else {
            Signposts.signposter.emitEvent(Signposts.messagesCountdownActivityStart, "\(CountdownEffectsRule.cardUnverified, privacy: .public)")
            onRuleHit?(CountdownEffectsRule.cardUnverified)
        }
        if postLocal.seenBoot != postSnap.ctx.bootSession {
            postLocal.seenCardIDs = []
            postLocal.seenBoot = postSnap.ctx.bootSession
        }
        if !postLocal.seenCardIDs.contains(startedCard.id) {
            postLocal.seenCardIDs.append(startedCard.id)
        }
        postLocal.seenDrainByCardID[startedCard.id] = postSnap.ctx.drainsCompleted
        postLocal.startIntentCardID = nil
        await facts.saveLocalState(postLocal, for: key, accountTag: accountTag)
        postInput.local = postLocal

        // Post-start check under the SAME lock (R5 / §13.3): if a stop mark or wrong account now
        // ends this card by row 8a, end it immediately before releasing the lock.
        let d = CountdownEffects.desired(postInput, postSnap.ctx, totalLiveCards: postSnap.totalLiveCards, config)
        if d.ends.contains(where: { $0.id == startedCard.id && $0.rule == CountdownEffectsRule.cardWrongAccountOrStop }) {
            if !postLocal.endingCardIDs.contains(startedCard.id) {
                postLocal.endingCardIDs.append(startedCard.id)
                await facts.saveLocalState(postLocal, for: key, accountTag: accountTag)
            }
            emitActivityEnd(CountdownEffectsRule.cardWrongAccountOrStop)
            let endStamp = CountdownEffects.endStampSeconds(for: readback ?? startedCard, config)
            try? await activityKit.end(cardID: startedCard.id, timestampSeconds: endStamp)
            postLocal.endingCardIDs.removeAll { $0 == startedCard.id }
            postLocal.seenCardIDs.removeAll { $0 == startedCard.id }
            await facts.saveLocalState(postLocal, for: key, accountTag: accountTag)
        }
    }

    // MARK: Small Bookkeeping & Signposts

    private func resetPassGuards() {
        failedOpsThisPass.removeAll()
        removedPendingIDsThisPass.removeAll()
        removedDeliveredIDsThisPass.removeAll()
    }

    private func isWorkFailedThisPass(_ work: CountdownWork) -> Bool {
        switch work {
        case .begin(.remAdd(let payload), _):
            failedOpsThisPass.contains(.remAdd(payload.key))
        case .begin(.cardStart(let key, _, _, _), _):
            failedOpsThisPass.contains(.cardStart(key))
        case .begin(.cardEnd(_, let cardID, _), _):
            failedOpsThisPass.contains(.cardEnd(cardID))
        case .begin(.cardRedraw(_, let cardID, _, _, _), _):
            failedOpsThisPass.contains(.cardRedraw(cardID))
        default:
            false
        }
    }

    private func incrementInFlightAdd(key: String, unredacted: Bool) {
        var entry = inFlightAdds[key] ?? (0, 0)
        entry.total += 1
        if unredacted { entry.unredacted += 1 }
        inFlightAdds[key] = entry
    }

    private func decrementInFlightAdd(key: String, unredacted: Bool) {
        guard var entry = inFlightAdds[key] else { return }
        entry.total = max(0, entry.total - 1)
        if unredacted { entry.unredacted = max(0, entry.unredacted - 1) }
        if entry.total == 0 {
            inFlightAdds.removeValue(forKey: key)
        } else {
            inFlightAdds[key] = entry
        }
    }

    private func emitReminder(_ rule: String) {
        Signposts.signposter.emitEvent(Signposts.messagesCountdownReminder, "\(rule, privacy: .public)")
        onRuleHit?(rule)
    }

    private func emitStop(_ rule: String) {
        Signposts.signposter.emitEvent(Signposts.messagesCountdownStop, "\(rule, privacy: .public)")
        onRuleHit?(rule)
    }

    private func emitAtOnce(_ rule: String) {
        Signposts.signposter.emitEvent(Signposts.messagesCountdownAtOnce, "\(rule, privacy: .public)")
        onRuleHit?(rule)
    }

    private func emitRowRemove(_ rule: String) {
        Signposts.signposter.emitEvent(Signposts.messagesCountdownRowRemove, "\(rule, privacy: .public)")
        onRuleHit?(rule)
    }

    private func emitActivityUpdate(_ rule: String) {
        Signposts.signposter.emitEvent(Signposts.messagesCountdownActivityUpdate, "\(rule, privacy: .public)")
        onRuleHit?(rule)
    }

    private func emitActivityEnd(_ rule: String) {
        Signposts.signposter.emitEvent(Signposts.messagesCountdownActivityEnd, "\(rule, privacy: .public)")
        onRuleHit?(rule)
    }
}
