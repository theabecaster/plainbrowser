import Foundation
@testable import Messages
import MessagesCore
import Testing

/// Smoke tests for L2 step B: `CountdownEffectsRunner`, `CountdownEffectLock`, and the
/// controllable test fakes (`CountdownEffectFakes`).
@Suite(.timeLimit(.minutes(1))) struct CountdownEffectsRunnerTests {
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

        let failPass = try await awaitBounded("failedReminderAdd: runPassAndWait while failAllAdds is true") {
            await env.runner.runPassAndWait()
        }
        guard failPass != nil else { return }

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
        let recoveryPass = try await awaitBounded("failedReminderAdd: runPassAndWait after failAllAdds clears") {
            await env.runner.runPassAndWait()
        }
        guard recoveryPass != nil else { return }
        #expect(env.notifications.pendingSnapshot().count == 1)
        #expect(env.activityKit.liveSnapshot().count == 1)
    }

    /// 8. When reminder adds persistently fail and card start fails in the same pass, `startRefused`
    /// is set and holds across non-foreground passes (which still retry the reminder) until
    /// `handleForeground`.
    @Test func refusedCardStartWaitsForNextForeground() async throws {
        let env = Self.makeEnv()
        env.notifications.failAllAdds = true
        env.activityKit.failNextStart = true

        let failPass = try await awaitBounded("refusedCardStart: runPassAndWait while failAllAdds is true") {
            await env.runner.runPassAndWait()
        }
        guard failPass != nil else { return }

        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.recordStore.record(for: "k1") == nil)
        let refusedAfterFail = await env.runner.isStartRefused
        #expect(refusedAfterFail == true)

        // A non-foreground trigger retries the reminder once OS adds recover, keeping card start suppressed.
        env.notifications.failAllAdds = false
        await env.runner.handleDrained()
        let drainIdle = try await awaitBounded("refusedCardStart: waitUntilIdle after handleDrained") {
            await env.runner.waitUntilIdle()
        }
        guard drainIdle != nil else { return }

        #expect(env.notifications.pendingSnapshot().count == 1)
        #expect(env.activityKit.liveSnapshot().isEmpty)
        let refusedAfterDrain = await env.runner.isStartRefused
        #expect(refusedAfterDrain == true)

        // Foreground clears `startRefused` and starts the local card.
        let fgDone = try await awaitBounded("refusedCardStart: handleForeground") {
            await env.runner.handleForeground()
        }
        guard fgDone != nil else { return }
        let fgIdle = try await awaitBounded("refusedCardStart: waitUntilIdle after handleForeground") {
            await env.runner.waitUntilIdle()
        }
        guard fgIdle != nil else { return }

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
        let liveIDsAfterPush = env.activityKit.liveSnapshot().map { $0.id }
        #expect(liveIDsAfterPush == [pushed.id])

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
        let pendingKeysAfterTap = env.notifications.pendingSnapshot().map { $0.key }
        #expect(pendingKeysAfterTap == ["k1"])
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

    /// B2.1 / L2 r2 H3: switching accounts (or bumping session epoch) while a reminder add waits
    /// on the effect lock drops account A's stale add instead of arming under account B or
    /// re-running an add across a session-epoch boundary.
    @Test func accountSwitchDuringLockWaitDropsReminderAdd() async throws {
        struct HeldLockBox: Sendable {
            let holder: Task<Void, any Error>
            let release: AsyncStream<Void>.Continuation
        }
        final class FlagBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func mark() { lock.lock(); defer { lock.unlock() }; value = true }
            func isSet() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
        }

        let foldA = Self.sampleFold(key: "k1", label: "AcctA Secret", answer: .going)
        let env = Self.makeEnv(fold: foldA)
        let lockKey = CountdownEffectLock.lockKey(accountTag: Self.account, key: "k1")

        let heldOpt = try await awaitBounded("B2.1 acct-switch holdLock acquires k1") {
            let h = try await Self.holdLock(env.lock, key: lockKey)
            return HeldLockBox(holder: h.holder, release: h.release)
        }
        guard let held = heldOpt else { return }
        var heldReleased = false
        defer {
            if !heldReleased {
                held.release.yield()
                held.release.finish()
            }
        }
        await env.runner.schedulePass()
        let waiter1 = try await awaitBounded("B2.1 acct-switch pass waits on k1 lock") {
            await Self.waitForLockWaiter(env.lock, key: lockKey)
        }
        guard waiter1 != nil else { return }

        // Account switches to acctB (unanswered on the same key "k1") during the lock wait.
        let foldB = Self.sampleFold(key: "k1", label: "AcctB Secret", answer: nil)
        env.facts.mutate { s in
            s.signedInAccountTag = "acctB"
            s.sessionEpoch += 1
            s.foldsByKey = ["k1": foldB]
            s.localByKey = [:]
        }

        heldReleased = true
        held.release.yield()
        held.release.finish()
        let holder1Done = try await awaitBounded("B2.1 acct-switch lock holder completes") {
            try await withTaskCancellationHandler {
                try await held.holder.value
            } onCancel: {
                held.holder.cancel()
            }
        }
        guard holder1Done != nil else { return }
        let idle1 = try await awaitBounded("B2.1 acct-switch runner idle") {
            await env.runner.waitUntilIdle()
        }
        guard idle1 != nil else { return }

        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.notifications.removalsSubmitted == 0)
        #expect(!env.rulesHit.contains(CountdownEffectsRule.armed))
        #expect(env.facts.localState(for: "k1").rem == .none)

        // Same accountTag after a re-enrollment (sessionEpoch bumped) also drops the stale add.
        // Keep the replacement fold fully eligible (same account tag, answered In, armed with a
        // matching pending reminder) so ONLY the session-epoch check can stop epoch 0's add.
        let envEpoch = Self.makeEnv(fold: foldA)
        let heldEpochOpt = try await awaitBounded("B2.1 epoch-only holdLock acquires k1") {
            let h = try await Self.holdLock(envEpoch.lock, key: lockKey)
            return HeldLockBox(holder: h.holder, release: h.release)
        }
        guard let heldEpoch = heldEpochOpt else { return }
        var heldEpochReleased = false
        defer {
            if !heldEpochReleased {
                heldEpoch.release.yield()
                heldEpoch.release.finish()
            }
        }
        await envEpoch.runner.schedulePass()
        let waiter2 = try await awaitBounded("B2.1 epoch-only pass waits on k1 lock") {
            await Self.waitForLockWaiter(envEpoch.lock, key: lockKey)
        }
        guard waiter2 != nil else { return }

        let foldReenrolled = Self.sampleFold(key: "k1", label: "Reenrolled", answer: .going)
        let reenrolledRemID = CountdownEffects.reminderID(accountTag: Self.account, key: "k1")
        try await envEpoch.notifications.add(CountdownReminderPayload(
            id: reenrolledRemID, key: "k1", accountTag: Self.account,
            fireServerMs: foldReenrolled.endServerMs, intervalSeconds: 600,
            redacted: false, endServerMs: foldReenrolled.endServerMs,
            title: foldReenrolled.title, subtitle: CountdownWords.now, body: foldReenrolled.label,
            isMine: false, conversationID: foldReenrolled.conversationID,
            thread: foldReenrolled.thread, senderAccountID: foldReenrolled.senderAccountID,
            seq: foldReenrolled.seq
        ))
        envEpoch.facts.mutate { s in
            s.sessionEpoch += 1
            s.foldsByKey = ["k1": foldReenrolled]
            s.localByKey = [
                "k1": CountdownLocalState(
                    rem: .armed,
                    remFireServerMs: foldReenrolled.endServerMs,
                    seenBoot: envEpoch.clock.bootSession
                )
            ]
        }

        let addAttemptsBeforeRelease = envEpoch.notifications.addAttempts
        let savedArming = FlagBox()
        envEpoch.facts.setOnSaveLocalHook { local, _, _ in
            if case .arming = local.rem {
                savedArming.mark()
            }
        }
        defer { envEpoch.facts.setOnSaveLocalHook(nil) }
        envEpoch.clearRulesHit()

        heldEpochReleased = true
        heldEpoch.release.yield()
        heldEpoch.release.finish()
        let holder2Done = try await awaitBounded("B2.1 epoch-only lock holder completes") {
            try await withTaskCancellationHandler {
                try await heldEpoch.holder.value
            } onCancel: {
                heldEpoch.holder.cancel()
            }
        }
        guard holder2Done != nil else { return }
        let idle2 = try await awaitBounded("B2.1 epoch-only runner idle") {
            await envEpoch.runner.waitUntilIdle()
        }
        guard idle2 != nil else { return }

        // Epoch 0's stale add must be dropped strictly by `sessionEpoch`: zero extra add calls,
        // no `.arming` intent written, no `13.3#1` emitted, and epoch 1's armed reminder intact.
        #expect(envEpoch.notifications.addAttempts == addAttemptsBeforeRelease)
        #expect(savedArming.isSet() == false)
        #expect(envEpoch.notifications.removalsSubmitted == 0)
        #expect(!envEpoch.rulesHit.contains(CountdownEffectsRule.armed))
        #expect(envEpoch.facts.localState(for: "k1").rem == .armed)
        let pendingEpoch = envEpoch.notifications.pendingSnapshot()
        #expect(pendingEpoch.count == 1)
        #expect(pendingEpoch.first?.id == reenrolledRemID)
        #expect(pendingEpoch.first?.accountTag == Self.account)
        #expect(pendingEpoch.first?.body == "Reenrolled")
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

    /// B2.4 / L2 r2 H4: a deferred card start that lands after an account switch is ended at once
    /// by the immediate ownership-loss undo path (while background passes are held so ordinary
    /// reconciliation cannot run), emitting row 8a (`13.4#8a`, `Model/Effects.swift:195-196`)
    /// without running verification update or mutating B's state; and a card start whose ownership
    /// changes during the lock wait is dropped completely.
    @Test func cardStartUnderSwitchedAccountIsDroppedOrEnded() async throws {
        struct HeldLockBox: Sendable {
            let holder: Task<Void, any Error>
            let release: AsyncStream<Void>.Continuation
        }

        // Part A: account switches while `activityKit.start` is suspended -> immediate undo ends
        // the landed card right after `start` returns, before any reconciliation pass runs.
        let env = Self.makeEnv()
        env.activityKit.deferCalls = true
        defer {
            env.activityKit.deferCalls = false
            env.activityKit.orphanPendingContinuations()
        }
        await env.runner.schedulePass()
        let queued = try await awaitBounded("B2.4 deferred card start queued") {
            await env.activityKit.waitForQueuedCalls(atLeast: 1)
        }
        guard queued != nil else { return }
        let inFlight = await env.runner.isLocalStartInFlight(for: "k1")
        #expect(inFlight == true)
        #expect(env.notifications.pendingSnapshot().count == 1)
        #expect(env.recordStore.record(for: "k1")?.accountTag == Self.account)

        // Hold background passes BEFORE releasing `start` so no reconciliation step or follow-up
        // pass runs after `executeCardStartUnderLock` finishes.
        await env.runner.setPassesHeld(true)
        let passesBeforeReturn = await env.runner.passesRunCount
        env.clearRulesHit()
        env.activityKit.clearUpdateCalls()

        env.facts.mutate { s in
            s.signedInAccountTag = "acctB"
            s.sessionEpoch += 1
            s.foldsByKey = ["k1": Self.sampleFold(key: "k1", label: "AcctB Secret", answer: nil)]
            s.localByKey = [:]
        }

        env.activityKit.deferCalls = false
        let appliedStart = env.activityKit.applyNextCall()
        #expect(appliedStart)
        let undoIdle = try await awaitBounded("B2.4 immediate ownership-loss undo completes with passes held") {
            await env.runner.waitUntilIdle()
        }
        guard undoIdle != nil else {
            await env.runner.setPassesHeld(false)
            return
        }

        // Assert while `passesHeld == true`: no extra pass or reconciliation ran (acctA's foreign
        // reminder and record are still untouched), yet the landed card was ended immediately by
        // the ownership-loss undo path with row 8a (`13.4#8a`), before verification update.
        let passesAfterUndo = await env.runner.passesRunCount
        #expect(passesAfterUndo == passesBeforeReturn)
        let inFlightAfter = await env.runner.isLocalStartInFlight(for: "k1")
        #expect(inFlightAfter == false)
        #expect(env.notifications.pendingSnapshot().count == 1)
        #expect(env.recordStore.record(for: "k1")?.accountTag == Self.account)
        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.activityKit.updateCalls.isEmpty)
        #expect(env.rulesHit.contains(CountdownEffectsRule.cardWrongAccountOrStop))
        #expect(!env.rulesHit.contains(CountdownEffectsRule.cardStart))
        #expect(env.facts.localState(for: "k1").verifiedCardIDs.isEmpty)
        #expect(env.facts.localState(for: "k1").seenCardIDs.isEmpty)

        // Releasing passes allows ordinary reconciliation to clean up acctA's remaining artifacts.
        await env.runner.setPassesHeld(false)
        let cleanupIdle = try await awaitBounded("B2.4 post-release pass cleans remaining acctA artifacts") {
            await env.runner.waitUntilIdle()
        }
        guard cleanupIdle != nil else { return }
        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.recordStore.record(for: "k1") == nil)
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
                showPreviewsAlways: true, startRefused: false, readLc: 0, fullReadLc: 0, nextLc: 1, openConversationID: nil
            ),
            rev: 1
        )
        try await envLockWait.recordStore.write(revCounter: 1, records: ["k1": record])

        let lockKey = CountdownEffectLock.lockKey(accountTag: Self.account, key: "k1")
        let heldOpt = try await awaitBounded("B2.4 lock-wait holdLock acquires k1") {
            let h = try await Self.holdLock(envLockWait.lock, key: lockKey)
            return HeldLockBox(holder: h.holder, release: h.release)
        }
        guard let held = heldOpt else { return }
        var heldReleased = false
        defer {
            if !heldReleased {
                held.release.yield()
                held.release.finish()
            }
        }
        await envLockWait.runner.schedulePass()
        let waiter = try await awaitBounded("B2.4 lock-wait pass waits on k1 lock") {
            await Self.waitForLockWaiter(envLockWait.lock, key: lockKey)
        }
        guard waiter != nil else { return }

        envLockWait.facts.mutate { s in
            s.signedInAccountTag = "acctB"
            s.sessionEpoch += 1
            s.foldsByKey = ["k1": Self.sampleFold(key: "k1", label: "AcctB Secret", answer: nil)]
            s.localByKey = [:]
        }

        heldReleased = true
        held.release.yield()
        held.release.finish()
        let holderDone = try await awaitBounded("B2.4 lock-wait holder completes") {
            try await withTaskCancellationHandler {
                try await held.holder.value
            } onCancel: {
                held.holder.cancel()
            }
        }
        guard holderDone != nil else { return }
        let idleB = try await awaitBounded("B2.4 lock-wait runner idle") {
            await envLockWait.runner.waitUntilIdle()
        }
        guard idleB != nil else { return }

        #expect(envLockWait.activityKit.startAttempts == 0)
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
        let liveIDsBeforeCant = env.activityKit.liveSnapshot().map { $0.id }
        #expect(liveIDsBeforeCant == [pushed.id])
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
        let liveIDsWhilePaused = env.activityKit.liveSnapshot().map { $0.id }
        #expect(liveIDsWhilePaused == [liveCard.id])

        // Simulate process termination dropping the unapplied end call before `recordAnswer`.
        await env.simulateProcessCrash()
        _ = env.activityKit.calls.drop(at: 0)
        env.activityKit.deferCalls = false
        await cantTask.value

        #expect(env.facts.recordedAnswers.isEmpty)
        #expect(env.facts.localState(for: "k1").stopMark == true)
        #expect(env.facts.localState(for: "k1").stopEndOpen == [liveCard.id])
        let liveIDsAfterCrash = env.activityKit.liveSnapshot().map { $0.id }
        #expect(liveIDsAfterCrash == [liveCard.id])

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

    /// L2 r1 #6a / r2 H2: In then Can't on one key with In's `recordAnswer` stalled keeps the
    /// final shared answer `.out` (no out-of-order overwrite on release) AND keeps the local stop
    /// set (earlier In resuming after a newer Can't never clears Can't's stop or arms effects).
    @Test func inThenCantWithStalledInAnswerEndsWithStopSet() async throws {
        // Subcase 1: earlier In stalls BEFORE writing to facts; newer Can't writes `.out` first,
        // and releasing the stale In must not overwrite `.out` or append `.going` after `.out`.
        let env = Self.makeEnv(fold: Self.sampleFold(answer: nil))
        let initPass1 = try await awaitBounded("stalled-In subcase 1 initial pass") {
            await env.runner.runPassAndWait()
        }
        guard initPass1 != nil else { return }

        let beforeGate = OneShotGate()
        let (enteredStream, enteredCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        env.facts.setBeforeAnswerHook { answer, _, _ in
            guard answer == .going, beforeGate.claim() else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            enteredCont.yield(releaseCont)
            enteredCont.finish()
            for await _ in releaseStream { break }
        }
        defer { env.facts.setBeforeAnswerHook(nil) }

        let inTask = Task { await env.runner.handleAnswer(.going, for: "k1") }
        let nextContOpt = try await awaitBounded("stalled-In enters beforeAnswerHook") {
            var iter = enteredStream.makeAsyncIterator()
            return await iter.next()
        }
        guard let nextCont = nextContOpt else {
            inTask.cancel()
            return
        }
        let releaseIn = try #require(nextCont)
        var inReleased = false
        defer {
            if !inReleased {
                releaseIn.yield()
                releaseIn.finish()
            }
        }
        env.facts.setBeforeAnswerHook(nil)

        // Newer Can't arrives while earlier In's answer is stalled before write.
        let cantDone1 = try await awaitBounded("stalled-In subcase 1 handleCant") {
            await env.runner.handleCant(key: "k1")
        }
        guard cantDone1 != nil else { return }
        let midAnswers1 = env.facts.recordedAnswers.map { $0.answer }
        #expect(midAnswers1 == [.out])
        #expect(env.facts.currentSnapshot().foldsByKey["k1"]?.effectiveAnswer == .out)
        #expect(env.facts.currentSnapshot().foldsByKey["k1"]?.selectionAnswer == .out)
        #expect(env.facts.localState(for: "k1").stopMark == true)
        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.notifications.pendingSnapshot().isEmpty)

        // Release earlier In: stale sequence is rejected (no overwrite of `.out`), stop stays set.
        inReleased = true
        releaseIn.yield()
        releaseIn.finish()
        let inDone1 = try await awaitBounded("stalled-In subcase 1 inTask finishes") {
            await withTaskCancellationHandler {
                await inTask.value
            } onCancel: {
                inTask.cancel()
            }
        }
        guard inDone1 != nil else { return }
        let idle1 = try await awaitBounded("stalled-In subcase 1 runner idle") {
            await env.runner.waitUntilIdle()
        }
        guard idle1 != nil else { return }

        let finalAnswers1 = env.facts.recordedAnswers.map { $0.answer }
        #expect(finalAnswers1 == [.out])
        #expect(env.facts.currentSnapshot().foldsByKey["k1"]?.effectiveAnswer == .out)
        #expect(env.facts.currentSnapshot().foldsByKey["k1"]?.selectionAnswer == .out)
        #expect(env.facts.localState(for: "k1").stopMark == true)
        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.recordStore.record(for: "k1") == nil)

        // Subcase 2: earlier In writes `.going` first (accepted) and stalls BEFORE `takeAnswer`
        // acquires the per-key state fence; newer Can't writes `.out` and sets `stopMark`; when
        // earlier In resumes with `.accepted`, `takeAnswer`'s newer-tap guard must keep `stopMark`.
        let env2 = Self.makeEnv(fold: Self.sampleFold(answer: nil))
        let initPass2 = try await awaitBounded("stalled-In subcase 2 initial pass") {
            await env2.runner.runPassAndWait()
        }
        guard initPass2 != nil else { return }

        let afterGate = OneShotGate()
        let (afterStream, afterCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        env2.facts.setAfterAnswerHook { answer, _, _ in
            guard answer == .going, afterGate.claim() else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            afterCont.yield(releaseCont)
            afterCont.finish()
            for await _ in releaseStream { break }
        }
        defer { env2.facts.setAfterAnswerHook(nil) }

        let inTask2 = Task { await env2.runner.handleAnswer(.going, for: "k1") }
        let nextCont2Opt = try await awaitBounded("stalled-In enters afterAnswerHook") {
            var iter = afterStream.makeAsyncIterator()
            return await iter.next()
        }
        guard let nextCont2 = nextCont2Opt else {
            inTask2.cancel()
            return
        }
        let releaseIn2 = try #require(nextCont2)
        var in2Released = false
        defer {
            if !in2Released {
                releaseIn2.yield()
                releaseIn2.finish()
            }
        }
        env2.facts.setAfterAnswerHook(nil)

        let answersBeforeCant = env2.facts.recordedAnswers.map { $0.answer }
        #expect(answersBeforeCant == [.going])

        let cantDone2 = try await awaitBounded("stalled-In subcase 2 handleCant") {
            await env2.runner.handleCant(key: "k1")
        }
        guard cantDone2 != nil else { return }
        let answersAfterCant = env2.facts.recordedAnswers.map { $0.answer }
        #expect(answersAfterCant == [.going, .out])
        #expect(env2.facts.localState(for: "k1").stopMark == true)

        // Release earlier In carrying `.accepted`: answers stay `[.going, .out]` and stop stays set.
        in2Released = true
        releaseIn2.yield()
        releaseIn2.finish()
        let inDone2 = try await awaitBounded("stalled-In subcase 2 inTask2 finishes") {
            await withTaskCancellationHandler {
                await inTask2.value
            } onCancel: {
                inTask2.cancel()
            }
        }
        guard inDone2 != nil else { return }
        let idle2 = try await awaitBounded("stalled-In subcase 2 runner idle") {
            await env2.runner.waitUntilIdle()
        }
        guard idle2 != nil else { return }

        let finalAnswers2 = env2.facts.recordedAnswers.map { $0.answer }
        #expect(finalAnswers2 == [.going, .out])
        #expect(env2.facts.currentSnapshot().foldsByKey["k1"]?.effectiveAnswer == .out)
        #expect(env2.facts.currentSnapshot().foldsByKey["k1"]?.selectionAnswer == .out)
        #expect(env2.facts.localState(for: "k1").stopMark == true)
        #expect(env2.activityKit.liveSnapshot().isEmpty)
        #expect(env2.notifications.pendingSnapshot().isEmpty)
        #expect(env2.recordStore.record(for: "k1") == nil)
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
        let recordedAnswerValues = env.facts.recordedAnswers.map { $0.answer }
        #expect(recordedAnswerValues == [.out, .going])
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
            let allocated = snap.nextLc
            snap.nextLc = allocated + 1
            snap.readLc = max(snap.readLc, allocated)
            snap.fullReadLc = max(snap.fullReadLc, allocated)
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
        let liveIDsAttempt1 = env.activityKit.liveSnapshot().map { $0.id }
        #expect(liveIDsAttempt1 == [ownStray.id])

        // Foreground retries the outstanding read (attempt 2 still fails -> card stays live).
        await env.runner.handleForeground()
        await env.runner.waitUntilIdle()
        #expect(env.facts.catchUpRequests == 2)
        let liveIDsAttempt2 = env.activityKit.liveSnapshot().map { $0.id }
        #expect(liveIDsAttempt2 == [ownStray.id])

        // Next drain retries (attempt 3 succeeds with a qualifying drain -> card ends via 13.4#8end).
        await env.runner.handleDrained()
        await env.runner.waitUntilIdle()
        #expect(env.facts.catchUpRequests == 3)
        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.rulesHit.contains(CountdownEffectsRule.cardUnmatchedEnded))
    }

    /// L2 r1 #8 (runner): sighting is recorded BEFORE requesting catch-up; a drain already in
    /// progress when the card appeared does NOT qualify; a drain started after sighting DOES; and
    /// a relaunch between sighting and drain preserves durable `seenLc`/`fullReadLc` so a new
    /// drain started after launch is still required.
    @Test func row8SightingRecordedBeforeCatchUpAndRequiresDrainStartedAfterSighting() async {
        let env = FakeCountdownEnvironment(accountTag: Self.account, serverNowMs: Self.nowMs)
        // Drain at readLc == 2 is ALREADY in progress (`fullReadLc == 1`, `nextLc == 3`).
        env.facts.mutate { s in
            s.readLc = 1
            s.fullReadLc = 1
            s.nextLc = 3
        }

        final class SightingCapture: @unchecked Sendable {
            private let lock = NSLock()
            var seenAtCatchUp: Int64?
            func set(_ v: Int64?) { lock.withLock { seenAtCatchUp = v } }
            func get() -> Int64? { lock.withLock { seenAtCatchUp } }
        }
        let capture = SightingCapture()
        let factsRef = env.facts
        let pushed = env.activityKit.deliverPushToStart(
            accountTag: Self.account, key: "k-row8",
            content: CountdownCardContent(endServerMs: Self.nowMs + 600_000, zero: false, stamp: 10),
            staleWallMs: Self.nowMs + 600_000
        )
        factsRef.setBeforeCatchUpHook {
            capture.set(factsRef.localState(for: "k-row8").seenLcByCardID[pushed.id])
        }

        await env.runner.handleActivityEvent(.started(pushed))
        await env.runner.waitUntilIdle()

        // First sighting was persisted with nextLc == 3 BEFORE requestCatchUp() ran.
        #expect(capture.get() == 3)
        let liveIDsAtSighting = env.activityKit.liveSnapshot().map { $0.id }
        #expect(liveIDsAtSighting == [pushed.id])

        // Completing drain at readLc == 2 (already in progress) does NOT qualify (`2 >= 3` is false).
        factsRef.setBeforeCatchUpHook(nil)
        env.facts.mutate { s in s.readLc = 2; s.fullReadLc = 2 }
        await env.runner.handleDrained()
        await env.runner.waitUntilIdle()
        let liveIDsAfterInProgressDrain = env.activityKit.liveSnapshot().map { $0.id }
        #expect(liveIDsAfterInProgressDrain == [pushed.id])

        // Relaunch between sighting and qualifying drain keeps durable seenLc == 3 and fullReadLc == 2.
        await env.simulateProcessRelaunch()
        await env.runner.handleLaunch()
        await env.runner.waitUntilIdle()
        #expect(env.facts.localState(for: "k-row8").seenLcByCardID[pushed.id] == 3)
        let liveIDsAfterRelaunch = env.activityKit.liveSnapshot().map { $0.id }
        #expect(liveIDsAfterRelaunch == [pushed.id])

        // A new drain started AFTER relaunch completes (`fullReadLc == 3 >= seenLc == 3`) -> ends via `13.4#8end`.
        env.facts.mutate { s in s.readLc = 3; s.fullReadLc = 3; s.nextLc = 4 }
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
        let currentLiveRaw = env.activityKit.liveSnapshot().first { $0.id == pushed.id }
        let currentLive = try #require(currentLiveRaw)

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
        let allStampsMatch = retryCalls.allSatisfy { $0.content.stamp == $0.timestampSeconds }
        #expect(allStampsMatch)
        #expect(retryCalls.first?.timestampSeconds == 105)
        #expect(retryCalls.last?.timestampSeconds == 110)
        #expect(env.activityKit.liveSnapshot().first?.drawn?.label == "Moved")

        await env.runner.stop()
    }

    /// Deterministic pin for L2 r1 #12 (`inFlightRedrawByCardID`): when Plain's own
    /// `.contentUpdated` echo at stamp `w` arrives and is fully handled by `handleActivityEvent`
    /// BEFORE `activityKit.update` returns, `inFlightRedrawByCardID` ignores it so that redraw
    /// never triggers a second `activityKit.update` call.
    @Test func echoArrivingDuringInFlightUpdateNeverRedrawsAgain() async throws {
        final class CounterBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() -> Int {
                lock.lock(); defer { lock.unlock() }
                value += 1
                return value
            }
            func get() -> Int {
                lock.lock(); defer { lock.unlock() }
                return value
            }
        }

        let fold = Self.sampleFold()
        let env = Self.makeEnv(fold: fold)
        let runner = env.runner
        let activityKit = env.activityKit
        defer { activityKit.setAfterUpdateHook(nil) }

        // Establish a drawn pushed card at w = 100 (`lastDrawnByCardID` records stamp 100).
        let pushed = activityKit.deliverPushToStart(
            accountTag: Self.account, key: "k1",
            content: CountdownCardContent(endServerMs: fold.endServerMs, zero: false, stamp: 100),
            staleWallMs: fold.endServerMs
        )
        await runner.handleActivityEvent(.started(pushed))
        let initialIdle = try await awaitBounded("echoDuringInFlightUpdate: initial draw at w=100 settles") {
            await runner.waitUntilIdle()
        }
        guard initialIdle != nil else {
            await runner.stop()
            return
        }
        let initialUpdateCount = activityKit.updateCalls.count
        #expect(initialUpdateCount == 1)

        // Deliver a pushed update at a higher stamp w = 105 so `lastDrawnByCardID` (stamp 100)
        // cannot mask the echo; only `inFlightRedrawByCardID` (stamp 105) can suppress it while
        // `activityKit.update` is still in flight.
        activityKit.clearUpdateCalls()
        let endAt105 = fold.endServerMs + 300_000
        let contentAt105 = CountdownCardContent(endServerMs: endAt105, zero: false, stamp: 105)
        activityKit.deliverChannelContent(key: "k1", content: contentAt105, staleWallMs: endAt105)
        let cardAt105Raw = activityKit.liveSnapshot().first { $0.id == pushed.id }
        let cardAt105 = try #require(cardAt105Raw)
        #expect(cardAt105.content.stamp == 105)

        // Force the order: inside `activityKit.update` for w = 105, fully handle the echo
        // `.contentUpdated` via `runner.handleActivityEvent` BEFORE `activityKit.update` returns.
        let echoGate = OneShotGate()
        let echoesHandled = CounterBox()
        let updateCountAtEchoReturn = CounterBox()
        let targetCardID = pushed.id
        activityKit.setAfterUpdateHook { updatedCard in
            guard updatedCard.id == targetCardID,
                  updatedCard.content.stamp == 105,
                  echoGate.claim()
            else { return }
            await runner.handleActivityEvent(.contentUpdated(updatedCard))
            _ = echoesHandled.increment()
            if activityKit.updateCalls.count == 1 {
                _ = updateCountAtEchoReturn.increment()
            }
        }

        await runner.handleActivityEvent(.contentUpdated(cardAt105))
        let redrawIdle = try await awaitBounded("echoDuringInFlightUpdate: redraw at w=105 settles") {
            await runner.waitUntilIdle()
        }
        guard redrawIdle != nil else {
            await runner.stop()
            return
        }

        let handledEchoCount = echoesHandled.get()
        #expect(handledEchoCount == 1)
        let observedSingleCallBeforeReturn = updateCountAtEchoReturn.get()
        #expect(observedSingleCallBeforeReturn == 1)

        let redrawCalls = activityKit.updateCalls
        #expect(redrawCalls.count == 1)
        let redrawCall = try #require(redrawCalls.first)
        #expect(redrawCall.cardID == pushed.id)
        #expect(redrawCall.content.stamp == 105)
        #expect(redrawCall.timestampSeconds == 105)

        await runner.stop()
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
            s.readLc = 1
            s.fullReadLc = 1
            s.nextLc = 3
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
        let liveIDsInitially = env.activityKit.liveSnapshot().map { $0.id }
        #expect(liveIDsInitially == [stray.id])
        #expect(env.facts.localState(for: "k-never-seen-unknown").seenLcByCardID[stray.id] == 3)
        #expect(!env.rulesHit.contains(CountdownEffectsRule.cardConversationLeft))
        #expect(!env.rulesHit.contains(CountdownEffectsRule.cardUnmatchedEnded))

        // Completing the already-in-progress drain (`fullReadLc == 2 < seenLc == 3`) still keeps it live.
        env.facts.mutate { s in s.readLc = 2; s.fullReadLc = 2 }
        await env.runner.handleDrained()
        await env.runner.waitUntilIdle()
        let liveIDsAfterGen3 = env.activityKit.liveSnapshot().map { $0.id }
        #expect(liveIDsAfterGen3 == [stray.id])
        #expect(!env.rulesHit.contains(CountdownEffectsRule.cardUnmatchedEnded))

        // Once a qualifying read started after sighting completes (`fullReadLc == 3 >= seenLc == 3`),
        // it ends specifically under row 8 (`13.4#8end`), never `13.4#8left`.
        env.facts.mutate { s in
            s.readLc = 3
            s.fullReadLc = 3
            s.nextLc = 4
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
        let initPass1 = try await awaitBounded("B1 subcase 1 initial pass") {
            await env1.runner.runPassAndWait()
        }
        guard initPass1 != nil else { return }
        #expect(env1.activityKit.liveSnapshot().count == 1)

        env1.activityKit.deferCalls = true
        defer {
            env1.activityKit.deferCalls = false
            env1.activityKit.orphanPendingContinuations()
        }
        let cantTask = Task { await env1.runner.handleCant(key: "k1") }
        let endQueued = try await awaitBounded("B1 subcase 1 card end queued") {
            await env1.activityKit.waitForQueuedCalls(atLeast: 1)
        }
        guard endQueued != nil else {
            cantTask.cancel()
            return
        }

        // Switch phone to acctB holding the same running countdown key `k1`.
        env1.facts.mutate { s in
            s.signedInAccountTag = "acctB"
            s.sessionEpoch = 2
            s.foldsByKey["k1"] = Self.sampleFold(key: "k1", answer: nil)
            s.localByKey = [:]
        }
        let appliedEnd = env1.activityKit.applyNextCall()
        #expect(appliedEnd == true)
        env1.activityKit.deferCalls = false
        let cantDone = try await awaitBounded("B1 subcase 1 cantTask completes") {
            await withTaskCancellationHandler {
                await cantTask.value
            } onCancel: {
                cantTask.cancel()
            }
        }
        guard cantDone != nil else { return }
        let idle1 = try await awaitBounded("B1 subcase 1 runner idle") {
            await env1.runner.waitUntilIdle()
        }
        guard idle1 != nil else { return }

        #expect(env1.facts.recordedAnswers.isEmpty)
        let answerAfterSub1 = env1.facts.currentSnapshot().foldsByKey["k1"]?.effectiveAnswer
        #expect(answerAfterSub1 == nil)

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
            defer { env2.facts.setBeforeAnswerHook(nil) }

            let tapTask = Task { await env2.runner.handleAnswer(tappedAnswer, for: "k1") }
            let nextContRaw = try await awaitBounded("B1 subcase 2 enters beforeAnswerHook") {
                var iter = entered.makeAsyncIterator()
                return await iter.next()
            }
            guard let nextCont = nextContRaw else {
                tapTask.cancel()
                return
            }
            let release = try #require(nextCont)
            var released = false
            defer {
                if !released {
                    release.yield()
                    release.finish()
                }
            }
            env2.facts.setBeforeAnswerHook(nil)

            env2.facts.mutate { s in
                s.signedInAccountTag = "acctB"
                s.sessionEpoch = 2
                s.foldsByKey["k1"] = Self.sampleFold(key: "k1", answer: nil)
                s.localByKey = [:]
            }
            released = true
            release.yield()
            release.finish()
            let tapDone = try await awaitBounded("B1 subcase 2 tapTask completes") {
                await withTaskCancellationHandler {
                    await tapTask.value
                } onCancel: {
                    tapTask.cancel()
                }
            }
            guard tapDone != nil else { return }
            let idle2 = try await awaitBounded("B1 subcase 2 runner idle") {
                await env2.runner.waitUntilIdle()
            }
            guard idle2 != nil else { return }

            #expect(env2.facts.recordedAnswers.isEmpty)
            let answerAfterSub2 = env2.facts.currentSnapshot().foldsByKey["k1"]?.effectiveAnswer
            #expect(answerAfterSub2 == nil)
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
        try await envWild.recordStore.update { rev, records in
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

        let wildPendingIDs = envWild.notifications.pendingSnapshot().map { $0.id }
        let wildLiveIDs = envWild.activityKit.liveSnapshot().map { $0.id }
        #expect(wildPendingIDs == [bRemID])
        #expect(wildLiveIDs == [bCardID])
        #expect(envWild.recordStore.record(for: "kA") == nil)
        #expect(envWild.recordStore.record(for: "kB")?.accountTag == "acctB")
        #expect(envWild.facts.currentSnapshot().signOutOpenForAccountTag == nil)
        #expect(envWild.facts.signOutCompletions == [CountdownAccountEffectsStore.anyAccountSignOutTag])

        // Part 2 (F4b): failed App Group record delete keeps sign-out open across passes and
        // relaunch until deletion succeeds.
        let envFail = Self.makeEnv()
        let failInitPass = try await awaitBounded("failedRecordDelete: initial runPassAndWait") {
            await envFail.runner.runPassAndWait()
        }
        guard failInitPass != nil else { return }
        #expect(envFail.recordStore.record(for: "k1") != nil)
        #expect(envFail.notifications.pendingSnapshot().count == 1)
        #expect(envFail.activityKit.liveSnapshot().count == 1)

        envFail.recordStore.failDeletes = true
        await envFail.runner.handleSignOut(accountTag: Self.account)
        let signOutFailIdle = try await awaitBounded("failedRecordDelete: waitUntilIdle after handleSignOut with failDeletes") {
            await envFail.runner.waitUntilIdle()
        }
        guard signOutFailIdle != nil else { return }

        // Reminders & cards are gone, but record delete failed -> sign-out MUST stay open!
        #expect(envFail.notifications.pendingSnapshot().isEmpty)
        #expect(envFail.activityKit.liveSnapshot().isEmpty)
        #expect(envFail.recordStore.record(for: "k1") != nil)
        #expect(envFail.facts.currentSnapshot().signOutOpenForAccountTag == Self.account)
        #expect(envFail.facts.signOutCompletions.isEmpty)

        // Relaunch while deletion still fails -> still stays open without completing.
        let runner2 = await envFail.simulateProcessRelaunch()
        await runner2.handleLaunch()
        let relaunchFailIdle = try await awaitBounded("failedRecordDelete: waitUntilIdle after relaunch with failDeletes") {
            await runner2.waitUntilIdle()
        }
        guard relaunchFailIdle != nil else { return }
        #expect(envFail.facts.currentSnapshot().signOutOpenForAccountTag == Self.account)
        #expect(envFail.facts.signOutCompletions.isEmpty)

        // Once App Group deletion recovers, the next pass deletes the record and completes sign-out.
        envFail.recordStore.failDeletes = false
        await runner2.handleLaunch()
        let recoveryIdle = try await awaitBounded("failedRecordDelete: waitUntilIdle after record delete recovery") {
            await runner2.waitUntilIdle()
        }
        guard recoveryIdle != nil else { return }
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
        let pendingIDsBefore = env.notifications.pendingSnapshot().map { $0.id }
        #expect(pendingIDsBefore == [bRemID])
        let bRowBefore = try #require(env.notifications.deliveredSnapshot().first)
        let deliveredIDsBefore = env.notifications.deliveredSnapshot().map { $0.id }
        #expect(deliveredIDsBefore == [bRowID])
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
        try await env.recordStore.update { rev, records in
            rev += 1
            records["kA"] = CountdownRecordContent(
                rev: rev, accountTag: "acctA", key: "kA", conversationID: "cA", messageID: "mA",
                words: .full, label: "Secret A", senderName: "Ana", startServerMs: Self.nowMs,
                selection: .going, buttons: true, serverMinusWallMs: 0, goingNames: [], isMine: false
            )
        }

        let pendingIDsSeeded = env.notifications.pendingSnapshot().map { $0.id }.sorted()
        let deliveredIDsSeeded = env.notifications.deliveredSnapshot().map { $0.id }.sorted()
        let liveIDsSeeded = env.activityKit.liveSnapshot().map { $0.id }.sorted()
        #expect(pendingIDsSeeded == [aRemID, bRemID].sorted())
        #expect(deliveredIDsSeeded == [aRowID, bRowID].sorted())
        #expect(liveIDsSeeded == ["card-a", "card-a-shared", bCardBefore.id].sorted())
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
        let cardIDsAfter = cardsAfter.map { $0.id }
        #expect(cardIDsAfter == [bCardBefore.id])
        #expect(env.activityKit.updateCalls.isEmpty)

        let pendingAfter = env.notifications.pendingSnapshot()
        #expect(pendingAfter == [bRemBefore])
        let pendingIDsAfter = pendingAfter.map { $0.id }
        #expect(pendingIDsAfter == [bRemID])

        let deliveredAfter = env.notifications.deliveredSnapshot()
        #expect(deliveredAfter == [bRowBefore])
        let deliveredIDsAfter = deliveredAfter.map { $0.id }
        #expect(deliveredIDsAfter == [bRowID])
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
        let fullWritesPass = envPass.recordStore.writtenRecords.filter { $0.words == .full }
        #expect(fullWritesPass.isEmpty)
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
        let fullWritesLive = envLive.recordStore.writtenRecords.filter { $0.words == .full }
        #expect(fullWritesLive.isEmpty)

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

    // MARK: L2 Review Round 2 — Part G (Stop-Rule Class: G1, G2, G4)

    /// L2 r2 G1 (B3): Can't issues every 13.4#8a card end for `key` at once before answer
    /// validation; when the first card's end stalls, the second card is already ended before the
    /// first end returns.
    @Test func cantIssuesAllCardEndsConcurrentlySoStalledFirstEndDoesNotDelaySecond() async throws {
        let fold = Self.sampleFold(key: "k1", answer: .going)
        let env = Self.makeEnv(fold: fold)
        env.activityKit.seedCard(CountdownCardSnapshot(
            id: "card-1", key: "k1", accountTag: Self.account, isPushed: true,
            content: CountdownCardContent(endServerMs: fold.endServerMs, zero: false, stamp: 10),
            appliedStamp: 10, staleWallMs: fold.endServerMs
        ))
        env.activityKit.seedCard(CountdownCardSnapshot(
            id: "card-2", key: "k1", accountTag: Self.account, isPushed: true,
            content: CountdownCardContent(endServerMs: fold.endServerMs, zero: false, stamp: 11),
            appliedStamp: 11, staleWallMs: fold.endServerMs
        ))
        let initialLiveIDs = env.activityKit.liveSnapshot().map { $0.id }
        #expect(initialLiveIDs == ["card-1", "card-2"])

        let card1Gate = OneShotGate()
        let (card1Stalled, card1StalledCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        env.activityKit.setBeforeEndHook { cardID in
            guard cardID == "card-1", card1Gate.claim() else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            card1StalledCont.yield(releaseCont)
            card1StalledCont.finish()
            for await _ in releaseStream { break }
        }

        let cantTask = Task { await env.runner.handleCant(key: "k1") }
        var iter = card1Stalled.makeAsyncIterator()
        let nextCont = await iter.next()
        let releaseCard1 = try #require(nextCont)
        var card1Released = false
        defer {
            if !card1Released {
                releaseCard1.yield()
                releaseCard1.finish()
            }
        }

        // Wait boundedly for card-2 to finish ending while card-1 is still stalled.
        for _ in 0..<200 {
            if !env.activityKit.liveSnapshot().contains(where: { $0.id == "card-2" }) { break }
            try? await Task.sleep(for: .milliseconds(5))
        }

        // card-2 MUST already be ended while card-1 is still stalled, and validation has not run yet.
        let liveIDsWhileCard1Stalled = env.activityKit.liveSnapshot().map { $0.id }
        #expect(liveIDsWhileCard1Stalled == ["card-1"])
        #expect(env.facts.recordedAnswers.isEmpty)

        env.activityKit.setBeforeEndHook(nil)
        card1Released = true
        releaseCard1.yield()
        releaseCard1.finish()
        await cantTask.value
        await env.runner.waitUntilIdle()

        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.facts.currentSnapshot().foldsByKey["k1"]?.effectiveAnswer == .out)
        #expect(env.facts.localState(for: "k1").stopMark == true)
    }

    /// L2 r2 G2 (#6): Can't #1 followed by a second Can't #2 (new stop token) with Can't #1's
    /// stop-intent completion arriving last must leave Can't #2's stop intent open and end Can't #2's card.
    @Test func staleCantCompletionNeverClosesNewerCantStopIntentAndNewerCardEnds() async throws {
        // Subcase 1: stale `executeRemRemoveUnderLock(stop: true)` completion arriving after Can't #2.
        let fold = Self.sampleFold(key: "k1", answer: .going)
        let env = Self.makeEnv(fold: fold)
        let initialPass = try await awaitBounded("initial pass arms reminder and starts card") {
            await env.runner.runPassAndWait()
        }
        guard initialPass != nil else { return }
        #expect(env.notifications.pendingSnapshot().count == 1)
        #expect(env.activityKit.liveSnapshot().count == 1)
        await env.runner.setPassesHeld(true)

        final class FlagBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func mark() { lock.lock(); defer { lock.unlock() }; value = true }
            func isSet() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
        }
        let reseedGate = OneShotGate()
        let reseeded = FlagBox()
        let remID = CountdownEffects.reminderID(accountTag: Self.account, key: "k1")
        let reseedPayload = CountdownReminderPayload(
            id: remID, key: "k1", accountTag: Self.account, fireServerMs: fold.endServerMs,
            intervalSeconds: 600, redacted: false, endServerMs: fold.endServerMs,
            title: fold.title, subtitle: CountdownWords.now, body: fold.label, isMine: false,
            conversationID: fold.conversationID, thread: fold.thread, senderAccountID: fold.senderAccountID, seq: fold.seq
        )
        let notifsRef = env.notifications
        env.facts.setOnSaveLocalHook { local, key, _ in
            guard key == "k1", local.stopRemoveOpen, reseedGate.claim() else { return }
            try? await notifsRef.add(reseedPayload)
            reseeded.mark()
        }

        let remDeliveredGate = OneShotGate()
        let (cant1Paused, cant1PausedCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        env.notifications.setBeforeDeliveredHook {
            // Pause inside `executeRemRemoveUnderLock` right after `markAndRemoveNotifications`
            // removed the reseeded reminder (before the post-removal `stopRemoveOpen = false` write).
            guard reseeded.isSet(), notifsRef.pendingSnapshot().isEmpty, remDeliveredGate.claim() else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            cant1PausedCont.yield(releaseCont)
            cant1PausedCont.finish()
            for await _ in releaseStream { break }
        }
        defer {
            env.notifications.setBeforeDeliveredHook(nil)
            env.facts.setOnSaveLocalHook(nil)
            env.activityKit.setBeforeEndHook(nil)
        }

        let cant1Task = Task { await env.runner.handleCant(key: "k1") }
        let cant1ContRaw = try await awaitBounded("cant1 paused before deliveredNotifications") {
            var iter = cant1Paused.makeAsyncIterator()
            return await iter.next()
        }
        guard let cant1Cont = cant1ContRaw else {
            cant1Task.cancel()
            return
        }
        let releaseCant1 = try #require(cant1Cont)
        var cant1Released = false
        defer {
            if !cant1Released {
                releaseCant1.yield()
                releaseCant1.finish()
            }
        }
        env.notifications.setBeforeDeliveredHook(nil)
        env.facts.setOnSaveLocalHook(nil)

        // Seed a new pushed card for Can't #2 and pause Can't #2 after it opens its new stop token.
        env.activityKit.seedCard(CountdownCardSnapshot(
            id: "card-cant2", key: "k1", accountTag: Self.account, isPushed: true,
            content: CountdownCardContent(endServerMs: fold.endServerMs, zero: false, stamp: 20),
            appliedStamp: 20, staleWallMs: fold.endServerMs
        ))
        let card2Gate = OneShotGate()
        let (card2Paused, card2PausedCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        env.activityKit.setBeforeEndHook { cardID in
            guard cardID == "card-cant2", card2Gate.claim() else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            card2PausedCont.yield(releaseCont)
            card2PausedCont.finish()
            for await _ in releaseStream { break }
        }

        let cant2Task = Task { await env.runner.handleCant(key: "k1") }
        let card2ContRaw = try await awaitBounded("cant2 card-cant2 end hook reached") {
            var iter = card2Paused.makeAsyncIterator()
            return await iter.next()
        }
        guard let card2Cont = card2ContRaw else {
            cant2Task.cancel()
            return
        }
        let releaseCard2 = try #require(card2Cont)
        var card2Released = false
        defer {
            if !card2Released {
                releaseCard2.yield()
                releaseCard2.finish()
            }
        }

        // Release Can't #1 so its stale completion arrives AFTER Can't #2 opened a newer stop token.
        cant1Released = true
        releaseCant1.yield()
        releaseCant1.finish()
        let cant1Done = try await awaitBounded("cant1Task completes") {
            await withTaskCancellationHandler {
                await cant1Task.value
            } onCancel: {
                cant1Task.cancel()
            }
        }
        guard cant1Done != nil else { return }

        // Can't #2's stop intent MUST stay open until Can't #2 itself finishes.
        let midLocal = env.facts.localState(for: "k1")
        #expect(midLocal.stopMark == true)
        #expect(midLocal.stopRemoveOpen == true)
        #expect(midLocal.stopEndOpen.contains("card-cant2"))

        // Release Can't #2: its card ends and its stop intent closes cleanly.
        env.activityKit.setBeforeEndHook(nil)
        card2Released = true
        releaseCard2.yield()
        releaseCard2.finish()
        let cant2Done = try await awaitBounded("cant2Task completes") {
            await withTaskCancellationHandler {
                await cant2Task.value
            } onCancel: {
                cant2Task.cancel()
            }
        }
        guard cant2Done != nil else { return }
        await env.runner.setPassesHeld(false)
        let idle1Done = try await awaitBounded("env runner idle after cant2") {
            await env.runner.waitUntilIdle()
        }
        guard idle1Done != nil else { return }

        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.notifications.pendingSnapshot().isEmpty)
        let finalLocal = env.facts.localState(for: "k1")
        #expect(finalLocal.stopMark == true)
        #expect(finalLocal.stopRemoveOpen == false)
        #expect(finalLocal.stopEndOpen.isEmpty)

        // Subcase 2: stale `stopWithoutLock` card-end completion arriving after Can't #2.
        struct HeldLockBox: Sendable {
            let holder: Task<Void, any Error>
            let release: AsyncStream<Void>.Continuation
        }
        var fastConfig = CountdownEffectsConfig.default
        fastConfig.stopFastPathDeadlineMs = 15
        let env2 = Self.makeEnv(config: fastConfig, fold: fold)
        await env2.runner.setPassesHeld(true)
        env2.activityKit.seedCard(CountdownCardSnapshot(
            id: "card-stop-1", key: "k1", accountTag: Self.account, isPushed: true,
            content: CountdownCardContent(endServerMs: fold.endServerMs, zero: false, stamp: 30),
            appliedStamp: 30, staleWallMs: fold.endServerMs
        ))
        // Force Can't #1's step 2 lock-free end to fail once so "card-stop-1" enters `stopWithoutLock`.
        env2.activityKit.failNextCall = true
        let lockKey = CountdownEffectLock.lockKey(accountTag: Self.account, key: "k1")
        let heldOpt = try await awaitBounded("holdLock acquires k1 effect lock") {
            let h = try await Self.holdLock(env2.lock, key: lockKey)
            return HeldLockBox(holder: h.holder, release: h.release)
        }
        guard let held = heldOpt else { return }
        var lockReleased = false
        defer {
            if !lockReleased {
                held.release.yield()
                held.release.finish()
            }
        }

        final class CallCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func next() -> Int {
                lock.lock(); defer { lock.unlock() }
                count += 1
                return count
            }
        }
        let card1Calls = CallCounter()
        let card2GateB = OneShotGate()
        let (stop1Paused, stop1PausedCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        let (stop2Paused, stop2PausedCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        env2.activityKit.setBeforeEndHook { cardID in
            if cardID == "card-stop-1" {
                guard card1Calls.next() == 2 else { return }
                let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
                stop1PausedCont.yield(releaseCont)
                stop1PausedCont.finish()
                for await _ in releaseStream { break }
            } else if cardID == "card-stop-2", card2GateB.claim() {
                let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
                stop2PausedCont.yield(releaseCont)
                stop2PausedCont.finish()
                for await _ in releaseStream { break }
            }
        }
        defer { env2.activityKit.setBeforeEndHook(nil) }

        let cant1BTask = Task { await env2.runner.handleCant(key: "k1") }
        let stop1ContRaw = try await awaitBounded("cant1B paused inside stopWithoutLock card-stop-1 end") {
            var iter = stop1Paused.makeAsyncIterator()
            return await iter.next()
        }
        guard let stop1Cont = stop1ContRaw else {
            cant1BTask.cancel()
            return
        }
        let releaseStop1 = try #require(stop1Cont)
        var stop1Released = false
        defer {
            if !stop1Released {
                releaseStop1.yield()
                releaseStop1.finish()
            }
        }

        // While Can't #1 is paused inside `stopWithoutLock`, seed card-stop-2 and launch Can't #2.
        env2.activityKit.seedCard(CountdownCardSnapshot(
            id: "card-stop-2", key: "k1", accountTag: Self.account, isPushed: true,
            content: CountdownCardContent(endServerMs: fold.endServerMs, zero: false, stamp: 31),
            appliedStamp: 31, staleWallMs: fold.endServerMs
        ))
        let cant2BTask = Task { await env2.runner.handleCant(key: "k1") }
        let stop2ContRaw = try await awaitBounded("cant2B paused inside card-stop-2 end") {
            var iter = stop2Paused.makeAsyncIterator()
            return await iter.next()
        }
        guard let stop2Cont = stop2ContRaw else {
            cant2BTask.cancel()
            return
        }
        let releaseStop2 = try #require(stop2Cont)
        var stop2Released = false
        defer {
            if !stop2Released {
                releaseStop2.yield()
                releaseStop2.finish()
            }
        }

        // Release Can't #1: its stale `stopWithoutLock` completion must NOT close Can't #2's stop intent.
        stop1Released = true
        releaseStop1.yield()
        releaseStop1.finish()
        let cant1BDone = try await awaitBounded("cant1BTask completes") {
            await withTaskCancellationHandler {
                await cant1BTask.value
            } onCancel: {
                cant1BTask.cancel()
            }
        }
        guard cant1BDone != nil else { return }

        let midLocalB = env2.facts.localState(for: "k1")
        #expect(midLocalB.stopMark == true)
        #expect(midLocalB.stopRemoveOpen == true)
        #expect(midLocalB.stopEndOpen.contains("card-stop-1"))
        #expect(midLocalB.stopEndOpen.contains("card-stop-2"))
        let hasCardStop2 = env2.activityKit.liveSnapshot().contains { $0.id == "card-stop-2" }
        #expect(hasCardStop2)

        // Release Can't #2 and the lock: card-stop-2 ends and Can't #2 closes cleanly.
        env2.activityKit.setBeforeEndHook(nil)
        stop2Released = true
        releaseStop2.yield()
        releaseStop2.finish()
        lockReleased = true
        held.release.yield()
        held.release.finish()
        let holderDone = try await awaitBounded("held lock holder completes") {
            try await withTaskCancellationHandler {
                try await held.holder.value
            } onCancel: {
                held.holder.cancel()
            }
        }
        guard holderDone != nil else { return }
        let cant2BDone = try await awaitBounded("cant2BTask completes") {
            await withTaskCancellationHandler {
                await cant2BTask.value
            } onCancel: {
                cant2BTask.cancel()
            }
        }
        guard cant2BDone != nil else { return }
        await env2.runner.setPassesHeld(false)
        let idle2Done = try await awaitBounded("env2 runner idle after cant2B") {
            await env2.runner.waitUntilIdle()
        }
        guard idle2Done != nil else { return }

        #expect(env2.activityKit.liveSnapshot().isEmpty)
        let finalLocalB = env2.facts.localState(for: "k1")
        #expect(finalLocalB.stopMark == true)
        #expect(finalLocalB.stopRemoveOpen == false)
        #expect(finalLocalB.stopEndOpen.isEmpty)
    }

    /// Lead ruling (B3 class pin): a card end must never wait behind an earlier answer. Ends run
    /// first and independently (G1); only answer writes are ordered per key. With Can't #1's
    /// `recordAnswer` stalled forever, Can't #2 on the same key with a new card still opens its
    /// stop intent and ends its card within the bound.
    @Test func cantCardEndNeverWaitsBehindStalledEarlierCant() async throws {
        let fold = Self.sampleFold(key: "k1", answer: .going)
        let env = Self.makeEnv(fold: fold)
        let initialPass = try await awaitBounded("initial pass arms reminder and starts local card") {
            await env.runner.runPassAndWait()
        }
        guard initialPass != nil else { return }
        #expect(env.notifications.pendingSnapshot().count == 1)
        #expect(env.activityKit.liveSnapshot().count == 1)

        // Stall Can't #1 forever inside `facts.recordAnswer` (released only during teardown).
        let cant1AnswerGate = OneShotGate()
        let (cant1InAnswer, cant1InAnswerCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        env.facts.setBeforeAnswerHook { answer, key, _ in
            guard answer == .out, key == "k1", cant1AnswerGate.claim() else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            cant1InAnswerCont.yield(releaseCont)
            cant1InAnswerCont.finish()
            for await _ in releaseStream { break }
        }
        defer { env.facts.setBeforeAnswerHook(nil) }

        let cant1Task = Task { await env.runner.handleCant(key: "k1") }
        let cant1AnswerContRaw = try await awaitBounded("cant1 entered recordAnswer") {
            var iter = cant1InAnswer.makeAsyncIterator()
            return await iter.next()
        }
        guard let cant1AnswerCont = cant1AnswerContRaw else {
            cant1Task.cancel()
            return
        }
        let releaseCant1Answer = try #require(cant1AnswerCont)
        var cant1Released = false
        defer {
            if !cant1Released {
                releaseCant1Answer.yield()
                releaseCant1Answer.finish()
            }
        }

        // Seed a new card for Can't #2 on the same key while Can't #1's answer is stalled forever,
        // and capture durable local state at the moment Can't #2 enters `activityKit.end("card-cant2")`.
        env.activityKit.seedCard(CountdownCardSnapshot(
            id: "card-cant2", key: "k1", accountTag: Self.account, isPushed: true,
            content: CountdownCardContent(endServerMs: fold.endServerMs, zero: false, stamp: 20),
            appliedStamp: 20, staleWallMs: fold.endServerMs
        ))
        let card2EndGate = OneShotGate()
        let (card2EndReached, card2EndReachedCont) = AsyncStream<CountdownLocalState>.makeStream()
        let factsRef = env.facts
        env.activityKit.setBeforeEndHook { cardID in
            guard cardID == "card-cant2", card2EndGate.claim() else { return }
            let stateAtEnd = factsRef.localState(for: "k1")
            card2EndReachedCont.yield(stateAtEnd)
            card2EndReachedCont.finish()
        }
        defer { env.activityKit.setBeforeEndHook(nil) }

        let cant2Task = Task { await env.runner.handleCant(key: "k1") }

        // Can't #2's card end must run within the bound while Can't #1's answer is still stalled.
        let stateAtCard2EndRaw = try await awaitBounded("cant2 card-cant2 end hook reached") {
            var iter = card2EndReached.makeAsyncIterator()
            return await iter.next()
        }
        guard let stateAtCard2EndOpt = stateAtCard2EndRaw else {
            cant2Task.cancel()
            return
        }
        let stateAtCard2End = try #require(stateAtCard2EndOpt)
        #expect(stateAtCard2End.stopMark == true)
        #expect(stateAtCard2End.stopRemoveOpen == true)
        #expect(stateAtCard2End.stopEndOpen.contains("card-cant2"))

        // Wait boundedly for Can't #2 to finish ending `card-cant2` while Can't #1 is still stalled.
        let cant2Done = try await awaitBounded("cant2Task completes while cant1 answer is stalled") {
            await withTaskCancellationHandler {
                await cant2Task.value
            } onCancel: {
                cant2Task.cancel()
            }
        }
        guard cant2Done != nil else { return }

        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.notifications.pendingSnapshot().isEmpty)
        let localWhileCant1Stalled = env.facts.localState(for: "k1")
        #expect(localWhileCant1Stalled.stopMark == true)

        // Release Can't #1's stall at teardown so nothing leaks, and verify Can't #2's stop holds.
        env.facts.setBeforeAnswerHook(nil)
        cant1Released = true
        releaseCant1Answer.yield()
        releaseCant1Answer.finish()

        let cant1Done = try await awaitBounded("cant1Task completes after stall release") {
            await withTaskCancellationHandler {
                await cant1Task.value
            } onCancel: {
                cant1Task.cancel()
            }
        }
        guard cant1Done != nil else { return }
        let idleDone = try await awaitBounded("runner idle after stall release") {
            await env.runner.waitUntilIdle()
        }
        guard idleDone != nil else { return }

        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.facts.localState(for: "k1").stopMark == true)
        #expect(env.facts.currentSnapshot().foldsByKey["k1"]?.effectiveAnswer == .out)
    }

    /// L2 r2 G4: when the App Group record store always fails, card ends and reminder removals
    /// still run first (never starved by failing record writes), failed writes are capped per op
    /// by `CountdownChoices.maxOpFailuresPerPass` and deferred to the next trigger, and the runner
    /// reaches idle instead of spinning.
    @Test func failingRecordStoreNeverStarvesCardEndsOrPreventsIdle() async throws {
        var tightConfig = CountdownEffectsConfig.default
        tightConfig.minPassSteps = 6
        tightConfig.passStepsPerKey = 2
        let env = FakeCountdownEnvironment(accountTag: Self.account, serverNowMs: Self.nowMs, config: tightConfig)

        // Keys sorting alphabetically BEFORE "z-end" that all want `.writeRecord` (and will fail).
        for i in 1...3 {
            env.facts.setFold(Self.sampleFold(key: "a-write-\(i)", conversationID: "c-a-\(i)", answer: .going))
        }
        // Key sorting AFTER all failing writes with a cancelled countdown, a live card to end, and
        // a delivered reminder row to remove in Step 5.
        var cancelled = Self.sampleFold(key: "z-end", conversationID: "c-z", answer: .going)
        cancelled.state = .cancelled
        env.facts.setFold(cancelled)
        env.activityKit.seedCard(CountdownCardSnapshot(
            id: "card-z-end", key: "z-end", accountTag: Self.account, isPushed: true,
            content: CountdownCardContent(endServerMs: cancelled.endServerMs, zero: false, stamp: 10),
            appliedStamp: 10, staleWallMs: cancelled.endServerMs
        ))
        let zRowID = CountdownEffects.reminderID(accountTag: Self.account, key: "z-end")
        try await env.notifications.add(CountdownReminderPayload(
            id: zRowID, key: "z-end", accountTag: Self.account, fireServerMs: cancelled.endServerMs,
            intervalSeconds: 1, redacted: false, endServerMs: cancelled.endServerMs,
            title: cancelled.title, subtitle: CountdownWords.now, body: cancelled.label, isMine: false,
            conversationID: cancelled.conversationID, thread: cancelled.thread,
            senderAccountID: cancelled.senderAccountID, seq: cancelled.seq
        ))
        #expect(env.notifications.fire(id: zRowID))
        // Seed a leftover record for "z-end" so `.deleteRecord` also encounters the failing store.
        try await env.recordStore.update { rev, records in
            rev += 1
            records["z-end"] = CountdownRecordContent(
                rev: rev, accountTag: Self.account, key: "z-end", conversationID: "c-z", messageID: "m-z",
                words: .full, label: "Old", senderName: "Ana", startServerMs: Self.nowMs,
                selection: .going, buttons: true, serverMinusWallMs: 0, goingNames: [], isMine: false
            )
        }
        env.recordStore.clearWriteAttempts()

        // Record how many record writes had been attempted when "card-z-end" ended.
        final class IntBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Int?
            func set(_ v: Int) { lock.lock(); defer { lock.unlock() }; value = v }
            func get() -> Int? { lock.lock(); defer { lock.unlock() }; return value }
        }
        let writesBeforeCardEnd = IntBox()
        let storeRef = env.recordStore
        env.activityKit.setBeforeEndHook { cardID in
            if cardID == "card-z-end" {
                writesBeforeCardEnd.set(storeRef.writeAttempts)
            }
        }

        // Make every record store write/delete fail persistently.
        env.recordStore.failWrites = true
        let failPass = try await awaitBounded("failingRecordStore: runPassAndWait while failWrites is true") {
            await env.runner.runPassAndWait()
        }
        guard failPass != nil else { return }

        // 1. Card end and delivered row removal ran BEFORE any failing record write.
        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.notifications.deliveredSnapshot().isEmpty)
        #expect(writesBeforeCardEnd.get() == 0)

        // 2. Runner reached idle cleanly; failed writes were capped by `maxOpFailuresPerPass`
        //    rather than spinning forever, and no local card started without a record.
        let attemptsAfterFirstPass = env.recordStore.writeAttempts
        #expect(attemptsAfterFirstPass >= CountdownChoices.maxOpFailuresPerPass)
        #expect(attemptsAfterFirstPass <= 4 * CountdownChoices.maxOpFailuresPerPass)
        #expect(env.activityKit.liveSnapshot().isEmpty)

        // 3. Once the record store recovers, the next trigger retries and writes the records cleanly.
        env.activityKit.setBeforeEndHook(nil)
        env.recordStore.failWrites = false
        let fgDone = try await awaitBounded("failingRecordStore: handleForeground after record store recovery") {
            await env.runner.handleForeground()
        }
        guard fgDone != nil else { return }
        let recoveryIdle = try await awaitBounded("failingRecordStore: waitUntilIdle after record store recovery") {
            await env.runner.waitUntilIdle()
        }
        guard recoveryIdle != nil else { return }

        #expect(env.recordStore.record(for: "z-end") == nil)
        #expect(env.recordStore.record(for: "a-write-1") != nil)
        #expect(env.recordStore.record(for: "a-write-2") != nil)
    }

    /// L2 r2 part G follow-up 2: `CountdownEffectsRunner.handleFullReconcile()` cleans up all five
    /// durable stop cases in one pass without waiting for a queue drain (left chats `13.4#8left`,
    /// blocked senders `13.4#7`, deleted conversations with fold gone `13.4#7`, hidden chats via
    /// redaction + `hide.atOnce`, and signed-out account artifacts `13.4#8a`), and reports `false`
    /// when passes are held or the runner is stopped.
    @Test func fullReconcileCleansAllFiveStopCasesWithoutWaitingForDrain() async throws {
        let env = FakeCountdownEnvironment(accountTag: "acctB", serverNowMs: Self.nowMs)
        env.facts.setCatchUpHandler { _ in false }
        let ctxB = CountdownPhoneContext(
            signedInAccountTag: "acctB", signOutOpenForAccountTag: nil,
            serverNowMs: Self.nowMs, wallNowMs: Self.nowMs, bootSession: 1,
            isForeground: true, unlocked: true, notifAuth: true, laAuth: true,
            showPreviewsAlways: true, startRefused: false, readLc: 0, fullReadLc: 0, nextLc: 1, openConversationID: nil
        )

        // 1. Hidden chat (`k1`): live pushed card + unredacted pending + `.full` record, plus a
        //    hidden delivered `.full` row (`k1-row`).
        let foldHidden = Self.sampleFold(key: "k1", conversationID: "c1", label: "Hidden secret", answer: .going, isHidden: true)
        let foldHiddenRow = Self.sampleFold(
            key: "k1-row", conversationID: "c1-row", label: "Hidden rang",
            endServerMs: Self.nowMs - 5_000, answer: .going, isHidden: true
        )
        env.facts.setFold(foldHidden)
        env.facts.setFold(foldHiddenRow)

        let fullBeforeHide = CountdownEffects.computeRecord(
            Self.sampleFold(key: "k1", conversationID: "c1", label: "Hidden secret", answer: .going, isHidden: false),
            ctxB, rev: 1
        )
        try await env.recordStore.update { rev, records in
            rev += 1
            var r = fullBeforeHide
            r.rev = rev
            records["k1"] = r
        }
        env.activityKit.seedCard(CountdownCardSnapshot(
            id: "card-k1", key: "k1", accountTag: "acctB", isPushed: true,
            content: CountdownCardContent(endServerMs: foldHidden.endServerMs, zero: false, stamp: 10),
            appliedStamp: 10, staleWallMs: foldHidden.endServerMs, drawn: fullBeforeHide
        ))
        try await env.notifications.add(CountdownReminderPayload(
            id: CountdownEffects.reminderID(accountTag: "acctB", key: "k1"),
            key: "k1", accountTag: "acctB", fireServerMs: foldHidden.endServerMs,
            intervalSeconds: 600, redacted: false, endServerMs: foldHidden.endServerMs,
            title: "Ana", subtitle: CountdownWords.now, body: "Hidden secret", isMine: false,
            conversationID: "c1", thread: nil, senderAccountID: "s1", seq: 1
        ))
        let hiddenRowID = CountdownEffects.reminderID(accountTag: "acctB", key: "k1-row")
        try await env.notifications.add(CountdownReminderPayload(
            id: hiddenRowID, key: "k1-row", accountTag: "acctB", fireServerMs: foldHiddenRow.endServerMs,
            intervalSeconds: 1, redacted: false, endServerMs: foldHiddenRow.endServerMs,
            title: "Ana", subtitle: CountdownWords.now, body: "Hidden rang", isMine: false,
            conversationID: "c1-row", thread: nil, senderAccountID: "s1", seq: 2
        ))
        #expect(env.notifications.fire(id: hiddenRowID))
        env.facts.setLocalState(
            CountdownLocalState(rem: .armed, remFireServerMs: foldHidden.endServerMs, seenCardIDs: ["card-k1"], seenBoot: 1, seenLcByCardID: ["card-k1": 1]),
            for: "k1"
        )

        // 2. Left chat (`k2`): fold gone, in `leftKeys`, pushed card + pending + record.
        env.facts.mutate { s in s.leftKeys.insert("k2") }
        env.activityKit.seedCard(CountdownCardSnapshot(
            id: "card-k2", key: "k2", accountTag: "acctB", isPushed: true,
            content: CountdownCardContent(endServerMs: Self.nowMs + 600_000, zero: false, stamp: 10),
            appliedStamp: 10, staleWallMs: Self.nowMs + 600_000
        ))
        try await env.notifications.add(CountdownReminderPayload(
            id: CountdownEffects.reminderID(accountTag: "acctB", key: "k2"),
            key: "k2", accountTag: "acctB", fireServerMs: Self.nowMs + 600_000,
            intervalSeconds: 600, redacted: false, endServerMs: Self.nowMs + 600_000,
            title: "Ana", subtitle: CountdownWords.now, body: "Left", isMine: false,
            conversationID: "c2", thread: nil, senderAccountID: "s1", seq: 3
        ))

        // 3. Blocked sender (`k3`): fold gone, in `blockedKeys`, pushed card + pending + delivered row.
        env.facts.mutate { s in s.blockedKeys.insert("k3") }
        env.activityKit.seedCard(CountdownCardSnapshot(
            id: "card-k3", key: "k3", accountTag: "acctB", isPushed: true,
            content: CountdownCardContent(endServerMs: Self.nowMs + 600_000, zero: false, stamp: 10),
            appliedStamp: 10, staleWallMs: Self.nowMs + 600_000
        ))
        try await env.notifications.add(CountdownReminderPayload(
            id: CountdownEffects.reminderID(accountTag: "acctB", key: "k3"),
            key: "k3", accountTag: "acctB", fireServerMs: Self.nowMs + 600_000,
            intervalSeconds: 600, redacted: false, endServerMs: Self.nowMs + 600_000,
            title: "Ana", subtitle: CountdownWords.now, body: "Blocked", isMine: false,
            conversationID: "c3", thread: nil, senderAccountID: "s-blocked", seq: 4
        ))

        // 4. Deleted conversation (`k4`): fold gone, in `deletedKeys` + `deletedConversationIDs`,
        //    pushed card + pending + record (must NOT wait for a drain!).
        env.facts.mutate { s in
            s.deletedKeys.insert("k4")
            s.deletedConversationIDs.insert("c4")
        }
        env.activityKit.seedCard(CountdownCardSnapshot(
            id: "card-k4", key: "k4", accountTag: "acctB", isPushed: true,
            content: CountdownCardContent(endServerMs: Self.nowMs + 600_000, zero: false, stamp: 10),
            appliedStamp: 10, staleWallMs: Self.nowMs + 600_000
        ))
        try await env.notifications.add(CountdownReminderPayload(
            id: CountdownEffects.reminderID(accountTag: "acctB", key: "k4"),
            key: "k4", accountTag: "acctB", fireServerMs: Self.nowMs + 600_000,
            intervalSeconds: 600, redacted: false, endServerMs: Self.nowMs + 600_000,
            title: "Ana", subtitle: CountdownWords.now, body: "Deleted", isMine: false,
            conversationID: "c4", thread: nil, senderAccountID: "s1", seq: 5
        ))
        try await env.recordStore.update { rev, records in
            rev += 1
            records["k4"] = CountdownRecordContent(
                rev: rev, accountTag: "acctB", key: "k4", conversationID: "c4", messageID: "m-k4",
                words: .full, label: "Deleted", senderName: "Ana", startServerMs: Self.nowMs,
                selection: .going, buttons: true, serverMinusWallMs: 0, goingNames: [], isMine: false
            )
        }

        // 5. Foreign signed-out account (`acctA`) artifacts: pushed card, pending, delivered row, record.
        env.activityKit.seedCard(CountdownCardSnapshot(
            id: "card-kA", key: "kA", accountTag: "acctA", isPushed: true,
            content: CountdownCardContent(endServerMs: Self.nowMs + 600_000, zero: false, stamp: 10),
            appliedStamp: 10, staleWallMs: Self.nowMs + 600_000
        ))
        try await env.notifications.add(CountdownReminderPayload(
            id: CountdownEffects.reminderID(accountTag: "acctA", key: "kA"),
            key: "kA", accountTag: "acctA", fireServerMs: Self.nowMs + 600_000,
            intervalSeconds: 600, redacted: false, endServerMs: Self.nowMs + 600_000,
            title: "Ana", subtitle: CountdownWords.now, body: "Foreign", isMine: false,
            conversationID: "cA", thread: nil, senderAccountID: "s1", seq: 6
        ))
        let foreignRowID = CountdownEffects.reminderID(accountTag: "acctA", key: "kA-row")
        try await env.notifications.add(CountdownReminderPayload(
            id: foreignRowID, key: "kA-row", accountTag: "acctA", fireServerMs: Self.nowMs - 5_000,
            intervalSeconds: 1, redacted: false, endServerMs: Self.nowMs - 5_000,
            title: "Ana", subtitle: CountdownWords.now, body: "Foreign row", isMine: false,
            conversationID: "cA", thread: nil, senderAccountID: "s1", seq: 7
        ))
        #expect(env.notifications.fire(id: foreignRowID))
        try await env.recordStore.update { rev, records in
            rev += 1
            records["kA"] = CountdownRecordContent(
                rev: rev, accountTag: "acctA", key: "kA", conversationID: "cA", messageID: "m-kA",
                words: .full, label: "Foreign secret", senderName: "Ana", startServerMs: Self.nowMs,
                selection: .going, buttons: true, serverMinusWallMs: 0, goingNames: [], isMine: false
            )
        }

        // Full reconcile returns `true` and cleans all 5 cases in one pass with zero catch-up drains.
        let completed = await env.runner.handleFullReconcile()
        #expect(completed == true)
        #expect(env.facts.catchUpRequests == 0)

        let liveCards = env.activityKit.liveSnapshot()
        let liveCardIDs = liveCards.map { $0.id }
        #expect(liveCardIDs == ["card-k1"])
        #expect(liveCards.first?.drawn?.words == .redacted)
        #expect(liveCards.first?.drawn?.label == nil)

        let pending = env.notifications.pendingSnapshot()
        let pendingKeys = pending.map { $0.key }
        #expect(pendingKeys == ["k1"])
        #expect(pending.first?.redacted == true)
        #expect(pending.first?.body == CountdownWords.countdown)

        #expect(env.notifications.deliveredSnapshot().isEmpty)
        #expect(env.recordStore.snapshot().records.keys.sorted() == ["k1"])
        #expect(env.recordStore.record(for: "k1")?.words == .redacted)
        #expect(env.recordStore.record(for: "k1")?.label == nil)
        #expect(env.rulesHit.contains(CountdownEffectsRule.cardConversationLeft))
        #expect(env.rulesHit.contains(CountdownEffectsRule.cardNotKept))
        #expect(env.rulesHit.contains(CountdownEffectsRule.cardWrongAccountOrStop))

        // While passes are held or after stop(), `handleFullReconcile()` returns `false`.
        await env.runner.setPassesHeld(true)
        let heldResult = await env.runner.handleFullReconcile()
        #expect(heldResult == false)
        await env.runner.setPassesHeld(false)
        await env.runner.waitUntilIdle()

        await env.runner.stop()
        let stoppedResult = await env.runner.handleFullReconcile()
        #expect(stoppedResult == false)
    }

    /// L2 r2 part G follow-up 6 (lead pin): when account A's leftover notifications (pending
    /// reminder `countdown.<tagA>.kA`, delivered reminder row `countdown.<tagA>.kA-row`) and live
    /// pushed card (`kA`, `accountTag: A`) are still in the system lists while account B is signed
    /// in with no fold for `kA` or `kA-row`, running `reconcileAll` and `removeAtOnce` in either
    /// order writes zero rows into B's durable `localByKey`, records zero `saveLocalState` calls
    /// for `kA` / `kA-row` (for B or at all), and cleans up every artifact of A.
    @Test func reconcileWritesNoLocalRowsForAnotherAccountsKeys() async throws {
        struct RecordedLocalSave: Sendable {
            let key: String
            let accountTag: String?
            let local: CountdownLocalState
        }
        final class LocalSaveRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var entries: [RecordedLocalSave] = []
            func record(local: CountdownLocalState, key: String, accountTag: String?) {
                lock.lock(); defer { lock.unlock() }
                entries.append(RecordedLocalSave(key: key, accountTag: accountTag, local: local))
            }
            func snapshot() -> [RecordedLocalSave] {
                lock.lock(); defer { lock.unlock() }
                return entries
            }
        }
        struct HeldLockBox: Sendable {
            let holder: Task<Void, any Error>
            let release: AsyncStream<Void>.Continuation
        }
        enum Order {
            case reconcileFirst
            case removeAtOnceFirst
        }

        let accountA = "acctA"
        let accountB = "acctB"
        let aRemID = CountdownEffects.reminderID(accountTag: accountA, key: "kA")
        let aRowID = CountdownEffects.reminderID(accountTag: accountA, key: "kA-row")

        for order in [Order.reconcileFirst, Order.removeAtOnceFirst] {
            let env = FakeCountdownEnvironment(accountTag: accountB, serverNowMs: Self.nowMs)
            let saveRecorder = LocalSaveRecorder()
            env.facts.setOnSaveLocalHook { local, key, accountTag in
                saveRecorder.record(local: local, key: key, accountTag: accountTag)
            }
            defer { env.facts.setOnSaveLocalHook(nil) }

            // Seed account A's leftover artifacts while account B is signed in with no fold for kA or kA-row.
            try await env.notifications.add(CountdownReminderPayload(
                id: aRemID, key: "kA", accountTag: accountA, fireServerMs: Self.nowMs + 300_000,
                intervalSeconds: 300, redacted: false, endServerMs: Self.nowMs + 300_000,
                title: "Ana", subtitle: CountdownWords.now, body: "Foreign pending A", isMine: false,
                conversationID: "cA", thread: nil, senderAccountID: "s1", seq: 1
            ))
            try await env.notifications.add(CountdownReminderPayload(
                id: aRowID, key: "kA-row", accountTag: accountA, fireServerMs: Self.nowMs - 5_000,
                intervalSeconds: 1, redacted: false, endServerMs: Self.nowMs - 5_000,
                title: "Ana", subtitle: CountdownWords.now, body: "Foreign delivered A", isMine: false,
                conversationID: "cA-row", thread: nil, senderAccountID: "s1", seq: 2
            ))
            let firedARow = env.notifications.fire(id: aRowID)
            #expect(firedARow)
            env.activityKit.seedCard(CountdownCardSnapshot(
                id: "card-a", key: "kA", accountTag: accountA, isPushed: true,
                content: CountdownCardContent(endServerMs: Self.nowMs + 300_000, zero: false, stamp: 10),
                appliedStamp: 10, staleWallMs: Self.nowMs + 300_000
            ))

            let seededPendingIDs = env.notifications.pendingSnapshot().map { $0.id }
            let seededDeliveredIDs = env.notifications.deliveredSnapshot().map { $0.id }
            let seededCardIDs = env.activityKit.liveSnapshot().map { $0.id }
            #expect(seededPendingIDs == [aRemID])
            #expect(seededDeliveredIDs == [aRowID])
            #expect(seededCardIDs == ["card-a"])

            switch order {
            case .reconcileFirst:
                // (a) Hold kA's effect lock so the normal pass runs `reconcileAll` over BOTH
                // system-list keys (`kA` and `kA-row`) and pauses at Step 5 before removing A's
                // notifications; then `handleSignOut(accountTag: accountA)` runs `removeAtOnce`
                // on both foreign notifications before releasing the lock to finish cleanup.
                let lockKey = CountdownEffectLock.lockKey(accountTag: accountB, key: "kA")
                let heldOpt = try await awaitBounded("reconcileFirst: holdLock acquires acctB:kA") {
                    let h = try await Self.holdLock(env.lock, key: lockKey)
                    return HeldLockBox(holder: h.holder, release: h.release)
                }
                guard let held = heldOpt else { return }
                var lockReleased = false
                defer {
                    if !lockReleased {
                        held.release.yield()
                        held.release.finish()
                    }
                }

                let passTask = Task { await env.runner.runPassAndWait() }
                let reachedLock = try await awaitBounded("reconcileFirst: pass completes reconcileAll and waits on kA lock") {
                    while env.lock.waiterCount(key: lockKey) == 0 {
                        try await Task.sleep(for: .milliseconds(1))
                    }
                }
                guard reachedLock != nil else {
                    passTask.cancel()
                    return
                }

                // After `reconcileAll` over `kA` and `kA-row` (before `removeAtOnce`), A's
                // artifacts are still in the system lists and B has zero rows and zero writes.
                let pendingAfterReconcile = env.notifications.pendingSnapshot().map { $0.id }
                let deliveredAfterReconcile = env.notifications.deliveredSnapshot().map { $0.id }
                let cardsAfterReconcile = env.activityKit.liveSnapshot().map { $0.id }
                #expect(pendingAfterReconcile == [aRemID])
                #expect(deliveredAfterReconcile == [aRowID])
                #expect(cardsAfterReconcile == ["card-a"])
                let midFacts = env.facts.currentSnapshot()
                #expect(midFacts.localByKey["kA"] == nil)
                #expect(midFacts.localByKey["kA-row"] == nil)
                let midSaves = saveRecorder.snapshot()
                #expect(midSaves.isEmpty)

                // Trigger `removeAtOnce` for A's foreign pending and delivered notifications.
                let signOutDone = try await awaitBounded("reconcileFirst: handleSignOut(acctA) runs removeAtOnce") {
                    await env.runner.handleSignOut(accountTag: accountA)
                }
                guard signOutDone != nil else {
                    passTask.cancel()
                    return
                }
                let pendingAfterAtOnce = env.notifications.pendingSnapshot()
                let deliveredAfterAtOnce = env.notifications.deliveredSnapshot()
                #expect(pendingAfterAtOnce.isEmpty)
                #expect(deliveredAfterAtOnce.isEmpty)

                // Release the lock so the pass finishes ending A's card and closing sign-out.
                lockReleased = true
                held.release.yield()
                held.release.finish()
                let holderDone = try await awaitBounded("reconcileFirst: held lock holder completes") {
                    try await withTaskCancellationHandler {
                        try await held.holder.value
                    } onCancel: {
                        held.holder.cancel()
                    }
                }
                guard holderDone != nil else {
                    passTask.cancel()
                    return
                }
                let passDone = try await awaitBounded("reconcileFirst: normal pass completes") {
                    await withTaskCancellationHandler {
                        await passTask.value
                    } onCancel: {
                        passTask.cancel()
                    }
                }
                guard passDone != nil else { return }
                let idleDone = try await awaitBounded("reconcileFirst: runner idle") {
                    await env.runner.waitUntilIdle()
                }
                guard idleDone != nil else { return }

            case .removeAtOnceFirst:
                // (b) Hold background passes while `handleSignOut(accountTag: accountA)` runs
                // `removeAtOnce` over A's foreign notifications first, then release passes and
                // run a normal pass (`reconcileAll` over A's still-live pushed card `kA`, card
                // end, and sign-out close) until idle.
                await env.runner.setPassesHeld(true)
                let signOutDone = try await awaitBounded("removeAtOnceFirst: handleSignOut(acctA) runs removeAtOnce") {
                    await env.runner.handleSignOut(accountTag: accountA)
                }
                guard signOutDone != nil else {
                    await env.runner.setPassesHeld(false)
                    return
                }

                // Immediately after `removeAtOnce` (before the normal pass runs), both foreign
                // notifications are gone, A's pushed card is still live for the pass to reconcile
                // and end, and B has zero local rows and zero writes.
                let pendingAfterAtOnce = env.notifications.pendingSnapshot()
                let deliveredAfterAtOnce = env.notifications.deliveredSnapshot()
                let cardsAfterAtOnce = env.activityKit.liveSnapshot().map { $0.id }
                #expect(pendingAfterAtOnce.isEmpty)
                #expect(deliveredAfterAtOnce.isEmpty)
                #expect(cardsAfterAtOnce == ["card-a"])
                let midFacts = env.facts.currentSnapshot()
                #expect(midFacts.localByKey["kA"] == nil)
                #expect(midFacts.localByKey["kA-row"] == nil)
                let midSaves = saveRecorder.snapshot()
                #expect(midSaves.isEmpty)

                await env.runner.setPassesHeld(false)
                let passDone = try await awaitBounded("removeAtOnceFirst: normal pass completes") {
                    await env.runner.runPassAndWait()
                }
                guard passDone != nil else { return }
                let idleDone = try await awaitBounded("removeAtOnceFirst: runner idle") {
                    await env.runner.waitUntilIdle()
                }
                guard idleDone != nil else { return }
            }

            // Assert B's durable store and every recorded `saveLocalState` call have zero rows
            // and zero writes for `kA` and `kA-row`, and all of A's artifacts are gone.
            let finalFacts = env.facts.currentSnapshot()
            #expect(finalFacts.signedInAccountTag == accountB)
            #expect(finalFacts.signOutOpenForAccountTag == nil)
            #expect(finalFacts.localByKey["kA"] == nil)
            #expect(finalFacts.localByKey["kA-row"] == nil)
            #expect(finalFacts.localByKey.isEmpty)

            let allSaves = saveRecorder.snapshot()
            let savesForB = allSaves.filter { $0.accountTag == accountB }
            let foreignKeySavesForB = savesForB.filter { $0.key == "kA" || $0.key == "kA-row" }
            let allForeignKeySaves = allSaves.filter { $0.key == "kA" || $0.key == "kA-row" }
            #expect(savesForB.isEmpty)
            #expect(foreignKeySavesForB.isEmpty)
            #expect(allForeignKeySaves.isEmpty)

            let finalPending = env.notifications.pendingSnapshot()
            let finalDelivered = env.notifications.deliveredSnapshot()
            let finalCards = env.activityKit.liveSnapshot()
            let signOutCompletions = env.facts.signOutCompletions
            #expect(finalPending.isEmpty)
            #expect(finalDelivered.isEmpty)
            #expect(finalCards.isEmpty)
            #expect(signOutCompletions == [accountA])
        }
    }

    /// L2 I1 #1 (B3 class): when a local card start is in flight and Can't #1 and Can't #2 are
    /// both queued on the waiting-tap path, draining the key runs the stop phase of EVERY queued
    /// Can't at once before any queued answer write — so even if Can't #1's `recordAnswer` stalls
    /// forever, Can't #2's card end still finishes within `awaitBounded`.
    @Test func queuedCantCardEndNeverWaitsBehindStalledQueuedAnswer() async throws {
        final class OneShotFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var claimed = false
            func claim() -> Bool {
                lock.lock(); defer { lock.unlock() }
                if claimed { return false }
                claimed = true
                return true
            }
        }

        let fold = Self.sampleFold()
        let env = Self.makeEnv(fold: fold)
        env.activityKit.deferCalls = true
        let activityKit = env.activityKit
        let runner = env.runner

        // 1. Start a pass so a local card start is in flight for `k1`.
        await runner.schedulePass()
        let startQueued = try await awaitBounded("local card start queued") {
            await activityKit.waitForQueuedCalls(atLeast: 1)
        }
        guard startQueued != nil else { return }
        let inFlight = await runner.isLocalStartInFlight(for: "k1")
        #expect(inFlight == true)

        // 2. Queue Can't #1 and Can't #2 while the local card start is in flight.
        await runner.handleCant(key: "k1")
        await runner.handleCant(key: "k1")
        let queuedCount = await runner.waitingTapCount(for: "k1")
        #expect(queuedCount == 2)

        // 3. Seed a second card (`card-cant2`) as soon as Can't #1 closes its stop intents
        //    (after Can't #1 ended the local card), and stall Can't #1's `recordAnswer` forever.
        let seedSecondCardGate = OneShotFlag()
        let secondCardID = "card-cant2"
        let endServerMs = fold.endServerMs
        env.facts.setOnSaveLocalHook { local, key, _ in
            guard key == "k1", local.stopMark, local.stopEndOpen.isEmpty, seedSecondCardGate.claim() else { return }
            activityKit.seedCard(CountdownCardSnapshot(
                id: secondCardID,
                key: "k1",
                accountTag: Self.account,
                isPushed: true,
                content: CountdownCardContent(endServerMs: endServerMs, zero: false, stamp: 10),
                appliedStamp: 10,
                staleWallMs: endServerMs
            ))
        }

        let secondCardEndGate = OneShotFlag()
        let (cant2EndedStream, cant2EndedCont) = AsyncStream<Void>.makeStream()
        activityKit.setBeforeEndHook { cardID in
            guard cardID == secondCardID, secondCardEndGate.claim() else { return }
            cant2EndedCont.yield()
            cant2EndedCont.finish()
        }

        let stallFirstAnswerGate = OneShotFlag()
        let (answerStalledStream, answerStalledCont) = AsyncStream<Void>.makeStream()
        let (releaseAnswerStream, releaseAnswerCont) = AsyncStream<Void>.makeStream()
        env.facts.setBeforeAnswerHook { answer, key, _ in
            guard answer == .out, key == "k1", stallFirstAnswerGate.claim() else { return }
            answerStalledCont.yield()
            answerStalledCont.finish()
            for await _ in releaseAnswerStream { break }
        }

        defer {
            releaseAnswerCont.yield()
            releaseAnswerCont.finish()
        }

        // 4. Complete the in-flight local card start so waiting-tap drain runs.
        activityKit.deferCalls = false
        let appliedStart = activityKit.applyNextCall()
        #expect(appliedStart == true)

        // Can't #2's card end must still happen within `awaitBounded` even though Can't #1's
        // `recordAnswer` is stalled forever.
        let cant2Ended = try await awaitBounded("Can't #2 card end completes despite stalled Can't #1 answer") { () async -> Bool in
            for await _ in cant2EndedStream { return true }
            return false
        }
        guard let cant2Ended else {
            await runner.stop()
            return
        }
        #expect(cant2Ended == true)

        let cant1Entered = try await awaitBounded("Can't #1 enters stalled recordAnswer") { () async -> Bool in
            for await _ in answerStalledStream { return true }
            return false
        }
        guard let cant1Entered else {
            await runner.stop()
            return
        }
        #expect(cant1Entered == true)

        let liveCardsWhileStalled = activityKit.liveSnapshot()
        let stopMarkWhileStalled = env.facts.localState(for: "k1").stopMark
        #expect(liveCardsWhileStalled.isEmpty)
        #expect(stopMarkWhileStalled == true)

        // Release stalled answer so runner settles cleanly with no leaked task.
        releaseAnswerCont.yield()
        releaseAnswerCont.finish()
        let settled = try await awaitBounded("runner settles after releasing stalled Can't #1 answer") {
            await runner.waitUntilIdle()
        }
        #expect(settled != nil)
        let finalCards = activityKit.liveSnapshot()
        let finalStopMark = env.facts.localState(for: "k1").stopMark
        let finalAnswers = env.facts.recordedAnswers.map { $0.answer }
        #expect(finalCards.isEmpty)
        #expect(finalStopMark == true)
        #expect(finalAnswers == [.out, .out])
    }

    /// Non-converging card redraw guard: if `ActivityKit.update` succeeds without converging the
    /// card's drawn state (for example, ActivityKit silently throttles an update or cannot read
    /// the App Group record), `executeCardRedrawUnderLock` counts the non-converging attempt
    /// toward `CountdownChoices.maxOpFailuresPerPass` so the pass reaches idle cleanly instead of
    /// spinning forever, while stop rules (`handleCant`) still end the card immediately.
    @Test func nonConvergingCardRedrawCapsRetriesAndReachesIdle() async throws {
        let clock = FakeClock(serverNowMs: Self.nowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let runnerRecordStore = FakeRecordStore()
        // Disconnected empty store forces `activityKit.update` to succeed with `drawn == nil` while
        // `runnerRecordStore` holds the record, mimicking a non-converging ActivityKit redraw.
        let activityKit = FakeActivityKit(clock: clock, recordStore: FakeRecordStore())
        let facts = FakeFactsSource(initial: CountdownFactsSnapshot(
            signedInAccountTag: Self.account, isForeground: true, readLc: 0, fullReadLc: 0, nextLc: 1
        ))
        facts.setFold(Self.sampleFold())
        let runner = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: runnerRecordStore,
            clock: clock,
            lock: CountdownEffectLock(),
            facts: facts,
            scheduleBoundaryTimer: false
        )

        let settled = try await awaitBounded("non-converging card redraw reaches idle") {
            await runner.runPassAndWait()
        }
        guard settled != nil else {
            await runner.stop()
            return
        }

        let liveCards = activityKit.liveSnapshot()
        let pending = notifications.pendingSnapshot()
        let updateCount = activityKit.updateCalls.count
        let storedRecord = runnerRecordStore.record(for: "k1")
        #expect(liveCards.count == 1)
        #expect(pending.count == 1)
        #expect(storedRecord != nil)
        // 1 verification update on card start + `maxOpFailuresPerPass` capped redraw attempts.
        #expect(updateCount == 1 + CountdownChoices.maxOpFailuresPerPass)

        let stopped = try await awaitBounded("Can't ends card after non-converging redraw") { () async -> Void in
            await runner.handleCant(key: "k1")
            await runner.waitUntilIdle()
        }
        guard stopped != nil else {
            await runner.stop()
            return
        }

        let cardsAfterCant = activityKit.liveSnapshot()
        let pendingAfterCant = notifications.pendingSnapshot()
        let recordAfterCant = runnerRecordStore.record(for: "k1")
        let stopMarkAfterCant = facts.localState(for: "k1").stopMark
        #expect(cardsAfterCant.isEmpty)
        #expect(pendingAfterCant.isEmpty)
        #expect(recordAfterCant == nil)
        #expect(stopMarkAfterCant == true)

        await runner.stop()
    }

    /// L2 I2 #1 pin: `awaitBounded` with a 0.2 s bound returns within 2 s and reports a timeout
    /// even when the operation waits on a continuation nobody resumes and ignores cancellation;
    /// and every checked continuation in `FakeCallQueue` (`waitForCalls`, `submit`) honours task
    /// cancellation instead of waiting forever.
    @Test func awaitBoundedFiresOnUncancellableWait() async throws {
        final class ContinuationHoldBox: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Void, Never>?
            func store(_ cont: CheckedContinuation<Void, Never>) {
                lock.lock(); defer { lock.unlock() }
                continuation = cont
            }
            func releaseForCleanup() {
                let cont: CheckedContinuation<Void, Never>? = {
                    lock.lock(); defer { lock.unlock() }
                    defer { continuation = nil }
                    return continuation
                }()
                cont?.resume()
            }
        }
        final class TimeoutMessageBox: @unchecked Sendable {
            private let lock = NSLock()
            private var message: String?
            func record(_ text: String) {
                lock.lock(); defer { lock.unlock() }
                message = text
            }
            func value() -> String? {
                lock.lock(); defer { lock.unlock() }
                return message
            }
        }

        // 1. Uncancellable continuation nobody resumes: `awaitBounded` fires at 0.2 s and returns
        //    within 2 s without waiting for the stuck operation, reporting the timeout.
        let holdBox = ContinuationHoldBox()
        let timeoutBox = TimeoutMessageBox()
        defer { holdBox.releaseForCleanup() }

        let clock = ContinuousClock()
        let start = clock.now
        let result: Int? = try await awaitBounded(
            "uncancellable-wait",
            seconds: 0.2,
            onTimeout: { message in timeoutBox.record(message) }
        ) {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                holdBox.store(cont)
            }
            return 42
        }
        let elapsed = start.duration(to: clock.now)

        #expect(result == nil)
        #expect(elapsed < .seconds(2))
        let reportedMessage = timeoutBox.value()
        #expect(reportedMessage != nil)
        let namesLabel = reportedMessage?.contains("uncancellable-wait") ?? false
        #expect(namesLabel == true)

        // 2. `FakeCallQueue.waitForCalls` honours task cancellation instead of hanging forever.
        let queue = FakeCallQueue<Int>()
        queue.deferCalls = true
        let waitTask = Task {
            await queue.waitForCalls(atLeast: 1)
        }
        try await Task.sleep(for: .milliseconds(10))
        let cancelWaitDone = try await awaitBounded("waitForCalls returns on cancel", seconds: 2) {
            waitTask.cancel()
            await waitTask.value
            return true
        }
        #expect(cancelWaitDone == true)

        // 3. `FakeCallQueue.submit` honours task cancellation while suspended and throws `CancellationError`.
        let submitTask = Task { () async -> Bool in
            do {
                _ = try await queue.submit(1) { 99 }
                return false
            } catch is CancellationError {
                return true
            } catch {
                return false
            }
        }
        let submitQueued = try await awaitBounded("submit suspends on deferred queue", seconds: 2) {
            await queue.waitForCalls(atLeast: 1)
            return true
        }
        #expect(submitQueued == true)
        let cancelSubmitDone = try await awaitBounded("submit throws CancellationError on cancel", seconds: 2) {
            submitTask.cancel()
            return await submitTask.value
        }
        #expect(cancelSubmitDone == true)
    }
}
