import Darwin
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
            senderLeft: false, goingNames: ["Leo"],
            isHidden: isHidden, isMuted: false, senderBlocked: false, historyIncomplete: false,
            orderState: .synthetic(held: true, state: .running, endServerMs: endServerMs, answer: answer)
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
        await env.runner.waitUntilSettled()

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
        await env.runner.waitUntilSettled()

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
        await env.runner.waitUntilSettled()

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

    private static func waitForLockWaiter(
        _ lock: CountdownEffectLock, key: String, what: String = "lock waiter"
    ) async throws {
        try await eventually(what) {
            lock.waiterCount(key: key) > 0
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
        try await Self.waitForLockWaiter(env.lock, key: lockKey, what: "B2.1 acct-switch pass waits on k1 lock")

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
        try await Self.waitForLockWaiter(envEpoch.lock, key: lockKey, what: "B2.1 epoch-only pass waits on k1 lock")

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
        var heldReleased = false
        defer {
            if !heldReleased {
                held.release.yield()
                held.release.finish()
            }
        }
        await env.runner.schedulePass()
        try await Self.waitForLockWaiter(env.lock, key: lockKey, what: "B2.3 pass waits on k1 lock")

        // Fold disappears before the add acquires the lock.
        env.facts.mutate { s in
            s.foldsByKey.removeValue(forKey: "k1")
        }

        heldReleased = true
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
        try await Self.waitForLockWaiter(envLockWait.lock, key: lockKey, what: "B2.4 lock-wait pass waits on k1 lock")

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
        await env.runner.waitUntilSettled()

        #expect(env.facts.recordedAnswers.count == 1)
        #expect(env.facts.recordedAnswers[0].answer == .out)
        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.recordStore.record(for: "k1") == nil)
    }

    /// B3.2: an ignored Can't still ended the live card first before lifting its stop where the
    /// model lifts it (unanswerable Can't owning `stop_lc` at `.drain` in `Reducer.swift:1525-1533`
    /// or on `.promote` in `Reducer.swift:1436-1457`); an unread Can't keeps its stop until its
    /// countdown arrives (`Reducer.swift:1513-1514`), and a late Can't ends the card and keeps the
    /// stop (`Reducer.swift:1525-1533`).
    @Test func ignoredCantStillEndedCardBeforeLiftingStop() async throws {
        // Subcase A1: an unmatched pushed card (`fold == nil`, kept under row 8). Can't ends the
        // card first, drains as `unread == true` while `!fold.held` (keeping `stopMark`/`stopLc`
        // per `Reducer.swift:1513-1514`), and once the countdown arrives unanswerable (`void`),
        // `.promote` settles the action `.ignored` and lifts the stop (`Reducer.swift:1436-1457`).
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
        await env.runner.waitUntilSettled()

        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.rulesHit.contains(CountdownEffectsRule.cantEndsCardsFirst))
        let unreadActions = env.facts.actions(for: "k1")
        #expect(unreadActions.count == 1)
        let unreadAction = try #require(unreadActions.first)
        #expect(unreadAction.value == .out)
        #expect(unreadAction.unread == true)
        #expect(unreadAction.sentState == .queued)
        #expect(env.facts.localState(for: "k1").stopMark == true)
        #expect(env.facts.localState(for: "k1").stopLc == unreadAction.lc)

        var voidFold = Self.sampleFold(key: "k1", answer: nil)
        voidFold.void = true
        env.facts.setFold(voidFold)
        await env.runner.handleDrained()
        await env.runner.waitUntilSettled()

        let promotedActions = env.facts.actions(for: "k1")
        #expect(promotedActions.count == 1)
        let promotedAction = try #require(promotedActions.first)
        #expect(promotedAction.unread == false)
        #expect(promotedAction.sentState == .ignored)
        #expect(env.facts.localState(for: "k1").stopLc == nil)
        #expect(env.facts.localState(for: "k1").stopMark == false)

        // Subcase A2: a held countdown with a live card whose read before `.drain` reveals it is
        // unanswerable (cancelled). Can't ends the live card first, then `.drain` settles it
        // `.ignored` and clears `stopLc`/`stopMark` (`Reducer.swift:1525-1533`).
        let envHeld = Self.makeEnv()
        await envHeld.runner.runPassAndWait()
        #expect(envHeld.activityKit.liveSnapshot().count == 1)
        let heldFacts = envHeld.facts
        heldFacts.setBeforeTapCatchUpHook { _ in
            heldFacts.mutate { s in s.foldsByKey["k1"]?.state = .cancelled }
        }
        envHeld.clearRulesHit()

        await envHeld.runner.handleCant(key: "k1")
        await envHeld.runner.waitUntilSettled()

        #expect(envHeld.activityKit.liveSnapshot().isEmpty)
        #expect(envHeld.rulesHit.contains(CountdownEffectsRule.cantEndsCardsFirst))
        let heldActions = envHeld.facts.actions(for: "k1")
        #expect(heldActions.count == 1)
        let heldAction = try #require(heldActions.first)
        #expect(heldAction.value == .out)
        #expect(heldAction.unread == false)
        #expect(heldAction.sentState == .ignored)
        #expect(envHeld.facts.localState(for: "k1").stopLc == nil)
        #expect(envHeld.facts.localState(for: "k1").stopMark == false)

        // Subcase B: a late Can't (during the post-zero settle window, still answerable) ends the
        // live card first, drains `.ignored`, and keeps `stopLc`/`stopMark` (model §13.7).
        let envLate = Self.makeEnv()
        await envLate.runner.runPassAndWait()
        #expect(envLate.activityKit.liveSnapshot().count == 1)
        envLate.clock.advanceServer(byMs: 605_000)
        envLate.clearRulesHit()

        await envLate.runner.handleCant(key: "k1")
        await envLate.runner.waitUntilSettled()

        #expect(envLate.activityKit.liveSnapshot().isEmpty)
        #expect(envLate.notifications.pendingSnapshot().isEmpty)
        #expect(envLate.rulesHit.contains(CountdownEffectsRule.cantEndsCardsFirst))
        let lateActions = envLate.facts.actions(for: "k1")
        #expect(lateActions.count == 1)
        let lateAction = try #require(lateActions.first)
        #expect(lateAction.value == .out)
        #expect(lateAction.sentState == .ignored)
        #expect(envLate.facts.localState(for: "k1").stopLc == lateAction.lc)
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
        func phoneContext(_ snap: CountdownFactsSnapshot, _ env: FakeCountdownEnvironment) -> CountdownPhoneContext {
            CountdownPhoneContext(
                signedInAccountTag: snap.signedInAccountTag,
                signOutOpenForAccountTag: snap.signOutOpenForAccountTag,
                serverNowMs: env.clock.sampledServerNowMs(),
                wallNowMs: env.clock.wallNowMs(),
                bootSession: env.clock.bootSession,
                isForeground: snap.isForeground,
                unlocked: true,
                notifAuth: true,
                laAuth: true,
                showPreviewsAlways: true,
                startRefused: false,
                readLc: snap.readLc,
                fullReadLc: snap.fullReadLc,
                nextLc: snap.nextLc,
                openConversationID: snap.openConversationID,
                sessionEpoch: snap.sessionEpoch
            )
        }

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

        // Newer Can't arrives while earlier In's drain is stalled in the serial pass loop:
        // Can't immediately sets the durable stop, ends cards/reminders, and appends `.out` at a
        // higher `lc` so selection is `.out` right away; after the stall releases, the journal
        // drains strictly in `lc` order (`[.going, .out]`) and Can't wins with stopMark kept.
        let cantDone1 = try await awaitBounded("stalled-In subcase 1 handleCant") {
            await env.runner.handleCant(key: "k1")
        }
        guard cantDone1 != nil else { return }
        let midSnap1 = await env.facts.snapshot()
        let midFold1 = midSnap1.foldsByKey["k1"]
        let midCtx1 = phoneContext(midSnap1, env)
        let midSelection1 = midFold1.flatMap { CountdownEffects.resolvedSelectionAnswer($0, midCtx1) }
        #expect(midSelection1 == .out)
        #expect(env.facts.localState(for: "k1").stopMark == true)
        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.notifications.pendingSnapshot().isEmpty)

        // Release earlier In: journal drains lc=1 (`.going`) then lc=2 (`.out`); stop stays set.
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
        let idle1 = try await awaitBounded("stalled-In subcase 1 runner settled") {
            await env.runner.waitUntilSettled()
        }
        guard idle1 != nil else { return }

        let finalAnswers1 = env.facts.recordedAnswers.map { $0.answer }
        let finalSnap1 = env.facts.currentSnapshot()
        let finalFold1 = finalSnap1.foldsByKey["k1"]
        let finalCtx1 = phoneContext(finalSnap1, env)
        let finalEffective1 = finalFold1.flatMap { CountdownEffects.resolvedEffectiveAnswer($0) }
        let finalSelection1 = finalFold1.flatMap { CountdownEffects.resolvedSelectionAnswer($0, finalCtx1) }
        #expect(finalAnswers1 == [.going, .out])
        #expect(finalEffective1 == .out)
        #expect(finalSelection1 == .out)
        #expect(env.facts.localState(for: "k1").stopMark == true)
        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.recordStore.record(for: "k1") == nil)

        // Subcase 2: earlier In drains `.going` at lc=1 and stalls in `afterAnswerHook`; newer
        // Can't appends `.out` at lc=2 and sets `stopMark`; when the stall releases, lc=2 drains
        // and final effective/selection answer is `.out` with `stopMark == true`.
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
        #expect(env2.facts.localState(for: "k1").stopMark == true)

        // Release earlier In: Can't at lc=2 drains next -> answers `[.going, .out]` and stop stays set.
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
        let idle2 = try await awaitBounded("stalled-In subcase 2 runner settled") {
            await env2.runner.waitUntilSettled()
        }
        guard idle2 != nil else { return }

        let finalAnswers2 = env2.facts.recordedAnswers.map { $0.answer }
        let finalSnap2 = env2.facts.currentSnapshot()
        let finalFold2 = finalSnap2.foldsByKey["k1"]
        let finalCtx2 = phoneContext(finalSnap2, env2)
        let finalEffective2 = finalFold2.flatMap { CountdownEffects.resolvedEffectiveAnswer($0) }
        let finalSelection2 = finalFold2.flatMap { CountdownEffects.resolvedSelectionAnswer($0, finalCtx2) }
        #expect(finalAnswers2 == [.going, .out])
        #expect(finalEffective2 == .out)
        #expect(finalSelection2 == .out)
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
        await env.runner.waitUntilSettled()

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
        await env.runner.setBeforeCantJournalAppendHook { key, _ in
            guard key == "k1" else { return }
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
        await env.runner.setBeforeCantJournalAppendHook(nil)

        // Both Can't (currently processing) and In remain in `waitingTaps` until Can't finishes!
        let countWhileProcessing = await env.runner.waitingTapCount(for: "k1")
        #expect(countWhileProcessing == 2)

        releaseDrain.yield()
        releaseDrain.finish()
        await env.runner.waitUntilSettled()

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
        await env.runner.waitUntilSettled()

        #expect(env.facts.localState(for: "k1").stopMark == true)
        #expect(env.facts.localState(for: "k1").rem == .none)
        let cantActions = env.facts.actions(for: "k1")
        #expect(cantActions.count == 1)
        #expect(cantActions.last?.value == .out)
        #expect(cantActions.last?.fromRow == false)
        #expect(cantActions.last?.sentState == .queued)

        // Later In lifts the stop and arms the reminder cleanly because it was never consumed.
        await env.runner.handleAnswer(.going, for: "k1", fromRow: false)
        await env.runner.waitUntilSettled()

        #expect(env.facts.localState(for: "k1").stopMark == false)
        #expect(env.facts.localState(for: "k1").rem == .armed)
        #expect(env.notifications.pendingSnapshot().count == 1)

        // Rejected tap on the incoming message row removes that row by its real identifier
        // without marking `rowAnsweredNothing` (the action's `fromRow` is false).
        env.facts.setAnswerHandler { _, _, _, _ in .ignoredLate }
        await env.runner.handleAnswer(.going, for: "k1", fromRow: false, notificationID: "incoming-msg-2")
        await env.runner.waitUntilSettled()

        #expect(env.notifications.removedDeliveredIdentifiers.contains("incoming-msg-2"))
        #expect(env.facts.localState(for: "k1").rowAnsweredNothing == false)
        let finalActions = env.facts.actions(for: "k1")
        #expect(finalActions.last?.fromRow == false)
        #expect(finalActions.last?.sentState == .ignored)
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
        let kitRef = env.activityKit
        do {
            try await eventually("higher w=105 update triggers redraw") {
                !kitRef.updateCalls.isEmpty
            }
        } catch {
            await env.runner.stop()
            throw error
        }
        await env.runner.waitUntilIdle()
        // Negative-check pause: allow any echoed .contentUpdated on the observation stream to settle so we prove it is ignored.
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
        let endFor110 = fold.endServerMs + 600_000
        kitRef.setBeforeUpdateHook {
            guard advanceGate.claim() else { return }
            kitRef.deliverChannelContent(
                key: "k1",
                content: CountdownCardContent(endServerMs: endFor110, zero: false, stamp: 110),
                staleWallMs: endFor110
            )
        }
        defer { kitRef.setBeforeUpdateHook(nil) }
        await env.runner.handleDrained(keys: ["k1"])
        await env.runner.waitUntilIdle()
        do {
            try await eventually("mid-update read-back advance retries redraw") {
                kitRef.updateCalls.count >= 2
            }
        } catch {
            await env.runner.stop()
            throw error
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
        await env.runner.waitUntilSettled()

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
        await envHide.runner.waitUntilSettled()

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
        await env.runner.waitUntilSettled()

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
        let idle1 = try await awaitBounded("B1 subcase 1 runner settled") {
            await env1.runner.waitUntilSettled()
        }
        guard idle1 != nil else { return }

        #expect(env1.facts.recordedAnswers.isEmpty)
        let answerAfterSub1 = env1.facts.currentSnapshot().foldsByKey["k1"].flatMap { CountdownEffects.resolvedEffectiveAnswer($0) }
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
            let idle2 = try await awaitBounded("B1 subcase 2 runner settled") {
                await env2.runner.waitUntilSettled()
            }
            guard idle2 != nil else { return }

            #expect(env2.facts.recordedAnswers.isEmpty)
            let answerAfterSub2 = env2.facts.currentSnapshot().foldsByKey["k1"].flatMap { CountdownEffects.resolvedEffectiveAnswer($0) }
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
        let activityKit = env.activityKit
        defer { activityKit.setBeforeEndHook(nil) }
        do {
            try await eventually("card-2 finishes ending while card-1 is stalled") {
                !activityKit.liveSnapshot().contains(where: { $0.id == "card-2" })
            }
        } catch {
            cantTask.cancel()
            throw error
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
        await env.runner.waitUntilSettled()

        #expect(env.activityKit.liveSnapshot().isEmpty)
        let effectiveAfterCant = env.facts.currentSnapshot().foldsByKey["k1"].flatMap { CountdownEffects.resolvedEffectiveAnswer($0) }
        #expect(effectiveAfterCant == .out)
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
        let idle1Done = try await awaitBounded("env runner settled after cant2") {
            await env.runner.waitUntilSettled()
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
        let idle2Done = try await awaitBounded("env2 runner settled after cant2B") {
            await env2.runner.waitUntilSettled()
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
        let idleDone = try await awaitBounded("runner settled after stall release") {
            await env.runner.waitUntilSettled()
        }
        guard idleDone != nil else { return }

        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.facts.localState(for: "k1").stopMark == true)
        let effectiveAfterStall = env.facts.currentSnapshot().foldsByKey["k1"].flatMap { CountdownEffects.resolvedEffectiveAnswer($0) }
        #expect(effectiveAfterStall == .out)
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
                let lock = env.lock
                do {
                    try await eventually("reconcileFirst: pass completes reconcileAll and waits on kA lock") {
                        lock.waiterCount(key: lockKey) > 0
                    }
                } catch {
                    passTask.cancel()
                    throw error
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
            await runner.waitUntilSettled()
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
            await runner.waitUntilSettled()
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
            private var released = false
            private var entered = false
            /// Holds `cont` until cleanup; one stored after cleanup goes at once.
            func store(_ cont: CheckedContinuation<Void, Never>) {
                let late: Bool = {
                    lock.lock(); defer { lock.unlock() }
                    if released { return true }
                    continuation = cont
                    return false
                }()
                if late { cont.resume() }
            }
            func markEntered() {
                lock.lock(); defer { lock.unlock() }
                entered = true
            }
            var operationEntered: Bool {
                lock.lock(); defer { lock.unlock() }
                return entered
            }
            private var finished = false
            func markFinished() {
                lock.lock(); defer { lock.unlock() }
                finished = true
            }
            var operationFinished: Bool {
                lock.lock(); defer { lock.unlock() }
                return finished
            }
            var isHolding: Bool {
                lock.lock(); defer { lock.unlock() }
                return continuation != nil
            }
            func releaseForCleanup() {
                let cont: CheckedContinuation<Void, Never>? = {
                    lock.lock(); defer { lock.unlock() }
                    released = true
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

        // 1. Uncancellable continuation nobody resumes: `awaitBounded` fires at its bound and
        //    returns without waiting for the stuck operation, reporting the timeout. The proof is
        //    the operation still stuck when it returns, never a wall-clock measure: a loaded Mac
        //    took 2.08 s to run a 0.2 s bound's timer (FLAKY in the merge gate of 2026-12-15).
        let holdBox = ContinuationHoldBox()
        let timeoutBox = TimeoutMessageBox()
        // The stuck wait is in place before the bound starts: a task suspended on a continuation
        // nobody resumes, which the operation awaits (a task's value ignores cancellation).
        let stuck = Task {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                holdBox.store(cont)
            }
        }
        defer { holdBox.releaseForCleanup() }
        try await eventually("the stuck wait is in place") { holdBox.isHolding }

        let result: Int? = try await awaitBounded(
            "uncancellable-wait",
            seconds: 0.2,
            onTimeout: { message in timeoutBox.record(message) }
        ) {
            holdBox.markEntered()
            await stuck.value
            holdBox.markFinished()
            return 42
        }

        #expect(result == nil)
        // The operation ran into the stuck wait, and only the cleanup below lets it end: the
        // bound returned without waiting for it.
        try await eventually("the bounded operation started") { holdBox.operationEntered }
        #expect(!holdBox.operationFinished, "returned before the stuck operation ended")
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
        defer { waitTask.cancel() }
        try await eventually("waitTask suspends inside waitForCalls") {
            queue.waiterCount == 1
        }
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

    // MARK: L3b Step 4 — Journal, Read Gate, Fall-Through, Stops, Sign-Out & R1b Pins

    /// L3b Step 4 pin 3 (`Reducer.swift:159-165`, §2.4): a journal tap at `lc` is NEVER validated
    /// until `read_lc > tap.lc` (strict `>` — even `read_lc == tap.lc` blocks), and a timed-out
    /// post-tap read raises `read_lc` ONLY (letting the tap validate and drain) without raising
    /// `full_read_lc` (so an unmatched pushed card waiting on Row 8 stays live until a full read
    /// actually reaches head).
    @Test func tapValidatedStrictlyAfterPostTapReadAndTimeoutDoesNotAdvanceFullReadLc() async throws {
        let env = Self.makeEnv(fold: Self.sampleFold(key: "k1", answer: nil))
        env.facts.setCatchUpHandler { _ in false }
        env.facts.tapCatchUpMode = .noOp

        // Seed an unmatched pushed card on "k-stray" so Row 8 records `seenLc == 1` (initial nextLc).
        let stray = env.activityKit.deliverPushToStart(
            accountTag: Self.account, key: "k-stray",
            content: CountdownCardContent(endServerMs: Self.nowMs + 600_000, zero: false, stamp: 10),
            staleWallMs: Self.nowMs + 600_000
        )
        await env.runner.handleActivityEvent(.started(stray))
        await env.runner.waitUntilIdle()
        #expect(env.facts.localState(for: "k-stray").seenLcByCardID[stray.id] == 1)

        // Tap In on "k1": appends tap at lc = 1, triggers catch-up (no-op here) -> read_lc = 0 <= 1.
        await env.runner.handleAnswer(.going, for: "k1")
        await env.runner.waitUntilSettled()
        let pendingAfterNoOp = try await env.facts.journal.entries(for: Self.account)
        #expect(pendingAfterNoOp.count == 1)
        let tapLc = try #require(pendingAfterNoOp.first?.lc)
        #expect(env.facts.recordedAnswers.isEmpty)
        #expect(env.facts.actions(for: "k1").isEmpty)
        #expect(env.facts.tapCatchUpRequests >= 1)

        // Advancing `read_lc` to EQUAL `tap.lc` still blocks strictly (`read_lc <= tap.lc`).
        env.facts.mutate { s in s.readLc = tapLc }
        await env.runner.runPassAndWait()
        await env.runner.waitUntilSettled()
        let stillBlocked = try await env.facts.journal.entries(for: Self.account)
        #expect(stillBlocked.count == 1)
        #expect(env.facts.recordedAnswers.isEmpty)

        // Switch tap catch-up to `.timeout`: allocates `readLc > tap.lc`, raises `read_lc` ONLY,
        // does NOT raise `full_read_lc`. Tap validates & drains; stray pushed card stays LIVE!
        env.facts.tapCatchUpMode = .timeout
        await env.runner.handleDrained()
        await env.runner.waitUntilSettled()

        let entriesAfterTimeout = try await env.facts.journal.entries(for: Self.account)
        let snapAfterTimeout = env.facts.currentSnapshot()
        let liveAfterTimeout = env.activityKit.liveSnapshot().map { $0.id }
        #expect(entriesAfterTimeout.isEmpty)
        #expect(snapAfterTimeout.readLc > tapLc)
        #expect(snapAfterTimeout.fullReadLc == 0)
        #expect(env.facts.recordedAnswers.count == 1)
        #expect(env.facts.actions(for: "k1").first?.value == .going)
        #expect(liveAfterTimeout.contains(stray.id))

        // Only once a full read reaches head (`fullReadLc >= seenLc`) does Row 8 end the stray card.
        env.facts.mutate { s in s.fullReadLc = snapAfterTimeout.readLc }
        await env.runner.handleDrained()
        await env.runner.waitUntilIdle()
        let liveAfterFullRead = env.activityKit.liveSnapshot().map { $0.id }
        #expect(!liveAfterFullRead.contains(stray.id))
        #expect(env.rulesHit.contains(CountdownEffectsRule.cardUnmatchedEnded))
    }

    /// L3b Step 4 pin 4 (`Reducer.swift:159-168`): while the head journal tap is blocked waiting
    /// for `read_lc > head.lc` (bounded post-tap read in flight), the serial pass does NOT stall:
    /// it falls through to `.promote` (promoting an unread tap whose countdown just landed) and
    /// `.pass` (arming reminders and starting cards for other keys).
    @Test func blockedJournalDrainFallsThroughToPromoteAndEffects() async throws {
        let env = FakeCountdownEnvironment(accountTag: Self.account, serverNowMs: Self.nowMs)
        env.facts.setFold(Self.sampleFold(key: "k-blocked", conversationID: "c-blocked", answer: nil))
        env.facts.setFold(Self.sampleFold(key: "k-unread", conversationID: "c-unread", answer: nil))
        env.facts.setFold(Self.sampleFold(key: "k-other", conversationID: "c-other", answer: .going))

        // Seed an unread action on "k-unread" whose countdown is now held, awaiting `.promote`.
        let unreadAction = CountdownActionRecord(
            lc: 1, key: "k-unread", clientID: "cid-unread-1", value: .late,
            momentServerMs: nil, sentState: .queued, postEnd: false, unread: true, fromRow: true
        )
        env.facts.mutate { s in
            s.readLc = 1
            s.fullReadLc = 1
        }
        // Advance journal nextLc past lc=1 so the upcoming blocked tap gets lc=2 (> readLc=1).
        _ = try await env.facts.journal.allocateReadLc(accountTag: Self.account)
        env.facts.seedAction(unreadAction)

        // Hold `catchUpForTap` open so "k-blocked"'s tap at lc=2 stays blocked in `.drain`.
        let catchUpGate = OneShotGate()
        let (catchUpEntered, catchUpEnteredCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        env.facts.setBeforeTapCatchUpHook { _ in
            guard catchUpGate.claim() else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            catchUpEnteredCont.yield(releaseCont)
            catchUpEnteredCont.finish()
            for await _ in releaseStream { break }
        }
        defer { env.facts.setBeforeTapCatchUpHook(nil) }

        await env.runner.handleAnswer(.going, for: "k-blocked")
        let releaseContOpt = try await awaitBounded("blockedJournalDrain: catchUpForTap starts") {
            var iter = catchUpEntered.makeAsyncIterator()
            return await iter.next()
        }
        guard let releaseCont = releaseContOpt else { return }
        let releaseCatchUp = try #require(releaseCont)
        var released = false
        defer {
            if !released {
                releaseCatchUp.yield()
                releaseCatchUp.finish()
            }
        }

        // Wait for the pass loop (`waitUntilIdle`, NOT `waitUntilSettled`) while catch-up is still held.
        let passDone = try await awaitBounded("blockedJournalDrain: serial pass finishes while catchUp held") {
            await env.runner.waitUntilIdle()
        }
        guard passDone != nil else { return }

        // 1. "k-blocked" is STILL waiting in the journal (not drained yet).
        let journalWhileBlocked = try await env.facts.journal.entries(for: Self.account)
        #expect(journalWhileBlocked.count == 1)
        #expect(env.facts.actions(for: "k-blocked").isEmpty)

        // 2. `.promote` ALREADY ran for "k-unread"!
        let unreadActionsAfterFallThrough = env.facts.actions(for: "k-unread")
        #expect(unreadActionsAfterFallThrough.count == 1)
        #expect(unreadActionsAfterFallThrough.first?.unread == false)
        #expect(unreadActionsAfterFallThrough.first?.sentState == .queued)
        #expect(env.facts.promotedKeys == [[1]])

        // 3. `.pass` ALREADY armed the reminder and started the local card for "k-other"!
        let pendingKeysWhileBlocked = env.notifications.pendingSnapshot().map { $0.key }
        let liveCardKeysWhileBlocked = env.activityKit.liveSnapshot().map { $0.key }
        #expect(pendingKeysWhileBlocked.contains("k-other"))
        #expect(liveCardKeysWhileBlocked.contains("k-other"))

        // Release catch-up: "k-blocked" now completes its read and drains cleanly.
        released = true
        releaseCatchUp.yield()
        releaseCatchUp.finish()
        let settled = try await awaitBounded("blockedJournalDrain: settles after catchUp release") {
            await env.runner.waitUntilSettled()
        }
        guard settled != nil else { return }

        let journalAfter = try await env.facts.journal.entries(for: Self.account)
        #expect(journalAfter.isEmpty)
        #expect(env.facts.actions(for: "k-blocked").first?.value == .going)
    }

    /// L3b Step 4 pin 5 (`Reducer.swift:1525-1533`): a late Can't (held, running, answerable, but
    /// `moment >= end`) settles `.ignored` and KEEPS its stop (`stop_lc` and `stop_mark`); an
    /// unanswerable Can't (e.g. cancelled/void where `answerable == false`) settles `.ignored` and
    /// CLEARS its own stop (`stop_lc = nil, stop_mark = false`) — and never clears a newer stop.
    @Test func lateCantKeepsStopWhileUnanswerableCantClearsStop() async throws {
        // Subcase A: late Can't (`momentServerMs >= endServerMs`, still `answerable == true`).
        let foldLate = Self.sampleFold(key: "k-late", endServerMs: Self.nowMs + 60_000, answer: .going)
        let envLate = Self.makeEnv(fold: foldLate)
        await envLate.runner.runPassAndWait()
        #expect(envLate.activityKit.liveSnapshot().count == 1)

        // Advance server clock past end (into settle window): still running & answerable, tap is late.
        envLate.clock.advanceServer(byMs: 65_000)
        await envLate.runner.handleCant(key: "k-late")
        await envLate.runner.waitUntilSettled()

        let lateAction = try #require(envLate.facts.actions(for: "k-late").first)
        let lateLocal = envLate.facts.localState(for: "k-late")
        #expect(lateAction.value == .out)
        #expect(lateAction.sentState == .ignored)
        #expect(lateLocal.stopMark == true)
        #expect(lateLocal.stopLc == lateAction.lc)
        #expect(envLate.activityKit.liveSnapshot().isEmpty)

        // Subcase B: unanswerable Can't (`state == .cancelled` -> `answerable == false`) clears stop.
        var cancelledFold = Self.sampleFold(key: "k-unans", endServerMs: Self.nowMs + 600_000, answer: .going)
        cancelledFold.state = .cancelled
        cancelledFold.orderState = .synthetic(held: true, state: .cancelled, endServerMs: cancelledFold.endServerMs, answer: .going)
        let envUnans = Self.makeEnv(fold: cancelledFold)
        await envUnans.runner.handleCant(key: "k-unans")
        await envUnans.runner.waitUntilSettled()

        let unansAction = try #require(envUnans.facts.actions(for: "k-unans").first)
        let unansLocal = envUnans.facts.localState(for: "k-unans")
        #expect(unansAction.value == .out)
        #expect(unansAction.sentState == .ignored)
        #expect(unansLocal.stopMark == false)
        #expect(unansLocal.stopLc == nil)
        #expect(unansLocal.stopRemoveOpen == false)
        #expect(unansLocal.stopEndOpen.isEmpty)
    }

    /// L3b Step 4 pin 8 (Q1 / Ruling A): pending journal taps for an account signing out are marked
    /// `lost = true` before erasure, never send even if drained, and the bucket is dropped once
    /// sign-out completes (leaving no surviving bucket for the signed-out account).
    @Test func signOutMarksPendingJournalTapsLost() async throws {
        let env = Self.makeEnv(fold: Self.sampleFold(key: "k1", answer: nil))
        // Hold passes so the pending tap stays undrained in the journal when sign-out hits.
        await env.runner.setPassesHeld(true)
        await env.runner.handleAnswer(.going, for: "k1")

        let beforeSignOut = try await env.facts.journal.entries(for: Self.account)
        #expect(beforeSignOut.count == 1)
        #expect(beforeSignOut.first?.lost == false)

        // Step 1 of Ruling A: mark all taps lost before erasure.
        try env.facts.journal.markAllTapsLostSync(for: Self.account)
        let afterMarkLost = try await env.facts.journal.entries(for: Self.account)
        #expect(afterMarkLost.count == 1)
        #expect(afterMarkLost.first?.lost == true)

        // Even if a drain inspects that lost tap while signed in, `CountdownOrder.drainDecision`
        // settles it `.ignored` and never enqueues an outbox send (`recordedAnswers` stays empty).
        let lostEntry = try #require(afterMarkLost.first)
        let fakeRead = try await env.facts.journal.allocateReadLc(accountTag: Self.account)
        env.facts.mutate { s in s.readLc = max(s.readLc, fakeRead) }
        let snap = env.facts.currentSnapshot()
        let drainOutcome = await env.facts.drainJournalEntry(
            lostEntry,
            accountTag: Self.account,
            expectedOwnership: CountdownOpOwnership(snap),
            hasOwnDeliveredRow: false
        )
        if case .drained(_, let accepted, _, let enqueuedOutbox) = drainOutcome {
            #expect(accepted == false)
            #expect(enqueuedOutbox == false)
        } else {
            Issue.record("expected lost tap to drain as ignored without enqueuing")
        }
        #expect(env.facts.recordedAnswers.isEmpty)
        #expect(env.facts.actions(for: "k1").first?.sentState == .ignored)

        // Step 2 of Ruling A: sign-out drops the bucket after erasure.
        await env.runner.setPassesHeld(false)
        await env.runner.handleSignOut(accountTag: Self.account)
        await env.runner.waitUntilIdle()
        try await env.facts.journal.dropAccountBucket(for: Self.account)

        let tagsAfterDrop = try await env.facts.journal.accountTags()
        #expect(!tagsAfterDrop.contains(Self.account))
        #expect(env.facts.recordedAnswers.isEmpty)
    }

    /// L3b Step 4 pin 9 (R1b / `Reducer.swift:1196-1200`): Can't removes the pending reminder
    /// lock-free and persists `stop_lc` + `stop_mark` BEFORE appending `.tap(.out)` to the journal,
    /// leaving `local.rem == .armed` until AFTER the append succeeds. A process crash right before
    /// the journal append therefore causes relaunch reconciliation to see `rem == .armed` with no
    /// pending request and mark `local.rem == .consumed` (R1b, `13.3#5`) while keeping `stopMark`.
    @Test func cantCrashBeforeJournalAppendConsumesArmedReminderR1b() async throws {
        let env = Self.makeEnv()
        await env.runner.runPassAndWait()
        #expect(env.notifications.pendingSnapshot().count == 1)
        #expect(env.facts.localState(for: "k1").rem == .armed)

        final class SnapshotAtCrashBox: @unchecked Sendable {
            private let lock = NSLock()
            private var pendingCountValue: Int?
            private var localStateValue: CountdownLocalState?
            private var journalCountValue: Int?

            func store(pendingCount: Int, localState: CountdownLocalState, journalCount: Int) {
                lock.lock()
                defer { lock.unlock() }
                pendingCountValue = pendingCount
                localStateValue = localState
                journalCountValue = journalCount
            }

            func read() -> (pendingCount: Int?, localState: CountdownLocalState?, journalCount: Int?) {
                lock.lock()
                defer { lock.unlock() }
                return (pendingCountValue, localStateValue, journalCountValue)
            }
        }
        let captured = SnapshotAtCrashBox()
        let envRef = env

        // Pause Can't right before journal append and simulate an immediate process crash there.
        await env.runner.setBeforeCantJournalAppendHook { key, _ in
            guard key == "k1" else { return }
            let entries = (try? await envRef.facts.journal.entries(for: Self.account)) ?? []
            let local = envRef.facts.localState(for: "k1")
            let pendingCount = envRef.notifications.pendingSnapshot().count
            captured.store(pendingCount: pendingCount, localState: local, journalCount: entries.count)
            await envRef.simulateProcessCrash()
        }

        await env.runner.handleCant(key: "k1")

        // At the crash point: pending reminder was ALREADY removed, stop_lc/stop_mark ALREADY
        // durable, journal STILL empty, and `local.rem` STILL `.armed` (not reset to `.none`!).
        let crashSnap = captured.read()
        #expect(crashSnap.pendingCount == 0)
        #expect(crashSnap.journalCount == 0)
        #expect(crashSnap.localState?.stopMark == true)
        #expect(crashSnap.localState?.stopLc != nil)
        #expect(crashSnap.localState?.rem == .armed)

        // Relaunch on the fresh runner created by `simulateProcessCrash()`: reconcile observes
        // `local.rem == .armed` with pending request absent -> marks `.consumed` (`13.3#5`, R1b)!
        let entriesAfterCrash = try await env.facts.journal.entries(for: Self.account)
        #expect(entriesAfterCrash.isEmpty)
        await env.runner.handleLaunch()
        await env.runner.waitUntilIdle()

        let localAfterRelaunch = env.facts.localState(for: "k1")
        #expect(localAfterRelaunch.rem == .consumed)
        #expect(localAfterRelaunch.stopMark == true)
        #expect(localAfterRelaunch.stopLc != nil)
        #expect(env.rulesHit.contains(CountdownEffectsRule.consumedReadback))
        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.activityKit.liveSnapshot().isEmpty)
    }

    /// P2 (product hang — `tapCatchUpExhaustedLc` stop rule in `startTapCatchUpIfNeeded` and
    /// `headStillBlocked` return in `finishTapCatchUp`): when a head journal tap's catch-up read
    /// never starts (`.noOp`, leaving `read_lc <= tap.lc`), the runner must settle promptly without
    /// spinning or re-requesting catch-up across subsequent passes and clock advances, leaving the
    /// tap pending; a later external trigger with a read that ends (`.timeout`) must then clear the
    /// stop guard, raise `read_lc > tap.lc`, and drain the tap.
    @Test func headTapNoOpCatchUpDoesNotSpinAndDrainsOnLaterTimeoutTrigger() async throws {
        let env = Self.makeEnv(fold: Self.sampleFold(key: "k1", answer: nil))
        env.facts.tapCatchUpMode = .noOp

        await env.runner.handleAnswer(.going, for: "k1")
        let initialSettled = try await awaitBounded("P2 noOp head tap settles without spinning", seconds: 3) {
            await env.runner.waitUntilSettled()
        }
        if initialSettled == nil {
            await env.runner.stop()
            try #require(initialSettled != nil)
        }

        let requestsAfterInitial = env.facts.tapCatchUpRequests
        #expect(requestsAfterInitial >= 1)
        #expect(requestsAfterInitial <= 2)
        let pendingAfterInitial = try await env.facts.journal.entries(for: Self.account)
        #expect(pendingAfterInitial.count == 1)
        #expect(env.facts.recordedAnswers.isEmpty)

        // Advance the fake clock and run several follow-up passes: catch-up must NOT spin or keep
        // re-launching while no external trigger has arrived.
        for _ in 0..<5 {
            env.clock.advanceServer(byMs: 1_000)
            let passSettled = try await awaitBounded("P2 follow-up pass settles without spinning", seconds: 3) {
                await env.runner.runPassAndWait()
                await env.runner.waitUntilSettled()
            }
            if passSettled == nil {
                await env.runner.stop()
                try #require(passSettled != nil)
            }
        }

        let requestsAfterPasses = env.facts.tapCatchUpRequests
        #expect(requestsAfterPasses <= 2)
        let pendingStillBlocked = try await env.facts.journal.entries(for: Self.account)
        #expect(pendingStillBlocked.count == 1)
        #expect(env.facts.recordedAnswers.isEmpty)

        // An external trigger with a read that ends (`.timeout`) clears the stop guard, advances
        // `read_lc > tap.lc`, and drains the pending tap.
        env.facts.tapCatchUpMode = .timeout
        await env.runner.handleDrained()
        let drainSettled = try await awaitBounded("P2 timeout trigger drains pending tap", seconds: 3) {
            await env.runner.waitUntilSettled()
        }
        if drainSettled == nil {
            await env.runner.stop()
            try #require(drainSettled != nil)
        }

        let entriesAfterDrain = try await env.facts.journal.entries(for: Self.account)
        #expect(entriesAfterDrain.isEmpty)
        #expect(env.facts.recordedAnswers.count == 1)
        let drainedAction = try #require(env.facts.actions(for: "k1").first)
        #expect(drainedAction.value == .going)
        #expect(drainedAction.sentState == .queued)

        await env.runner.stop()
    }

    /// Product Row 8 stop-rule pin (`CountdownEffectsRunner.runOnePass` post-catch-up check):
    /// bug — gating `shouldContinue = true` on `succeeded && postSnap.ctx.fullReadLc >= item.seenLc`
    /// stranded an unmatched pushed card whenever `requestCatchUp()` returned `false` (e.g.
    /// `MessagesEngine.runCountdownCatchUp()` saw `queueDrains > 0`) while an overlapping full drain
    /// had already raised `fullReadLc >= seenLc` before `captureSnapshot()` ran.
    @Test func unmatchedPushedCardEndsWhenConcurrentDrainAdvancesFullReadLcDuringCatchUp() async throws {
        let env = FakeCountdownEnvironment(accountTag: Self.account, serverNowMs: Self.nowMs)
        env.facts.setCatchUpHandler { snap in
            // Simulate an overlapping `drainQueue()` reaching head (`fullReadLc >= seenLc`) while
            // `runCountdownCatchUp()` itself returns `false` because `queueDrains > 0`.
            let seenLc = snap.localByKey["stray-row8"]?.seenLcByCardID.values.max() ?? CountdownChoices.initialLc
            let allocated = max(snap.nextLc, seenLc, CountdownChoices.initialLc)
            snap.nextLc = allocated + 1
            snap.readLc = max(snap.readLc, allocated)
            snap.fullReadLc = max(snap.fullReadLc, allocated)
            return false
        }

        let endMs = Self.nowMs + 600_000
        let pushed = env.activityKit.deliverPushToStart(
            accountTag: Self.account, key: "stray-row8",
            content: CountdownCardContent(endServerMs: endMs, zero: false, stamp: 10),
            staleWallMs: endMs
        )
        await env.runner.handleActivityEvent(.started(pushed))
        let settled = try await awaitBounded("row 8 catch-up ends unmatched pushed card") {
            await env.runner.waitUntilSettled()
        }
        if settled == nil {
            await env.runner.stop()
            try #require(settled != nil)
        }

        let remainingLive = env.activityKit.liveSnapshot()
        #expect(remainingLive.isEmpty)
        let hitUnmatchedEnd = env.rulesHit.contains(CountdownEffectsRule.cardUnmatchedEnded)
        #expect(hitUnmatchedEnd)
        let catchUps = env.facts.catchUpRequests
        #expect(catchUps == 1)

        await env.runner.stop()
    }

    /// M7 pin (`CountdownEffectsRunner.handleAnswer` / `handleCant` / `takeAnswer` / `takeCant`
    /// `matchesAccountTag` guards): runs cross-platform (macOS + iOS, not gated behind `#if os(iOS)`).
    /// A notification or card tap tagged with foreign account B while account A is signed in must
    /// be rejected at entry — without scheduling a pass (`passesRunCount` unchanged), without
    /// touching A's journal or creating any bucket, without removing A's live effects, and without
    /// recording or sending any answer.
    @Test func foreignAccountTagTapIsIgnoredBeforeTouchingJournalOrSchedulingPass() async throws {
        let env = Self.makeEnv(fold: Self.sampleFold(key: "k1", answer: nil))
        let foreignTag = "acctB"

        // 1. Foreign In/Late notification and card taps while A is signed in (0 passes run so far).
        await env.runner.handleAnswer(
            .going, for: "k1", fromRow: false, notificationID: "push-foreign-in",
            expectedAccountTag: foreignTag
        )
        await env.runner.handleAnswer(
            .late, for: "k1", fromRow: true, notificationID: "push-foreign-late",
            expectedAccountTag: foreignTag
        )
        await env.runner.handleCardAnswer(.going, for: "k1", cardAccountTag: foreignTag)
        let settledAfterAnswer = try await awaitBounded("M7 foreign answer settles") {
            await env.runner.waitUntilSettled()
        }
        if settledAfterAnswer == nil {
            await env.runner.stop()
            try #require(settledAfterAnswer != nil)
        }

        let passesAfterForeignAnswer = await env.runner.passesRunCount
        let ownEntriesAfterAnswer = try await env.facts.journal.entries(for: Self.account)
        let foreignEntriesAfterAnswer = try await env.facts.journal.entries(for: foreignTag)
        let hasOwnBucketAfterAnswer = try await env.facts.journal.hasAccountBucket(for: Self.account)
        let hasForeignBucketAfterAnswer = try await env.facts.journal.hasAccountBucket(for: foreignTag)
        let nextLcAfterAnswer = try await env.facts.journal.peekNextLc(for: Self.account)
        let actionsAfterAnswer = env.facts.actions(for: "k1")
        let recordedAfterAnswer = env.facts.recordedAnswers
        #expect(passesAfterForeignAnswer == 0)
        #expect(ownEntriesAfterAnswer.isEmpty)
        #expect(foreignEntriesAfterAnswer.isEmpty)
        #expect(hasOwnBucketAfterAnswer == false)
        #expect(hasForeignBucketAfterAnswer == false)
        #expect(nextLcAfterAnswer == CountdownChoices.initialLc)
        #expect(actionsAfterAnswer.isEmpty)
        #expect(recordedAfterAnswer.isEmpty)

        // 2. Arm a live reminder and card for A on "k2", then send a foreign Can't tap tagged with
        //    account B: must reject at `handleCant` entry without removing A's reminder/card,
        //    without setting `stopMark`/`stopLc`, without touching A's journal, and without
        //    scheduling a pass.
        env.facts.setFold(Self.sampleFold(key: "k2", conversationID: "c2", answer: .going))
        let armedSettled = try await awaitBounded("M7 arm k2 for account A") {
            await env.runner.runPassAndWait()
        }
        if armedSettled == nil {
            await env.runner.stop()
            try #require(armedSettled != nil)
        }
        let passesBeforeForeignCant = await env.runner.passesRunCount
        let pendingBeforeForeignCant = env.notifications.pendingSnapshot()
        let liveBeforeForeignCant = env.activityKit.liveSnapshot()
        #expect(pendingBeforeForeignCant.count == 1)
        #expect(liveBeforeForeignCant.count == 1)

        await env.runner.handleCant(
            key: "k2", fromRow: false, notificationID: "push-foreign-cant",
            expectedAccountTag: foreignTag
        )
        await env.runner.handleCardAnswer(.out, for: "k2", cardAccountTag: foreignTag)
        let settledAfterCant = try await awaitBounded("M7 foreign Can't settles") {
            await env.runner.waitUntilSettled()
        }
        if settledAfterCant == nil {
            await env.runner.stop()
            try #require(settledAfterCant != nil)
        }

        let passesAfterForeignCant = await env.runner.passesRunCount
        let pendingAfterForeignCant = env.notifications.pendingSnapshot()
        let liveAfterForeignCant = env.activityKit.liveSnapshot()
        let k2Local = env.facts.localState(for: "k2")
        let ownEntriesAfterCant = try await env.facts.journal.entries(for: Self.account)
        let foreignEntriesAfterCant = try await env.facts.journal.entries(for: foreignTag)
        let hasOwnBucketAfterCant = try await env.facts.journal.hasAccountBucket(for: Self.account)
        let hasForeignBucketAfterCant = try await env.facts.journal.hasAccountBucket(for: foreignTag)
        let nextLcAfterCant = try await env.facts.journal.peekNextLc(for: Self.account)
        let recordedAfterCant = env.facts.recordedAnswers
        #expect(passesAfterForeignCant == passesBeforeForeignCant)
        #expect(pendingAfterForeignCant.count == 1)
        #expect(liveAfterForeignCant.count == 1)
        #expect(k2Local.stopMark == false)
        #expect(k2Local.stopLc == nil)
        #expect(ownEntriesAfterCant.isEmpty)
        #expect(foreignEntriesAfterCant.isEmpty)
        #expect(hasOwnBucketAfterCant == false)
        #expect(hasForeignBucketAfterCant == false)
        #expect(nextLcAfterCant == CountdownChoices.initialLc)
        #expect(recordedAfterCant.isEmpty)

        await env.runner.stop()
    }

    /// F5 cross-platform red pin: external actions (`handleCardAnswer` and `requireAccountTag: true`
    /// notification calls) MUST carry a non-empty, non-wildcard tag matching the signed-in account.
    /// Untagged, empty, wildcard, or foreign-tagged calls with A signed in return `false` and do
    /// nothing: no journal entry, no pass, no send, no unread barrier, no stopMark.
    @Test func f5_untaggedAndForeignExternalActionsDoNothing() async throws {
        let env = Self.makeEnv(fold: Self.sampleFold(key: "k1", answer: nil))
        let unreadTarget = CountdownUnreadTarget(
            conversationServerID: "c-unread", targetClientID: "m-unread", targetSenderAccountID: "s-unread"
        )

        let cardNil = await env.runner.handleCardAnswer(.going, for: "k1", cardAccountTag: nil)
        let cardEmpty = await env.runner.handleCardAnswer(.going, for: "k1", cardAccountTag: "")
        let cardWild = await env.runner.handleCardAnswer(.out, for: "k1", cardAccountTag: "*")
        let cardForeign = await env.runner.handleCardAnswer(.going, for: "k1", cardAccountTag: "acctB")
        let notifNilIn = await env.runner.handleAnswer(
            .going, for: "k-unread", fromRow: false, notificationID: "n1",
            expectedAccountTag: nil, unreadTarget: unreadTarget, requireAccountTag: true
        )
        let notifEmptyCant = await env.runner.handleCant(
            key: "k1", fromRow: false, notificationID: "n2",
            expectedAccountTag: "", unreadTarget: nil, requireAccountTag: true
        )
        let notifForeignIn = await env.runner.handleAnswer(
            .going, for: "k-unread", fromRow: false, notificationID: "n3",
            expectedAccountTag: "acctB", unreadTarget: unreadTarget, requireAccountTag: true
        )
        let notifForeignCant = await env.runner.handleCant(
            key: "k1", fromRow: false, notificationID: "n4",
            expectedAccountTag: "acctB", unreadTarget: nil, requireAccountTag: true
        )

        #expect(cardNil == false)
        #expect(cardEmpty == false)
        #expect(cardWild == false)
        #expect(cardForeign == false)
        #expect(notifNilIn == false)
        #expect(notifEmptyCant == false)
        #expect(notifForeignIn == false)
        #expect(notifForeignCant == false)

        let settled = try await awaitBounded("F5 rejected external actions settle") {
            await env.runner.waitUntilSettled()
        }
        if settled == nil {
            await env.runner.stop()
            try #require(settled != nil)
        }

        let passes = await env.runner.passesRunCount
        let ownEntries = try await env.facts.journal.entries(for: Self.account)
        let foreignEntries = try await env.facts.journal.entries(for: "acctB")
        let hasOwnBucket = try await env.facts.journal.hasAccountBucket(for: Self.account)
        let nextLc = try await env.facts.journal.peekNextLc(for: Self.account)
        let k1Actions = env.facts.actions(for: "k1")
        let unreadActions = env.facts.actions(for: "k-unread")
        let k1Local = env.facts.localState(for: "k1")
        let recorded = env.facts.recordedAnswers
        #expect(passes == 0)
        #expect(ownEntries.isEmpty)
        #expect(foreignEntries.isEmpty)
        #expect(hasOwnBucket == false)
        #expect(nextLc == CountdownChoices.initialLc)
        #expect(k1Actions.isEmpty)
        #expect(unreadActions.isEmpty)
        #expect(k1Local.stopMark == false)
        #expect(k1Local.stopLc == nil)
        #expect(recorded.isEmpty)

        await env.runner.stop()
    }

    /// F4 red pin: taps are taken in strict FIFO arrival order (`Reducer.swift:1101-1115`,
    /// `Properties.swift:115-118`).
    /// 1. Can't suspends in its immediate lock-free first removal while In arrives and completes:
    ///    final answer is In, `lc` order is Can't then In, and the stop is lifted because In is valid.
    /// 2. Same race when In is ignored (late): `lc` order is still Can't then In, and the stop is
    ///    NOT lifted (`Reducer.swift:1544`).
    /// 3. Unpublished earlier reservation on `k1` prevents a later higher-`lc` reservation on `k2`
    ///    from draining past it.
    @Test func f4_cantSuspendedInFirstRemovalPreservesArrivalOrderOverIn() async throws {
        // Part 1: Can't suspends in cantFirstRemoval while valid In arrives and completes.
        let env1 = Self.makeEnv(fold: Self.sampleFold(key: "k1", answer: nil))
        let (entered1, entered1Cont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        await env1.runner.setBeforeCantFirstRemovalHook { _ in
            let (relStream, relCont) = AsyncStream<Void>.makeStream()
            entered1Cont.yield(relCont)
            entered1Cont.finish()
            for await _ in relStream { break }
        }

        let cantTask1 = Task { await env1.runner.handleCant(key: "k1", fromRow: false) }
        let release1Raw = try await awaitBounded("F4 part 1: Can't enters cantFirstRemoval") {
            var iter = entered1.makeAsyncIterator()
            return await iter.next()
        }
        await env1.runner.setBeforeCantFirstRemovalHook(nil)
        guard let release1Opt = release1Raw else {
            cantTask1.cancel()
            await env1.runner.stop()
            try #require(release1Raw != nil)
            return
        }
        let release1 = try #require(release1Opt)

        // While Can't is suspended in cantFirstRemoval, In arrives and COMPLETES without blocking.
        let inAccepted1 = try await awaitBounded("F4 part 1: In arrives and completes while Can't suspended") {
            await env1.runner.handleAnswer(.going, for: "k1", fromRow: false)
        }
        if inAccepted1 == nil {
            release1.yield(); release1.finish()
            cantTask1.cancel()
            await env1.runner.stop()
            try #require(inAccepted1 != nil)
            return
        }
        #expect(inAccepted1 == true)

        // Resume Can't and wait for everything to settle.
        release1.yield()
        release1.finish()
        let cantRes1 = try await awaitBounded("F4 part 1: Can't finishes after release") {
            await cantTask1.value
        }
        try #require(cantRes1 != nil)
        let settled1 = try await awaitBounded("F4 part 1: runner settles") {
            await env1.runner.waitUntilSettled()
        }
        try #require(settled1 != nil)

        let actions1 = env1.facts.actions(for: "k1")
        try #require(actions1.count == 2)
        #expect(actions1[0].value == .out)
        #expect(actions1[1].value == .going)
        #expect(actions1[0].lc < actions1[1].lc)
        let fold1 = try #require(env1.facts.currentSnapshot().foldsByKey["k1"])
        let finalAnswer1 = CountdownEffects.resolvedEffectiveAnswer(fold1)
        let local1 = env1.facts.localState(for: "k1")
        #expect(finalAnswer1 == .going)
        #expect(local1.stopMark == false)
        #expect(local1.stopLc == nil)
        await env1.runner.stop()

        // Part 2: Same suspension race when In is late/ignored -> stop MUST remain active (`Reducer.swift:1544`).
        let env2 = Self.makeEnv(fold: Self.sampleFold(key: "k1", answer: nil))
        env2.facts.setAnswerHandler { ans, _, _, _ in
            ans == .out ? .accepted : .ignoredLate
        }
        let (entered2, entered2Cont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        await env2.runner.setBeforeCantFirstRemovalHook { _ in
            let (relStream, relCont) = AsyncStream<Void>.makeStream()
            entered2Cont.yield(relCont)
            entered2Cont.finish()
            for await _ in relStream { break }
        }

        let cantTask2 = Task { await env2.runner.handleCant(key: "k1", fromRow: false) }
        let release2Raw = try await awaitBounded("F4 part 2: Can't enters cantFirstRemoval") {
            var iter = entered2.makeAsyncIterator()
            return await iter.next()
        }
        await env2.runner.setBeforeCantFirstRemovalHook(nil)
        guard let release2Opt = release2Raw else {
            cantTask2.cancel()
            await env2.runner.stop()
            try #require(release2Raw != nil)
            return
        }
        let release2 = try #require(release2Opt)

        let inAccepted2 = try await awaitBounded("F4 part 2: late In arrives and completes") {
            await env2.runner.handleAnswer(.going, for: "k1", fromRow: false)
        }
        if inAccepted2 == nil {
            release2.yield(); release2.finish()
            cantTask2.cancel()
            await env2.runner.stop()
            try #require(inAccepted2 != nil)
            return
        }
        #expect(inAccepted2 == true)

        release2.yield()
        release2.finish()
        let cantRes2 = try await awaitBounded("F4 part 2: Can't finishes after release") {
            await cantTask2.value
        }
        try #require(cantRes2 != nil)
        let settled2 = try await awaitBounded("F4 part 2: runner settles") {
            await env2.runner.waitUntilSettled()
        }
        try #require(settled2 != nil)

        let actions2 = env2.facts.actions(for: "k1")
        try #require(actions2.count == 2)
        #expect(actions2[0].value == .out)
        #expect(actions2[1].value == .going)
        #expect(actions2[0].lc < actions2[1].lc)
        #expect(actions2[1].sentState == .ignored)
        let local2 = env2.facts.localState(for: "k1")
        #expect(local2.stopMark == true)
        #expect(local2.stopLc == actions2[0].lc)
        await env2.runner.stop()

        // Part 3: An unpublished earlier reservation (`k1` Can't stalled before journal append)
        // prevents a later reservation (`k2` In, higher `lc`) from draining past it.
        let env3 = Self.makeEnv(fold: Self.sampleFold(key: "k1", conversationID: "c1", answer: nil))
        env3.facts.setFold(Self.sampleFold(key: "k2", conversationID: "c2", answer: nil))
        let (entered3, entered3Cont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        await env3.runner.setBeforeCantJournalAppendHook { _, _ in
            let (relStream, relCont) = AsyncStream<Void>.makeStream()
            entered3Cont.yield(relCont)
            entered3Cont.finish()
            for await _ in relStream { break }
        }

        let cantTask3 = Task { await env3.runner.handleCant(key: "k1", fromRow: false) }
        let release3Raw = try await awaitBounded("F4 part 3: k1 Can't stalls before journal append") {
            var iter = entered3.makeAsyncIterator()
            return await iter.next()
        }
        await env3.runner.setBeforeCantJournalAppendHook(nil)
        guard let release3Opt = release3Raw else {
            cantTask3.cancel()
            await env3.runner.stop()
            try #require(release3Raw != nil)
            return
        }
        let release3 = try #require(release3Opt)

        // Advance read_lc high so k2's tap would otherwise drain immediately if not fenced.
        env3.facts.mutate { s in
            s.readLc = 100
            s.fullReadLc = 100
        }
        let k2Accepted = try await awaitBounded("F4 part 3: k2 In arrives while k1 Can't unpublished") {
            await env3.runner.handleAnswer(.going, for: "k2", fromRow: false)
        }
        if k2Accepted == nil {
            release3.yield(); release3.finish()
            cantTask3.cancel()
            await env3.runner.stop()
            try #require(k2Accepted != nil)
            return
        }
        let midPass = try await awaitBounded("F4 part 3: pass runs while k1 unpublished") {
            await env3.runner.runPassAndWait()
        }
        if midPass == nil {
            release3.yield(); release3.finish()
            cantTask3.cancel()
            await env3.runner.stop()
            try #require(midPass != nil)
            return
        }
        // k2 MUST NOT have drained past unpublished earlier reservation k1.
        let k2ActionsWhileBlocked = env3.facts.actions(for: "k2")
        #expect(k2ActionsWhileBlocked.isEmpty)

        release3.yield()
        release3.finish()
        let cantRes3 = try await awaitBounded("F4 part 3: k1 Can't finishes") {
            await cantTask3.value
        }
        try #require(cantRes3 != nil)
        let settled3 = try await awaitBounded("F4 part 3: runner settles after release") {
            await env3.runner.waitUntilSettled()
        }
        try #require(settled3 != nil)

        let k1Final = env3.facts.actions(for: "k1")
        let k2Final = env3.facts.actions(for: "k2")
        try #require(k1Final.count == 1)
        try #require(k2Final.count == 1)
        #expect(k1Final[0].lc < k2Final[0].lc)
        await env3.runner.stop()
    }

    private nonisolated static func currentThreadIsMain() -> Bool {
        Thread.isMainThread
    }

    /// Lead ruling pin (direct runner + bounded wait + off-main-thread): removing delivered
    /// countdown notifications for an account tag runs off the main thread, removes only rows
    /// carrying `CountdownNotifications.accountTagKey == oldTag`, leaves non-countdown rows and
    /// other accounts' rows untouched, and returns within its timeout if Notification Center stalls.
    @Test func deliveredCountdownCleanupRunsOffMainThreadSelectsTagOnlyAndIsBounded() async throws {
        let env = Self.makeEnv()
        env.notifications.seedDeliveredCountdownNotification(id: "cd-a-1", accountTag: Self.account)
        env.notifications.seedDeliveredCountdownNotification(id: "cd-a-2", accountTag: Self.account)
        env.notifications.seedDeliveredNotification(id: "other-row-1", userInfo: [NotificationChoices.conversationKey: "c1"])
        env.notifications.seedDeliveredCountdownNotification(id: "cd-b-1", accountTag: "acctB")

        let observedOnMain = MainThreadObservation()
        env.notifications.setBeforeRemoveTaggedDeliveredHook { _ in
            observedOnMain.record(Self.currentThreadIsMain())
        }

        let cleaned = try await awaitBounded("runner removes delivered countdown rows for acctA") {
            await env.runner.handleRemoveDeliveredCountdownNotifications(forAccountTag: Self.account)
        }
        if cleaned == nil {
            await env.runner.stop()
            try #require(cleaned != nil)
            return
        }

        let wasOnMain = observedOnMain.lastValue
        let remainingIDs = env.notifications.deliveredUserNotificationsSnapshot().map { $0.id }
        let removedIDs = env.notifications.removedDeliveredIdentifiers
        let removedA1 = removedIDs.contains("cd-a-1")
        let removedA2 = removedIDs.contains("cd-a-2")
        let removedNonCd = removedIDs.contains("other-row-1")
        let removedB1 = removedIDs.contains("cd-b-1")
        #expect(wasOnMain == false)
        #expect(remainingIDs == ["other-row-1", "cd-b-1"])
        #expect(removedA1 == true)
        #expect(removedA2 == true)
        #expect(removedNonCd == false)
        #expect(removedB1 == false)

        // Bounded wait: a stalled Notification Center call never blocks cleanup past the timeout.
        await env.runner.setDeliveredNotificationCleanupTimeoutSeconds(0.05)
        let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
        env.notifications.setBeforeRemoveTaggedDeliveredHook { _ in
            for await _ in releaseStream { break }
        }
        let timedOutCleanly = try await awaitBounded("stalled delivered notification cleanup returns boundedly", seconds: 3) {
            await env.runner.handleRemoveDeliveredCountdownNotifications(forAccountTag: "acctB")
        }
        releaseCont.yield()
        releaseCont.finish()
        env.notifications.setBeforeRemoveTaggedDeliveredHook(nil)
        try #require(timedOutCleanly != nil)

        await env.runner.stop()
    }

    /// Pin for `overflowFullReconcileEqualsInOrderReplay` flake & sign-out/switch notification
    /// cleanup ordering:
    /// 1. Sign-out path: a plain reaction clearing `k6`'s answer captures `k6` (armed, unfired 680 s
    ///    pending reminder) before `handleSignOut("acctA")` advances `sessionEpoch` and pauses
    ///    mid-way inside `removeDeliveredCountdownNotifications(forAccountTag: "acctA")`. While
    ///    delivered-row removal is held mid-way, `CountdownEffectLock` is held, resuming the plain
    ///    reaction waits behind cleanup instead of reading notification state or half-removing `k6`
    ///    with a stale epoch, and after release `k6.local.rem == CountdownRemState.none`.
    /// 2. Account-switch path: holding `handleRemoveDeliveredCountdownNotifications(forAccountTag: "acctA")`
    ///    mid-way holds the same effect lock and blocks a concurrent plain reaction on `k6` from
    ///    reading notification state until delivered-row cleanup finishes, ending with `rem == .none`.
    @Test func deliveredCleanupOnSignOutAndSwitchSerializesAndPreservesPlainReactionRemNone() async throws {
        // --- Part 1: sign-out delivered-row removal held mid-way while plain reaction removes k6 ---
        let env1 = FakeCountdownEnvironment(accountTag: "acctB", serverNowMs: Self.nowMs)
        await env1.runner.setDeliveredNotificationCleanupTimeoutSeconds(30)
        let k6End = Self.nowMs + 680_000
        env1.facts.setFold(Self.sampleFold(key: "k6", conversationID: "c6", label: "Plain reaction game", endServerMs: k6End, answer: nil))
        let k6ID = CountdownEffects.reminderID(accountTag: "acctB", key: "k6")
        try await env1.notifications.add(CountdownReminderPayload(
            id: k6ID, key: "k6", accountTag: "acctB", fireServerMs: k6End, intervalSeconds: 680,
            redacted: false, endServerMs: k6End, title: "Ana", subtitle: CountdownWords.now,
            body: "Plain reaction game", isMine: false, conversationID: "c6", thread: "t1",
            senderAccountID: "s1", seq: 7
        ))
        env1.facts.setLocalState(
            CountdownLocalState(
                rem: .armed, remFireServerMs: k6End, remRedacted: false,
                verificationEndServerMs: k6End, seenBoot: 1
            ),
            for: "k6"
        )
        let kAID = CountdownEffects.reminderID(accountTag: "acctA", key: "kA")
        try await env1.notifications.add(CountdownReminderPayload(
            id: kAID, key: "kA", accountTag: "acctA", fireServerMs: Self.nowMs + 500_000, intervalSeconds: 500,
            redacted: false, endServerMs: Self.nowMs + 500_000, title: "Ana", subtitle: CountdownWords.now,
            body: "Account A pending", isMine: false, conversationID: "cA", thread: "tA",
            senderAccountID: "sA", seq: 1
        ))
        env1.notifications.seedDeliveredCountdownNotification(id: "cd-a-1", accountTag: "acctA")

        // Gate A: hold plain reaction inside `captureSnapshot()` after `facts.snapshot()` read epoch 0.
        let plainReadClaim = DeliveredCleanupOneShot()
        let (plainEnteredStream, plainEnteredCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        env1.notifications.setBeforeDeliveredHook {
            guard plainReadClaim.claim() else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            plainEnteredCont.yield(releaseCont)
            plainEnteredCont.finish()
            for await _ in releaseStream { break }
        }

        // Gate B: hold `handleSignOut("acctA")`'s delivered-row removal mid-way.
        let cleanupClaim = DeliveredCleanupOneShot()
        let (cleanupEnteredStream, cleanupEnteredCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        env1.notifications.setBeforeRemoveTaggedDeliveredHook { _ in
            guard cleanupClaim.claim() else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            cleanupEnteredCont.yield(releaseCont)
            cleanupEnteredCont.finish()
            for await _ in releaseStream { break }
        }

        let plainTask1 = Task { await env1.runner.handlePlainReaction(key: "k6") }
        let releasePlainRaw = try await awaitBounded("Part 1: plain reaction pauses in captureSnapshot at epoch 0") {
            var iter = plainEnteredStream.makeAsyncIterator()
            return await iter.next()
        }
        env1.notifications.setBeforeDeliveredHook(nil)
        guard let releasePlainOpt = releasePlainRaw else {
            plainTask1.cancel()
            await env1.runner.stop()
            try #require(releasePlainRaw != nil)
            return
        }
        let releasePlain1 = try #require(releasePlainOpt)
        var plain1Released = false
        defer {
            if !plain1Released {
                releasePlain1.yield()
                releasePlain1.finish()
            }
        }

        let signOutTask1 = Task { await env1.runner.handleSignOut(accountTag: "acctA") }
        let releaseCleanupRaw = try await awaitBounded("Part 1: sign-out pauses mid-way in delivered-row removal") {
            var iter = cleanupEnteredStream.makeAsyncIterator()
            return await iter.next()
        }
        env1.notifications.setBeforeRemoveTaggedDeliveredHook(nil)
        guard let releaseCleanupOpt = releaseCleanupRaw else {
            signOutTask1.cancel()
            plainTask1.cancel()
            await env1.runner.stop()
            try #require(releaseCleanupRaw != nil)
            return
        }
        let releaseCleanup1 = try #require(releaseCleanupOpt)
        var cleanup1Released = false
        defer {
            if !cleanup1Released {
                releaseCleanup1.yield()
                releaseCleanup1.finish()
            }
        }

        let signOutLockKey = CountdownEffectLock.deliveredCleanupLockKey(accountTag: "acctA")
        let signOutLockHeld = env1.lock.isLocked(key: signOutLockKey)
        #expect(signOutLockHeld == true)

        let (signalStream1, signalCont1) = AsyncStream<String>.makeStream()
        await env1.runner.setOnDeliveredCleanupWaiterHook {
            signalCont1.yield("waitedForCleanup")
        }
        env1.notifications.setBeforeDeliveredHook {
            let rows = env1.notifications.deliveredUserNotificationsSnapshot()
            let stillPresent = rows.contains { $0.id == "cd-a-1" }
            if stillPresent {
                signalCont1.yield("readWhileCleanupHeld")
            }
        }

        plain1Released = true
        releasePlain1.yield()
        releasePlain1.finish()

        let firstSignal1Raw = try await awaitBounded("Part 1: plain reaction waits behind held delivered cleanup") {
            var iter = signalStream1.makeAsyncIterator()
            return await iter.next()
        }
        await env1.runner.setOnDeliveredCleanupWaiterHook(nil)
        env1.notifications.setBeforeDeliveredHook(nil)
        signalCont1.finish()

        cleanup1Released = true
        releaseCleanup1.yield()
        releaseCleanup1.finish()

        let part1Settled = try await awaitBounded("Part 1: plain reaction, sign-out, and runner settle") { () async -> Void in
            _ = await plainTask1.value
            await signOutTask1.value
            await env1.runner.waitUntilIdle()
        }
        if part1Settled == nil {
            plainTask1.cancel()
            signOutTask1.cancel()
            await env1.runner.stop()
            try #require(part1Settled != nil)
            return
        }

        let firstSignal1Opt = try #require(firstSignal1Raw)
        let firstSignal1 = try #require(firstSignal1Opt)
        #expect(firstSignal1 == "waitedForCleanup")
        let k6Local1 = env1.facts.localState(for: "k6")
        let pendingAfter1 = env1.notifications.pendingSnapshot()
        let remainingUserRows1 = env1.notifications.deliveredUserNotificationsSnapshot().map { $0.id }
        let removedDelivered1 = env1.notifications.removedDeliveredIdentifiers
        let removedCdA1 = removedDelivered1.contains("cd-a-1")
        let signOutCompletions1 = env1.facts.signOutCompletions
        #expect(k6Local1.rem == CountdownRemState.none)
        #expect(pendingAfter1.isEmpty)
        #expect(remainingUserRows1.isEmpty)
        #expect(removedCdA1 == true)
        #expect(signOutCompletions1 == ["acctA"])
        await env1.runner.stop()

        // --- Part 2: account-switch delivered-row removal held mid-way while plain reaction runs ---
        let env2 = FakeCountdownEnvironment(accountTag: "acctB", serverNowMs: Self.nowMs)
        await env2.runner.setDeliveredNotificationCleanupTimeoutSeconds(30)
        env2.facts.setFold(Self.sampleFold(key: "k6", conversationID: "c6", label: "Plain reaction game", endServerMs: k6End, answer: nil))
        try await env2.notifications.add(CountdownReminderPayload(
            id: k6ID, key: "k6", accountTag: "acctB", fireServerMs: k6End, intervalSeconds: 680,
            redacted: false, endServerMs: k6End, title: "Ana", subtitle: CountdownWords.now,
            body: "Plain reaction game", isMine: false, conversationID: "c6", thread: "t1",
            senderAccountID: "s1", seq: 7
        ))
        env2.facts.setLocalState(
            CountdownLocalState(
                rem: .armed, remFireServerMs: k6End, remRedacted: false,
                verificationEndServerMs: k6End, seenBoot: 1
            ),
            for: "k6"
        )
        env2.notifications.seedDeliveredCountdownNotification(id: "cd-a-switch", accountTag: "acctA")

        let switchClaim = DeliveredCleanupOneShot()
        let (switchEnteredStream, switchEnteredCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        env2.notifications.setBeforeRemoveTaggedDeliveredHook { _ in
            guard switchClaim.claim() else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            switchEnteredCont.yield(releaseCont)
            switchEnteredCont.finish()
            for await _ in releaseStream { break }
        }

        let switchCleanupTask = Task {
            await env2.runner.handleRemoveDeliveredCountdownNotifications(forAccountTag: "acctA")
        }
        let releaseSwitchRaw = try await awaitBounded("Part 2: account-switch delivered cleanup pauses mid-way") {
            var iter = switchEnteredStream.makeAsyncIterator()
            return await iter.next()
        }
        env2.notifications.setBeforeRemoveTaggedDeliveredHook(nil)
        guard let releaseSwitchOpt = releaseSwitchRaw else {
            switchCleanupTask.cancel()
            await env2.runner.stop()
            try #require(releaseSwitchRaw != nil)
            return
        }
        let releaseSwitch = try #require(releaseSwitchOpt)
        var switchReleased = false
        defer {
            if !switchReleased {
                releaseSwitch.yield()
                releaseSwitch.finish()
            }
        }

        let switchLockHeld = env2.lock.isLocked(key: CountdownEffectLock.deliveredCleanupLockKey(accountTag: "acctA"))
        #expect(switchLockHeld == true)

        let (signalStream2, signalCont2) = AsyncStream<String>.makeStream()
        await env2.runner.setOnDeliveredCleanupWaiterHook {
            signalCont2.yield("waitedForCleanup")
        }
        env2.notifications.setBeforeDeliveredHook {
            let rows = env2.notifications.deliveredUserNotificationsSnapshot()
            let stillPresent = rows.contains { $0.id == "cd-a-switch" }
            if stillPresent {
                signalCont2.yield("readWhileCleanupHeld")
            }
        }

        let plainTask2 = Task { await env2.runner.handlePlainReaction(key: "k6") }
        let firstSignal2Raw = try await awaitBounded("Part 2: plain reaction waits behind account-switch delivered cleanup") {
            var iter = signalStream2.makeAsyncIterator()
            return await iter.next()
        }
        await env2.runner.setOnDeliveredCleanupWaiterHook(nil)
        env2.notifications.setBeforeDeliveredHook(nil)
        signalCont2.finish()

        switchReleased = true
        releaseSwitch.yield()
        releaseSwitch.finish()

        let part2Settled = try await awaitBounded("Part 2: account-switch cleanup, plain reaction, and runner settle") { () async -> Void in
            await switchCleanupTask.value
            _ = await plainTask2.value
            await env2.runner.waitUntilIdle()
        }
        if part2Settled == nil {
            switchCleanupTask.cancel()
            plainTask2.cancel()
            await env2.runner.stop()
            try #require(part2Settled != nil)
            return
        }

        let firstSignal2Opt = try #require(firstSignal2Raw)
        let firstSignal2 = try #require(firstSignal2Opt)
        #expect(firstSignal2 == "waitedForCleanup")
        let k6Local2 = env2.facts.localState(for: "k6")
        let pendingAfter2 = env2.notifications.pendingSnapshot()
        let remainingUserRows2 = env2.notifications.deliveredUserNotificationsSnapshot().map { $0.id }
        let removedDelivered2 = env2.notifications.removedDeliveredIdentifiers
        let removedSwitchRow = removedDelivered2.contains("cd-a-switch")
        #expect(k6Local2.rem == CountdownRemState.none)
        #expect(pendingAfter2.isEmpty)
        #expect(remainingUserRows2.isEmpty)
        #expect(removedSwitchRow == true)
        await env2.runner.stop()
    }

    /// Pin for `removeAtOnce`'s ownership-before-remove guard without any delivered-row cleanup:
    /// `k6` has `wants == false` (`ownAnswer == nil` after a plain reaction) and an unfired pending
    /// reminder with `rem == .armed`. Holding a pass right after `captureSnapshot()` and advancing
    /// `sessionEpoch` on the same account tag (no sign-out, no delivered-row cleanup) hits the
    /// stale-ownership branch of `removeAtOnce`. It must not remove the pending reminder without
    /// recording `.removed`, or reconcile would mark `rem == .consumed`; instead it marks `dirty`
    /// so a fresh pass removes the reminder and records `rem == .none`.
    @Test func staleOwnershipRemovalNeverRemovesWithoutRecordingAndFreshPassRecordsNone() async throws {
        let key = "k6"
        let endServerMs = Self.nowMs + 680_000
        let fold = Self.sampleFold(
            key: key, conversationID: "c6", label: "Plain reaction game",
            endServerMs: endServerMs, answer: nil
        )
        let env = Self.makeEnv(fold: fold)
        let reminderID = CountdownEffects.reminderID(accountTag: Self.account, key: key)
        try await env.notifications.add(CountdownReminderPayload(
            id: reminderID, key: key, accountTag: Self.account,
            fireServerMs: endServerMs, intervalSeconds: 680,
            redacted: false, endServerMs: endServerMs,
            title: "Ana", subtitle: CountdownWords.now, body: "Plain reaction game",
            isMine: false, conversationID: "c6", thread: "t1",
            senderAccountID: "s1", seq: 7
        ))
        env.facts.setLocalState(
            CountdownLocalState(
                rem: .armed, remFireServerMs: endServerMs, remRedacted: false,
                verificationEndServerMs: endServerMs, seenBoot: 1
            ),
            for: key
        )

        let hookClaim = DeliveredCleanupOneShot()
        let (enteredStream, enteredCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        await env.runner.setAfterPassCaptureSnapshotHook {
            guard hookClaim.claim() else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            enteredCont.yield(releaseCont)
            enteredCont.finish()
            for await _ in releaseStream { break }
        }

        await env.runner.schedulePass()
        let releaseRaw = try await awaitBounded("stale-ownership pin: pass pauses after captureSnapshot") {
            var iter = enteredStream.makeAsyncIterator()
            return await iter.next()
        }
        await env.runner.setAfterPassCaptureSnapshotHook(nil)
        guard let releaseOpt = releaseRaw else {
            await env.runner.stop()
            try #require(releaseRaw != nil)
            return
        }
        let releasePass = try #require(releaseOpt)
        var passReleased = false
        defer {
            if !passReleased {
                releasePass.yield()
                releasePass.finish()
            }
        }

        // Bump sessionEpoch while keeping the same account tag, with no sign-out and no delivered cleanup.
        env.facts.mutate { snapshot in
            snapshot.sessionEpoch += 1
        }

        passReleased = true
        releasePass.yield()
        releasePass.finish()

        let settled = try await awaitBounded("stale-ownership pin: runner settles to idle after fresh pass") {
            await env.runner.waitUntilIdle()
        }
        if settled == nil {
            await env.runner.stop()
            try #require(settled != nil)
            return
        }

        let localAfter = env.facts.localState(for: key)
        let pendingAfter = env.notifications.pendingSnapshot()
        let deliveredCleanupCalls = env.notifications.removeDeliveredTaggedCalls
        let passesRun = await env.runner.passesRunCount
        #expect(localAfter.rem == CountdownRemState.none)
        #expect(localAfter.rem != CountdownRemState.consumed)
        #expect(pendingAfter.isEmpty)
        #expect(deliveredCleanupCalls.isEmpty)
        #expect(passesRun >= 2)
        await env.runner.stop()
    }

    /// F17 red pin: `hasRunnableWork` must count drainable journal work so a backlog larger than
    /// `maxSteps` drains completely with no external trigger, while separating progress from a
    /// failed journal removal so a persistent I/O failure cannot spin.
    @Test func f17_journalBacklogLargerThanStepBudgetDrainsCompletelyAndFailedRemovalDoesNotSpin() async throws {
        let stepBudget = 3
        let backlogCount = 10
        let failBacklogCount = 4
        let expectedMinBacklogPasses = (backlogCount + stepBudget - 1) / stepBudget
        let expectedMinHealPasses = (failBacklogCount + stepBudget - 1) / stepBudget

        let config = CountdownEffectsConfig(minPassSteps: stepBudget, passStepsPerKey: 1)
        let env = Self.makeEnv(config: config, fold: Self.sampleFold(key: "k1"))
        // Disable reminder and Live Activity authorization so zero non-journal work (no reminder
        // add, no App Group record write, no Live Activity start/redraw) can exist while draining.
        // Otherwise draining alternating answers rewrites the App Group record and leaves a pending
        // `cardRedraw` that makes `hasRunnableWork` return `true` even if `hasDrainableJournalWork`
        // is disabled.
        env.notifications.setSettings(CountdownNotificationSettings(authorizationAllowed: false, showPreviewsAlways: true))
        env.activityKit.setActivitiesEnabled(false)

        // Settle orphan sweep and `seenBoot` reconciliation before measuring backlog passes.
        let setupDone = try await awaitBounded("F17 setup pass settles") {
            await env.runner.runPassAndWait()
        }
        if setupDone == nil {
            await env.runner.stop()
            try #require(setupDone != nil)
            return
        }
        let pendingBeforeBacklog = env.notifications.pendingSnapshot()
        let cardsBeforeBacklog = env.activityKit.liveSnapshot()
        let recordBeforeBacklog = env.recordStore.record(for: "k1")
        #expect(pendingBeforeBacklog.isEmpty)
        #expect(cardsBeforeBacklog.isEmpty)
        #expect(recordBeforeBacklog == nil)

        // Enqueue 10 drainable tap entries (> maxSteps == 3) and advance `readLc` past all of them.
        for idx in 0..<backlogCount {
            let answer: CountdownJournalAnswer = idx.isMultiple(of: 2) ? .going : .late
            let appended = await env.facts.appendJournalTap(
                accountTag: Self.account,
                key: "k1",
                answer: answer,
                momentServerMs: Self.nowMs + UInt64(idx),
                fromRow: false,
                postEnd: false,
                unread: false,
                unreadTarget: nil,
                tappedWallMs: Self.nowMs + UInt64(idx),
                preallocatedLc: nil
            )
            try #require(appended != nil)
        }
        _ = await env.facts.completeFullQueueDrain()

        // A single `schedulePass()` trigger with NO external follow-up MUST keep scheduling
        // continuation passes until the entire 10-entry backlog is drained and reach idle only
        // once the journal is empty.
        let passesBeforeBacklog = await env.runner.passesRunCount
        await env.runner.schedulePass()
        let backlogIdle = try await awaitBounded("F17 journal backlog drains to idle without external trigger") {
            await env.runner.waitUntilIdle()
        }
        if backlogIdle == nil {
            await env.runner.stop()
            try #require(backlogIdle != nil)
            return
        }

        let headAfterBacklog = await env.facts.headJournalEntry(for: Self.account)
        let journalAfterBacklog = try await env.facts.journal.entries(for: Self.account)
        let drainedActions = env.facts.actions(for: "k1")
        let passesAfterBacklog = await env.runner.passesRunCount
        let pendingAfterBacklog = env.notifications.pendingSnapshot()
        let cardsAfterBacklog = env.activityKit.liveSnapshot()
        let recordAfterBacklog = env.recordStore.record(for: "k1")
        #expect(headAfterBacklog == nil)
        #expect(journalAfterBacklog.isEmpty)
        #expect(drainedActions.count == backlogCount)
        #expect(passesAfterBacklog - passesBeforeBacklog >= expectedMinBacklogPasses)
        #expect(pendingAfterBacklog.isEmpty)
        #expect(cardsAfterBacklog.isEmpty)
        #expect(recordAfterBacklog == nil)

        // Part 2: persistent journal removal I/O failure MUST NOT spin — pass count stays bounded.
        env.facts.setFailJournalRemoval(true)
        for idx in 0..<failBacklogCount {
            let appended = await env.facts.appendJournalTap(
                accountTag: Self.account,
                key: "k1",
                answer: .going,
                momentServerMs: Self.nowMs + 100 + UInt64(idx),
                fromRow: false,
                postEnd: false,
                unread: false,
                unreadTarget: nil,
                tappedWallMs: Self.nowMs + 100 + UInt64(idx),
                preallocatedLc: nil
            )
            try #require(appended != nil)
        }
        _ = await env.facts.completeFullQueueDrain()

        let passesBeforeFail = await env.runner.passesRunCount
        await env.runner.schedulePass()
        let failIdle = try await awaitBounded("F17 failed journal removal settles boundedly without spinning") {
            await env.runner.waitUntilIdle()
        }
        if failIdle == nil {
            await env.runner.stop()
            try #require(failIdle != nil)
            return
        }
        let passesAfterFail = await env.runner.passesRunCount
        let headWhileFailing = await env.facts.headJournalEntry(for: Self.account)
        #expect(passesAfterFail == passesBeforeFail + 1)
        #expect(headWhileFailing != nil)

        // Once journal I/O recovers, a single trigger drains all remaining entries across
        // continuation passes without any external nudge.
        env.facts.setFailJournalRemoval(false)
        await env.runner.schedulePass()
        let healIdle = try await awaitBounded("F17 recovered journal backlog drains completely") {
            await env.runner.waitUntilIdle()
        }
        if healIdle == nil {
            await env.runner.stop()
            try #require(healIdle != nil)
            return
        }
        let passesAfterHeal = await env.runner.passesRunCount
        let headAfterHeal = await env.facts.headJournalEntry(for: Self.account)
        let journalAfterHeal = try await env.facts.journal.entries(for: Self.account)
        let actionsAfterHeal = env.facts.actions(for: "k1")
        #expect(headAfterHeal == nil)
        #expect(journalAfterHeal.isEmpty)
        #expect(actionsAfterHeal.count == backlogCount + failBacklogCount)
        #expect(passesAfterHeal - passesAfterFail >= expectedMinHealPasses)
        await env.runner.stop()
    }

    /// F9 pin (ordinary effect lock): when another holder holds `CountdownEffectLock` for a key,
    /// `CountdownEffectsRunner.executeWork` fails closed at the injected short deadline without
    /// hanging, defers the key without dropping it, and automatically retries to completion once
    /// the holder releases the lock.
    @Test func f9_runnerOrdinaryEffectLockTimesOutAtDeadlineAndRetriesOnNextPass() async throws {
        let env = Self.makeEnv(fold: Self.sampleFold(key: "k1", answer: .going))
        env.activityKit.setActivitiesEnabled(false)
        await env.runner.setOrdinaryEffectLockDeadlineMs(50)

        let lockKey = CountdownEffectLock.lockKey(accountTag: Self.account, key: "k1")
        let (enteredStream, enteredCont) = AsyncStream<Void>.makeStream()
        let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
        let holderTask = Task {
            try? await env.lock.withLock(key: lockKey, deadlineMs: nil) {
                enteredCont.yield()
                enteredCont.finish()
                for await _ in releaseStream { break }
            }
        }
        var released = false
        defer {
            if !released {
                releaseCont.yield()
                releaseCont.finish()
                holderTask.cancel()
            }
        }
        let entered = try await awaitBounded("F9 effect lock holder acquires lock", seconds: 15) { () async -> Bool in
            var iter = enteredStream.makeAsyncIterator()
            let next = await iter.next()
            return next != nil
        }
        let didEnter = try #require(entered)
        #expect(didEnter == true)

        // Pass while lock is held MUST finish boundedly at the injected 50 ms deadline without
        // hanging, leaving the reminder deferred rather than dropped.
        let deferredPass = try await awaitBounded("F9 pass finishes at injected ordinaryEffectLockDeadlineMs", seconds: 15) {
            await env.runner.runPassAndWait()
        }
        try #require(deferredPass != nil)
        let pendingWhileHeld = env.notifications.pendingSnapshot()
        #expect(pendingWhileHeld.isEmpty)

        // Restore default deadline and release the external holder -> the runner's automatic
        // lock-timeout retry arms the reminder without dropping or needing a manual pass nudge.
        await env.runner.setOrdinaryEffectLockDeadlineMs(nil)
        released = true
        releaseCont.yield()
        releaseCont.finish()
        await holderTask.value

        let notifications = env.notifications
        do {
            try await eventually("F9 automatic retry arms reminder after lock release") {
                notifications.pendingSnapshot().count == 1
            }
        } catch {
            await env.runner.stop()
            throw error
        }
        let pendingAfterRetry = env.notifications.pendingSnapshot()
        #expect(pendingAfterRetry.count == 1)
        await env.runner.stop()
    }

    /// F9 pin (waiting-tap journal lock timeout): if `journal.lock` is held by another holder when
    /// a user taps an answer, `handleAnswer` fails closed at the injected short deadline without
    /// dropping the waiting tap, and once `journal.lock` is released the runner's automatic retry
    /// publishes and drains it.
    @Test func f9_runnerWaitingTapDefersOnJournalLockTimeoutAndRetriesWithoutDrop() async throws {
        let env = Self.makeEnv(fold: Self.sampleFold(key: "k1", answer: nil))
        env.facts.journal.setLockTimeoutMs(50)
        let lockURL = try #require(env.facts.journal.lockURL)

        let holderFD: Int32 = try await Task.detached(priority: .utility) {
            try FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let fd = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return Int32(-1) }
            if flock(fd, LOCK_EX | LOCK_NB) != 0 {
                _ = close(fd)
                return Int32(-1)
            }
            return fd
        }.value
        try #require(holderFD >= 0)
        var holderOpen = true
        defer {
            env.facts.journal.setLockTimeoutMs(CountdownChoices.fileLockTimeoutMs)
            if holderOpen {
                _ = flock(holderFD, LOCK_UN)
                _ = close(holderFD)
            }
        }

        let tapReturned = try await awaitBounded("F9 handleAnswer returns boundedly on journal.lock timeout", seconds: 15) {
            await env.runner.handleAnswer(.going, for: "k1")
        }
        let accepted = try #require(tapReturned)
        #expect(accepted == true)
        let waitingCount = await env.runner.waitingTapCount(for: "k1")
        #expect(waitingCount == 1)

        // Restore default lock deadline and release journal.lock -> automatic lock-timeout retry
        // publishes the deferred waiting tap and drains it cleanly.
        env.facts.journal.setLockTimeoutMs(CountdownChoices.fileLockTimeoutMs)
        holderOpen = false
        await Task.detached(priority: .utility) {
            _ = flock(holderFD, LOCK_UN)
            _ = close(holderFD)
        }.value

        let runner = env.runner
        let facts = env.facts
        do {
            try await eventually("F9 deferred waiting tap retries automatically and drains") {
                let waiting = await runner.waitingTapCount(for: "k1")
                let actions = facts.actions(for: "k1")
                return waiting == 0 && actions.count == 1
            }
        } catch {
            await runner.stop()
            throw error
        }
        let settled = try await awaitBounded("F9 runner settles after waiting tap retry", seconds: 15) {
            await env.runner.waitUntilSettled()
        }
        try #require(settled != nil)
        let remainingWaiting = await env.runner.waitingTapCount(for: "k1")
        let actionsAfter = env.facts.actions(for: "k1")
        #expect(remainingWaiting == 0)
        try #require(actionsAfter.count == 1)
        #expect(actionsAfter[0].value == .going)
        await env.runner.stop()
    }

    /// F14 pin: Can't removes an armed unfired reminder, persists `.tap(.out)` WITH its
    /// `cantReminderRemoval` evidence atomically in `journal.json`, and crashes BEFORE persisting
    /// the reminder result to `countdown_local`. On relaunch, `reconcileAll` replays the journal's
    /// removal evidence BEFORE ordinary missing-request reconciliation (`reconciled`), setting
    /// `rem == .none` (never `.consumed`) with idempotent `cantRemAppliedLc`, so a later `In`
    /// re-arms the reminder.
    @Test func f14_cantCrashAfterJournalAppendReplaysReminderRemovalAndAllowsRearm() async throws {
        let env = Self.makeEnv(fold: Self.sampleFold(key: "k1", answer: .going))
        env.activityKit.setActivitiesEnabled(false)

        // 1. Arm a reminder that has NOT fired.
        await env.runner.runPassAndWait()
        let armedPending = env.notifications.pendingSnapshot()
        try #require(armedPending.count == 1)
        #expect(env.facts.localState(for: "k1").rem == .armed)
        #expect(env.notifications.rings == 0)

        // 2. Crash right AFTER Can't appends `.tap(.out)` to the journal and BEFORE persisting
        //    the reminder-removal result to `countdown_local`.
        let runnerRef = env.runner
        await env.runner.setBeforeCantReminderResultHook { _, _ in
            await runnerRef.stop()
        }
        await env.runner.handleCant(key: "k1")

        // Verify the simulated crash window: pending request is gone, journal holds `.tap(.out)`
        // with `cantReminderRemoval(fired: false, rang: false)`, and local state STILL says `.armed`
        // with `cantRemAppliedLc == nil`.
        let pendingAfterCrash = env.notifications.pendingSnapshot()
        let entriesAfterCrash = try await env.facts.journal.entries(for: Self.account)
        let localAfterCrash = env.facts.localState(for: "k1")
        #expect(pendingAfterCrash.isEmpty)
        try #require(entriesAfterCrash.count == 1)
        let cantEntry = entriesAfterCrash[0]
        var recordedRemoval: CountdownCantReminderRemoval? = nil
        if case .tap(let tap) = cantEntry.kind {
            recordedRemoval = tap.cantReminderRemoval
        }
        #expect(recordedRemoval == CountdownCantReminderRemoval(fired: false, rang: false))
        #expect(localAfterCrash.rem == .armed)
        #expect(localAfterCrash.cantRemAppliedLc == nil)

        // 3. Relaunch: recovery MUST replay `cantReminderRemoval` BEFORE `reconciled`, turning
        //    `rem` into `.none` (NOT `.consumed`) and recording `cantRemAppliedLc == cantEntry.lc`.
        let relaunched = await env.simulateProcessRelaunch()
        await relaunched.handleLaunch()
        let launchSettled = try await awaitBounded("F14 relaunch settles", seconds: 3) {
            await relaunched.waitUntilSettled()
        }
        try #require(launchSettled != nil)
        let localAfterRelaunch = env.facts.localState(for: "k1")
        #expect(localAfterRelaunch.rem == .none)
        #expect(localAfterRelaunch.cantRemAppliedLc == cantEntry.lc)

        // 4. A later `In` MUST re-arm the reminder (would fail if relaunch had marked `.consumed`).
        await relaunched.handleAnswer(.going, for: "k1")
        let rearmSettled = try await awaitBounded("F14 later In re-arms reminder", seconds: 3) {
            await relaunched.waitUntilSettled()
        }
        try #require(rearmSettled != nil)
        let pendingAfterRearm = env.notifications.pendingSnapshot()
        let localAfterRearm = env.facts.localState(for: "k1")
        #expect(pendingAfterRearm.count == 1)
        #expect(localAfterRearm.rem == .armed)
        await relaunched.stop()
    }

    /// Regression pin for non-stop card end ownership race in `executeCardEndUnderLock`:
    /// when `sessionEpoch` changes between `executeCardEndUnderLock`'s first snapshot and its
    /// `endingCardIDs` intent recording, the intent write returns `nil`. The runner must NOT end
    /// the card without an intent recorded (which would cause the next reconcile to mark
    /// `goneBoot = bootSession`); instead it marks itself dirty and returns so the rerun ends the
    /// card under the new ownership with `endingCardIDs` recorded and then cleared, leaving
    /// `goneBoot == nil` and clearing `seenCardIDs` through the normal path.
    @Test func nonStopCardEndEpochChangeBeforeIntentDefersAndPreservesGoneBootNil() async throws {
        struct EndObservation: Sendable {
            let cardID: String
            let epoch: Int
            let endingCardIDs: [String]
            let seenCardIDs: [String]
            let goneBoot: Int64?
        }

        final class TraceBox: @unchecked Sendable {
            private let lock = NSLock()
            private var hookFired = false
            private var endRecords: [EndObservation] = []
            private var recordedIntent = false
            private var clearedTrackingAfterEnd = false
            private var sawGoneBootSaved = false
            private var events: [String] = []

            func recordEpochBump() {
                lock.lock(); defer { lock.unlock() }
                hookFired = true
                events.append("epochBumped")
            }

            func recordSave(_ local: CountdownLocalState, targetCardID: String) {
                lock.lock(); defer { lock.unlock() }
                if local.goneBoot != nil {
                    sawGoneBootSaved = true
                    events.append("goneBootSaved")
                }
                if local.endingCardIDs.contains(targetCardID) {
                    if !recordedIntent {
                        recordedIntent = true
                        events.append("intentSaved")
                    }
                } else if !endRecords.isEmpty && local.endingCardIDs.isEmpty && local.seenCardIDs.isEmpty && local.goneBoot == nil {
                    if !clearedTrackingAfterEnd {
                        clearedTrackingAfterEnd = true
                        events.append("trackingCleared")
                    }
                }
            }

            func recordEnd(_ obs: EndObservation) {
                lock.lock(); defer { lock.unlock() }
                endRecords.append(obs)
                events.append("cardEnd")
            }

            func snapshot() -> (
                hookFired: Bool,
                endRecords: [EndObservation],
                recordedIntent: Bool,
                clearedTrackingAfterEnd: Bool,
                sawGoneBootSaved: Bool,
                events: [String]
            ) {
                lock.lock(); defer { lock.unlock() }
                return (hookFired, endRecords, recordedIntent, clearedTrackingAfterEnd, sawGoneBootSaved, events)
            }
        }

        let key = "k2"
        let runningFold = Self.sampleFold(key: key, conversationID: "c2", label: "Ended pushed card", answer: nil)
        let env = Self.makeEnv(fold: runningFold)
        let pushed = env.activityKit.deliverPushToStart(
            accountTag: Self.account,
            key: key,
            content: CountdownCardContent(endServerMs: runningFold.endServerMs, zero: false, stamp: 10),
            staleWallMs: runningFold.endServerMs
        )
        let cardID = pushed.id

        // Initial pass: reconcile sights the pushed card (`seenCardIDs == [cardID]`, `seenBoot == 1`)
        // and sweeps orphans for epoch 0 so the target pass has deterministic snapshot ordering.
        let setupDone = try await awaitBounded("card-end epoch race: setup pass settles") {
            await env.runner.runPassAndWait()
        }
        if setupDone == nil {
            await env.runner.stop()
            try #require(setupDone != nil)
            return
        }

        let liveBefore = env.activityKit.liveSnapshot()
        let localBefore = env.facts.localState(for: key)
        try #require(liveBefore.count == 1)
        #expect(liveBefore[0].id == cardID)
        #expect(localBefore.seenCardIDs == [cardID])
        #expect(localBefore.seenBoot == env.clock.bootSession)
        #expect(localBefore.endingCardIDs.isEmpty)
        #expect(localBefore.goneBoot == nil)

        // Mark the held countdown ended (cancelled) so the next pass issues a non-stop `.cardEnd`
        // (`13.4#7`) for `pushed`.
        var endedFold = runningFold
        endedFold.state = .cancelled
        env.facts.setFold(endedFold)
        env.clearRulesHit()

        let trace = TraceBox()
        let factsRef = env.facts
        env.facts.setOnSaveLocalHook { local, savedKey, _ in
            guard savedKey == key else { return }
            trace.recordSave(local, targetCardID: cardID)
        }
        env.activityKit.setBeforeEndHook { endedID in
            guard endedID == cardID else { return }
            let snap = factsRef.currentSnapshot()
            let local = factsRef.localState(for: key)
            trace.recordEnd(EndObservation(
                cardID: endedID,
                epoch: snap.sessionEpoch,
                endingCardIDs: local.endingCardIDs,
                seenCardIDs: local.seenCardIDs,
                goneBoot: local.goneBoot
            ))
        }
        defer {
            env.facts.setOneShotSnapshotHook(nil)
            env.facts.setOnSaveLocalHook(nil)
            env.activityKit.setBeforeEndHook(nil)
        }

        // Snapshot #1: `runOnePass()` Step 2 `captureSnapshot()` (epoch 0).
        // Snapshot #2: `executeCardEndUnderLock()` first `captureSnapshot()` (epoch 0, matches ownership).
        // Snapshot #3: `mutateLocalState()` inside `executeCardEndUnderLock()` recording `endingCardIDs`
        // -> bump `sessionEpoch` right here so intent recording returns `nil`.
        env.facts.setOneShotSnapshotHook(onCall: 3) { snapshot in
            snapshot.sessionEpoch += 1
            trace.recordEpochBump()
        }

        let passesBefore = await env.runner.passesRunCount
        let passDone = try await awaitBounded("card-end epoch race: end pass and rerun settle") {
            await env.runner.runPassAndWait()
        }
        if passDone == nil {
            await env.runner.stop()
            try #require(passDone != nil)
            return
        }

        let passesAfter = await env.runner.passesRunCount
        let obs = trace.snapshot()
        let liveAfter = env.activityKit.liveSnapshot()
        let localAfter = env.facts.localState(for: key)
        let rulesAfter = env.rulesHit
        var cardNotKeptCount = 0
        for rule in rulesAfter where rule == CountdownEffectsRule.cardNotKept {
            cardNotKeptCount += 1
        }
        let hitGoneBootRule = rulesAfter.contains(CountdownEffectsRule.cardGoneForBoot)

        #expect(obs.hookFired == true)
        #expect(obs.recordedIntent == true)
        #expect(obs.clearedTrackingAfterEnd == true)
        #expect(obs.sawGoneBootSaved == false)
        #expect(obs.events == ["epochBumped", "intentSaved", "cardEnd", "trackingCleared"])
        try #require(obs.endRecords.count == 1)
        let endRecord = obs.endRecords[0]
        #expect(endRecord.cardID == cardID)
        #expect(endRecord.epoch == 1)
        #expect(endRecord.endingCardIDs == [cardID])
        #expect(endRecord.seenCardIDs == [cardID])
        #expect(endRecord.goneBoot == nil)
        #expect(cardNotKeptCount == 1)
        #expect(hitGoneBootRule == false)
        #expect(liveAfter.isEmpty)
        #expect(localAfter.endingCardIDs.isEmpty)
        #expect(localAfter.seenCardIDs.isEmpty)
        #expect(localAfter.goneBoot == nil)
        #expect(passesAfter - passesBefore >= 2)

        await env.runner.stop()
    }
}

private final class DeliveredCleanupOneShot: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

private final class MainThreadObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool?

    var lastValue: Bool? {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func record(_ isMain: Bool) {
        lock.lock(); defer { lock.unlock() }
        value = isMain
    }
}
