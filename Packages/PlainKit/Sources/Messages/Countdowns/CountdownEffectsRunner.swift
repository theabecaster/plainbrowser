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
    public var isForeground: Bool, drainsCompleted: Int, openConversationID: String?
    public var foldsByKey: [String: CountdownFoldSnapshot], localByKey: [String: CountdownLocalState]
    /// Countdown keys whose conversation the signed-in account has left, even when no fold is held
    /// on this phone (§13.4 row 8left, lead ruling 2026-12-13).
    public var leftKeys: Set<String>
    /// Engine session/store/token epoch at snapshot time so mutating ops drop or undo across
    /// account switches and re-enrollments (B2).
    public var sessionEpoch: Int

    public init(
        signedInAccountTag: String? = nil, signOutOpenForAccountTag: String? = nil,
        isForeground: Bool = true, drainsCompleted: Int = 0, openConversationID: String? = nil,
        foldsByKey: [String: CountdownFoldSnapshot] = [:], localByKey: [String: CountdownLocalState] = [:],
        leftKeys: Set<String> = [], sessionEpoch: Int = 0
    ) {
        self.signedInAccountTag = signedInAccountTag; self.signOutOpenForAccountTag = signOutOpenForAccountTag
        self.isForeground = isForeground; self.drainsCompleted = drainsCompleted; self.openConversationID = openConversationID
        self.foldsByKey = foldsByKey; self.localByKey = localByKey; self.leftKeys = leftKeys
        self.sessionEpoch = sessionEpoch
    }
}

/// Store/engine boundary consumed by `CountdownEffectsRunner`. Real conformance lands in step D.
public protocol CountdownFactsSource: Sendable {
    func snapshot() async -> CountdownFactsSnapshot
    func saveLocalState(_ state: CountdownLocalState, for key: String, accountTag: String?) async
    func setSignOutOpen(for accountTag: String) async
    func completeSignOut(for accountTag: String) async
    func recordAnswer(_ answer: CountdownAnswer?, for key: String, fromRow: Bool) async -> CountdownAnswerOutcome
    func requestCatchUp() async
}

/// Drives the pure `CountdownEffects` decision core against the four effect ports and the per-key
/// effect lock (plan §5.2).
public actor CountdownEffectsRunner {
    /// Account and session-epoch ownership captured at decision time for every mutating op (B2).
    private struct OpOwnership: Equatable, Sendable {
        var accountTag: String?
        var sessionEpoch: Int

        init(_ ctx: CountdownPhoneContext) {
            self.accountTag = ctx.signedInAccountTag
            self.sessionEpoch = ctx.sessionEpoch
        }

        init(_ facts: CountdownFactsSnapshot) {
            self.accountTag = facts.signedInAccountTag
            self.sessionEpoch = facts.sessionEpoch
        }

        var hasAccount: Bool {
            guard let accountTag else { return false }
            return !accountTag.isEmpty
        }

        func matches(_ ctx: CountdownPhoneContext) -> Bool {
            ctx.signedInAccountTag == accountTag && ctx.sessionEpoch == sessionEpoch
        }

        func matches(_ facts: CountdownFactsSnapshot) -> Bool {
            facts.signedInAccountTag == accountTag && facts.sessionEpoch == sessionEpoch
        }

        func matchesSignedIn(_ ctx: CountdownPhoneContext) -> Bool {
            hasAccount && matches(ctx) && CountdownEffects.signedIn(ctx)
        }

        func matchesSignedIn(_ facts: CountdownFactsSnapshot) -> Bool {
            hasAccount && matches(facts) && facts.signOutOpenForAccountTag != accountTag
        }
    }

    private struct WaitingTap: Sendable {
        enum Kind: Sendable { case cant, answer(CountdownAnswer?), plainReaction }
        var kind: Kind, fromRow: Bool, fired: Bool, rang: Bool
        var expectedAccountTag: String? = nil
        var ownership: OpOwnership? = nil
    }

    private enum FailedOpKey: Hashable, Sendable {
        case remAdd(String), cardStart(String), cardEnd(String), cardRedraw(String)
    }

    private struct PassSnapshot: Sendable {
        var ctx: CountdownPhoneContext, keys: [String], inputsByKey: [String: CountdownKeyInput]
        var revCounter: Int, records: [String: CountdownRecordContent], liveCards: [CountdownCardSnapshot]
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
    private var redrawPendingCardIDs = Set<String>(), everArmedKeys = Set<String>(), catchUpRequestedCardIDs = Set<String>()
    /// R5: keys with an in-flight local Live Activity start, and FIFO taps queued behind it.
    private var localStartInFlightKeys = Set<String>()
    private var waitingTaps: [String: [WaitingTap]] = [:]
    /// Runner-tracked awaiting `notifications.add` calls and per-pass anti-spin guards.
    private var inFlightAdds: [String: (total: Int, unredacted: Int)] = [:]
    private var removedPendingIDsThisPass = Set<String>(), removedDeliveredIDsThisPass = Set<String>()
    private var failedOpCountsThisPass: [FailedOpKey: Int] = [:]
    private var signOutInterval: OSSignpostIntervalState?
    /// Per-key monotonic token for the active Can't stop (mirrors model `stopLc == e.lc`, B3).
    private var nextStopToken: Int = 1
    private var stopTokenByKey: [String: Int] = [:]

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
        guard !isLoopRunning else { return }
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

    public func handleCant(key: String, fromRow: Bool = false, expectedAccountTag: String? = nil) async {
        let initialFacts = await facts.snapshot()
        let ownership = OpOwnership(initialFacts)
        if let expectedAccountTag {
            guard ownership.matchesSignedIn(initialFacts),
                  CountdownActivityRecord.matchesAccountTag(initialFacts.signedInAccountTag, cardAccountTag: expectedAccountTag)
            else { return }
        }
        resetPassGuards()
        let first = await cantFirstRemoval(for: key)
        if isKeyDeferredForWaitingTap(key) {
            queueWaitingTap(
                WaitingTap(
                    kind: .cant, fromRow: fromRow, fired: first.fired, rang: first.rang,
                    expectedAccountTag: expectedAccountTag, ownership: ownership
                ),
                for: key
            )
            return
        }
        await takeCant(
            key: key, fromRow: fromRow, priorFired: first.fired, priorRang: first.rang,
            expectedAccountTag: expectedAccountTag, expectedOwnership: ownership
        )
        schedulePass()
    }

    public func handleAnswer(_ answer: CountdownAnswer?, for key: String, fromRow: Bool = false, expectedAccountTag: String? = nil) async {
        if answer == .out { await handleCant(key: key, fromRow: fromRow, expectedAccountTag: expectedAccountTag); return }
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
                    kind: .answer(answer), fromRow: fromRow, fired: false, rang: false,
                    expectedAccountTag: expectedAccountTag, ownership: ownership
                ),
                for: key
            )
            return
        }
        await takeAnswer(
            answer, for: key, fromRow: fromRow, expectedAccountTag: expectedAccountTag, expectedOwnership: ownership
        )
        schedulePass()
    }

    /// A plain emoji reaction replaced any prior In/Late answer on this countdown (plan §5.2 item 6).
    public func handlePlainReaction(key: String) async {
        let initialFacts = await facts.snapshot()
        let ownership = OpOwnership(initialFacts)
        resetPassGuards()
        if !(waitingTaps[key]?.isEmpty ?? true) {
            queueWaitingTap(
                WaitingTap(kind: .plainReaction, fromRow: false, fired: false, rang: false, ownership: ownership),
                for: key
            )
            return
        }
        await takePlainReaction(for: key, expectedOwnership: ownership)
        schedulePass()
    }

    public func handleHide(key: String) async {
        resetPassGuards(); await removeFirst(keys: [key], reach: .hide); await syncRecordAndFastRedraw(for: key); schedulePass()
    }

    public func handleSignOut(accountTag: String) async {
        resetPassGuards()
        if signOutInterval == nil { signOutInterval = Signposts.signposter.beginInterval(Signposts.messagesCountdownSignOut) }
        await facts.setSignOutOpen(for: accountTag); await removeFirst(keys: nil, reach: .owned); schedulePass()
    }

    public func handleBlock(keys: [String]? = nil) async { await removeOwnedAndSchedule(keys: keys) }
    public func handleLeave(keys: [String]? = nil) async { await removeOwnedAndSchedule(keys: keys) }
    public func handleDeleteConversation(keys: [String]? = nil) async { await removeOwnedAndSchedule(keys: keys) }
    public func handleTimeChange() async { triggerPass("timeChange") }

    public func handleActivityEvent(_ event: CountdownActivityEvent) async {
        resetPassGuards()
        switch event {
        case .started(let card):
            emitEvent(Signposts.messagesCountdownActivityStart, card.isPushed ? "push" : "local")
            if card.isPushed {
                let snap = await facts.snapshot()
                let fold = snap.foldsByKey[card.key]
                let left = snap.leftKeys.contains(card.key)
                    || (fold.map { !$0.member || ($0.isMine && $0.senderLeft) } ?? false)
                if fold?.held != true, !left,
                   catchUpRequestedCardIDs.insert(card.id).inserted {
                    await facts.requestCatchUp()
                }
            }
        case .stateChanged: break
        case .contentUpdated(let card): redrawPendingCardIDs.insert(card.id)
        case .enablementChanged(let enabled): if enabled { startRefused = false }
        }
        schedulePass()
    }

    public func handleChatOpen(conversationID: String) async {
        resetPassGuards()
        let snap = await captureSnapshot()
        for key in snap.keys {
            guard let input = snap.inputsByKey[key], let fold = input.fold, fold.conversationID == conversationID,
                  let row = input.deliveredRow, row.accountTag == nil || row.accountTag == snap.ctx.signedInAccountTag,
                  !input.local.chatOpened
            else { continue }
            await updateLocal(input.local, for: key, accountTag: snap.ctx.signedInAccountTag) { $0.chatOpened = true }
        }
        emitEvent(Signposts.messagesCountdownPass, "chatOpen")
        schedulePass()
    }

    // MARK: Serial Non-Reentrant Pass Loop (plan §5.2 steps 1–6)

    private func runLoop() async {
        while dirty {
            if Task.isCancelled || isStopped { break }
            dirty = false
            await runOnePass()
        }
        isLoopRunning = false
        loopTask = nil
    }

    private func runOnePass() async {
        defer { failedOpCountsThisPass.removeAll() }

        // Step 1: drain R5 waiting taps first (never overtaken by a queue step).
        await drainReadyWaitingTaps()

        // Step 2: snapshot phone context, system lists, records, and durable facts.
        var snap = await captureSnapshot()
        let passInterval = Signposts.signposter.beginInterval(Signposts.messagesCountdownPass, "\(snap.keys.count, privacy: .public)")
        defer { Signposts.signposter.endInterval(Signposts.messagesCountdownPass, passInterval) }

        // Step 3: reconcile every key against system lists and persist before any call.
        snap = await reconcileAll(snap)

        // Step 4: run scope .first across all keys, then close signOutOpen when clean.
        let maxSteps = max(64, snap.keys.count * 16)
        var stepCount = 0
        while stepCount < maxSteps {
            if shouldAbortPass() { return }
            guard await runNextStep(in: snap.keys, snap: &snap, scope: .first, allowedReminders: nil) else { break }
            stepCount += 1
        }
        snap = await closeSignOutIfClean(snap)

        // Step 5: multi-countdown budget/room + scope .pass until quiescent.
        while stepCount < maxSteps {
            if shouldAbortPass() { return }
            let allInputs = snap.allInputs
            let allowedReminders = CountdownEffects.reminderBudgetAllowedKeys(allInputs, snap.ctx, config)
            if let evict = CountdownEffects.cardRoomEviction(allInputs, snap.ctx, config), !isKeyDeferredForWaitingTap(evict.key) {
                let work: CountdownWork = .begin(.cardEnd(key: evict.key, cardID: evict.cardID, stop: false), rule: evict.rule)
                if !isWorkFailedThisPass(work) { await performStep(work, key: evict.key, snap: &snap); stepCount += 1; continue }
            }
            let ranPassStep = await runNextStep(in: snap.keys, snap: &snap, scope: .pass, allowedReminders: allowedReminders, skipCardStarts: true)
            if ranPassStep {
                stepCount += 1
                continue
            }
            let ranCardStart = await runNextStep(in: CountdownEffects.cardStartOrder(allInputs, snap.ctx, config), snap: &snap, scope: .pass, allowedReminders: allowedReminders)
            if ranCardStart {
                stepCount += 1
                continue
            }
            break
        }
        if snap.ctx.signOutOpenForAccountTag != nil {
            snap = await closeSignOutIfClean(snap)
        }

        // Step 6: reschedule single boundary task for the earliest future boundary.
        rescheduleBoundary(nextServerMs: CountdownEffects.nextBoundaryMs(snap.allInputs, snap.ctx, config), currentServerMs: snap.ctx.serverNowMs)
    }

    private func shouldAbortPass() -> Bool {
        if Task.isCancelled { return true }
        if hasReadyWaitingTaps() { dirty = true; return true }
        return false
    }

    private func runNextStep(
        in keys: [String], snap: inout PassSnapshot, scope: CountdownScope,
        allowedReminders: Set<String>?, skipCardStarts: Bool = false
    ) async -> Bool {
        let totalLive = snap.totalLiveCards
        for key in keys {
            guard !isKeyDeferredForWaitingTap(key), let input = snap.inputsByKey[key] else { continue }
            let inBudget = allowedReminders?.contains(key) ?? true
            guard let work = nextRunnableWork(
                for: input, ctx: snap.ctx, totalLive: totalLive,
                scope: scope, inBudget: inBudget, skipCardStarts: skipCardStarts
            ) else { continue }
            await performStep(work, key: key, snap: &snap)
            return true
        }
        return false
    }

    /// Selects the next runnable work for `key`, skipping ops that already failed in this pass
    /// without letting a failed reminder op (`remAdd`) starve independent `cardStep` work
    /// (record write, local card start, ends, retime, redraw; §13.6).
    private func nextRunnableWork(
        for input: CountdownKeyInput, ctx: CountdownPhoneContext, totalLive: Int,
        scope: CountdownScope, inBudget: Bool, skipCardStarts: Bool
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
        if let remWork = CountdownEffects.reminderStep(
            input, desired, ctx, config, inReminderBudget: inBudget
        ), !isWorkFailedThisPass(remWork) {
            return remWork
        }
        if let cardWork = CountdownEffects.cardStep(input, desired, ctx, config),
           !isWorkFailedThisPass(cardWork) {
            if skipCardStarts, case .begin(.cardStart, _) = cardWork { return nil }
            return cardWork
        }
        return nil
    }

    private func performStep(_ work: CountdownWork, key: String, snap: inout PassSnapshot) async {
        await executeWork(work, key: key, snapshot: snap)
        snap = await reconcileAll(await captureSnapshot())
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
            signedInAccountTag: factsSnap.signedInAccountTag, signOutOpenForAccountTag: factsSnap.signOutOpenForAccountTag,
            serverNowMs: clock.sampledServerNowMs(), wallNowMs: clock.wallNowMs(), bootSession: clock.bootSession,
            isForeground: factsSnap.isForeground, unlocked: unlocked, notifAuth: notifSettings.authorizationAllowed,
            laAuth: laEnabled, showPreviewsAlways: notifSettings.showPreviewsAlways, startRefused: startRefused,
            drainsCompleted: factsSnap.drainsCompleted, openConversationID: factsSnap.openConversationID,
            sessionEpoch: factsSnap.sessionEpoch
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
            inputsByKey[key] = CountdownKeyInput(
                key: key, fold: factsSnap.foldsByKey[key], local: factsSnap.localByKey[key] ?? CountdownLocalState(),
                pendingRequest: pending, deliveredRow: delivered, liveCards: keyCards, record: records[key],
                inFlightNotifications: inFlight, addCallbackPending: false,
                redrawPendingCardIDs: redrawPendingCardIDs.intersection(Set(keyCards.map(\.id))),
                conversationLeft: factsSnap.leftKeys.contains(key)
            )
        }
        let allLiveIDs = Set(liveCards.map(\.id))
        redrawPendingCardIDs.formIntersection(allLiveIDs); catchUpRequestedCardIDs.formIntersection(allLiveIDs)
        return PassSnapshot(ctx: ctx, keys: sortedKeys, inputsByKey: inputsByKey, revCounter: revCounter, records: records, liveCards: liveCards)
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
        for key in snap.keys {
            guard !isKeyDeferredForWaitingTap(key), var input = snap.inputsByKey[key] else { continue }
            let rec = CountdownEffects.reconciled(input, snap.ctx)
            if rec.changed {
                input.local = rec.local
                snap.inputsByKey[key] = input
                await facts.saveLocalState(rec.local, for: key, accountTag: snap.ctx.signedInAccountTag)
                for rule in rec.rulesHit {
                    if rule == CountdownEffectsRule.consumedReadback { emit(Signposts.messagesCountdownReminder, rule: rule) }
                    else if rule == CountdownEffectsRule.cardGoneForBoot { emit(Signposts.messagesCountdownActivityEnd, rule: rule) }
                    else { onRuleHit?(rule) }
                }
            }
            if input.fold?.held != true, !CountdownEffects.conversationLeft(input) {
                for card in input.liveCards where card.isPushed && catchUpRequestedCardIDs.insert(card.id).inserted {
                    await facts.requestCatchUp()
                }
            }
        }
        return snap
    }

    private func closeSignOutIfClean(_ initial: PassSnapshot) async -> PassSnapshot {
        guard let signOutTag = initial.ctx.signOutOpenForAccountTag, !signOutTag.isEmpty else { return initial }

        guard !initial.allInputs.contains(where: { input in
            (input.pendingRequest.map { CountdownEffects.isPending(input) && ($0.accountTag == signOutTag || $0.accountTag == nil) } ?? false)
                || (input.deliveredRow.map { $0.accountTag == signOutTag || $0.accountTag == nil } ?? false)
                || input.liveCards.contains(where: { $0.accountTag == signOutTag || $0.accountTag == nil })
        }) else { return initial }

        let remainingRecords = initial.records.filter { $0.value.accountTag != signOutTag && !$0.value.accountTag.isEmpty }
        if remainingRecords != initial.records { await recordStore.write(revCounter: initial.revCounter, records: remainingRecords) }
        if initial.ctx.signedInAccountTag == nil || initial.ctx.signedInAccountTag == signOutTag {
            for key in initial.keys {
                guard let input = initial.inputsByKey[key], input.local.rem == .armed else { continue }
                let fired = CountdownEffects.firedEvidence(input, initial.ctx)
                await updateLocal(input.local, for: key, accountTag: signOutTag, onlyIfChanged: true) {
                    CountdownEffects.recordResult(&$0, result: .removed(.fired, fired: fired, rang: false), byOp: false)
                }
            }
        }
        await facts.completeSignOut(for: signOutTag)
        endSignOutInterval(emitFallback: true)
        onRuleHit?("signOut")
        return await reconcileAll(await captureSnapshot())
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

    private func hasReadyWaitingTaps() -> Bool { waitingTaps.contains { !$1.isEmpty && !localStartInFlightKeys.contains($0) } }
    private func isKeyDeferredForWaitingTap(_ key: String) -> Bool { localStartInFlightKeys.contains(key) || !(waitingTaps[key]?.isEmpty ?? true) }

    private func queueWaitingTap(_ tap: WaitingTap, for key: String) {
        waitingTaps[key, default: []].append(tap)
        emit(Signposts.messagesCountdownStop, rule: CountdownEffectsRule.tapWaitsForStart)
        dirty = true
    }

    private func drainReadyWaitingTaps() async {
        while true {
            let readyKeys = waitingTaps.keys.sorted().filter { !(waitingTaps[$0]?.isEmpty ?? true) && !localStartInFlightKeys.contains($0) }
            guard !readyKeys.isEmpty else { return }
            for key in readyKeys {
                while !localStartInFlightKeys.contains(key), var queue = waitingTaps[key], !queue.isEmpty {
                    let tap = queue.removeFirst()
                    waitingTaps[key] = queue.isEmpty ? nil : queue
                    switch tap.kind {
                    case .cant:
                        await takeCant(
                            key: key, fromRow: tap.fromRow, priorFired: tap.fired, priorRang: tap.rang,
                            expectedAccountTag: tap.expectedAccountTag, expectedOwnership: tap.ownership
                        )
                    case .answer(let answer):
                        await takeAnswer(
                            answer, for: key, fromRow: tap.fromRow,
                            expectedAccountTag: tap.expectedAccountTag, expectedOwnership: tap.ownership
                        )
                    case .plainReaction:
                        await takePlainReaction(for: key, expectedOwnership: tap.ownership)
                    }
                }
            }
        }
    }

    /// Can't first removal without the lock (`13.7.firstRemoval`, `record: false`; R1b/G8).
    private func cantFirstRemoval(for key: String) async -> (fired: Bool, rang: Bool) {
        let snap = await captureSnapshot()
        guard let input = snap.inputsByKey[key] else { return (false, false) }
        var stopped = input; stopped.local.stopMark = true
        let rang = input.deliveredRow != nil, fired = CountdownEffects.firedEvidence(input, snap.ctx)
        if case .now(let atOnce)? = CountdownEffects.effectWork(
            stopped, snap.ctx, totalLiveCards: 0, config, scope: .atOnce, reach: .owned
        ) {
            await removeAtOnce(atOnce, input: input, ctx: snap.ctx, record: false, emitSignpost: false)
            emit(Signposts.messagesCountdownStop, rule: CountdownEffectsRule.cantFirstRemoval)
        }
        return (fired, rang)
    }

    private func takeCant(
        key: String, fromRow: Bool, priorFired: Bool, priorRang: Bool,
        expectedAccountTag: String? = nil, expectedOwnership: OpOwnership? = nil
    ) async {
        let snap = await captureSnapshot()
        guard CountdownEffects.signedIn(snap.ctx) else { return }
        let ownership = expectedOwnership ?? OpOwnership(snap.ctx)
        guard ownership.matchesSignedIn(snap.ctx) else { return }
        if let expectedAccountTag {
            guard CountdownActivityRecord.matchesAccountTag(snap.ctx.signedInAccountTag, cardAccountTag: expectedAccountTag) else { return }
        }
        let input = snap.input(for: key)
        let second = await cantFirstRemoval(for: key)
        guard !isStopped else { return }

        let freshSnap = await captureSnapshot()
        guard !isStopped, ownership.matchesSignedIn(freshSnap.ctx) else { return }
        let freshInput = freshSnap.inputsByKey[key] ?? input
        let ownCardIDs = CountdownEffects.cardsForSignedInAccount(freshInput, freshSnap.ctx).map(\.id)

        // 1. Durably persist the stop mark and open stop intents before card ends or answer wait (R5 / B3).
        let stopToken = nextStopToken
        nextStopToken &+= 1
        stopTokenByKey[key] = stopToken

        var local = freshInput.local
        local.stopMark = true; local.stopRemoveOpen = true; local.stopEndOpen = ownCardIDs
        for id in ownCardIDs where !local.endingCardIDs.contains(id) { local.endingCardIDs.append(id) }
        let firedNow = priorFired || second.fired || CountdownEffects.firedEvidence(freshInput, freshSnap.ctx)
        let rangNow = fromRow || priorRang || second.rang || freshInput.deliveredRow != nil
        CountdownEffects.recordResult(&local, result: .removed(.fired, fired: firedNow, rang: rangNow), byOp: false)
        await facts.saveLocalState(local, for: key, accountTag: freshSnap.ctx.signedInAccountTag)
        guard !isStopped else { return }

        // 2. R5 design (b): immediately issue the lock-free 13.4#8a ends for every card of `key`
        //    and close the stop intents BEFORE answer validation, catch-up/network wait, or redraw.
        var stoppedInput = freshInput; stoppedInput.local = local
        let stopEnds = CountdownEffects.desired(
            stoppedInput, freshSnap.ctx, totalLiveCards: freshSnap.totalLiveCards, config
        ).ends.filter { $0.rule == CountdownEffectsRule.cardWrongAccountOrStop }
        if !stopEnds.isEmpty {
            emit(Signposts.messagesCountdownActivityEnd, rule: CountdownEffectsRule.cantEndsCardsFirst)
            for endItem in stopEnds {
                try? await activityKit.end(cardID: endItem.id, timestampSeconds: endStamp(for: endItem.id, in: freshSnap.liveCards))
                guard !isStopped else { return }
            }
        }
        await runStopFastPath(key: key, ownership: ownership)
        guard !isStopped else { return }

        // 3. Validate and record the answer (may await DB lookup / network catch-up).
        let outcome = await facts.recordAnswer(.out, for: key, fromRow: fromRow)
        guard !isStopped else { return }
        let postAnswerSnap = await captureSnapshot()
        guard !isStopped, ownership.matchesSignedIn(postAnswerSnap.ctx) else { return }

        // Model lift rule (`Reducer.swift:1525-1539`): only an unanswerable Can't lifts its own
        // stop (after the card ends already ran); a late Can't keeps the stop.
        let shouldLiftStop = outcome == .ignoredNotAnswerable && stopTokenByKey[key] == stopToken
        let markRowNothing = fromRow && (outcome == .ignoredNotAnswerable || outcome == .ignoredLate)
        if shouldLiftStop || markRowNothing {
            if shouldLiftStop { stopTokenByKey[key] = nil }
            let postLocal = postAnswerSnap.input(for: key).local
            await updateLocal(postLocal, for: key, accountTag: postAnswerSnap.ctx.signedInAccountTag, onlyIfChanged: true) { updated in
                if shouldLiftStop { Self.clearStop(in: &updated, clearMark: true) }
                if markRowNothing { updated.rowAnsweredNothing = true }
            }
        }

        // 4. Redraw the App Group record only after stop ends and answer settlement.
        await rewriteRecordIfPresent(for: key, ownership: ownership)
    }

    private func takeAnswer(
        _ answer: CountdownAnswer?, for key: String, fromRow: Bool,
        expectedAccountTag: String? = nil, expectedOwnership: OpOwnership? = nil
    ) async {
        let preSnap = await captureSnapshot()
        let ownership = expectedOwnership ?? OpOwnership(preSnap.ctx)
        if let expectedOwnership, !expectedOwnership.matchesSignedIn(preSnap.ctx) { return }
        if let expectedAccountTag {
            guard CountdownEffects.signedIn(preSnap.ctx),
                  CountdownActivityRecord.matchesAccountTag(preSnap.ctx.signedInAccountTag, cardAccountTag: expectedAccountTag)
            else { return }
        }
        emitEvent(Signposts.messagesCountdownAnswer, fromRow ? "notification" : "app")
        let outcome = await facts.recordAnswer(answer, for: key, fromRow: fromRow)
        let snap = await captureSnapshot()
        guard ownership.matchesSignedIn(snap.ctx), let input = snap.inputsByKey[key] else { return }
        if answer?.asksForReminder == true, outcome == .accepted { stopTokenByKey[key] = nil }
        await updateLocal(input.local, for: key, accountTag: snap.ctx.signedInAccountTag, onlyIfChanged: true) { local in
            if answer?.asksForReminder == true, outcome == .accepted, local.stopMark { Self.clearStop(in: &local, clearMark: true) }
            if outcome != .accepted, fromRow { local.rowAnsweredNothing = true }
        }
        await syncRecordAndFastRedraw(for: key, ownership: ownership)
    }

    private func takePlainReaction(for key: String, expectedOwnership: OpOwnership? = nil) async {
        if let expectedOwnership {
            let checkFacts = await facts.snapshot()
            guard expectedOwnership.matchesSignedIn(checkFacts) else { return }
        }
        await removeFirst(keys: [key], reach: .pending)
        await syncRecordAndFastRedraw(for: key, ownership: expectedOwnership)
    }

    private func runStopFastPath(key: String, ownership: OpOwnership) async {
        let lockKey = CountdownEffectLock.lockKey(accountTag: ownership.accountTag ?? "", key: key)
        do {
            try await lock.withLock(key: lockKey, deadlineMs: config.stopFastPathDeadlineMs) {
                await self.closeStopIntentsUnderLock(key: key, ownership: ownership)
            }
        } catch CountdownEffectLock.Failure.timedOut {
            await stopWithoutLock(key: key, ownership: ownership)
        } catch {}
    }

    private func closeStopIntentsUnderLock(key: String, ownership: OpOwnership) async {
        for _ in 0..<16 {
            let snap = await captureSnapshot()
            guard ownership.matchesSignedIn(snap.ctx), let input = snap.inputsByKey[key] else { return }
            if let work = CountdownEffects.effectWork(input, snap.ctx, totalLiveCards: snap.totalLiveCards, config, scope: .stop, reach: .pending) {
                switch work {
                case .begin(let op, let rule):
                    await executeOpBodyUnderLock(op, rule: rule, key: key, snapshot: snap, ownership: ownership)
                case .now(let atOnce):
                    await removeAtOnce(atOnce, input: input, ctx: snap.ctx, record: true, emitSignpost: true)
                case .writeRecord, .deleteRecord:
                    break
                }
                continue
            }
            if input.local.stopRemoveOpen || !input.local.stopEndOpen.isEmpty {
                let liveIDs = Set(input.liveCards.map(\.id))
                await updateLocal(input.local, for: key, accountTag: snap.ctx.signedInAccountTag) {
                    $0.stopRemoveOpen = false
                    $0.stopEndOpen.removeAll { !liveIDs.contains($0) }
                }
            }
            return
        }
    }

    /// Stop fast path at its lock deadline (§13.7): removes and ends without the lock (`13.7.stopDeadline`).
    private func stopWithoutLock(key: String, ownership: OpOwnership) async {
        stopLoop: for _ in 0..<16 {
            let snap = await captureSnapshot()
            guard ownership.matchesSignedIn(snap.ctx),
                  let input = snap.inputsByKey[key],
                  let work = CountdownEffects.effectWork(input, snap.ctx, totalLiveCards: snap.totalLiveCards, config, scope: .stop, reach: .owned)
            else { break }
            switch work {
            case .now(let atOnce):
                await removeAtOnce(atOnce, input: input, ctx: snap.ctx, record: true, emitSignpost: true)
                let latestFacts = await facts.snapshot()
                guard ownership.matchesSignedIn(latestFacts) else { return }
                let latestLocal = latestFacts.localByKey[key] ?? input.local
                await updateLocal(latestLocal, for: key, accountTag: snap.ctx.signedInAccountTag) { $0.stopRemoveOpen = false }
            case .begin(.cardEnd(_, let cardID, _), _):
                try? await activityKit.end(cardID: cardID, timestampSeconds: endStamp(for: cardID, in: snap.liveCards))
                let latestFacts = await facts.snapshot()
                guard ownership.matchesSignedIn(latestFacts) else { return }
                let latestLocal = latestFacts.localByKey[key] ?? input.local
                await updateLocal(latestLocal, for: key, accountTag: snap.ctx.signedInAccountTag) {
                    Self.clearCardTracking(cardID, in: &$0, clearStopEnd: true)
                }
            default: break stopLoop
            }
        }
        let finalSnap = await captureSnapshot()
        guard ownership.matchesSignedIn(finalSnap.ctx) else { return }
        if let input = finalSnap.inputsByKey[key], input.local.stopRemoveOpen || !input.local.stopEndOpen.isEmpty {
            await updateLocal(input.local, for: key, accountTag: finalSnap.ctx.signedInAccountTag) { Self.clearStop(in: &$0, clearMark: false) }
        }
        emit(Signposts.messagesCountdownStop, rule: CountdownEffectsRule.stopDeadline)
    }

    private func removeFirst(keys: [String]?, reach: CountdownReach) async {
        let snap = await captureSnapshot()
        for key in (keys ?? snap.keys) {
            var currentSnap = snap
            for _ in 0..<4 {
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
        let rang = input.deliveredRow != nil
        let targetID = input.pendingRequest?.id
            ?? input.deliveredRow?.id
            ?? ctx.signedInAccountTag.map { CountdownEffects.reminderID(accountTag: $0, key: atOnce.key) }

        markAndRemoveNotifications(
            pendingID: atOnce.request ? targetID : nil,
            deliveredID: atOnce.row ? (input.deliveredRow?.id ?? targetID) : nil
        )
        if record, !(atOnce.why == .notSignedIn && ctx.signedInAccountTag != nil) {
            await updateLocal(input.local, for: atOnce.key, accountTag: ctx.signedInAccountTag, onlyIfChanged: true) {
                CountdownEffects.recordResult(&$0, result: .removed(atOnce.why.readback, fired: fired, rang: rang), byOp: false)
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

    private func rewriteRecordIfPresent(for key: String, ownership: OpOwnership? = nil) async {
        let snap = await captureSnapshot()
        let expected = ownership ?? OpOwnership(snap.ctx)
        guard expected.matchesSignedIn(snap.ctx),
              let input = snap.inputsByKey[key], let fold = input.fold, fold.held,
              input.record != nil || !CountdownEffects.cardsForSignedInAccount(input, snap.ctx).isEmpty
        else { return }
        var records = snap.records
        let nextRev = snap.revCounter + 1
        records[key] = CountdownEffects.computeRecord(fold, snap.ctx, rev: nextRev)
        let latestFacts = await facts.snapshot()
        guard expected.matchesSignedIn(latestFacts), latestFacts.foldsByKey[key]?.held == true else { return }
        await recordStore.write(revCounter: nextRev, records: records)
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
            for _ in 0..<8 {
                let fresh = await self.captureSnapshot()
                guard expected.matchesSignedIn(fresh.ctx),
                      let freshInput = fresh.inputsByKey[key],
                      case .begin(let op, let rule)? = CountdownEffects.effectWork(
                        freshInput, fresh.ctx, totalLiveCards: fresh.totalLiveCards, self.config, scope: .redraw
                      )
                else { return }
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
            var (rev, records) = await recordStore.readAll()
            let latestFacts = await facts.snapshot()
            guard ownership.matchesSignedIn(latestFacts), latestFacts.foldsByKey[recordKey]?.held == true else { return }
            rev = max(rev + 1, content.rev)
            var stamped = content; stamped.rev = rev
            records[recordKey] = stamped
            await recordStore.write(revCounter: rev, records: records)
        case .deleteRecord(let recordKey):
            var (rev, records) = await recordStore.readAll()
            let latestFacts = await facts.snapshot()
            guard ownership.matches(latestFacts) else { return }
            if records.removeValue(forKey: recordKey) != nil { await recordStore.write(revCounter: rev, records: records) }
        case .begin(let op, let rule):
            let lockAccount = snapshot.ctx.signedInAccountTag ?? snapshot.ctx.signOutOpenForAccountTag ?? ""
            let lockKey = CountdownEffectLock.lockKey(accountTag: lockAccount, key: key)
            try? await lock.withLock(key: lockKey) {
                await self.executeOpBodyUnderLock(op, rule: rule, key: key, snapshot: snapshot, ownership: ownership)
            }
        }
    }

    private func executeOpBodyUnderLock(
        _ op: CountdownOpKind, rule: String, key: String, snapshot: PassSnapshot, ownership: OpOwnership
    ) async {
        switch op {
        case .remAdd(let payload):
            await executeRemAddUnderLock(payload, rule: rule, key: key, ownership: ownership, isReplace: false)
        case .remRemove(_, let id, let rb, let stop, let delivered, let andThen):
            await executeRemRemoveUnderLock(
                key: key, id: id, readback: rb, stop: stop, delivered: delivered, andThen: andThen,
                rule: rule, ownership: ownership
            )
        case .rowRemove(_, let id):
            let freshFacts = await facts.snapshot()
            guard ownership.matches(freshFacts) else { return }
            markAndRemoveNotifications(pendingID: nil, deliveredID: id)
            emit(Signposts.messagesCountdownRowRemove, rule: rule)
        case .cardEnd(_, let cardID, let stop):
            await executeCardEndUnderLock(
                key: key, cardID: cardID, stop: stop, rule: rule, fallbackCards: snapshot.liveCards, ownership: ownership
            )
        case .cardStart:
            await executeCardStartUnderLock(key: key, rule: rule, ownership: ownership)
        case .cardRedraw(_, let cardID, _, _, let fallbackStaleWallMs):
            let freshSnap = await captureSnapshot()
            guard ownership.matchesSignedIn(freshSnap.ctx),
                  let card = freshSnap.liveCards.first(where: { $0.id == cardID && $0.accountTag == ownership.accountTag })
            else { return }
            var freshContent = card.content
            if !card.isPushed, let fold = freshSnap.inputsByKey[key]?.fold {
                freshContent.endServerMs = fold.endServerMs
                if let now = freshSnap.ctx.serverNowMs { freshContent.zero = now >= fold.endServerMs }
            }
            let freshStamp = card.isPushed ? card.appliedStamp : freshContent.stamp
            let freshStale = CountdownEffects.staleWallMs(freshSnap.ctx, endServerMs: freshContent.endServerMs)
                ?? card.staleWallMs ?? fallbackStaleWallMs
            redrawPendingCardIDs.remove(cardID)
            emit(Signposts.messagesCountdownActivityUpdate, rule: rule)
            do {
                _ = try await activityKit.update(
                    cardID: cardID, content: freshContent, staleWallMs: freshStale, timestampSeconds: freshStamp
                )
                failedOpCountsThisPass.removeValue(forKey: .cardRedraw(cardID))
            } catch {
                redrawPendingCardIDs.insert(cardID)
                failedOpCountsThisPass[.cardRedraw(cardID), default: 0] += 1
            }
        }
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
        var local = freshInput.local
        guard !local.stopMark, !local.nseMark, local.rem != .consumed,
              freshSnap.ctx.notifAuth,
              CountdownEffects.wants(freshFold, local, freshSnap.ctx)
        else { return }
        guard let payload = recomputeAddPayload(initialPayload, input: freshInput, ctx: freshSnap.ctx, isReplace: isReplace) else {
            return
        }
        CountdownEffects.recordIntent(&local, op: .remAdd(payload), fold: freshFold)
        await facts.saveLocalState(local, for: key, accountTag: freshSnap.ctx.signedInAccountTag)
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
        var postInput = postSnap.inputsByKey[key] ?? CountdownKeyInput(key: key, local: local)
        var postLocal = postInput.local
        let landed = CountdownEffects.isPending(postInput)
        let fired = CountdownEffects.firedEvidence(postInput, postSnap.ctx)
        CountdownEffects.recordResult(&postLocal, result: .added(pending: landed, failed: failed, fired: fired), byOp: true)
        await facts.saveLocalState(postLocal, for: key, accountTag: postSnap.ctx.signedInAccountTag)
        postInput.local = postLocal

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
        andThen: CountdownReminderPayload?, rule: String, ownership: OpOwnership
    ) async {
        let op: CountdownOpKind = .remRemove(key: key, id: id, readback: readback, stop: stop, delivered: delivered, andThen: andThen)
        let freshSnap = await captureSnapshot()
        guard ownership.matches(freshSnap.ctx) else { return }
        let freshInput = freshSnap.input(for: key)
        var local = freshInput.local
        CountdownEffects.recordIntent(&local, op: op, fold: freshInput.fold)
        let sawFire = CountdownEffects.firedEvidence(freshInput, freshSnap.ctx)
        await facts.saveLocalState(local, for: key, accountTag: freshSnap.ctx.signedInAccountTag)
        markAndRemoveNotifications(pendingID: id, deliveredID: delivered ? id : nil)
        emit(Signposts.messagesCountdownReminder, rule: rule)

        let deliveredList = await notifications.deliveredNotifications()
        let postFacts = await facts.snapshot()
        guard ownership.matches(postFacts) else { return }
        var postLocal = local
        let postDelivered = deliveredList.contains { $0.key == key && !removedDeliveredIDsThisPass.contains($0.id) }
        CountdownEffects.recordResult(&postLocal, result: .removed(readback, fired: sawFire, rang: postDelivered), byOp: true)
        if stop { postLocal.stopRemoveOpen = false }
        await facts.saveLocalState(postLocal, for: key, accountTag: freshSnap.ctx.signedInAccountTag)

        if let nextPayload = andThen, postLocal.rem == .none {
            await executeRemAddUnderLock(nextPayload, rule: CountdownEffectsRule.add, key: key, ownership: ownership, isReplace: true)
        }
    }

    private func executeCardEndUnderLock(
        key: String, cardID: String, stop: Bool, rule: String, fallbackCards: [CountdownCardSnapshot], ownership: OpOwnership
    ) async {
        let freshSnap = await captureSnapshot()
        guard ownership.matches(freshSnap.ctx) else { return }
        let freshInput = freshSnap.input(for: key)
        var local = freshInput.local
        let saveIntent = !local.endingCardIDs.contains(cardID)
        if saveIntent { local.endingCardIDs.append(cardID) }
        let stamp = endStamp(for: cardID, in: freshSnap.liveCards, fallback: fallbackCards)
        if saveIntent { await facts.saveLocalState(local, for: key, accountTag: freshSnap.ctx.signedInAccountTag) }
        emit(Signposts.messagesCountdownActivityEnd, rule: rule)
        do {
            try await activityKit.end(cardID: cardID, timestampSeconds: stamp)
            failedOpCountsThisPass.removeValue(forKey: .cardEnd(cardID))
        } catch {
            failedOpCountsThisPass[.cardEnd(cardID), default: 0] += 1
            return
        }
        let postSnap = await captureSnapshot()
        guard ownership.matches(postSnap.ctx) else { return }
        let postInput = postSnap.inputsByKey[key] ?? CountdownKeyInput(key: key, local: local)
        var postLocal = postInput.local
        Self.clearCardTracking(cardID, in: &postLocal, clearStopEnd: stop)
        await facts.saveLocalState(postLocal, for: key, accountTag: postSnap.ctx.signedInAccountTag)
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

        var local = freshInput.local
        let startIntentID = UUID().uuidString
        localStartInFlightKeys.insert(key); local.startIntentCardID = startIntentID
        let req = CountdownActivityStartRequest(
            accountTag: accountTag, key: key, endServerMs: endServerMs, staleWallMs: staleWallMs,
            initialStamp: verificationStamp - 1, startIntentID: local.startIntentCardID ?? startIntentID
        )
        await facts.saveLocalState(local, for: key, accountTag: accountTag)

        guard let started = try? await activityKit.start(req) else {
            guard !isStopped else { return }
            let failFacts = await facts.snapshot()
            if !isStopped, ownership.matchesSignedIn(failFacts) {
                startRefused = true
                failedOpCountsThisPass[.cardStart(key)] = CountdownChoices.maxOpFailuresPerPass
                local.startIntentCardID = nil
                await facts.saveLocalState(local, for: key, accountTag: accountTag)
            }
            return
        }
        guard !isStopped else { return }
        let afterStartSnap = await captureSnapshot()
        guard !isStopped else { return }
        guard ownership.matchesSignedIn(afterStartSnap.ctx) else {
            // Ownership changed while `activityKit.start` was in flight: end the landed card at
            // once without mutating the new account's local state (B2).
            emit(Signposts.messagesCountdownActivityEnd, rule: CountdownEffectsRule.cardWrongAccountOrStop)
            try? await activityKit.end(cardID: started.id, timestampSeconds: CountdownEffects.endStampSeconds(for: started, config))
            return
        }
        emit(Signposts.messagesCountdownActivityStart, rule: rule)
        let verify = CountdownCardContent(endServerMs: endServerMs, zero: false, stamp: verificationStamp)
        let readback = try? await activityKit.update(cardID: started.id, content: verify, staleWallMs: staleWallMs, timestampSeconds: verificationStamp)

        let postSnap = await captureSnapshot()
        guard ownership.matchesSignedIn(postSnap.ctx) else {
            // Ownership changed while verification update was in flight: end the landed card at
            // once without mutating the new account's local state (B2).
            emit(Signposts.messagesCountdownActivityEnd, rule: CountdownEffectsRule.cardWrongAccountOrStop)
            try? await activityKit.end(cardID: started.id, timestampSeconds: CountdownEffects.endStampSeconds(for: readback ?? started, config))
            return
        }
        var postInput = postSnap.inputsByKey[key] ?? CountdownKeyInput(key: key, local: local)
        var postLocal = postInput.local
        let id = started.id, verified = readback?.content.stamp == verificationStamp
        if verified, !postLocal.verifiedCardIDs.contains(id) { postLocal.verifiedCardIDs.append(id) }
        emit(Signposts.messagesCountdownActivityStart, rule: verified ? CountdownEffectsRule.cardVerified : CountdownEffectsRule.cardUnverified)
        if postLocal.seenBoot != postSnap.ctx.bootSession { postLocal.seenCardIDs = []; postLocal.seenBoot = postSnap.ctx.bootSession }
        if !postLocal.seenCardIDs.contains(id) { postLocal.seenCardIDs.append(id) }
        postLocal.seenDrainByCardID[id] = postSnap.ctx.drainsCompleted
        postLocal.startIntentCardID = nil
        await facts.saveLocalState(postLocal, for: key, accountTag: accountTag)
        postInput.local = postLocal

        // Post-start check under the SAME lock (R5 / §13.3).
        let d = CountdownEffects.desired(postInput, postSnap.ctx, totalLiveCards: postSnap.totalLiveCards, config)
        guard d.ends.contains(where: { $0.id == started.id && $0.rule == CountdownEffectsRule.cardWrongAccountOrStop }) else { return }
        if !postLocal.endingCardIDs.contains(started.id) {
            postLocal.endingCardIDs.append(started.id)
            await facts.saveLocalState(postLocal, for: key, accountTag: accountTag)
        }
        emit(Signposts.messagesCountdownActivityEnd, rule: CountdownEffectsRule.cardWrongAccountOrStop)
        try? await activityKit.end(cardID: started.id, timestampSeconds: CountdownEffects.endStampSeconds(for: readback ?? started, config))
        await updateLocal(postLocal, for: key, accountTag: accountTag) { Self.clearCardTracking(started.id, in: &$0, clearStopEnd: false) }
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

    private func updateLocal(
        _ base: CountdownLocalState, for key: String, accountTag: String?, onlyIfChanged: Bool = false,
        _ mutate: (inout CountdownLocalState) -> Void
    ) async {
        var next = base
        mutate(&next)
        if !onlyIfChanged || next != base { await facts.saveLocalState(next, for: key, accountTag: accountTag) }
    }

    private func markAndRemoveNotifications(pendingID: String?, deliveredID: String?) {
        if let id = pendingID, !id.isEmpty { removedPendingIDsThisPass.insert(id); notifications.removePending(identifiers: [id]) }
        if let id = deliveredID, !id.isEmpty { removedDeliveredIDsThisPass.insert(id); notifications.removeDelivered(identifiers: [id]) }
    }

    private static func clearStop(in local: inout CountdownLocalState, clearMark: Bool) {
        if clearMark { local.stopMark = false }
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
        failedOpCountsThisPass.removeAll(); removedPendingIDsThisPass.removeAll(); removedDeliveredIDsThisPass.removeAll()
    }

    private func isWorkFailedThisPass(_ work: CountdownWork) -> Bool {
        let opKey: FailedOpKey
        switch work {
        case .begin(.remAdd(let p), _): opKey = .remAdd(p.key)
        case .begin(.cardStart(let key, _, _, _), _): opKey = .cardStart(key)
        case .begin(.cardEnd(_, let id, _), _): opKey = .cardEnd(id)
        case .begin(.cardRedraw(_, let id, _, _, _), _): opKey = .cardRedraw(id)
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
