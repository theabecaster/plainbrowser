import Foundation
@testable import Messages
import MessagesCore
import Testing

/// Smoke tests for L2 step B: `CountdownEffectsRunner`, `CountdownEffectLock`, and the
/// controllable test fakes (`CountdownEffectFakes`).
@Suite struct CountdownEffectsRunnerTests {
    static let account = "acctA"
    static let nowMs: UInt64 = 10_000_000

    static func sampleFold(
        key: String = "k1", conversationID: String = "c1", label: String = "I'm on",
        endServerMs: UInt64 = nowMs + 600_000, answer: CountdownAnswer? = .going, isHidden: Bool = false
    ) -> CountdownFoldSnapshot {
        CountdownFoldSnapshot(
            key: key, conversationID: conversationID, messageID: "m-" + key, thread: "t1",
            title: "Ana", senderName: "Ana", senderAccountID: "s1", isGroup: false, label: label,
            seq: 7, startServerMs: nowMs - 60_000, endServerMs: endServerMs, state: .running,
            held: true, void: false, member: true, deleted: false, isMine: false, provisional: false,
            senderLeft: false, goingNames: ["Leo"], effectiveAnswer: answer, selectionAnswer: answer,
            isHidden: isHidden, isMuted: false, senderBlocked: false, isSuppressed: false, historyIncomplete: false
        )
    }

    static func makeEnv(
        config: CountdownEffectsConfig = .default, fold: CountdownFoldSnapshot = sampleFold()
    ) -> FakeCountdownEnvironment {
        let env = FakeCountdownEnvironment(accountTag: Self.account, serverNowMs: Self.nowMs, config: config)
        env.facts.setFold(fold)
        return env
    }

    /// 1. A serial pass arms an account-tagged reminder, writes the App Group record, starts and
    /// verifies a local Live Activity, and schedules the next boundary.
    @Test func passArmsReminderAndStartsLocalCard() async throws {
        let fold = Self.sampleFold()
        let env = Self.makeEnv(fold: fold)

        await env.runner.runPassAndWait()

        let pending = env.notifications.pendingSnapshot()
        #expect(pending.count == 1)
        let req = try #require(pending.first)
        #expect(req.id == CountdownEffects.reminderID(accountTag: Self.account, key: "k1"))
        #expect(req.accountTag == Self.account)
        #expect(req.endServerMs == fold.endServerMs)
        #expect(env.facts.localState(for: "k1").rem == .armed)

        let cards = env.activityKit.liveSnapshot()
        #expect(cards.count == 1)
        let card = try #require(cards.first)
        #expect(!card.isPushed)
        #expect(card.accountTag == Self.account)
        #expect(env.facts.localState(for: "k1").verifiedCardIDs == [card.id])
        #expect(env.recordStore.record(for: "k1")?.label == "I'm on")
        let boundary = await env.runner.scheduledBoundaryServerMs
        #expect(boundary != nil)
    }

    /// 2. Can't removes the pending reminder at once without the lock, ends the live card first,
    /// writes the durable stop mark, and cleans up the App Group record.
    @Test func cantRemovesAtOnceAndEndsCard() async {
        let env = Self.makeEnv()
        await env.runner.runPassAndWait()
        #expect(env.notifications.pendingSnapshot().count == 1)
        #expect(env.activityKit.liveSnapshot().count == 1)

        await env.runner.handleCant(key: "k1")
        await env.runner.waitUntilIdle()

        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.recordStore.record(for: "k1") == nil)
        #expect(env.facts.localState(for: "k1").stopMark == true)
        #expect(env.facts.localState(for: "k1").rem == .none)
        #expect(env.rulesHit.contains(CountdownEffectsRule.cantFirstRemoval))
        #expect(env.rulesHit.contains(CountdownEffectsRule.cantEndsCardsFirst))
        #expect(env.facts.recordedAnswers.last?.answer == .out)
    }

    /// 3. R5: when a local card start is in flight, Can't removes the reminder at once without the
    /// lock, queues behind the start in `waiting`, and ends the card as soon as the start finishes.
    @Test func localStartInFlightMakesCantWaitR5() async {
        let env = Self.makeEnv()
        env.activityKit.deferCalls = true

        // Start a pass: reminder arms immediately, then local card start suspends in FakeActivityKit.
        await env.runner.schedulePass()
        await env.activityKit.waitForQueuedCalls(atLeast: 1)

        #expect(env.notifications.pendingSnapshot().count == 1)
        let inFlight = await env.runner.isLocalStartInFlight(for: "k1")
        #expect(inFlight == true)

        // Can't arrives while local start is in flight: reminder goes at once; Can't waits.
        await env.runner.handleCant(key: "k1")

        #expect(env.notifications.pendingSnapshot().isEmpty)
        let waitingCount = await env.runner.waitingTapCount(for: "k1")
        #expect(waitingCount == 1)
        #expect(env.facts.localState(for: "k1").stopMark == false)
        #expect(env.rulesHit.contains(CountdownEffectsRule.cantFirstRemoval))
        #expect(env.rulesHit.contains(CountdownEffectsRule.tapWaitsForStart))

        // Let the suspended local start land (and allow verification + subsequent end to proceed).
        env.activityKit.deferCalls = false
        #expect(env.activityKit.applyNextCall())
        await env.runner.waitUntilIdle()

        // Waiting Can't drained first, set stopMark, and ended the newly landed card.
        let waitingAfter = await env.runner.waitingTapCount(for: "k1")
        #expect(waitingAfter == 0)
        #expect(env.facts.localState(for: "k1").stopMark == true)
        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.recordStore.record(for: "k1") == nil)
        #expect(env.rulesHit.contains(CountdownEffectsRule.cantEndsCardsFirst))
    }

    /// 4. Lock deadline path: verifies `CountdownEffectLock.Failure.timedOut` (including with a
    /// `flock` directory) and verifies Can't bypasses a stalled `remAdd` lock via `13.7.stopDeadline`,
    /// after which the stalled add's post-add check (`13.3.stopMarkAfterAdd`) cleans up a late landing.
    @Test func lockDeadlineBypassesStalledLock() async throws {
        // Direct lock deadline + flock check in a temporary directory.
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-lock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let directLock = CountdownEffectLock(lockDirectory: tempDir)
        let directKey = CountdownEffectLock.lockKey(accountTag: Self.account, key: "k1")
        let (enteredStream, enteredCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        let holder = Task {
            try await directLock.withLock(key: directKey) {
                let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
                enteredCont.yield(releaseCont)
                enteredCont.finish()
                for await _ in releaseStream { break }
            }
        }
        var enteredIter = enteredStream.makeAsyncIterator()
        let nextCont = await enteredIter.next()
        let releaseCont = try #require(nextCont)
        #expect(directLock.isLocked(key: directKey))
        await #expect(throws: CountdownEffectLock.Failure.timedOut) {
            try await directLock.withLock(key: directKey, deadlineMs: 25) {}
        }
        releaseCont.yield()
        releaseCont.finish()
        try await holder.value
        #expect(!directLock.isLocked(key: directKey))

        // Runner lock deadline path: stalled remAdd holds the lock; Can't hits 13.7.stopDeadline.
        var fastConfig = CountdownEffectsConfig.default
        fastConfig.stopFastPathDeadlineMs = 30
        let fold = Self.sampleFold()
        let env = Self.makeEnv(config: fastConfig, fold: fold)

        // Seed a verified live card so Can't must also end it while the lock is stalled by remAdd.
        let seededCard = CountdownCardSnapshot(
            id: "local-seeded", key: "k1", accountTag: Self.account, isPushed: false,
            content: CountdownCardContent(endServerMs: fold.endServerMs, zero: false, stamp: 10_060),
            appliedStamp: 10_060, staleWallMs: fold.endServerMs
        )
        env.activityKit.seedCard(seededCard)
        env.facts.setLocalState(
            CountdownLocalState(seenCardIDs: [seededCard.id], seenBoot: 1, verifiedCardIDs: [seededCard.id]),
            for: "k1"
        )

        env.notifications.deferCalls = true
        await env.runner.schedulePass()
        await env.notifications.waitForQueuedCalls(atLeast: 1)

        // Can't runs while remAdd holds the effect lock -> hits stopDeadline and ends card anyway.
        await env.runner.handleCant(key: "k1")

        #expect(env.rulesHit.contains(CountdownEffectsRule.stopDeadline))
        #expect(env.facts.localState(for: "k1").stopMark == true)
        #expect(env.facts.localState(for: "k1").stopRemoveOpen == false)
        #expect(env.activityKit.liveSnapshot().isEmpty)

        // Reorder the earlier removal before the stalled add so the add lands AFTER the removal;
        // the add's post-add check must catch stopMark (13.3.stopMarkAfterAdd) and remove it.
        #expect(env.notifications.queuedCallCount == 2)
        #expect(env.notifications.reorderCall(from: 1, to: 0))
        env.notifications.deferCalls = false
        #expect(env.notifications.applyNextCall()) // removal runs first (no-op)
        #expect(env.notifications.applyNextCall()) // stalled add lands -> post-add check removes it
        await env.runner.waitUntilIdle()

        #expect(env.rulesHit.contains(CountdownEffectsRule.stopMarkAfterAdd))
        #expect(env.notifications.pendingSnapshot().isEmpty)
    }

    /// 5. Process crash drops runner/lock in-memory state; relaunch recovers via `reconciled` even
    /// when iOS delays showing the ring in the delivered list.
    @Test func processCrashAndDelayedRingRecoverOnLaunch() async {
        let fold = Self.sampleFold()
        let env = Self.makeEnv(fold: fold)
        await env.runner.runPassAndWait()

        let reqID = CountdownEffects.reminderID(accountTag: Self.account, key: "k1")
        env.notifications.delayListShowingRing = true
        #expect(env.notifications.fire(id: reqID))
        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.notifications.deliveredSnapshot().isEmpty)
        #expect(env.notifications.hiddenRingsSnapshot().count == 1)

        // Process crashes and relaunches before the delivered list reflects the ring.
        await env.simulateProcessCrash()
        await env.runner.handleLaunch()
        await env.runner.waitUntilIdle()

        #expect(env.facts.localState(for: "k1").rem == .consumed)
        #expect(env.rulesHit.contains(CountdownEffectsRule.consumedReadback))
        #expect(env.notifications.pendingSnapshot().isEmpty)

        // Ring later appears in delivered list; opening the chat removes the delivered row.
        #expect(env.notifications.revealDelayedRings() == 1)
        #expect(env.notifications.deliveredSnapshot().count == 1)
        await env.runner.handleChatOpen(conversationID: fold.conversationID)
        await env.runner.waitUntilIdle()

        #expect(env.notifications.deliveredSnapshot().isEmpty)
        #expect(env.rulesHit.contains(CountdownEffectsRule.rowRemoved))
    }

    /// 6. Exercises fake failure and event-drop/reorder knobs (`failNextAdd`, `failNextStart`,
    /// `dropNextEvent`, `deferEvents`/`reorderEvent`).
    @Test func fakeFailureAndEventKnobsBehaveDeterministically() async {
        let env = Self.makeEnv()

        // A transient add failure is retried within the same pass (matching the model:
        // Reducer.swift:1651-1661, Effects.swift:182, 314), while a refused card start sets
        // startRefused until foreground clears it.
        env.notifications.failNextAdd = true
        env.activityKit.failNextStart = true
        await env.runner.runPassAndWait()

        #expect(env.notifications.pendingSnapshot().count == 1)
        #expect(env.activityKit.liveSnapshot().isEmpty)
        let refusedBefore = await env.runner.isStartRefused
        #expect(refusedBefore == true)

        await env.runner.handleForeground()
        await env.runner.waitUntilIdle()

        let refusedAfter = await env.runner.isStartRefused
        #expect(refusedAfter == false)
        #expect(env.notifications.pendingSnapshot().count == 1)
        #expect(env.activityKit.liveSnapshot().count == 1)

        // Drop and reorder ActivityKit events deterministically.
        let stream = env.activityKit.events()
        env.activityKit.deferEvents = true
        let c1 = env.activityKit.deliverPushToStart(
            accountTag: Self.account, key: "k2",
            content: CountdownCardContent(endServerMs: Self.nowMs + 300_000, zero: false, stamp: 10),
            staleWallMs: Self.nowMs + 300_000
        )
        let c2 = env.activityKit.deliverPushToStart(
            accountTag: Self.account, key: "k3",
            content: CountdownCardContent(endServerMs: Self.nowMs + 400_000, zero: false, stamp: 11),
            staleWallMs: Self.nowMs + 400_000
        )
        #expect(env.activityKit.bufferedEventCount == 2)
        #expect(env.activityKit.reorderEvent(from: 1, to: 0))
        // Drop the first event (now c2) and deliver the second (c1).
        env.activityKit.dropNextEvent = true
        #expect(env.activityKit.deliverNextEvent() == false)
        #expect(env.activityKit.deliverNextEvent() == true)

        var iterator = stream.makeAsyncIterator()
        let received = await iterator.next()
        #expect(received == .started(c1))
        _ = c2
    }

    /// 7. Persistent reminder add failures in a pass must not block independent card work (App
    /// Group record write and local Live Activity start) for the same key; a later pass retries
    /// once the OS error clears.
    @Test func failedReminderAddStillStartsLocalCard() async throws {
        let env = Self.makeEnv()
        env.notifications.failAllAdds = true

        await env.runner.runPassAndWait()

        #expect(env.notifications.pendingSnapshot().isEmpty)
        let refused = await env.runner.isStartRefused
        #expect(refused == false)
        let cards = env.activityKit.liveSnapshot()
        #expect(cards.count == 1)
        let card = try #require(cards.first)
        #expect(env.facts.localState(for: "k1").verifiedCardIDs == [card.id])
        #expect(env.recordStore.record(for: "k1")?.label == "I'm on")

        // Once the persistent OS error clears, a later pass retries the reminder add cleanly.
        env.notifications.failAllAdds = false
        await env.runner.runPassAndWait()
        #expect(env.notifications.pendingSnapshot().count == 1)
        #expect(env.activityKit.liveSnapshot().count == 1)
    }

    /// 8. When reminder adds persistently fail and card start fails in the same pass, `startRefused`
    /// is set and holds across non-foreground passes (which still retry the reminder) until
    /// `handleForeground`.
    @Test func refusedCardStartWaitsForNextForeground() async {
        let env = Self.makeEnv()
        env.notifications.failAllAdds = true
        env.activityKit.failNextStart = true

        await env.runner.runPassAndWait()

        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.recordStore.record(for: "k1") == nil)
        let refusedAfterFail = await env.runner.isStartRefused
        #expect(refusedAfterFail == true)

        // A non-foreground trigger retries the reminder once OS adds recover, keeping card start suppressed.
        env.notifications.failAllAdds = false
        await env.runner.handleDrained()
        await env.runner.waitUntilIdle()

        #expect(env.notifications.pendingSnapshot().count == 1)
        #expect(env.activityKit.liveSnapshot().isEmpty)
        let refusedAfterDrain = await env.runner.isStartRefused
        #expect(refusedAfterDrain == true)

        // Foreground clears `startRefused` and starts the local card.
        await env.runner.handleForeground()
        await env.runner.waitUntilIdle()

        let refusedAfterForeground = await env.runner.isStartRefused
        #expect(refusedAfterForeground == false)
        #expect(env.activityKit.liveSnapshot().count == 1)
    }

    /// 9. Regression for step C property walk failure (`seed:pushed-live | injectFailure |
    /// swipe(push-1) | tap(k1, in, row:false)`): a transient `notifications.add` failure when the
    /// user taps In must be retried in the same pass (matching the model: `Reducer.swift:1651-1661`,
    /// `Effects.swift:182, 314`, `Properties.swift:227-233, 291-293`), leaving the reminder armed.
    @Test func transientAddFailureAfterPushedSwipeAndTapRetriesToArm() async {
        let fold = Self.sampleFold(answer: nil)
        let env = Self.makeEnv(fold: fold)

        // seed:pushed-live — pushed card live, unanswered (not yet armable).
        let content = CountdownCardContent(endServerMs: fold.endServerMs, zero: false, stamp: 101)
        let pushed = env.activityKit.deliverPushToStart(
            accountTag: Self.account, key: "k1", content: content, staleWallMs: fold.endServerMs
        )
        await env.runner.handleActivityEvent(.started(pushed))
        await env.runner.waitUntilIdle()
        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.activityKit.liveSnapshot().map(\.id) == [pushed.id])

        // injectFailure — arms one-shot failNextAdd while no reminder add is owed yet.
        env.notifications.failNextAdd = true
        await env.runner.runPassAndWait()
        #expect(env.notifications.failNextAdd == true)

        // swipe(push-1) — sets goneBoot for this boot; still unanswered, failNextAdd still armed.
        #expect(env.activityKit.swipe(cardID: pushed.id))
        await env.runner.handleActivityEvent(.stateChanged(cardID: pushed.id, key: "k1", dismissedOrEnded: true))
        await env.runner.waitUntilIdle()
        #expect(env.facts.localState(for: "k1").goneBoot == env.clock.bootSession)
        #expect(env.activityKit.liveSnapshot().isEmpty)

        // tap(k1, in, row:false) — first add hits the transient failure and must retry to arm.
        await env.runner.handleAnswer(.going, for: "k1", fromRow: false)
        await env.runner.waitUntilIdle()

        #expect(env.notifications.failNextAdd == false)
        #expect(env.notifications.pendingSnapshot().map(\.key) == ["k1"])
        #expect(env.facts.localState(for: "k1").rem == .armed)
        #expect(env.activityKit.liveSnapshot().isEmpty)
    }

    // MARK: B2 — Ownership & Session-Epoch Guards Across Lock Waits and Awaits

    private static func holdLock(
        _ lock: CountdownEffectLock, key: String
    ) async throws -> (holder: Task<Void, any Error>, release: AsyncStream<Void>.Continuation) {
        let (enteredStream, enteredCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        let holder = Task {
            try await lock.withLock(key: key) {
                let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
                enteredCont.yield(releaseCont)
                enteredCont.finish()
                for await _ in releaseStream { break }
            }
        }
        var iter = enteredStream.makeAsyncIterator()
        let nextCont = await iter.next()
        let releaseCont = try #require(nextCont)
        #expect(lock.isLocked(key: key))
        return (holder, releaseCont)
    }

    private static func waitForLockWaiter(_ lock: CountdownEffectLock, key: String) async {
        while lock.waiterCount(key: key) == 0 {
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    /// B2.1: switching accounts (or bumping session epoch) while a reminder add waits on the
    /// effect lock drops account A's stale add instead of arming under account B or mixing words.
    @Test func accountSwitchDuringLockWaitDropsReminderAdd() async throws {
        let foldA = Self.sampleFold(key: "k1", label: "AcctA Secret", answer: .going)
        let env = Self.makeEnv(fold: foldA)
        let lockKey = CountdownEffectLock.lockKey(accountTag: Self.account, key: "k1")

        let held = try await Self.holdLock(env.lock, key: lockKey)
        await env.runner.schedulePass()
        await Self.waitForLockWaiter(env.lock, key: lockKey)

        // Account switches to acctB (unanswered on the same key "k1") during the lock wait.
        let foldB = Self.sampleFold(key: "k1", label: "AcctB Secret", answer: nil)
        env.facts.mutate { s in
            s.signedInAccountTag = "acctB"
            s.sessionEpoch += 1
            s.foldsByKey = ["k1": foldB]
            s.localByKey = [:]
        }

        held.release.yield()
        held.release.finish()
        try await held.holder.value
        await env.runner.waitUntilIdle()

        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.notifications.removalsSubmitted == 0)
        #expect(!env.rulesHit.contains(CountdownEffectsRule.armed))
        #expect(env.facts.localState(for: "k1").rem == .none)

        // Same accountTag after a re-enrollment (sessionEpoch bumped) also drops the stale add.
        let envEpoch = Self.makeEnv(fold: foldA)
        let heldEpoch = try await Self.holdLock(envEpoch.lock, key: lockKey)
        await envEpoch.runner.schedulePass()
        await Self.waitForLockWaiter(envEpoch.lock, key: lockKey)

        envEpoch.facts.mutate { s in
            s.sessionEpoch += 1
            s.foldsByKey = ["k1": Self.sampleFold(key: "k1", label: "Reenrolled", answer: nil)]
            s.localByKey = [:]
        }

        heldEpoch.release.yield()
        heldEpoch.release.finish()
        try await heldEpoch.holder.value
        await envEpoch.runner.waitUntilIdle()

        #expect(envEpoch.notifications.pendingSnapshot().isEmpty)
        #expect(envEpoch.notifications.removalsSubmitted == 0)
        #expect(!envEpoch.rulesHit.contains(CountdownEffectsRule.armed))
        #expect(envEpoch.facts.localState(for: "k1").rem == .none)
    }

    /// B2.2: switching accounts while a deferred reminder add is in flight immediately undoes the
    /// landed request for the old account without polluting the new account's local state.
    @Test func accountSwitchDuringDeferredAddRemovesLandedRequest() async {
        let foldA = Self.sampleFold(key: "k1", label: "AcctA Secret", answer: .going)
        let env = Self.makeEnv(fold: foldA)

        env.notifications.deferCalls = true
        await env.runner.schedulePass()
        await env.notifications.waitForQueuedCalls(atLeast: 1)

        // Account switches to acctB while acctA's `notifications.add` is suspended.
        let foldB = Self.sampleFold(key: "k1", label: "AcctB Secret", answer: nil)
        env.facts.mutate { s in
            s.signedInAccountTag = "acctB"
            s.sessionEpoch += 1
            s.foldsByKey = ["k1": foldB]
            s.localByKey = [:]
        }

        env.notifications.deferCalls = false
        #expect(env.notifications.applyNextCall())
        await env.runner.waitUntilIdle()

        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.rulesHit.contains(CountdownEffectsRule.signOutLateAddRemoved))
        #expect(env.facts.localState(for: "k1").rem == .none)
    }

    /// B2.3: when the fold disappears during the lock wait, `recomputeAddPayload` returns `nil`
    /// and the stale reminder add is dropped without calling `notifications.add`.
    @Test func foldDisappearingDuringLockWaitDropsReminderAdd() async throws {
        let env = Self.makeEnv()
        let lockKey = CountdownEffectLock.lockKey(accountTag: Self.account, key: "k1")

        let held = try await Self.holdLock(env.lock, key: lockKey)
        await env.runner.schedulePass()
        await Self.waitForLockWaiter(env.lock, key: lockKey)

        // Fold disappears before the add acquires the lock.
        env.facts.mutate { s in
            s.foldsByKey.removeValue(forKey: "k1")
        }

        held.release.yield()
        held.release.finish()
        try await held.holder.value
        await env.runner.waitUntilIdle()

        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.notifications.removalsSubmitted == 0)
        #expect(!env.rulesHit.contains(CountdownEffectsRule.armed))
        #expect(env.facts.localState(for: "k1").rem == .none)
    }

    /// B2.4: a card start whose ownership changes during the lock wait is dropped, and a deferred
    /// card start that lands after an account switch is ended at once without mutating B's state.
    @Test func cardStartUnderSwitchedAccountIsDroppedOrEnded() async throws {
        // Part A: account switches while `activityKit.start` is suspended -> landed card ended at once.
        let env = Self.makeEnv()
        env.activityKit.deferCalls = true
        await env.runner.schedulePass()
        await env.activityKit.waitForQueuedCalls(atLeast: 1)
        let inFlight = await env.runner.isLocalStartInFlight(for: "k1")
        #expect(inFlight == true)

        env.facts.mutate { s in
            s.signedInAccountTag = "acctB"
            s.sessionEpoch += 1
            s.foldsByKey = ["k1": Self.sampleFold(key: "k1", label: "AcctB Secret", answer: nil)]
            s.localByKey = [:]
        }

        env.activityKit.deferCalls = false
        #expect(env.activityKit.applyNextCall())
        await env.runner.waitUntilIdle()

        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.rulesHit.contains(CountdownEffectsRule.cardWrongAccountOrStop))
        #expect(env.facts.localState(for: "k1").verifiedCardIDs.isEmpty)
        #expect(env.facts.localState(for: "k1").seenCardIDs.isEmpty)

        // Part B: account switches while `.cardStart` waits on the lock -> start is dropped completely.
        let fold = Self.sampleFold(key: "k1", answer: .going)
        let envLockWait = Self.makeEnv(fold: fold)
        // Pre-arm reminder and write record so the next pass's locked op is `.cardStart`.
        let scopedID = CountdownEffects.reminderID(accountTag: Self.account, key: "k1")
        try await envLockWait.notifications.add(CountdownReminderPayload(
            id: scopedID, key: "k1", accountTag: Self.account, fireServerMs: fold.endServerMs,
            intervalSeconds: 600, redacted: false, endServerMs: fold.endServerMs,
            title: fold.title, subtitle: CountdownWords.now, body: fold.label, isMine: false,
            conversationID: fold.conversationID, thread: fold.thread, senderAccountID: fold.senderAccountID, seq: fold.seq
        ))
        envLockWait.facts.setLocalState(CountdownLocalState(rem: .armed, remFireServerMs: fold.endServerMs), for: "k1")
        let record = CountdownEffects.computeRecord(
            fold,
            CountdownPhoneContext(
                signedInAccountTag: Self.account, signOutOpenForAccountTag: nil,
                serverNowMs: Self.nowMs, wallNowMs: Self.nowMs, bootSession: 1,
                isForeground: true, unlocked: true, notifAuth: true, laAuth: true,
                showPreviewsAlways: true, startRefused: false, drainsCompleted: 1, openConversationID: nil
            ),
            rev: 1
        )
        await envLockWait.recordStore.write(revCounter: 1, records: ["k1": record])

        let lockKey = CountdownEffectLock.lockKey(accountTag: Self.account, key: "k1")
        let held = try await Self.holdLock(envLockWait.lock, key: lockKey)
        await envLockWait.runner.schedulePass()
        await Self.waitForLockWaiter(envLockWait.lock, key: lockKey)

        envLockWait.facts.mutate { s in
            s.signedInAccountTag = "acctB"
            s.sessionEpoch += 1
            s.foldsByKey = ["k1": Self.sampleFold(key: "k1", label: "AcctB Secret", answer: nil)]
            s.localByKey = [:]
        }

        held.release.yield()
        held.release.finish()
        try await held.holder.value
        await envLockWait.runner.waitUntilIdle()

        #expect(envLockWait.activityKit.liveSnapshot().isEmpty)
        #expect(!envLockWait.rulesHit.contains(CountdownEffectsRule.cardStart))
        #expect(envLockWait.facts.localState(for: "k1").verifiedCardIDs.isEmpty)
    }

    // MARK: B3 — Can't Ends Cards Before Answer Processing / Catch-Up / Redraw (R5 Design (b))

    /// B3.1: when `recordAnswer` stalls (e.g. awaiting DB lookup or network catch-up), Can't has
    /// already persisted the stop, removed the reminder, and ended every live card BEFORE
    /// `recordAnswer` returns.
    @Test func cantEndsCardBeforeStalledRecordAnswerReturns() async throws {
        let env = Self.makeEnv()
        await env.runner.runPassAndWait()
        #expect(env.activityKit.liveSnapshot().count == 1)
        #expect(env.notifications.pendingSnapshot().count == 1)

        let (enteredStream, enteredCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        env.facts.setBeforeAnswerHook { _, _, _ in
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            enteredCont.yield(releaseCont)
            enteredCont.finish()
            for await _ in releaseStream { break }
        }

        let cantTask = Task { await env.runner.handleCant(key: "k1") }
        var enteredIter = enteredStream.makeAsyncIterator()
        let nextCont = await enteredIter.next()
        let releaseCont = try #require(nextCont)

        // While `recordAnswer` is still suspended, the card and reminder must already be gone.
        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.facts.localState(for: "k1").stopMark == true)
        #expect(env.rulesHit.contains(CountdownEffectsRule.cantEndsCardsFirst))
        #expect(env.facts.recordedAnswers.isEmpty)

        releaseCont.yield()
        releaseCont.finish()
        await cantTask.value
        await env.runner.waitUntilIdle()

        #expect(env.facts.recordedAnswers.count == 1)
        #expect(env.facts.recordedAnswers[0].answer == .out)
        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.recordStore.record(for: "k1") == nil)
    }

    /// B3.2: an ignored Can't (`.ignoredNotAnswerable`) still ended the live card first before
    /// lifting its stop per the model's lift rule (`Reducer.swift:1525-1533`); a late Can't
    /// (`.ignoredLate`) ends the card and keeps the stop.
    @Test func ignoredCantStillEndedCardBeforeLiftingStop() async {
        // Subcase A: an unmatched pushed card (`fold == nil`, `seenDrain == drainsCompleted`) keeps
        // its card alive across passes under row 8, and `recordAnswer` returns `.ignoredNotAnswerable`.
        // Can't must STILL end the card first before lifting `stopMark`.
        let env = FakeCountdownEnvironment(accountTag: Self.account, serverNowMs: Self.nowMs)
        let pushed = env.activityKit.deliverPushToStart(
            accountTag: Self.account, key: "k1",
            content: CountdownCardContent(endServerMs: Self.nowMs + 600_000, zero: false, stamp: 10),
            staleWallMs: Self.nowMs + 600_000
        )
        await env.runner.handleActivityEvent(.started(pushed))
        await env.runner.waitUntilIdle()
        #expect(env.activityKit.liveSnapshot().map(\.id) == [pushed.id])
        env.clearRulesHit()

        await env.runner.handleCant(key: "k1")
        await env.runner.waitUntilIdle()

        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.rulesHit.contains(CountdownEffectsRule.cantEndsCardsFirst))
        #expect(env.facts.localState(for: "k1").stopMark == false)

        // Subcase B: a late Can't (`.ignoredLate`, during the post-zero settle window) ends the
        // live card first and keeps `stopMark` (model §13.7).
        let envLate = Self.makeEnv()
        await envLate.runner.runPassAndWait()
        #expect(envLate.activityKit.liveSnapshot().count == 1)
        envLate.clock.advanceServer(byMs: 605_000)
        envLate.facts.setAnswerHandler { _, _, _, _ in .ignoredLate }
        envLate.clearRulesHit()

        await envLate.runner.handleCant(key: "k1")
        await envLate.runner.waitUntilIdle()

        #expect(envLate.activityKit.liveSnapshot().isEmpty)
        #expect(envLate.notifications.pendingSnapshot().isEmpty)
        #expect(envLate.rulesHit.contains(CountdownEffectsRule.cantEndsCardsFirst))
        #expect(envLate.facts.localState(for: "k1").stopMark == true)
    }

    /// B3.3: a process crash between the durable stop write and `recordAnswer` (before the first
    /// card end applies) leaves `stopMark` and `stopEndOpen` durable so the next launch ends the
    /// card on its first pass.
    @Test func processStopBetweenStopWriteAndAnswerEndsCardOnNextLaunch() async throws {
        let env = Self.makeEnv()
        await env.runner.runPassAndWait()
        let liveCard = try #require(env.activityKit.liveSnapshot().first)

        // Defer ActivityKit so the lock-free end pauses immediately after the durable stop write
        // and BEFORE `recordAnswer` is ever invoked.
        env.activityKit.deferCalls = true
        let cantTask = Task { await env.runner.handleCant(key: "k1") }
        await env.activityKit.waitForQueuedCalls(atLeast: 1)

        // Durable stop intents are written and the card end was queued before `recordAnswer` ran.
        #expect(env.facts.recordedAnswers.isEmpty)
        #expect(env.facts.localState(for: "k1").stopMark == true)
        #expect(env.facts.localState(for: "k1").stopEndOpen == [liveCard.id])
        #expect(env.activityKit.liveSnapshot().map(\.id) == [liveCard.id])

        // Simulate process termination dropping the unapplied end call before `recordAnswer`.
        await env.simulateProcessCrash()
        _ = env.activityKit.calls.drop(at: 0)
        env.activityKit.deferCalls = false
        await cantTask.value

        #expect(env.facts.recordedAnswers.isEmpty)
        #expect(env.facts.localState(for: "k1").stopMark == true)
        #expect(env.facts.localState(for: "k1").stopEndOpen == [liveCard.id])
        #expect(env.activityKit.liveSnapshot().map(\.id) == [liveCard.id])

        // Next launch recovers the durable stop and ends the live card immediately.
        await env.runner.handleLaunch()
        await env.runner.waitUntilIdle()

        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.facts.localState(for: "k1").stopMark == true)
        #expect(env.facts.localState(for: "k1").stopEndOpen.isEmpty)
        #expect(env.facts.localState(for: "k1").stopRemoveOpen == false)
        #expect(env.recordStore.record(for: "k1") == nil)
    }

    // MARK: L2 Review Round 1 — Part B Runner & Adapter Tests (#6, #7, #8, #11, #12, #13, #14, #16)

    private final class OneShotGate: @unchecked Sendable {
        private let lock = NSLock()
        private var triggered = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if triggered { return false }
            triggered = true
            return true
        }
    }

    /// L2 r1 #6a: In then Can't on one key with In's `recordAnswer` stalled ends with the stop
    /// still set (earlier In resuming after a newer Can't must never clear the newer Can't's stop).
    @Test func inThenCantWithStalledInAnswerEndsWithStopSet() async throws {
        let env = Self.makeEnv(fold: Self.sampleFold(answer: nil))
        await env.runner.runPassAndWait()

        let (enteredStream, enteredCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        env.facts.setBeforeAnswerHook { answer, _, _ in
            guard answer == .going else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            enteredCont.yield(releaseCont)
            enteredCont.finish()
            for await _ in releaseStream { break }
        }

        let inTask = Task { await env.runner.handleAnswer(.going, for: "k1") }
        var iter = enteredStream.makeAsyncIterator()
        let nextCont = await iter.next()
        let releaseIn = try #require(nextCont)

        // Newer Can't arrives while earlier In's answer is stalled.
        await env.runner.handleCant(key: "k1")
        #expect(env.facts.localState(for: "k1").stopMark == true)
        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.notifications.pendingSnapshot().isEmpty)

        // Release earlier In: it must NOT clear Can't's stop or arm a reminder/card.
        releaseIn.yield()
        releaseIn.finish()
        await inTask.value
        await env.runner.waitUntilIdle()

        #expect(env.facts.localState(for: "k1").stopMark == true)
        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.recordStore.record(for: "k1") == nil)
    }

    /// L2 r1 #6b: a reminder removal (`executeRemRemoveUnderLock`) completing after a concurrent
    /// Can't stop merges ONLY its removal fields into the CURRENT durable local state under the
    /// per-key fence, keeping `stopMark == true` instead of writing back a stale pre-stop snapshot.
    @Test func removalCompletingAfterConcurrentStopKeepsStop() async throws {
        var fastConfig = CountdownEffectsConfig.default
        fastConfig.stopFastPathDeadlineMs = 20
        let fold = Self.sampleFold()
        let env = Self.makeEnv(config: fastConfig, fold: fold)
        await env.runner.runPassAndWait()
        #expect(env.notifications.pendingSnapshot().count == 1)
        #expect(env.activityKit.liveSnapshot().count == 1)

        // Edit the label so the next pass enters `executeRemRemoveUnderLock` (`13.3#2` replace,
        // `stop == false`, `andThen != nil`) rather than a lock-free `.early` at-once removal.
        env.facts.mutate { s in s.foldsByKey["k1"]?.label = "Updated label" }

        // Pause `executeRemRemoveUnderLock` right after `markAndRemoveNotifications` (when pending
        // just became empty) at its post-removal `deliveredNotifications()` call.
        let gate = OneShotGate()
        let (enteredStream, enteredCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        let notifications = env.notifications
        notifications.setBeforeDeliveredHook {
            guard notifications.pendingSnapshot().isEmpty, gate.claim() else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            enteredCont.yield(releaseCont)
            enteredCont.finish()
            for await _ in releaseStream { break }
        }

        await env.runner.schedulePass()
        var iter = enteredStream.makeAsyncIterator()
        let nextCont = await iter.next()
        let releaseRemove = try #require(nextCont)
        notifications.setBeforeDeliveredHook(nil)

        // Concurrent Can't runs while `executeRemRemoveUnderLock` is paused holding the lock.
        await env.runner.handleCant(key: "k1")
        #expect(env.facts.localState(for: "k1").stopMark == true)
        #expect(env.activityKit.liveSnapshot().isEmpty)

        // Resume the paused removal: it must merge field-by-field and KEEP `stopMark == true`.
        releaseRemove.yield()
        releaseRemove.finish()
        await env.runner.waitUntilIdle()

        #expect(env.facts.localState(for: "k1").stopMark == true)
        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.activityKit.liveSnapshot().isEmpty)
    }

    /// L2 r1 #6c: waiting taps reserve their FIFO slot synchronously at intake (before any await)
    /// and are NOT removed from `waitingTaps` until processing completes.
    @Test func waitingTapFIFOReservedSynchronouslyAndKeptUntilProcessed() async throws {
        let env = Self.makeEnv()
        env.activityKit.deferCalls = true
        await env.runner.schedulePass()
        await env.activityKit.waitForQueuedCalls(atLeast: 1)
        let inFlight = await env.runner.isLocalStartInFlight(for: "k1")
        #expect(inFlight == true)

        // Pause Can't inside its intake `cantFirstRemoval` (`deliveredNotifications()`) to prove
        // its FIFO slot is ALREADY reserved synchronously before that await.
        let intakeGate = OneShotGate()
        let (intakeStream, intakeCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        env.notifications.setBeforeDeliveredHook {
            guard intakeGate.claim() else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            intakeCont.yield(releaseCont)
            intakeCont.finish()
            for await _ in releaseStream { break }
        }

        let cantTask = Task { await env.runner.handleCant(key: "k1") }
        var intakeIter = intakeStream.makeAsyncIterator()
        let nextIntake = await intakeIter.next()
        let releaseIntake = try #require(nextIntake)
        env.notifications.setBeforeDeliveredHook(nil)

        // Slot already reserved while Can't is suspended inside intake; In queues strictly behind it.
        let countAfterCantReserve = await env.runner.waitingTapCount(for: "k1")
        #expect(countAfterCantReserve == 1)
        await env.runner.handleAnswer(.going, for: "k1")
        let countAfterInReserve = await env.runner.waitingTapCount(for: "k1")
        #expect(countAfterInReserve == 2)

        releaseIntake.yield()
        releaseIntake.finish()
        await cantTask.value

        // Pause Can't while `drainReadyWaitingTaps` processes it to verify it is NOT removed before processed.
        let (drainStream, drainCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        env.facts.setBeforeAnswerHook { answer, _, _ in
            guard answer == .out else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            drainCont.yield(releaseCont)
            drainCont.finish()
            for await _ in releaseStream { break }
        }

        env.activityKit.deferCalls = false
        #expect(env.activityKit.applyNextCall())
        var drainIter = drainStream.makeAsyncIterator()
        let nextDrain = await drainIter.next()
        let releaseDrain = try #require(nextDrain)

        // Both Can't (currently processing) and In remain in `waitingTaps` until Can't finishes!
        let countWhileProcessing = await env.runner.waitingTapCount(for: "k1")
        #expect(countWhileProcessing == 2)

        releaseDrain.yield()
        releaseDrain.finish()
        await env.runner.waitUntilIdle()

        let countFinal = await env.runner.waitingTapCount(for: "k1")
        #expect(countFinal == 0)
        #expect(env.facts.recordedAnswers.map(\.answer) == [.out, .going])
    }

    /// L2 r1 #7: unconditional ends (`13.4#8a` wrong account / stop, `13.4#8left`) run BEFORE any
    /// catch-up is awaited; and a failed catch-up leaves an unmatched own-account pushed card
    /// outstanding so later opportunities (foreground, next drain) retry until a qualifying drain succeeds.
    @Test func unmatchedPushEndsUnconditionallyBeforeCatchUpAndRetriesFailedCatchUp() async {
        let env = FakeCountdownEnvironment(accountTag: Self.account, serverNowMs: Self.nowMs)
        env.facts.setLocalState(CountdownLocalState(stopMark: true), for: "k-stopped")
        env.facts.mutate { s in s.leftKeys.insert("k-left") }

        // Part A: wrong account (8a), stopped (8a), and left conversation (8left) end immediately
        // without calling `requestCatchUp()`.
        let wrongAcct = env.activityKit.deliverPushToStart(
            accountTag: "acctB", key: "k-wrong",
            content: CountdownCardContent(endServerMs: Self.nowMs + 600_000, zero: false, stamp: 10),
            staleWallMs: Self.nowMs + 600_000
        )
        let stoppedCard = env.activityKit.deliverPushToStart(
            accountTag: Self.account, key: "k-stopped",
            content: CountdownCardContent(endServerMs: Self.nowMs + 600_000, zero: false, stamp: 11),
            staleWallMs: Self.nowMs + 600_000
        )
        let leftCard = env.activityKit.deliverPushToStart(
            accountTag: Self.account, key: "k-left",
            content: CountdownCardContent(endServerMs: Self.nowMs + 600_000, zero: false, stamp: 12),
            staleWallMs: Self.nowMs + 600_000
        )
        await env.runner.handleActivityEvent(.started(wrongAcct))
        await env.runner.handleActivityEvent(.started(stoppedCard))
        await env.runner.handleActivityEvent(.started(leftCard))
        await env.runner.waitUntilIdle()

        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.facts.catchUpRequests == 0)

        // Part B: unmatched own-account pushed card keeps its read outstanding when catch-up fails
        // and retries on foreground and next drain until a qualifying drain succeeds.
        final class AttemptCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int { lock.withLock { value += 1; return value } }
        }
        let attempts = AttemptCounter()
        env.facts.setCatchUpHandler { snap in
            let n = attempts.next()
            if n < 3 { return false }
            snap.drainStartGeneration += 1
            snap.drainsCompleted = snap.drainStartGeneration
            return true
        }

        let ownStray = env.activityKit.deliverPushToStart(
            accountTag: Self.account, key: "k-unmatched",
            content: CountdownCardContent(endServerMs: Self.nowMs + 600_000, zero: false, stamp: 13),
            staleWallMs: Self.nowMs + 600_000
        )
        await env.runner.handleActivityEvent(.started(ownStray))
        await env.runner.waitUntilIdle()
        #expect(env.facts.catchUpRequests == 1)
        #expect(env.activityKit.liveSnapshot().map(\.id) == [ownStray.id])

        // Foreground retries the outstanding read (attempt 2 still fails -> card stays live).
        await env.runner.handleForeground()
        await env.runner.waitUntilIdle()
        #expect(env.facts.catchUpRequests == 2)
        #expect(env.activityKit.liveSnapshot().map(\.id) == [ownStray.id])

        // Next drain retries (attempt 3 succeeds with a qualifying drain -> card ends via 13.4#8end).
        await env.runner.handleDrained()
        await env.runner.waitUntilIdle()
        #expect(env.facts.catchUpRequests == 3)
        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.rulesHit.contains(CountdownEffectsRule.cardUnmatchedEnded))
    }

    /// L2 r1 #8 (runner): sighting is recorded BEFORE requesting catch-up; a drain already in
    /// progress when the card appeared does NOT qualify; a drain started after sighting DOES; and
    /// a relaunch between sighting and drain still requires a new drain started after launch.
    @Test func row8SightingRecordedBeforeCatchUpAndRequiresDrainStartedAfterSighting() async {
        let env = FakeCountdownEnvironment(accountTag: Self.account, serverNowMs: Self.nowMs)
        // Drain #2 is ALREADY in progress (`drainStartGeneration == 2`, `drainsCompleted == 1`).
        env.facts.mutate { s in
            s.drainStartGeneration = 2
            s.drainsCompleted = 1
        }

        final class SightingCapture: @unchecked Sendable {
            private let lock = NSLock()
            var seenAtCatchUp: Int?
            func set(_ v: Int?) { lock.withLock { seenAtCatchUp = v } }
            func get() -> Int? { lock.withLock { seenAtCatchUp } }
        }
        let capture = SightingCapture()
        let factsRef = env.facts
        let pushed = env.activityKit.deliverPushToStart(
            accountTag: Self.account, key: "k-row8",
            content: CountdownCardContent(endServerMs: Self.nowMs + 600_000, zero: false, stamp: 10),
            staleWallMs: Self.nowMs + 600_000
        )
        factsRef.setBeforeCatchUpHook {
            capture.set(factsRef.localState(for: "k-row8").seenDrainByCardID[pushed.id])
        }

        await env.runner.handleActivityEvent(.started(pushed))
        await env.runner.waitUntilIdle()

        // First sighting was persisted with drainStartGeneration == 2 BEFORE requestCatchUp() ran.
        #expect(capture.get() == 2)
        #expect(env.activityKit.liveSnapshot().map(\.id) == [pushed.id])

        // Completing drain #2 (which was already in progress) does NOT qualify (`2 > 2` is false).
        factsRef.setBeforeCatchUpHook(nil)
        env.facts.mutate { s in s.drainsCompleted = 2 }
        await env.runner.handleDrained()
        await env.runner.waitUntilIdle()
        #expect(env.activityKit.liveSnapshot().map(\.id) == [pushed.id])

        // Relaunch between sighting and qualifying drain resets generations & normalizes sighting to 0.
        await env.simulateProcessRelaunch()
        await env.runner.handleLaunch()
        await env.runner.waitUntilIdle()
        #expect(env.facts.localState(for: "k-row8").seenDrainByCardID[pushed.id] == 0)
        #expect(env.activityKit.liveSnapshot().map(\.id) == [pushed.id])

        // A new drain started AFTER relaunch completes (`1 > 0`) -> ends via `13.4#8end`.
        env.facts.mutate { s in s.drainStartGeneration = 1; s.drainsCompleted = 1 }
        await env.runner.handleDrained()
        await env.runner.waitUntilIdle()
        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.rulesHit.contains(CountdownEffectsRule.cardUnmatchedEnded))
    }

    /// L2 r1 #11 (runner): Can't from an incoming countdown message notification (`fromRow: false`,
    /// non-reminder `notificationID`) does NOT consume a reminder that never rang, so a later In
    /// can arm; a rejected tap on that incoming row removes it by its real identifier.
    @Test func cantFromIncomingMessageNotificationDoesNotConsumeUnrangReminder() async {
        let env = Self.makeEnv(fold: Self.sampleFold(answer: nil))
        await env.runner.runPassAndWait()
        #expect(env.facts.localState(for: "k1").rem == .none)

        await env.runner.handleCant(key: "k1", fromRow: false, notificationID: "incoming-msg-1")
        await env.runner.waitUntilIdle()

        #expect(env.facts.localState(for: "k1").stopMark == true)
        #expect(env.facts.localState(for: "k1").rem == .none)
        #expect(env.facts.recordedAnswers.last?.fromRow == true)

        // Later In lifts the stop and arms the reminder cleanly because it was never consumed.
        await env.runner.handleAnswer(.going, for: "k1", fromRow: false)
        await env.runner.waitUntilIdle()

        #expect(env.facts.localState(for: "k1").stopMark == false)
        #expect(env.facts.localState(for: "k1").rem == .armed)
        #expect(env.notifications.pendingSnapshot().count == 1)

        // Rejected tap on the incoming message row removes that row by its real identifier.
        env.facts.setAnswerHandler { _, _, _, _ in .ignoredLate }
        await env.runner.handleAnswer(.going, for: "k1", fromRow: false, notificationID: "incoming-msg-2")
        await env.runner.waitUntilIdle()

        #expect(env.notifications.removedDeliveredIdentifiers.contains("incoming-msg-2"))
        #expect(env.facts.localState(for: "k1").rowAnsweredNothing == false)
    }

    /// L2 r1 #12: an echo `.contentUpdated` of Plain's own update causes NO new redraw; a pushed
    /// update with a higher `w` redraws ONCE; and if read-back `w` advances mid-redraw, Plain
    /// retries with content and timestamp carrying the SAME new stamp.
    @Test func redrawEchoIgnoredAndHigherWRedrawsOnceAndRetriesOnReadbackAdvance() async throws {
        let fold = Self.sampleFold()
        let env = Self.makeEnv(fold: fold)
        env.activityKit.emitContentUpdateOnUpdate = true
        await env.runner.startObservingActivityEvents()

        let pushed = env.activityKit.deliverPushToStart(
            accountTag: Self.account, key: "k1",
            content: CountdownCardContent(endServerMs: fold.endServerMs, zero: false, stamp: 100),
            staleWallMs: fold.endServerMs
        )
        await env.runner.handleActivityEvent(.started(pushed))
        await env.runner.waitUntilIdle()
        // Allow any echoed event on the observation stream to settle.
        try? await Task.sleep(for: .milliseconds(15))
        await env.runner.waitUntilIdle()

        let countAfterInitialDraw = env.activityKit.updateCalls.count
        #expect(countAfterInitialDraw >= 1)
        let currentLive = try #require(env.activityKit.liveSnapshot().first { $0.id == pushed.id })

        // Direct echo of Plain's own update at w = 100 must cause ZERO new redraws.
        await env.runner.handleActivityEvent(.contentUpdated(currentLive))
        await env.runner.waitUntilIdle()
        #expect(env.activityKit.updateCalls.count == countAfterInitialDraw)

        // A server-pushed update with a higher w = 105 must redraw ONCE (and its echo ignored).
        env.activityKit.clearUpdateCalls()
        let higherContent = CountdownCardContent(endServerMs: fold.endServerMs + 300_000, zero: false, stamp: 105)
        env.activityKit.deliverChannelContent(key: "k1", content: higherContent, staleWallMs: fold.endServerMs + 300_000)
        for _ in 0..<200 {
            if !env.activityKit.updateCalls.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(2))
        }
        await env.runner.waitUntilIdle()
        try? await Task.sleep(for: .milliseconds(15))
        await env.runner.waitUntilIdle()

        #expect(env.activityKit.updateCalls.count == 1)
        let higherCall = try #require(env.activityKit.updateCalls.first)
        #expect(higherCall.content.stamp == 105)
        #expect(higherCall.timestampSeconds == 105)

        // Mid-update read-back advance: push w = 110 right as Plain attempts w = 105 -> retries
        // once at w = 110, sending matching (content.stamp == timestampSeconds) on EVERY call.
        env.activityKit.clearUpdateCalls()
        env.facts.mutate { s in s.foldsByKey["k1"]?.label = "Moved" }
        let advanceGate = OneShotGate()
        let kitRef = env.activityKit
        let endFor110 = fold.endServerMs + 600_000
        kitRef.setBeforeUpdateHook {
            guard advanceGate.claim() else { return }
            kitRef.deliverChannelContent(
                key: "k1",
                content: CountdownCardContent(endServerMs: endFor110, zero: false, stamp: 110),
                staleWallMs: endFor110
            )
        }
        await env.runner.handleDrained(keys: ["k1"])
        await env.runner.waitUntilIdle()
        for _ in 0..<200 {
            if env.activityKit.updateCalls.count >= 2 { break }
            try? await Task.sleep(for: .milliseconds(2))
        }
        await env.runner.waitUntilIdle()
        kitRef.setBeforeUpdateHook(nil)

        let retryCalls = env.activityKit.updateCalls
        #expect(retryCalls.count >= 2)
        #expect(retryCalls.allSatisfy { $0.content.stamp == $0.timestampSeconds })
        #expect(retryCalls.first?.timestampSeconds == 105)
        #expect(retryCalls.last?.timestampSeconds == 110)
        #expect(env.activityKit.liveSnapshot().first?.drawn?.label == "Moved")

        await env.runner.stop()
    }

    /// L2 r1 #13: App Group record writes serialize atomically with sign-out deletion and Hide
    /// redaction on the record store actor; a sign-out deletion between a tap's read and write
    /// leaves NO record, and a redaction between read and write is never overwritten with full words.
    @Test func signOutDeletionBetweenTapReadAndWriteLeavesNoRecord() async throws {
        // Subcase A: sign-out deletion between tap's read and tap's record write -> no record left.
        let env = Self.makeEnv()
        await env.runner.runPassAndWait()
        #expect(env.recordStore.record(for: "k1")?.label == "I'm on")

        let gate = OneShotGate()
        let (enteredStream, enteredCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        env.recordStore.setBeforeUpdateHook {
            guard gate.claim() else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            enteredCont.yield(releaseCont)
            enteredCont.finish()
            for await _ in releaseStream { break }
        }

        let tapTask = Task { await env.runner.handleAnswer(.late, for: "k1") }
        var iter = enteredStream.makeAsyncIterator()
        let nextCont = await iter.next()
        let releaseTap = try #require(nextCont)
        env.recordStore.setBeforeUpdateHook(nil)

        // Sign-out runs and deletes records through the same record store actor while tap is paused.
        await env.runner.handleSignOut(accountTag: Self.account)
        await env.runner.waitUntilIdle()
        #expect(env.recordStore.snapshot().records.isEmpty)

        // Resume delayed tap: its stale revision check fails and re-check sees signed out -> empty.
        releaseTap.yield()
        releaseTap.finish()
        await tapTask.value
        await env.runner.waitUntilIdle()

        #expect(env.recordStore.snapshot().records.isEmpty)

        // Subcase B: Hide redaction between tap's read and write -> final record stays redacted.
        let envHide = Self.makeEnv()
        await envHide.runner.runPassAndWait()
        #expect(envHide.recordStore.record(for: "k1")?.words == .full)

        let hideGate = OneShotGate()
        let (hideEntered, hideEnteredCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        envHide.recordStore.setBeforeUpdateHook {
            guard hideGate.claim() else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            hideEnteredCont.yield(releaseCont)
            hideEnteredCont.finish()
            for await _ in releaseStream { break }
        }

        let tapHideTask = Task { await envHide.runner.handleAnswer(.late, for: "k1") }
        var hideIter = hideEntered.makeAsyncIterator()
        let nextHideCont = await hideIter.next()
        let releaseHideTap = try #require(nextHideCont)
        envHide.recordStore.setBeforeUpdateHook(nil)

        envHide.facts.mutate { s in s.foldsByKey["k1"]?.isHidden = true }
        await envHide.runner.handleHide(key: "k1")
        await envHide.runner.waitUntilIdle()
        #expect(envHide.recordStore.record(for: "k1")?.words == .redacted)

        releaseHideTap.yield()
        releaseHideTap.finish()
        await tapHideTask.value
        await envHide.runner.waitUntilIdle()

        #expect(envHide.recordStore.record(for: "k1")?.words == .redacted)
        #expect(envHide.recordStore.record(for: "k1")?.label == nil)
    }

    /// L2 r1 #14: failure to open the cross-process lock file throws `Failure.lockUnavailable`
    /// (never fails open); ordinary locked ops defer cleanly, while explicitly lock-free removal
    /// paths (`cantFirstRemoval` / `stopWithoutLock`) still run.
    @Test func unopenableLockPathThrowsDistinctErrorAndDefersOrdinaryOps() async throws {
        // A regular file passed as `lockDirectory` guarantees `open(fileURL)` fails with ENOTDIR.
        let blockingFile = FileManager.default.temporaryDirectory.appending(path: "plain-cd-badlock-\(UUID().uuidString)")
        try Data("not-a-directory".utf8).write(to: blockingFile)
        defer { try? FileManager.default.removeItem(at: blockingFile) }

        let badLock = CountdownEffectLock(lockDirectory: blockingFile)
        await #expect(throws: CountdownEffectLock.Failure.lockUnavailable) {
            try await badLock.withLock(key: "acctA:k1") {}
        }

        let fold = Self.sampleFold()
        let env = FakeCountdownEnvironment(accountTag: Self.account, serverNowMs: Self.nowMs, lockDirectory: blockingFile)
        env.facts.setFold(fold)

        // Ordinary locked ops (`remAdd`, `cardStart`) must defer rather than running without lock.
        await env.runner.runPassAndWait()
        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.activityKit.liveSnapshot().isEmpty)

        // Explicitly lock-free removal paths (Can't first removal & stopWithoutLock) still run.
        let scopedID = CountdownEffects.reminderID(accountTag: Self.account, key: "k1")
        try await env.notifications.add(CountdownReminderPayload(
            id: scopedID, key: "k1", accountTag: Self.account, fireServerMs: fold.endServerMs,
            intervalSeconds: 600, redacted: false, endServerMs: fold.endServerMs,
            title: fold.title, subtitle: CountdownWords.now, body: fold.label, isMine: false,
            conversationID: fold.conversationID, thread: fold.thread, senderAccountID: fold.senderAccountID, seq: fold.seq
        ))
        let seededCard = CountdownCardSnapshot(
            id: "local-seeded", key: "k1", accountTag: Self.account, isPushed: false,
            content: CountdownCardContent(endServerMs: fold.endServerMs, zero: false, stamp: 10_060),
            appliedStamp: 10_060, staleWallMs: fold.endServerMs
        )
        env.activityKit.seedCard(seededCard)
        env.facts.setLocalState(
            CountdownLocalState(rem: .armed, remFireServerMs: fold.endServerMs, seenCardIDs: [seededCard.id], seenBoot: 1, verifiedCardIDs: [seededCard.id]),
            for: "k1"
        )

        await env.runner.handleCant(key: "k1")
        await env.runner.waitUntilIdle()

        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.facts.localState(for: "k1").stopMark == true)
    }

    /// L2 r1 #16: inline pass/fast-path/lookup limits live in `CountdownChoices`, and when a pass
    /// hits its per-pass step limit, it schedules a continuation pass so remaining keys still finish.
    @Test func passWorkLimitSchedulesContinuationSoAllKeysFinish() async {
        // Verify moved constants exist in CountdownChoices with expected values.
        #expect(CountdownChoices.minPassSteps == 64)
        #expect(CountdownChoices.passStepsPerKey == 16)
        #expect(CountdownChoices.maxStopFastPathSteps == 16)
        #expect(CountdownChoices.maxAtOnceStepsPerKey == 4)
        #expect(CountdownChoices.maxFastRedrawSteps == 8)
        #expect(CountdownChoices.maxRedrawRetries == 4)
        #expect(CountdownChoices.lookupHorizonMs == 6 * MessagesRules.hourMs)

        // Cap each pass to 1 step across 4 armable keys; continuation passes must finish all 4.
        let cappedConfig = CountdownEffectsConfig(minPassSteps: 1, passStepsPerKey: 0)
        let env = FakeCountdownEnvironment(accountTag: Self.account, serverNowMs: Self.nowMs, config: cappedConfig)
        env.activityKit.setActivitiesEnabled(false)
        for i in 1...4 {
            let key = "k\(i)"
            env.facts.setFold(Self.sampleFold(key: key, conversationID: "c\(i)", endServerMs: Self.nowMs + UInt64(i * 120_000)))
        }

        await env.runner.runPassAndWait()

        #expect(env.notifications.pendingSnapshot().count == 4)
        for i in 1...4 {
            #expect(env.facts.localState(for: "k\(i)").rem == .armed)
        }
    }

    /// Lead Ruling B (2026-12-13): a pushed card for an unknown key with no fold and no known row
    /// (never seen on this phone, even while `leftKeys` holds other seen keys from a left chat)
    /// stays live until a qualifying queue read completes, and then ends with `13.4#8end` (not
    /// `13.4#8left`).
    @Test func neverSeenStrayPushedCardKeptUntilQualifyingReadThenEndsWithRow8End() async {
        let env = FakeCountdownEnvironment(accountTag: Self.account, serverNowMs: Self.nowMs)
        env.facts.mutate { s in
            s.leftKeys.insert("k-seen-left")
            s.drainStartGeneration = 3
            s.drainsCompleted = 2
        }
        // Catch-up fails initially so no qualifying drain completes yet.
        env.facts.setCatchUpHandler { _ in false }

        let stray = env.activityKit.deliverPushToStart(
            accountTag: Self.account, key: "k-never-seen-unknown",
            content: CountdownCardContent(endServerMs: Self.nowMs + 600_000, zero: false, stamp: 15),
            staleWallMs: Self.nowMs + 600_000
        )
        await env.runner.handleActivityEvent(.started(stray))
        await env.runner.waitUntilIdle()

        // Kept live while no qualifying read has completed; neither 8left nor 8end fired.
        #expect(env.activityKit.liveSnapshot().map(\.id) == [stray.id])
        #expect(env.facts.localState(for: "k-never-seen-unknown").seenDrainByCardID[stray.id] == 3)
        #expect(!env.rulesHit.contains(CountdownEffectsRule.cardConversationLeft))
        #expect(!env.rulesHit.contains(CountdownEffectsRule.cardUnmatchedEnded))

        // Completing the already-in-progress drain (gen 3 == seenDrain 3) still keeps it live.
        env.facts.mutate { s in s.drainsCompleted = 3 }
        await env.runner.handleDrained()
        await env.runner.waitUntilIdle()
        #expect(env.activityKit.liveSnapshot().map(\.id) == [stray.id])
        #expect(!env.rulesHit.contains(CountdownEffectsRule.cardUnmatchedEnded))

        // Once a qualifying read started after sighting completes (gen 4 > seenDrain 3), it ends
        // specifically under row 8 (`13.4#8end`), never `13.4#8left`.
        env.facts.mutate { s in
            s.drainStartGeneration = 4
            s.drainsCompleted = 4
        }
        await env.runner.handleDrained()
        await env.runner.waitUntilIdle()

        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.rulesHit.contains(CountdownEffectsRule.cardUnmatchedEnded))
        #expect(!env.rulesHit.contains(CountdownEffectsRule.cardConversationLeft))
    }

    /// L2 r1 #5 (runner): sign-out reconciles armed records against a ring that occurred while
    /// Plain was away before deleting, and a persistence failure on `setSignOutOpen` keeps the
    /// sign-out recovery work queued so a later pass finishes cleanup once writes succeed.
    @Test func signOutReconcilesArmedRingBeforeDeletingAndQueuesRecoveryOnPersistFailure() async {
        let env = Self.makeEnv()
        await env.runner.runPassAndWait()
        let reqID = CountdownEffects.reminderID(accountTag: Self.account, key: "k1")
        #expect(env.facts.localState(for: "k1").rem == .armed)
        #expect(env.activityKit.liveSnapshot().count == 1)

        // Reminder rings while Plain is away; runner has not reconciled yet.
        #expect(env.notifications.fire(id: reqID))
        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.notifications.deliveredSnapshot().count == 1)
        env.clearRulesHit()

        // Inject persistence failure for sign-out intent write.
        env.facts.failSignOutPersist = true
        await env.runner.handleSignOut(accountTag: Self.account)

        // Armed record was reconciled against the ring (`13.3#5`) BEFORE sign-out failed, and
        // recovery work stayed queued on the runner.
        #expect(env.facts.localState(for: "k1").rem == .consumed)
        #expect(env.rulesHit.contains(CountdownEffectsRule.consumedReadback))
        let queuedCount = await env.runner.pendingSignOutRecoveryCount
        #expect(queuedCount == 1)
        #expect(env.facts.signOutCompletions.isEmpty)

        // Once persistence recovers, the next pass completes sign-out cleanup cleanly.
        env.facts.failSignOutPersist = false
        await env.runner.runPassAndWait()

        let queuedAfter = await env.runner.pendingSignOutRecoveryCount
        #expect(queuedAfter == 0)
        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.notifications.deliveredSnapshot().isEmpty)
        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.recordStore.snapshot().records.isEmpty)
        #expect(env.facts.signOutCompletions == [Self.account])
    }

    /// L2 r2 F1 (B1): switching accounts between tap acceptance and `facts.recordAnswer` (both
    /// during Can't's stop fast-path before `recordAnswer` is called and inside `recordAnswer`
    /// itself for Can't and In) drops the stale `OpOwnership` so nothing is recorded under B.
    @Test func accountSwitchBetweenAcceptanceAndRecordAnswerDropsUnderAccountB() async throws {
        // Subcase 1: Can't switches from acctA (epoch 1) to acctB (epoch 2) while stop card-end is
        // in flight, BEFORE `facts.recordAnswer` is called.
        let env1 = Self.makeEnv()
        env1.facts.mutate { s in s.sessionEpoch = 1 }
        await env1.runner.runPassAndWait()
        #expect(env1.activityKit.liveSnapshot().count == 1)

        env1.activityKit.deferCalls = true
        let cantTask = Task { await env1.runner.handleCant(key: "k1") }
        await env1.activityKit.waitForQueuedCalls(atLeast: 1)

        // Switch phone to acctB holding the same running countdown key `k1`.
        env1.facts.mutate { s in
            s.signedInAccountTag = "acctB"
            s.sessionEpoch = 2
            s.foldsByKey["k1"] = Self.sampleFold(key: "k1", answer: nil)
            s.localByKey = [:]
        }
        #expect(env1.activityKit.applyNextCall())
        env1.activityKit.deferCalls = false
        await cantTask.value
        await env1.runner.waitUntilIdle()

        #expect(env1.facts.recordedAnswers.isEmpty)
        #expect(env1.facts.currentSnapshot().foldsByKey["k1"]?.effectiveAnswer == nil)

        // Subcase 2: In and Can't switch from acctA (epoch 1) to acctB (epoch 2) AFTER runner
        // enters `facts.recordAnswer` (proving `expectedOwnership` is carried into `recordAnswer`).
        for tappedAnswer in [CountdownAnswer.going, CountdownAnswer.out] {
            let env2 = Self.makeEnv()
            env2.facts.mutate { s in
                s.sessionEpoch = 1
                s.foldsByKey["k1"] = Self.sampleFold(key: "k1", answer: nil)
            }
            let gate = OneShotGate()
            let (entered, enteredCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
            env2.facts.setBeforeAnswerHook { _, _, _ in
                guard gate.claim() else { return }
                let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
                enteredCont.yield(releaseCont)
                enteredCont.finish()
                for await _ in releaseStream { break }
            }

            let tapTask = Task { await env2.runner.handleAnswer(tappedAnswer, for: "k1") }
            var iter = entered.makeAsyncIterator()
            let nextCont = await iter.next()
            let release = try #require(nextCont)
            env2.facts.setBeforeAnswerHook(nil)

            env2.facts.mutate { s in
                s.signedInAccountTag = "acctB"
                s.sessionEpoch = 2
                s.foldsByKey["k1"] = Self.sampleFold(key: "k1", answer: nil)
                s.localByKey = [:]
            }
            release.yield()
            release.finish()
            await tapTask.value
            await env2.runner.waitUntilIdle()

            #expect(env2.facts.recordedAnswers.isEmpty)
            #expect(env2.facts.currentSnapshot().foldsByKey["k1"]?.effectiveAnswer == nil)
        }
    }

    /// L2 r2 F2 (B2): switching accounts while the op intent is being persisted (`saveLocalState`)
    /// aborts before `notifications.add` or `activityKit.start` is ever called (0 attempts, no
    /// pending reminder, no live card), while keeping post-call undo intact.
    @Test func accountSwitchDuringIntentWritePreventsAddAndStartCalls() async {
        // Subcase 1: switch during `remAdd` intent persistence -> zero `notifications.add` calls.
        let envAdd = Self.makeEnv()
        envAdd.activityKit.setActivitiesEnabled(false)
        envAdd.facts.mutate { s in s.sessionEpoch = 1 }
        envAdd.facts.setOnSaveLocalHook { local, _, _ in
            if case .arming = local.rem {
                envAdd.facts.mutate { s in
                    s.signedInAccountTag = "acctB"
                    s.sessionEpoch = 2
                    s.foldsByKey = [:]
                    s.localByKey = [:]
                }
            }
        }
        await envAdd.runner.runPassAndWait()

        #expect(envAdd.notifications.addAttempts == 0)
        #expect(envAdd.notifications.pendingSnapshot().isEmpty)

        // Subcase 2: switch during `cardStart` intent persistence -> zero `activityKit.start` calls.
        let envStart = Self.makeEnv()
        envStart.notifications.setSettings(CountdownNotificationSettings(authorizationAllowed: false, showPreviewsAlways: true))
        envStart.facts.mutate { s in s.sessionEpoch = 1 }
        envStart.facts.setOnSaveLocalHook { local, _, _ in
            if local.startIntentCardID != nil {
                envStart.facts.mutate { s in
                    s.signedInAccountTag = "acctB"
                    s.sessionEpoch = 2
                    s.foldsByKey = [:]
                    s.localByKey = [:]
                }
            }
        }
        await envStart.runner.runPassAndWait()

        #expect(envStart.activityKit.startAttempts == 0)
        #expect(envStart.activityKit.liveSnapshot().isEmpty)
    }

    /// L2 r2 F4a & F4b (#5):
    /// 1. Wildcard sign-out (`*`) removes every card, pending/delivered reminder, and App Group
    ///    record that does not belong to a currently signed-in account while keeping a newly
    ///    signed-in account's own artifacts intact.
    /// 2. A failed App Group record delete must NOT complete sign-out: the durable intent stays
    ///    open across passes and relaunch and completes only once deletion succeeds.
    @Test func wildcardSignOutFailsClosedAndFailedRecordDeleteKeepsSignOutOpenUntilRetry() async throws {
        // Part 1 (F4a): wildcard sign-out while account B is signed in removes A's & legacy
        // artifacts while preserving B's own reminder, card, and App Group record.
        let envWild = FakeCountdownEnvironment(accountTag: "acctB", serverNowMs: Self.nowMs)
        let foldB = Self.sampleFold(key: "kB", conversationID: "cB")
        envWild.facts.setFold(foldB)
        await envWild.runner.runPassAndWait()
        let bRemID = CountdownEffects.reminderID(accountTag: "acctB", key: "kB")
        let bCardID = try #require(envWild.activityKit.liveSnapshot().first?.id)

        // Seed leftover artifacts from an unsigned-out account A plus an untagged legacy reminder.
        let aRemID = CountdownEffects.reminderID(accountTag: "acctA", key: "kA")
        try await envWild.notifications.add(CountdownReminderPayload(
            id: aRemID, key: "kA", accountTag: "acctA", fireServerMs: Self.nowMs + 300_000,
            intervalSeconds: 300, redacted: false, endServerMs: Self.nowMs + 300_000,
            title: "Ana", subtitle: "Now", body: "Leftover A", isMine: false,
            conversationID: "cA", thread: nil, senderAccountID: "s1", seq: 1
        ))
        try await envWild.notifications.add(CountdownReminderPayload(
            id: "countdown.legacyA", key: "legacyA", accountTag: "", fireServerMs: Self.nowMs + 300_000,
            intervalSeconds: 300, redacted: false, endServerMs: Self.nowMs + 300_000,
            title: "Ana", subtitle: "Now", body: "Legacy", isMine: false,
            conversationID: "cA", thread: nil, senderAccountID: "s1", seq: 2
        ))
        envWild.activityKit.seedCard(CountdownCardSnapshot(
            id: "card-a", key: "kA", accountTag: "acctA", isPushed: false,
            content: CountdownCardContent(endServerMs: Self.nowMs + 300_000, zero: false, stamp: 10),
            appliedStamp: 10, staleWallMs: Self.nowMs + 300_000
        ))
        await envWild.recordStore.update { rev, records in
            rev += 1
            records["kA"] = CountdownRecordContent(
                rev: rev, accountTag: "acctA", key: "kA", conversationID: "cA", messageID: "mA",
                words: .full, label: "Secret A", senderName: "Ana", startServerMs: Self.nowMs,
                selection: .going, buttons: true, serverMinusWallMs: 0, goingNames: [], isMine: false
            )
        }

        // Open wildcard sign-out intent and run a pass.
        envWild.facts.mutate { s in s.signOutOpenForAccountTag = CountdownAccountEffectsStore.anyAccountSignOutTag }
        await envWild.runner.runPassAndWait()

        #expect(envWild.notifications.pendingSnapshot().map(\.id) == [bRemID])
        #expect(envWild.activityKit.liveSnapshot().map(\.id) == [bCardID])
        #expect(envWild.recordStore.record(for: "kA") == nil)
        #expect(envWild.recordStore.record(for: "kB")?.accountTag == "acctB")
        #expect(envWild.facts.currentSnapshot().signOutOpenForAccountTag == nil)
        #expect(envWild.facts.signOutCompletions == [CountdownAccountEffectsStore.anyAccountSignOutTag])

        // Part 2 (F4b): failed App Group record delete keeps sign-out open across passes and
        // relaunch until deletion succeeds.
        let envFail = Self.makeEnv()
        await envFail.runner.runPassAndWait()
        #expect(envFail.recordStore.record(for: "k1") != nil)
        #expect(envFail.notifications.pendingSnapshot().count == 1)
        #expect(envFail.activityKit.liveSnapshot().count == 1)

        envFail.recordStore.failDeletes = true
        await envFail.runner.handleSignOut(accountTag: Self.account)
        await envFail.runner.waitUntilIdle()

        // Reminders & cards are gone, but record delete failed -> sign-out MUST stay open!
        #expect(envFail.notifications.pendingSnapshot().isEmpty)
        #expect(envFail.activityKit.liveSnapshot().isEmpty)
        #expect(envFail.recordStore.record(for: "k1") != nil)
        #expect(envFail.facts.currentSnapshot().signOutOpenForAccountTag == Self.account)
        #expect(envFail.facts.signOutCompletions.isEmpty)

        // Relaunch while deletion still fails -> still stays open without completing.
        let runner2 = await envFail.simulateProcessRelaunch()
        await runner2.handleLaunch()
        await runner2.waitUntilIdle()
        #expect(envFail.facts.currentSnapshot().signOutOpenForAccountTag == Self.account)
        #expect(envFail.facts.signOutCompletions.isEmpty)

        // Once App Group deletion recovers, the next pass deletes the record and completes sign-out.
        envFail.recordStore.failDeletes = false
        await runner2.handleLaunch()
        await runner2.waitUntilIdle()
        #expect(envFail.recordStore.snapshot().records.isEmpty)
        #expect(envFail.facts.currentSnapshot().signOutOpenForAccountTag == nil)
        #expect(envFail.facts.signOutCompletions == [Self.account])
    }

    /// Lead pin for L2 r2 F4: when account B is signed in with a live card, pending reminder,
    /// delivered reminder row, and App Group record, an open wildcard (`*`) sign-out intent from
    /// an earlier account whose tag could not be computed removes every foreign artifact of
    /// account A and closes cleanly without touching any of account B's artifacts (same IDs, same
    /// record rev).
    @Test func wildcardSignOutNeverTouchesSignedInAccountArtifacts() async throws {
        let env = FakeCountdownEnvironment(accountTag: "acctB", serverNowMs: Self.nowMs)
        let foldB = Self.sampleFold(
            key: "kB", conversationID: "cB", label: "B active",
            endServerMs: Self.nowMs + 600_000, answer: .going
        )
        let foldBRow = Self.sampleFold(
            key: "kB-row", conversationID: "cB-row", label: "B rang",
            endServerMs: Self.nowMs - 10_000, answer: .going
        )
        env.facts.setFold(foldB)
        env.facts.setFold(foldBRow)

        // Establish B's delivered reminder row on `kB-row` (within settle window), plus B's
        // pending reminder, live card, and App Group record on `kB`.
        let bRemID = CountdownEffects.reminderID(accountTag: "acctB", key: "kB")
        let bRowID = CountdownEffects.reminderID(accountTag: "acctB", key: "kB-row")
        try await env.notifications.add(CountdownReminderPayload(
            id: bRowID, key: "kB-row", accountTag: "acctB", fireServerMs: foldBRow.endServerMs,
            intervalSeconds: 1, redacted: false, endServerMs: foldBRow.endServerMs,
            title: foldBRow.title, subtitle: CountdownWords.now, body: foldBRow.label, isMine: false,
            conversationID: foldBRow.conversationID, thread: foldBRow.thread,
            senderAccountID: foldBRow.senderAccountID, seq: foldBRow.seq
        ))
        #expect(env.notifications.fire(id: bRowID))
        await env.runner.runPassAndWait()

        let bCardBefore = try #require(env.activityKit.liveSnapshot().first)
        #expect(env.activityKit.liveSnapshot().count == 1)
        #expect(bCardBefore.key == "kB" && bCardBefore.accountTag == "acctB")
        let bRemBefore = try #require(env.notifications.pendingSnapshot().first)
        #expect(env.notifications.pendingSnapshot().map(\.id) == [bRemID])
        let bRowBefore = try #require(env.notifications.deliveredSnapshot().first)
        #expect(env.notifications.deliveredSnapshot().map(\.id) == [bRowID])
        let bRecBefore = try #require(env.recordStore.record(for: "kB"))
        #expect(bRecBefore.accountTag == "acctB")
        #expect(env.facts.localState(for: "kB").rem == .armed)
        #expect(env.facts.localState(for: "kB-row").rem == .consumed)

        // Seed foreign artifacts of account A: live cards (on both A's key and B's key), pending
        // reminder, delivered reminder row, and App Group record.
        let aRemID = CountdownEffects.reminderID(accountTag: "acctA", key: "kA")
        let aRowID = CountdownEffects.reminderID(accountTag: "acctA", key: "kA-row")
        try await env.notifications.add(CountdownReminderPayload(
            id: aRemID, key: "kA", accountTag: "acctA", fireServerMs: Self.nowMs + 300_000,
            intervalSeconds: 300, redacted: false, endServerMs: Self.nowMs + 300_000,
            title: "Ana", subtitle: CountdownWords.now, body: "Foreign pending A", isMine: false,
            conversationID: "cA", thread: nil, senderAccountID: "s1", seq: 1
        ))
        try await env.notifications.add(CountdownReminderPayload(
            id: aRowID, key: "kA-row", accountTag: "acctA", fireServerMs: Self.nowMs - 5_000,
            intervalSeconds: 1, redacted: false, endServerMs: Self.nowMs - 5_000,
            title: "Ana", subtitle: CountdownWords.now, body: "Foreign delivered A", isMine: false,
            conversationID: "cA-row", thread: nil, senderAccountID: "s1", seq: 2
        ))
        #expect(env.notifications.fire(id: aRowID))
        env.activityKit.seedCard(CountdownCardSnapshot(
            id: "card-a", key: "kA", accountTag: "acctA", isPushed: false,
            content: CountdownCardContent(endServerMs: Self.nowMs + 300_000, zero: false, stamp: 10),
            appliedStamp: 10, staleWallMs: Self.nowMs + 300_000
        ))
        env.activityKit.seedCard(CountdownCardSnapshot(
            id: "card-a-shared", key: "kB", accountTag: "acctA", isPushed: true,
            content: CountdownCardContent(endServerMs: Self.nowMs + 600_000, zero: false, stamp: 11),
            appliedStamp: 11, staleWallMs: Self.nowMs + 600_000
        ))
        await env.recordStore.update { rev, records in
            rev += 1
            records["kA"] = CountdownRecordContent(
                rev: rev, accountTag: "acctA", key: "kA", conversationID: "cA", messageID: "mA",
                words: .full, label: "Secret A", senderName: "Ana", startServerMs: Self.nowMs,
                selection: .going, buttons: true, serverMinusWallMs: 0, goingNames: [], isMine: false
            )
        }

        #expect(env.notifications.pendingSnapshot().map(\.id).sorted() == [aRemID, bRemID].sorted())
        #expect(env.notifications.deliveredSnapshot().map(\.id).sorted() == [aRowID, bRowID].sorted())
        #expect(env.activityKit.liveSnapshot().map(\.id).sorted() == ["card-a", "card-a-shared", bCardBefore.id].sorted())
        #expect(env.recordStore.record(for: "kA")?.accountTag == "acctA")
        #expect(env.recordStore.record(for: "kB") == bRecBefore)

        env.activityKit.clearUpdateCalls()
        env.recordStore.clearWrittenRecords()

        // Open wildcard "*" sign-out intent from an earlier account whose tag could not be
        // computed, then run the passes to idle.
        env.facts.mutate { s in s.signOutOpenForAccountTag = CountdownChoices.wildcardSignOutTag }
        await env.runner.runPassAndWait()

        // Every foreign artifact of account A is gone, and every artifact of signed-in account B
        // (live card, pending reminder, delivered row, App Group record) is untouched with the
        // same IDs and same record rev.
        let cardsAfter = env.activityKit.liveSnapshot()
        #expect(cardsAfter == [bCardBefore])
        #expect(cardsAfter.map(\.id) == [bCardBefore.id])
        #expect(env.activityKit.updateCalls.isEmpty)

        let pendingAfter = env.notifications.pendingSnapshot()
        #expect(pendingAfter == [bRemBefore])
        #expect(pendingAfter.map(\.id) == [bRemID])

        let deliveredAfter = env.notifications.deliveredSnapshot()
        #expect(deliveredAfter == [bRowBefore])
        #expect(deliveredAfter.map(\.id) == [bRowID])
        #expect(!env.notifications.removedDeliveredIdentifiers.contains(bRowID))

        #expect(env.recordStore.record(for: "kA") == nil)
        let bRecAfter = try #require(env.recordStore.record(for: "kB"))
        #expect(bRecAfter == bRecBefore)
        #expect(bRecAfter.rev == bRecBefore.rev)
        #expect(bRecAfter.accountTag == "acctB")
        #expect(env.recordStore.snapshot().records.keys.sorted() == ["kB"])
        #expect(env.recordStore.writtenRecords.isEmpty)

        // B's durable local state stayed intact and the "*" sign-out intent closed cleanly.
        #expect(env.facts.localState(for: "kB").rem == .armed)
        #expect(env.facts.localState(for: "kB").verifiedCardIDs == [bCardBefore.id])
        #expect(env.facts.localState(for: "kB").goneBoot == nil)
        #expect(env.facts.localState(for: "kB-row").rem == .consumed)
        #expect(env.facts.currentSnapshot().signOutOpenForAccountTag == nil)
        #expect(env.facts.signOutCompletions == [CountdownChoices.wildcardSignOutTag])
    }

    /// L2 r2 F6 (#13, label leak): when Hide lands between building a record write (`.full` words)
    /// and committing inside `recordStore.update(_:)` — even before `revCounter` advances — the
    /// atomic transform drops the stale write so a hidden countdown's label, sender, and going names
    /// never reach the App Group again until explicitly unhidden.
    @Test func hideBetweenBuildingAndWritingRecordStaysRedactedUntilUnhidden() async throws {
        // Subcase 1: `.writeRecord` paused right before `recordStore.update(_:)` while Hide flips
        // `fold.isHidden = true` in facts (without advancing `revCounter`).
        let envPass = FakeCountdownEnvironment(accountTag: Self.account, serverNowMs: Self.nowMs)
        envPass.notifications.setSettings(CountdownNotificationSettings(authorizationAllowed: false, showPreviewsAlways: true))
        var fold1 = Self.sampleFold(key: "k1", label: "Secret Dinner", answer: nil)
        fold1.isMine = true
        fold1.senderName = "Ana"
        fold1.goingNames = ["Ben", "Cy"]
        envPass.facts.setFold(fold1)

        let gate1 = OneShotGate()
        let (entered1, entered1Cont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        envPass.recordStore.setBeforeUpdateHook {
            guard gate1.claim() else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            entered1Cont.yield(releaseCont)
            entered1Cont.finish()
            for await _ in releaseStream { break }
        }

        let passTask = Task { await envPass.runner.runPassAndWait() }
        var iter1 = entered1.makeAsyncIterator()
        let next1 = await iter1.next()
        let release1 = try #require(next1)
        envPass.recordStore.setBeforeUpdateHook(nil)

        // Hide lands in facts right before the atomic update transform runs (revCounter unchanged).
        envPass.facts.mutate { s in s.foldsByKey["k1"]?.isHidden = true }
        envPass.recordStore.clearWrittenRecords()

        release1.yield()
        release1.finish()
        await passTask.value
        await envPass.runner.waitUntilIdle()

        // No `.full` record ever reached the App Group after Hide.
        #expect(envPass.recordStore.writtenRecords.filter { $0.words == .full }.isEmpty)
        if let stored = envPass.recordStore.record(for: "k1") {
            #expect(stored.words == .redacted)
            #expect(stored.label == nil)
            #expect(stored.senderName == nil)
            #expect(stored.goingNames.isEmpty)
        }

        // Subcase 2: live card with existing record; a pass builds a `.full` `.writeRecord` update
        // (new goingNames) and pauses before `recordStore.update(_:)`; Hide lands and redacts the
        // record; resuming the stale `.writeRecord` leaves the stored record redacted and never
        // writes `.full` words after Hide.
        let envLive = FakeCountdownEnvironment(accountTag: Self.account, serverNowMs: Self.nowMs)
        var fold2 = Self.sampleFold(key: "k1", label: "Secret Launch", answer: .going)
        fold2.isMine = false
        fold2.senderName = "Ana"
        fold2.goingNames = ["Ben"]
        envLive.facts.setFold(fold2)
        await envLive.runner.runPassAndWait()
        #expect(envLive.recordStore.record(for: "k1")?.words == .full)

        // Mutate goingNames so the next pass schedules a `.writeRecord` with `.full` words.
        envLive.facts.mutate { s in s.foldsByKey["k1"]?.goingNames = ["Ben", "Cy"] }

        let gate2 = OneShotGate()
        let (entered2, entered2Cont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        envLive.recordStore.setBeforeUpdateHook {
            guard gate2.claim() else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            entered2Cont.yield(releaseCont)
            entered2Cont.finish()
            for await _ in releaseStream { break }
        }

        let passTask2 = Task { await envLive.runner.runPassAndWait() }
        var iter2 = entered2.makeAsyncIterator()
        let next2 = await iter2.next()
        let release2 = try #require(next2)
        envLive.recordStore.setBeforeUpdateHook(nil)

        envLive.facts.mutate { s in s.foldsByKey["k1"]?.isHidden = true }
        await envLive.runner.handleHide(key: "k1")
        let afterHide = try #require(envLive.recordStore.record(for: "k1"))
        #expect(afterHide.words == .redacted)
        #expect(afterHide.label == nil && afterHide.senderName == nil && afterHide.goingNames.isEmpty)

        envLive.recordStore.clearWrittenRecords()
        release2.yield()
        release2.finish()
        await passTask2.value
        await envLive.runner.waitUntilIdle()

        let finalHidden = try #require(envLive.recordStore.record(for: "k1"))
        #expect(finalHidden.words == .redacted)
        #expect(finalHidden.label == nil)
        #expect(finalHidden.senderName == nil)
        #expect(finalHidden.goingNames.isEmpty)
        #expect(envLive.recordStore.writtenRecords.filter { $0.words == .full }.isEmpty)

        // Subcase 3: explicit Unhide cleanly restores `.full` words once `isHidden` becomes `false`.
        envLive.facts.mutate { s in s.foldsByKey["k1"]?.isHidden = false }
        await envLive.runner.handleHide(key: "k1")
        await envLive.runner.waitUntilIdle()
        let afterUnhide = try #require(envLive.recordStore.record(for: "k1"))
        #expect(afterUnhide.words == .full)
        #expect(afterUnhide.label == "Secret Launch")
        #expect(afterUnhide.senderName == "Ana")
        #expect(afterUnhide.goingNames == ["Ben", "Cy"])
    }
}
