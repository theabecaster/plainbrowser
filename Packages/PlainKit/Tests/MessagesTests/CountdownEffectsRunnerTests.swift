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
}
