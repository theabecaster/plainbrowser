import Foundation
@testable import Messages
import MessagesCore
import Testing

/// L2 Step C product property tests (`build/l2-design-plan.md` §4.2–4.4): drives the real
/// `CountdownEffectsRunner` + `CountdownEffects` + `CountdownEffectLock` against the deterministic
/// Step B fakes (`FakeNotificationCenter`, `FakeActivityKit`, `FakeRecordStore`, `FakeClock`,
/// `FakeFactsSource`), plus:
/// - The 6 mandatory R5 deterministic tests (plan §4.4)
/// - Lead ruling #4 pin (`scheduledReminderFiresOfflineAfterReboot`, G2)
/// - Seeded random walks over all 8 prefix seeds exercising delay, queue reordering, drops, crashes,
///   reboots, clock skew/wall jumps, sign-out/multi-account, sender phone, and multi-countdown
///   reminder budget (20) + card room (2).
@Suite(.timeLimit(.minutes(1))) struct CountdownEffectsPropertyTests {
    static let accountA = "acctA"
    static let accountB = "acctB"
    static let baseNowMs: UInt64 = 10_000_000
    private static let slowTestsEnabled = ProcessInfo.processInfo.environment["PLAIN_SLOW_TESTS"] == "1"

    // MARK: - Deterministic Helpers

    static func makeFold(
        key: String = "k1",
        conversationID: String = "c1",
        label: String = "I'm on",
        senderName: String = "Ana",
        isGroup: Bool = false,
        startServerMs: UInt64 = baseNowMs - 60_000,
        endServerMs: UInt64 = baseNowMs + 600_000,
        state: CountdownFoldSnapshot.State = .running,
        held: Bool = true,
        void: Bool = false,
        member: Bool = true,
        deleted: Bool = false,
        isMine: Bool = false,
        provisional: Bool = false,
        senderLeft: Bool = false,
        goingNames: [String] = ["Leo"],
        answer: CountdownAnswer? = .going,
        isHidden: Bool = false,
        isMuted: Bool = false,
        senderBlocked: Bool = false,
        isSuppressed: Bool = false,
        historyIncomplete: Bool = false
    ) -> CountdownFoldSnapshot {
        CountdownFoldSnapshot(
            key: key,
            conversationID: conversationID,
            messageID: "m-" + key,
            thread: "t-" + conversationID,
            title: isGroup ? "Game night" : senderName,
            senderName: senderName,
            senderAccountID: "s1",
            isGroup: isGroup,
            label: label,
            seq: 7,
            startServerMs: startServerMs,
            endServerMs: endServerMs,
            state: state,
            held: held,
            void: void,
            member: member,
            deleted: deleted,
            isMine: isMine,
            provisional: provisional,
            senderLeft: senderLeft,
            goingNames: goingNames,
            isHidden: isHidden,
            isMuted: isMuted,
            senderBlocked: senderBlocked,
            historyIncomplete: historyIncomplete,
            orderState: .synthetic(
                held: held,
                state: state,
                endServerMs: endServerMs,
                answer: isMine ? nil : answer,
                suppressed: isSuppressed
            )
        )
    }

    static func makeEnv(
        accountTag: String? = accountA,
        serverNowMs: UInt64 = baseNowMs,
        sampled: Bool = true,
        config: CountdownEffectsConfig = .default,
        folds: [CountdownFoldSnapshot] = [makeFold()]
    ) -> FakeCountdownEnvironment {
        let env = FakeCountdownEnvironment(
            accountTag: accountTag, serverNowMs: serverNowMs, sampled: sampled, config: config
        )
        for f in folds { env.facts.setFold(f) }
        return env
    }

    // MARK: - Mandatory R5 Deterministic Tests (Plan §4.4, Cases 1–6)

    /// Plan §4.4 #1: local card start suspended in `FakeActivityKit` -> Can't removes pending
    /// reminder immediately without lock (`13.7.firstRemoval`) and buffers in `waiting`
    /// (`R5.tapWaitsForStart`); a subsequent In queues behind Can't in FIFO order -> landing the
    /// start takes Can't first (`R5.cantEndsCardsFirst`) so `noCardAfterCant` holds at every step.
    @Test func r5LocalStartInFlightWaitsAndEnds() async throws {
        // Part A: Can't alone behind a suspended local card start.
        let env = Self.makeEnv()
        env.activityKit.deferCalls = true
        await env.runner.schedulePass()
        await env.activityKit.waitForQueuedCalls(atLeast: 1)

        #expect(env.notifications.pendingSnapshot().count == 1)
        #expect(await env.runner.isLocalStartInFlight(for: "k1") == true)

        await env.runner.handleCant(key: "k1")
        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(await env.runner.waitingTapCount(for: "k1") == 1)
        #expect(env.facts.localState(for: "k1").stopMark == false)
        #expect(env.rulesHit.contains(CountdownEffectsRule.cantFirstRemoval))
        #expect(env.rulesHit.contains(CountdownEffectsRule.tapWaitsForStart))

        env.activityKit.deferCalls = false
        #expect(env.activityKit.applyNextCall())
        await env.runner.waitUntilSettled()

        #expect(await env.runner.waitingTapCount(for: "k1") == 0)
        #expect(env.facts.localState(for: "k1").stopMark == true)
        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.recordStore.record(for: "k1") == nil)
        #expect(env.rulesHit.contains(CountdownEffectsRule.cantEndsCardsFirst))
        let recordedAnswers1 = env.facts.recordedAnswers.map { $0.answer }
        #expect(recordedAnswers1 == [.out])

        // Part B: Can't followed by In while local start is in flight drains in strict FIFO order.
        let env2 = Self.makeEnv()
        env2.activityKit.deferCalls = true
        await env2.runner.schedulePass()
        await env2.activityKit.waitForQueuedCalls(atLeast: 1)

        await env2.runner.handleCant(key: "k1")
        await env2.runner.handleAnswer(.going, for: "k1")
        #expect(await env2.runner.waitingTapCount(for: "k1") == 2)

        env2.activityKit.deferCalls = false
        #expect(env2.activityKit.applyNextCall())
        await env2.runner.waitUntilSettled()

        #expect(await env2.runner.waitingTapCount(for: "k1") == 0)
        let recordedAnswers2 = env2.facts.recordedAnswers.map { $0.answer }
        #expect(recordedAnswers2 == [.out, .going])
        #expect(env2.rulesHit.contains(CountdownEffectsRule.cantEndsCardsFirst))
        #expect(env2.facts.localState(for: "k1").stopMark == false)
        let replacement = try #require(env2.activityKit.liveSnapshot().first)
        #expect(replacement.id != "local-1")
    }

    /// Plan §4.4 #2: local card start returns after `stopMark` was durably written -> post-start
    /// check detects `13.4#8a` in `desired.ends` and chains `cardEnd` under the same effect lock.
    @Test func r5LocalStartPostCheckUndoesUnderStop() async {
        let env = Self.makeEnv()
        env.activityKit.deferCalls = true

        await env.runner.schedulePass()
        await env.activityKit.waitForQueuedCalls(atLeast: 1)

        env.facts.mutate { snap in
            var local = snap.localByKey["k1"] ?? CountdownLocalState()
            local.stopMark = true
            snap.localByKey["k1"] = local
        }

        env.activityKit.deferCalls = false
        #expect(env.activityKit.applyNextCall())
        await env.runner.waitUntilIdle()

        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.facts.localState(for: "k1").stopMark == true)
        #expect(env.facts.localState(for: "k1").endingCardIDs.isEmpty)
        #expect(env.rulesHit.contains(CountdownEffectsRule.cardWrongAccountOrStop))
    }

    /// Plan §4.4 #3: Can't settles -> late APNs push-to-start arrives (permitted to flash while
    /// `checked == false`) -> push wake runs one pass -> `cardEnd` (`13.4#8a`) is issued before
    /// the first pass finishes and the pushed card is gone after `applyNextCall()`.
    @Test func r5PushedCardAfterCantEndsAtFirstPass() async {
        let env = Self.makeEnv()
        await env.runner.runPassAndWait()
        await env.runner.handleCant(key: "k1")
        await env.runner.waitUntilSettled()
        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.facts.localState(for: "k1").stopMark == true)
        env.clearRulesHit()

        env.activityKit.deferEvents = true
        let pushed = env.activityKit.deliverPushToStart(
            accountTag: Self.accountA, key: "k1",
            content: CountdownCardContent(endServerMs: Self.baseNowMs + 600_000, zero: false, stamp: 10),
            staleWallMs: Self.baseNowMs + 600_000
        )
        let liveIDsAfterPush = env.activityKit.liveSnapshot().map { $0.id }
        #expect(liveIDsAfterPush == [pushed.id])

        env.activityKit.deferCalls = true
        await env.runner.handleActivityEvent(.started(pushed))
        await env.activityKit.waitForQueuedCalls(atLeast: 1)

        #expect(env.rulesHit.contains(CountdownEffectsRule.cardWrongAccountOrStop))
        env.activityKit.deferCalls = false
        #expect(env.activityKit.applyNextCall())
        await env.runner.waitUntilIdle()

        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.recordStore.record(for: "k1") == nil)
    }

    /// Plan §4.4 #4: armed reminder -> Can't issues lock-free first removal (`record: false`) ->
    /// process crashes before durable `stopMark` write -> relaunch `reconciled` sees `rem == .armed`
    /// + pending missing -> transitions to `.consumed` (`13.3#5`, R1b/G8) and never re-arms.
    @Test func r5CrashAfterCantFirstRemovalConsumesReminder() async {
        let env = Self.makeEnv()
        env.activityKit.deferCalls = true
        await env.runner.schedulePass()
        await env.activityKit.waitForQueuedCalls(atLeast: 1)

        #expect(env.notifications.pendingSnapshot().count == 1)
        #expect(env.facts.localState(for: "k1").rem == .armed)

        // Can't runs cantFirstRemoval(record: false) then buffers in memory-only waiting because
        // the local card start is in flight: pending is removed while durable rem stays .armed.
        await env.runner.handleCant(key: "k1")
        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.facts.localState(for: "k1").rem == .armed)
        #expect(env.facts.localState(for: "k1").stopMark == false)

        await env.simulateProcessCrash()
        _ = env.activityKit.calls.drop(at: 0)
        env.activityKit.deferCalls = false

        await env.runner.handleLaunch()
        await env.runner.waitUntilIdle()

        #expect(env.facts.localState(for: "k1").rem == .consumed)
        #expect(env.rulesHit.contains(CountdownEffectsRule.consumedReadback))
        #expect(env.notifications.pendingSnapshot().isEmpty)
    }

    /// Plan §4.4 #5: effect lock held by a stalled reminder add -> Can't hits `stopFastPathDeadlineMs`
    /// -> executes `stopStep(reach: .owned)` without the lock (`13.7.stopDeadline`), removing the
    /// in-flight add and ending live cards -> when the stalled add lands later (reordered past the
    /// removal), its post-add check sees `stopMark` (`13.3.stopMarkAfterAdd`) and removes it at once.
    @Test func r5StopFastPathDeadlineBypassesStalledLock() async {
        var fastConfig = CountdownEffectsConfig.default
        fastConfig.stopFastPathDeadlineMs = 20
        let fold = Self.makeFold()
        let env = Self.makeEnv(config: fastConfig, folds: [fold])

        let seeded = CountdownCardSnapshot(
            id: "local-seeded", key: "k1", accountTag: Self.accountA, isPushed: false,
            content: CountdownCardContent(endServerMs: fold.endServerMs, zero: false, stamp: 10_060),
            appliedStamp: 10_060, staleWallMs: fold.endServerMs
        )
        env.activityKit.seedCard(seeded)
        env.facts.setLocalState(
            CountdownLocalState(seenCardIDs: [seeded.id], seenBoot: 1, verifiedCardIDs: [seeded.id]),
            for: "k1"
        )

        env.notifications.deferCalls = true
        await env.runner.schedulePass()
        await env.notifications.waitForQueuedCalls(atLeast: 1)

        await env.runner.handleCant(key: "k1")

        #expect(env.rulesHit.contains(CountdownEffectsRule.stopDeadline))
        #expect(env.facts.localState(for: "k1").stopMark == true)
        #expect(env.facts.localState(for: "k1").stopRemoveOpen == false)
        #expect(env.activityKit.liveSnapshot().isEmpty)

        // Reorder removal before the stalled add so the add lands after the removal and must be
        // caught by the post-add check (`13.3.stopMarkAfterAdd`).
        #expect(env.notifications.queuedCallCount == 2)
        #expect(env.notifications.reorderCall(from: 1, to: 0))
        env.notifications.deferCalls = false
        #expect(env.notifications.applyNextCall())
        #expect(env.notifications.applyNextCall())
        await env.runner.waitUntilIdle()

        #expect(env.rulesHit.contains(CountdownEffectsRule.stopMarkAfterAdd))
        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.facts.localState(for: "k1").rem == .none)
    }

    /// Plan §4.4 #6: Can't ends card and holds `stopMark` -> newer In tap arrives and is accepted ->
    /// clears `stopMark` and re-enables local card start (and reminder if not already consumed).
    @Test func r5NewerInLiftsStop() async {
        // Subcase A: unfired reminder re-arms and local card starts after newer In.
        let env = Self.makeEnv()
        await env.runner.runPassAndWait()
        await env.runner.handleCant(key: "k1")
        await env.runner.waitUntilSettled()
        #expect(env.facts.localState(for: "k1").stopMark == true)
        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(env.facts.localState(for: "k1").rem == .none)

        await env.runner.handleAnswer(.going, for: "k1")
        await env.runner.waitUntilSettled()

        #expect(env.facts.localState(for: "k1").stopMark == false)
        #expect(env.activityKit.liveSnapshot().count == 1)
        #expect(env.notifications.pendingSnapshot().count == 1)
        #expect(env.facts.localState(for: "k1").rem == .armed)
        #expect(env.rulesHit.contains(CountdownEffectsRule.rearmed))

        // Subcase B: already-consumed reminder stays consumed when newer In lifts stop and restarts card.
        let env2 = Self.makeEnv()
        await env2.runner.runPassAndWait()
        let reqID = CountdownEffects.reminderID(accountTag: Self.accountA, key: "k1")
        #expect(env2.notifications.fire(id: reqID))
        await env2.runner.runPassAndWait()
        #expect(env2.facts.localState(for: "k1").rem == .consumed)

        await env2.runner.handleCant(key: "k1")
        await env2.runner.waitUntilSettled()
        #expect(env2.facts.localState(for: "k1").stopMark == true)
        #expect(env2.activityKit.liveSnapshot().isEmpty)

        await env2.runner.handleAnswer(.going, for: "k1")
        await env2.runner.waitUntilSettled()

        #expect(env2.facts.localState(for: "k1").stopMark == false)
        #expect(env2.activityKit.liveSnapshot().count == 1)
        #expect(env2.facts.localState(for: "k1").rem == .consumed)
        #expect(env2.notifications.pendingSnapshot().isEmpty)
    }

    // MARK: - Lead Ruling #4 Pin (G2 Unsampled Offline Reboot)

    /// Lead ruling 4 (2026-12-13): a reminder armed before a reboot, with no server sample after
    /// the reboot (`serverNowMs == nil`, G2), is NOT removed by any pass and still fires when the
    /// fake centre delivers it at its moment; and no new reminder add or Live Activity start
    /// happens until a server sample arrives.
    @Test func scheduledReminderFiresOfflineAfterReboot() async {
        let k1 = Self.makeFold(key: "k1", endServerMs: Self.baseNowMs + 600_000)
        let k2 = Self.makeFold(key: "k2", conversationID: "c2", endServerMs: Self.baseNowMs + 900_000)
        let env = Self.makeEnv(folds: [k1])
        await env.runner.runPassAndWait()

        let k1ID = CountdownEffects.reminderID(accountTag: Self.accountA, key: "k1")
        let pendingIDsBeforeReboot = env.notifications.pendingSnapshot().map { $0.id }
        #expect(pendingIDsBeforeReboot == [k1ID])
        #expect(env.activityKit.liveSnapshot().count == 1)
        #expect(env.facts.localState(for: "k1").rem == .armed)

        // Device reboots offline: live cards gone, clock unsampled (now == nil), k2 also present.
        await env.simulateProcessCrash()
        env.activityKit.reboot()
        env.clock.reboot()
        env.facts.setFold(k2)
        #expect(env.clock.sampledServerNowMs() == nil)
        #expect(env.activityKit.liveSnapshot().isEmpty)

        // Multiple passes while offline (now == nil) must keep k1's pending reminder and must not
        // add k2 or start any card.
        await env.runner.handleLaunch()
        await env.runner.waitUntilIdle()
        await env.runner.handleForeground()
        await env.runner.waitUntilIdle()
        await env.runner.handleDrained()
        await env.runner.waitUntilIdle()

        let pendingIDsWhileOffline = env.notifications.pendingSnapshot().map { $0.id }
        #expect(pendingIDsWhileOffline == [k1ID])
        #expect(env.facts.localState(for: "k1").rem == .armed)
        #expect(env.facts.localState(for: "k2").rem == .none)
        #expect(env.activityKit.liveSnapshot().isEmpty)
        #expect(await env.runner.scheduledBoundaryServerMs == nil)

        // Advance to k1's fire moment while still offline: the scheduled reminder fires.
        env.clock.advanceServer(byMs: 600_000)
        #expect(env.notifications.fire(id: k1ID))
        #expect(env.notifications.rings == 1)
        let deliveredKeysOffline = env.notifications.deliveredSnapshot().map { $0.key }
        #expect(deliveredKeysOffline == ["k1"])

        // Still offline: k1 reconciles to .consumed; k2 still cannot arm or start a card.
        await env.runner.handleDrained()
        await env.runner.waitUntilIdle()
        #expect(env.facts.localState(for: "k1").rem == .consumed)
        #expect(env.facts.localState(for: "k2").rem == .none)
        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.activityKit.liveSnapshot().isEmpty)

        // First server-time sample arrives: k2 now arms and starts its local card; k1 stays consumed.
        env.clock.sample(skewMs: 0)
        await env.runner.handleTimeChange()
        await env.runner.waitUntilIdle()

        let pendingKeysAfterSample = env.notifications.pendingSnapshot().map { $0.key }
        #expect(pendingKeysAfterSample == ["k2"])
        #expect(env.facts.localState(for: "k2").rem == .armed)
        let liveKeysAfterSample = env.activityKit.liveSnapshot().map { $0.key }
        #expect(liveKeysAfterSample == ["k2"])
        #expect(env.facts.localState(for: "k1").rem == .consumed)
    }

    /// Walk 17 regression (lead ruling 2026-12-13, `Effects.swift`, `Properties.swift`): a user
    /// who left a chat never keeps a live card for it. A push-to-start that arrives after
    /// `senderLeft` (whether the countdown is held or failed/unheld) ends at the first pass after
    /// launch or wake with rule `13.4#8left`, with no wait for a drain and no catch-up read.
    @Test func senderLeftPushStartEndsByHeldOrDrain() async {
        // Part A: held sender countdown after sender leaves + crash+launch -> push-to-start ends
        // immediately on the first pass (`13.4#8left`, winning over `13.4#7`).
        let heldFold = Self.makeFold(
            key: "k1", isMine: true, provisional: false, goingNames: [], answer: nil
        )
        let envHeld = Self.makeEnv(folds: [heldFold])
        await envHeld.runner.runPassAndWait()
        envHeld.facts.mutate { $0.foldsByKey["k1"]?.senderLeft = true }
        await envHeld.runner.handleLeave(keys: ["k1"])
        await envHeld.runner.waitUntilIdle()
        await envHeld.simulateProcessCrash()
        await envHeld.runner.handleLaunch()
        await envHeld.runner.waitUntilIdle()
        envHeld.clearRulesHit()

        let pushedHeld = envHeld.activityKit.deliverPushToStart(
            accountTag: Self.accountA, key: "k1",
            content: CountdownCardContent(endServerMs: Self.baseNowMs + 600_000, zero: false, stamp: 10),
            staleWallMs: Self.baseNowMs + 600_000
        )
        await envHeld.runner.handleActivityEvent(.started(pushedHeld))
        await envHeld.runner.waitUntilIdle()
        #expect(envHeld.activityKit.liveSnapshot().isEmpty)
        #expect(envHeld.rulesHit.contains(CountdownEffectsRule.cardConversationLeft))

        // Part B: failed/unheld sender countdown (`!held`) after sender leaves + crash -> iOS
        // starts the pushed card while Plain is dead; at the first pass after launch, Plain ends
        // it immediately with `13.4#8left` (no drain wait, no catch-up request).
        let provFold = Self.makeFold(
            key: "k1", isMine: true, provisional: true, goingNames: [], answer: nil
        )
        let envUnheld = Self.makeEnv(folds: [provFold])
        await envUnheld.runner.runPassAndWait()
        envUnheld.facts.mutate {
            $0.foldsByKey["k1"]?.held = false
            $0.foldsByKey["k1"]?.provisional = false
        }
        await envUnheld.runner.handleDrained(keys: ["k1"])
        await envUnheld.runner.waitUntilIdle()
        envUnheld.facts.mutate { $0.foldsByKey["k1"]?.senderLeft = true }
        await envUnheld.runner.handleLeave(keys: ["k1"])
        await envUnheld.runner.waitUntilIdle()
        await envUnheld.simulateProcessCrash()

        _ = envUnheld.activityKit.deliverPushToStart(
            accountTag: Self.accountA, key: "k1",
            content: CountdownCardContent(endServerMs: Self.baseNowMs + 600_000, zero: false, stamp: 11),
            staleWallMs: Self.baseNowMs + 600_000
        )
        let catchUpsBeforeLaunch = envUnheld.facts.catchUpRequests
        envUnheld.clearRulesHit()
        await envUnheld.runner.handleLaunch()
        await envUnheld.runner.waitUntilIdle()
        #expect(envUnheld.activityKit.liveSnapshot().isEmpty)
        #expect(envUnheld.rulesHit.contains(CountdownEffectsRule.cardConversationLeft))
        #expect(!envUnheld.rulesHit.contains(CountdownEffectsRule.cardUnmatchedEnded))
        #expect(envUnheld.facts.catchUpRequests == catchUpsBeforeLaunch)

        // Also when no fold exists at all (`fold == nil`), conversation-level `leftKeys` ends a
        // push-to-start at wake with `13.4#8left` and requests no catch-up.
        envUnheld.facts.mutate {
            $0.foldsByKey.removeValue(forKey: "k1")
            $0.leftKeys.insert("k1")
        }
        let catchUpsBeforeWake = envUnheld.facts.catchUpRequests
        envUnheld.clearRulesHit()
        let pushedNoFold = envUnheld.activityKit.deliverPushToStart(
            accountTag: Self.accountA, key: "k1",
            content: CountdownCardContent(endServerMs: Self.baseNowMs + 600_000, zero: false, stamp: 12),
            staleWallMs: Self.baseNowMs + 600_000
        )
        await envUnheld.runner.handleActivityEvent(.started(pushedNoFold))
        await envUnheld.runner.waitUntilIdle()
        #expect(envUnheld.activityKit.liveSnapshot().isEmpty)
        #expect(envUnheld.rulesHit.contains(CountdownEffectsRule.cardConversationLeft))
        #expect(!envUnheld.rulesHit.contains(CountdownEffectsRule.cardUnmatchedEnded))
        #expect(envUnheld.facts.catchUpRequests == catchUpsBeforeWake)
    }

    /// Deterministic pin for property walk `seed=0x50170004` walk 10 (`pushed-live`):
    /// bug — `FakeFactsSource` `nextLc` vs `CountdownIntakeJournal.nextLc` desync after a `.cut`
    /// append caused a subsequently sighted unmatched pushed card to record `seenLc` above the
    /// next full drain's allocated `fullReadLc`, stranding the card past Row 8 (`full_read_lc >= seenLc`).
    /// Replays the minimal trace: tap + drain advances `nextLc`, an unmatched pushed card is
    /// sighted, a sender `.cut` advances `journal.nextLc`, a second unmatched pushed card is
    /// sighted, and a post-sighting full queue drain must allocate `fullReadLc >= seenLc` and end
    /// both unmatched pushed cards via Row 8 (`13.4#8end`).
    @Test func walk10UnmatchedPushedCardAfterBlockCutEndsOnPostSightingFullDrain() async throws {
        let env = Self.makeEnv(folds: [Self.makeFold(key: "k1", answer: nil)])
        await env.runner.runPassAndWait()

        // 1. Tap + catch-up advances both snapshot `nextLc` and journal `nextLc`.
        await env.runner.handleAnswer(.going, for: "k1")
        await env.runner.waitUntilSettled()

        // 2. First unmatched pushed card sighted before the cut.
        let endMs = Self.baseNowMs + 500_000
        let push1 = env.activityKit.deliverPushToStart(
            accountTag: Self.accountA, key: "stray-ev-1",
            content: CountdownCardContent(endServerMs: endMs, zero: false, stamp: 101),
            staleWallMs: endMs
        )
        await env.runner.handleActivityEvent(.started(push1))
        await env.runner.waitUntilIdle()

        // 3. Sender block appends a `.cut` entry to the journal (walk 10 step 57).
        var blockedFold = try #require(env.facts.currentSnapshot().foldsByKey["k1"])
        blockedFold.senderBlocked = true
        env.facts.setFold(blockedFold)
        let cutEntry = await env.facts.appendJournalCut(
            accountTag: Self.accountA,
            scope: .sender,
            senderAccountID: blockedFold.senderAccountID,
            provisionalWallMs: env.clock.wallNowMs()
        )
        let resolvedCut = try #require(cutEntry)
        env.facts.setCut(key: "k1", cutLc: resolvedCut.lc)
        await env.runner.handleBlock(keys: ["k1"])
        await env.runner.waitUntilSettled()

        // 4. Second unmatched pushed card sighted after the cut (walk 10 step 60, `push-12`).
        let push2 = env.activityKit.deliverPushToStart(
            accountTag: Self.accountA, key: "stray-ev-2",
            content: CountdownCardContent(endServerMs: endMs, zero: false, stamp: 102),
            staleWallMs: endMs
        )
        await env.runner.handleActivityEvent(.started(push2))
        await env.runner.waitUntilIdle()

        let seenLc1 = try #require(env.facts.localState(for: "stray-ev-1").seenLcByCardID[push1.id])
        let seenLc2 = try #require(env.facts.localState(for: "stray-ev-2").seenLcByCardID[push2.id])
        #expect(seenLc2 > seenLc1)

        // 5. Post-sighting full queue drain must allocate `fullReadLc >= seenLc2` and end both cards.
        let drainLc = await env.facts.completeFullQueueDrain()
        #expect(drainLc >= seenLc2)
        await env.runner.handleDrained()
        await env.runner.waitUntilSettled()

        let remainingLive = env.activityKit.liveSnapshot()
        #expect(remainingLive.isEmpty)
        let finalSnap = await env.facts.snapshot()
        #expect(finalSnap.fullReadLc >= seenLc2)
        let hitUnmatchedEnd = env.rulesHit.contains(CountdownEffectsRule.cardUnmatchedEnded)
        #expect(hitUnmatchedEnd)
        await env.runner.stop()
    }
}

// MARK: - Seeded Random Walks Over All 8 Plan §4.3 Seeds

/// The 8 plan §4.3 seeds' random walks, each its own test case with its own time limit of two
/// minutes (a suite of its own: a suite's limit would cap them at its one). Alone a seed takes a
/// few seconds; in full runs on loaded Macs (nice 10, every suite in parallel) three seeds went
/// past one minute (stress run 6 of 6, 2026-12-16), and a cut-off walk proves nothing.
@Suite struct CountdownEffectsPropertyWalkTests {
    private static let slowTestsEnabled = ProcessInfo.processInfo.environment["PLAIN_SLOW_TESTS"] == "1"

    struct WalkSeed: Sendable, CustomTestStringConvertible {
        let name: String
        fileprivate let kind: WalkSeedKind
        let walks: Int
        let steps: Int
        let rng: UInt64
        var testDescription: String { name }
    }

    /// The 8 plan §4.3 seeds, each its own test case with its own time limit: one walk of all 8
    /// went over a single 60 s limit on loaded Macs (63 and 66 s in full runs, 8 s alone), and the
    /// cancelled walk then reported invariants it had not broken.
    static let walkSeeds: [WalkSeed] = {
        let scale = slowTestsEnabled ? 5 : 1
        return [
            WalkSeed(name: "start", kind: .start, walks: 24 * scale, steps: 60, rng: 0x5017_0001),
            WalkSeed(name: "held", kind: .held, walks: 24 * scale, steps: 60, rng: 0x5017_0002),
            WalkSeed(name: "in-armed", kind: .inArmed, walks: 24 * scale, steps: 60, rng: 0x5017_0003),
            WalkSeed(name: "pushed-live", kind: .pushedLive, walks: 24 * scale, steps: 60, rng: 0x5017_0004),
            WalkSeed(name: "hidden", kind: .hidden, walks: 24 * scale, steps: 60, rng: 0x5017_0005),
            WalkSeed(name: "sender", kind: .sender, walks: 20 * scale, steps: 50, rng: 0x5017_0006),
            WalkSeed(name: "multi-budget", kind: .multiBudget, walks: 10 * scale, steps: 35, rng: 0x5017_0007),
            WalkSeed(name: "multi-room", kind: .multiRoom, walks: 16 * scale, steps: 50, rng: 0x5017_0008),
        ]
    }()

    @Test(
        "seeded random walks over CountdownEffectsRunner preserve all L2 always, quiescent, eventual, and multi-countdown properties",
        .timeLimit(.minutes(2)),
        arguments: walkSeeds
    )
    func seededPropertyWalks(_ spec: WalkSeed) async {
        var totalWalks = 0
        var totalSteps = 0
        var totalStates = 0
        var totalQuiescent = 0
        let tag = "[\(spec.name)] seed=0x\(String(spec.rng, radix: 16))"
        // A walk the time limit cancels is cut off, never a broken invariant: a cancelled task's
        // waits return early, so the states it then reads prove nothing.
        func failure(_ at: String, _ err: String, _ trace: [String]) {
            if Task.isCancelled {
                Issue.record("\(tag) \(at): cut off by the time limit (\(totalWalks) walks, \(totalSteps) steps done)")
            } else {
                Issue.record("\(tag) \(at) \(err)\ntrace: \(trace.joined(separator: " | "))")
            }
        }
        func cutOff(_ at: String) -> Bool {
            guard Task.isCancelled else { return false }
            Issue.record("\(tag) \(at): cut off by the time limit (\(totalWalks) walks, \(totalSteps) steps done)")
            return true
        }

        var rng = SplitMix64(state: spec.rng)
        for walkIdx in 0..<spec.walks {
            if cutOff("walk=\(walkIdx)") { return }
            totalWalks += 1
            var driver = await PropertyWalkDriver.make(seed: spec.kind)
            var trace: [String] = ["seed:\(spec.name)"]

            totalStates += 1
            if let err = await driver.checkAlways(step: 0, trace: trace) {
                failure("walk=\(walkIdx) step=0", "ALWAYS FAIL: \(err)", trace)
                return
            }

            for step in 1...spec.steps {
                if cutOff("walk=\(walkIdx) step=\(step)") { return }
                let desc = await driver.randomStep(rng: &rng)
                trace.append(desc)
                totalSteps += 1
                totalStates += 1

                if let err = await driver.checkAlways(step: step, trace: trace) {
                    failure("walk=\(walkIdx) step=\(step)", "ALWAYS FAIL: \(err)", trace)
                    return
                }
                if await driver.isQuiescent() {
                    totalQuiescent += 1
                    if let err = await driver.checkQuiescent() {
                        failure("walk=\(walkIdx) step=\(step)", "QUIESCENT FAIL: \(err)", trace)
                        return
                    }
                }
                if step.isMultiple(of: 25) {
                    totalStates += 1
                    if let err = await driver.settleAndCheckEventual() {
                        failure("walk=\(walkIdx) step=\(step)", "MID-SETTLE FAIL: \(err)", trace)
                        return
                    }
                }
            }

            totalStates += 1
            if let err = await driver.settleAndCheckEventual() {
                failure("walk=\(walkIdx)", "FINAL SETTLE FAIL: \(err)", trace)
                return
            }
            await driver.env.runner.stop()
        }

        print(
            "CountdownEffectsPropertyTests (\(Self.slowTestsEnabled ? "slow" : "tier1")) \(spec.name): "
                + "\(totalWalks) walks, \(totalSteps) steps, \(totalStates) states, \(totalQuiescent) quiescent checks"
        )
        #expect(totalWalks == spec.walks && totalSteps == spec.walks * spec.steps && totalStates > 0)
        #expect(totalQuiescent > 0)
    }
}

// MARK: - Deterministic PRNG & Walk Seed Kinds

private struct SplitMix64: Sendable {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func below(_ n: Int) -> Int { Int(next() % UInt64(n)) }
}

private enum WalkSeedKind: Sendable {
    case start, held, inArmed, pushedLive, hidden, sender, multiBudget, multiRoom
}

// MARK: - Property Walk Driver & Independent Oracle

private struct PropertyWalkDriver {
    struct ServerContentKey: Hashable { var endServerMs: UInt64; var zero: Bool }
    struct AccountKey: Hashable { var account: String; var key: String }

    let kind: WalkSeedKind
    let env: FakeCountdownEnvironment
    var keys: [String]
    var serverStamp: Int64 = 100

    // Per-account persistent state simulating `CountdownAccountEffectsStore` + DB across sign-out (G12).
    var savedFoldsByAccount: [String: [String: CountdownFoldSnapshot]] = [:]
    var persistedConsumed: [String: Set<String>] = [:]
    var persistedGoneBoot: [String: [String: Int64]] = [:]

    // Independent test oracle (ghost facts outside product code).
    var lastSampledNow: UInt64?
    var lastSampledBoot: Int64
    var ringsByAcctKey: [AccountKey: Int] = [:]
    var lateRemovalRings: [AccountKey: Int] = [:]
    var orphanRings: [AccountKey: Int] = [:]
    var everConsumed: Set<AccountKey> = []
    var consumeCauseSeen: [AccountKey: Set<String>] = [:]
    var uncheckedPendingIDs: Set<String> = []
    var diedOwingPendingIDs: Set<String> = []
    var badRing: String?
    var stopActive: [AccountKey: Bool] = [:]
    var pushedAfterStopUnchecked: Set<String> = []
    var localCardAfterStop: String?
    var publishedServerContents: [String: Set<ServerContentKey>] = [:]
    var unmatchedSeenLc: [String: (key: String, seenLc: Int64)] = [:]
    var unmatchedEndedEarly: String?
    var tapRevExpected: [String: (rev: Int, cards: Set<String>)] = [:]
    var badTap: String?
    var hideResidualKeys: Set<String> = []
    var extensionsUsed: [String: Int] = [:]
    var senderBlockedR = false
    var serverFailed = false

    static func make(seed: WalkSeedKind) async -> PropertyWalkDriver {
        var cfg = CountdownEffectsConfig.default
        cfg.stopFastPathDeadlineMs = 15

        let env: FakeCountdownEnvironment
        let keys: [String]
        switch seed {
        case .start:
            env = CountdownEffectsPropertyTests.makeEnv(sampled: false, config: cfg, folds: [])
            keys = ["k1"]
        case .held:
            let f = CountdownEffectsPropertyTests.makeFold(key: "k1", answer: nil)
            env = CountdownEffectsPropertyTests.makeEnv(config: cfg, folds: [f])
            keys = ["k1"]
        case .inArmed:
            let f = CountdownEffectsPropertyTests.makeFold(key: "k1", answer: .going)
            env = CountdownEffectsPropertyTests.makeEnv(config: cfg, folds: [f])
            keys = ["k1"]
        case .pushedLive:
            let f = CountdownEffectsPropertyTests.makeFold(key: "k1", answer: nil)
            env = CountdownEffectsPropertyTests.makeEnv(config: cfg, folds: [f])
            keys = ["k1"]
        case .hidden:
            let f = CountdownEffectsPropertyTests.makeFold(key: "k1", answer: .going, isHidden: true)
            env = CountdownEffectsPropertyTests.makeEnv(config: cfg, folds: [f])
            keys = ["k1"]
        case .sender:
            let f = CountdownEffectsPropertyTests.makeFold(
                key: "k1", isMine: true, provisional: true, goingNames: [], answer: nil
            )
            env = CountdownEffectsPropertyTests.makeEnv(config: cfg, folds: [f])
            keys = ["k1"]
        case .multiBudget:
            var folds: [CountdownFoldSnapshot] = []
            var ks: [String] = []
            for i in 0..<22 {
                let k = String(format: "k%02d", i)
                ks.append(k)
                folds.append(CountdownEffectsPropertyTests.makeFold(
                    key: k, conversationID: "c\(i)",
                    endServerMs: CountdownEffectsPropertyTests.baseNowMs + UInt64((120 + i * 20) * 1_000),
                    answer: .going
                ))
            }
            env = CountdownEffectsPropertyTests.makeEnv(config: cfg, folds: folds)
            keys = ks
        case .multiRoom:
            let folds = [
                CountdownEffectsPropertyTests.makeFold(
                    key: "k1", conversationID: "c1",
                    endServerMs: CountdownEffectsPropertyTests.baseNowMs + 300_000, answer: .going
                ),
                CountdownEffectsPropertyTests.makeFold(
                    key: "k2", conversationID: "c2",
                    endServerMs: CountdownEffectsPropertyTests.baseNowMs + 600_000, answer: .going
                ),
                CountdownEffectsPropertyTests.makeFold(
                    key: "k3", conversationID: "c3",
                    endServerMs: CountdownEffectsPropertyTests.baseNowMs + 900_000, answer: .going
                ),
            ]
            env = CountdownEffectsPropertyTests.makeEnv(config: cfg, folds: folds)
            keys = ["k1", "k2", "k3"]
        }

        var driver = PropertyWalkDriver(
            kind: seed, env: env, keys: keys,
            lastSampledNow: env.clock.sampledServerNowMs(),
            lastSampledBoot: env.clock.bootSession
        )

        // Seed-specific initial effects.
        switch seed {
        case .start, .held:
            break
        case .inArmed, .hidden, .sender, .multiBudget:
            await env.runner.runPassAndWait()
        case .pushedLive:
            let end = CountdownEffectsPropertyTests.baseNowMs + 600_000
            let content = CountdownCardContent(endServerMs: end, zero: false, stamp: driver.nextStamp())
            driver.publishedServerContents["k1", default: []].insert(.init(endServerMs: end, zero: false))
            let c = env.activityKit.deliverPushToStart(
                accountTag: CountdownEffectsPropertyTests.accountA, key: "k1", content: content, staleWallMs: end
            )
            await env.runner.handleActivityEvent(.started(c))
            await env.runner.waitUntilIdle()
        case .multiRoom:
            await env.runner.runPassAndWait()
            // Add a pushed card on k3 so 2 local + 1 pushed collide over room 2.
            let end = CountdownEffectsPropertyTests.baseNowMs + 900_000
            let content = CountdownCardContent(endServerMs: end, zero: false, stamp: driver.nextStamp())
            driver.publishedServerContents["k3", default: []].insert(.init(endServerMs: end, zero: false))
            let c = env.activityKit.deliverPushToStart(
                accountTag: CountdownEffectsPropertyTests.accountA, key: "k3", content: content, staleWallMs: end
            )
            await env.runner.handleActivityEvent(.started(c))
            await env.runner.waitUntilIdle()
        }
        driver.syncOracleAfterPass()
        return driver
    }

    mutating func nextStamp() -> Int64 {
        serverStamp += 1
        return serverStamp
    }

    // MARK: - Random Step Execution

    mutating func randomStep(rng: inout SplitMix64) async -> String {
        let snap = env.facts.currentSnapshot()
        let key = keys[rng.below(keys.count)]
        let choice = rng.below(100)

        // 0..11: Advance server clock (with occasional boundary jumps).
        if choice < 12 {
            let deltas: [UInt64] = [15_000, 60_000, 180_000, 300_000]
            let delta = deltas[rng.below(deltas.count)]
            env.clock.advanceServer(byMs: delta)
            recordPastFireOrGraceCauses()
            await env.runner.handleBoundary()
            await env.runner.waitUntilIdle()
            syncOracleAfterPass()
            return "tick(+\(delta / 1_000)s)"
        }

        // 12..19: Server-side fold changes (extend, cancel, unsend, replace, or sender accept/fail/goingNames).
        if choice < 20 {
            if kind == .sender, let f = snap.foldsByKey[key], f.isMine {
                let sub = rng.below(5)
                if sub == 0 && f.provisional {
                    env.facts.mutate { $0.foldsByKey[key]?.provisional = false }
                    await env.runner.handleDrained(keys: [key]); await env.runner.waitUntilIdle(); syncOracleAfterPass()
                    return "sender.accept(\(key))"
                } else if sub == 1 && f.provisional {
                    serverFailed = true
                    env.facts.mutate { $0.foldsByKey[key]?.held = false; $0.foldsByKey[key]?.provisional = false }
                    await env.runner.handleDrained(keys: [key]); await env.runner.waitUntilIdle(); syncOracleAfterPass()
                    return "sender.fail(\(key))"
                } else if sub == 2 && !f.senderLeft {
                    env.facts.mutate { $0.foldsByKey[key]?.senderLeft = true }
                    await env.runner.handleLeave(keys: [key]); await env.runner.waitUntilIdle(); syncOracleAfterPass()
                    return "sender.leave(\(key))"
                } else if sub == 3 {
                    senderBlockedR.toggle()
                    env.facts.mutate { $0.foldsByKey[key]?.goingNames = senderBlockedR ? [] : ["Leo"] }
                    await env.runner.handleDrained(keys: [key]); await env.runner.waitUntilIdle(); syncOracleAfterPass()
                    return "sender.blockR(\(senderBlockedR))"
                } else {
                    let names: [[String]] = [[], ["Leo"], ["Ana", "Leo"]]
                    let picked = names[rng.below(names.count)]
                    env.facts.mutate { $0.foldsByKey[key]?.goingNames = senderBlockedR ? [] : picked }
                    await env.runner.handleDrained(keys: [key]); await env.runner.waitUntilIdle(); syncOracleAfterPass()
                    return "sender.names(\(picked.count))"
                }
            }
            if snap.foldsByKey[key] == nil, snap.signedInAccountTag != nil {
                let now = env.clock.sampledServerNowMs() ?? CountdownEffectsPropertyTests.baseNowMs
                let f = CountdownEffectsPropertyTests.makeFold(
                    key: key, endServerMs: now + 600_000, answer: nil
                )
                env.facts.setFold(f)
                await env.runner.handleDrained(keys: [key]); await env.runner.waitUntilIdle(); syncOracleAfterPass()
                return "deliverCountdown(\(key))"
            }
            guard var f = snap.foldsByKey[key], f.held else {
                await env.runner.runPassAndWait(); syncOracleAfterPass()
                return "pass"
            }
            let change = rng.below(4)
            let beforeEnd = env.clock.sampledServerNowMs().map { $0 < f.endServerMs } ?? true
            if change == 0, f.state == .running, beforeEnd, (extensionsUsed[key] ?? 0) < 2 {
                extensionsUsed[key, default: 0] += 1
                f.endServerMs += 300_000
                env.facts.setFold(f)
                // Only publish to channel half the time to also exercise L7/L8 modified-sender divergence.
                if rng.below(2) == 0 {
                    let content = CountdownCardContent(endServerMs: f.endServerMs, zero: false, stamp: nextStamp())
                    publishedServerContents[key, default: []].insert(.init(endServerMs: f.endServerMs, zero: false))
                    env.activityKit.deliverChannelContent(key: key, content: content, staleWallMs: f.endServerMs)
                }
                await env.runner.handleDrained(keys: [key]); await env.runner.waitUntilIdle(); syncOracleAfterPass()
                return "extend(\(key))"
            } else if change == 1, f.state == .running, beforeEnd {
                f.state = .cancelled
                env.facts.setFold(f)
                await env.runner.handleDrained(keys: [key]); await env.runner.waitUntilIdle(); syncOracleAfterPass()
                return "cancel(\(key))"
            } else if change == 2, f.state == .running {
                f.state = .unsent
                env.facts.setFold(f)
                await env.runner.handleDrained(keys: [key]); await env.runner.waitUntilIdle(); syncOracleAfterPass()
                return "unsend(\(key))"
            } else if change == 3, f.state == .running, beforeEnd {
                f.state = .replaced
                env.facts.setFold(f)
                await env.runner.handleDrained(keys: [key]); await env.runner.waitUntilIdle(); syncOracleAfterPass()
                return "replace(\(key))"
            }
        }

        // 20..35: User answer taps (In, Late, Can't, plain reaction nil) from app or delivered row.
        if choice < 36, let acct = snap.signedInAccountTag {
            let answers: [CountdownAnswer?] = [.going, .late, .out, nil]
            let ans = answers[rng.below(answers.count)]
            let hasRow = env.notifications.deliveredSnapshot().contains { $0.key == key }
            let fromRow = hasRow && ans != nil && rng.below(2) == 0
            let hadCards = Set(env.activityKit.liveSnapshot().filter { $0.key == key && $0.accountTag == acct }.map(\.id))
            let beforeLocal = env.facts.localState(for: key)
            let beforeFold = snap.foldsByKey[key]
            recordPastFireOrGraceCauses()

            if ans == .out {
                if hasRow || fromRow {
                    consumeCauseSeen[AccountKey(account: acct, key: key), default: []].insert("fired")
                }
                await env.runner.handleCant(key: key, fromRow: fromRow)
                await env.runner.waitUntilSettled()
                let afterLocal = env.facts.localState(for: key)
                stopActive[AccountKey(account: acct, key: key)] = afterLocal.stopMark
                syncOracleAfterPass()
                return "tap(\(key), cant, row:\(fromRow))"
            } else {
                await env.runner.handleAnswer(ans, for: key, fromRow: fromRow)
                await env.runner.waitUntilSettled()
                let afterLocal = env.facts.localState(for: key)
                stopActive[AccountKey(account: acct, key: key)] = afterLocal.stopMark
                if snap.signOutOpenForAccountTag == nil,
                   let f = beforeFold, f.held, f.state == .running, !f.isMine, !f.void, !f.senderBlocked,
                   f.member, !f.deleted, !f.historyIncomplete,
                   (env.clock.sampledServerNowMs().map { $0 < f.endServerMs } ?? true),
                   let rec = env.recordStore.record(for: key), !hadCards.isEmpty {
                    if rec.selection != ans {
                        badTap = "record selection \(String(describing: rec.selection)) != tapped \(String(describing: ans)) for \(key)"
                    }
                    tapRevExpected[key] = (rev: rec.rev, cards: hadCards)
                }
                _ = beforeLocal
                syncOracleAfterPass()
                return "tap(\(key), \(ans.map(\.rawValue) ?? "none"), row:\(fromRow))"
            }
        }

        // 36..44: Notification center events (fire, delayed ring reveal, dropPending, dueWindow).
        if choice < 45 {
            let pending = env.notifications.pendingSnapshot()
            let hiddenRings = env.notifications.hiddenRingsSnapshot()
            if !hiddenRings.isEmpty && rng.below(2) == 0 {
                let n = env.notifications.revealDelayedRings()
                await env.runner.handleDrained(); await env.runner.waitUntilIdle(); syncOracleAfterPass()
                return "revealRings(\(n))"
            }
            if !pending.isEmpty {
                let req = pending[rng.below(pending.count)]
                let sub = rng.below(3)
                if sub == 0 {
                    let delayed = rng.below(3) == 0
                    env.notifications.delayListShowingRing = delayed
                    await firePendingWithOracle(req)
                    env.notifications.delayListShowingRing = false
                    await env.runner.handleDrained(keys: [req.key]); await env.runner.waitUntilIdle(); syncOracleAfterPass()
                    return "fire(\(req.key), delayed:\(delayed))"
                } else if sub == 1 {
                    let acct = req.accountTag ?? snap.signedInAccountTag ?? CountdownEffectsPropertyTests.accountA
                    consumeCauseSeen[AccountKey(account: acct, key: req.key), default: []].insert("dropped")
                    _ = env.notifications.dropPending(id: req.id)
                    await env.runner.handleDrained(keys: [req.key]); await env.runner.waitUntilIdle(); syncOracleAfterPass()
                    return "dropPending(\(req.key))"
                } else {
                    env.notifications.setDueOpen(id: req.id, true)
                    await env.runner.handleBoundary(); await env.runner.waitUntilIdle(); syncOracleAfterPass()
                    return "dueWindow(\(req.key))"
                }
            }
        }

        // 45..55: ActivityKit events (push-to-start, unmatched/stray push, channel content, swipe, event reorder/drop).
        if choice < 56 {
            let sub = rng.below(5)
            let acct = snap.signedInAccountTag ?? CountdownEffectsPropertyTests.accountA
            if sub == 0, await env.activityKit.areActivitiesEnabled() {
                // Push-to-start (either for an existing key or an unmatched stray key).
                let isStray = rng.below(3) == 0
                let targetKey = isStray ? "stray-key" : key
                let end = snap.foldsByKey[targetKey]?.endServerMs ?? (CountdownEffectsPropertyTests.baseNowMs + 600_000)
                let content = CountdownCardContent(endServerMs: end, zero: false, stamp: nextStamp())
                publishedServerContents[targetKey, default: []].insert(.init(endServerMs: end, zero: false))
                let pushed = env.activityKit.deliverPushToStart(accountTag: acct, key: targetKey, content: content, staleWallMs: end)
                if stopActive[AccountKey(account: acct, key: targetKey)] == true {
                    pushedAfterStopUnchecked.insert(pushed.id)
                }
                await env.runner.handleActivityEvent(.started(pushed))
                await env.runner.waitUntilIdle()
                syncOracleAfterPass()
                return "pushStart(\(targetKey), stray:\(isStray))"
            } else if sub == 1 {
                // Channel content update (zero or end) on a live pushed card.
                let pushedCards = env.activityKit.liveSnapshot().filter(\.isPushed)
                if let c = pushedCards.first {
                    let isEnd = rng.below(3) == 0
                    let content = CountdownCardContent(endServerMs: c.content.endServerMs, zero: true, stamp: nextStamp())
                    publishedServerContents[c.key, default: []].insert(.init(endServerMs: content.endServerMs, zero: true))
                    env.activityKit.deliverChannelContent(key: c.key, content: content, staleWallMs: c.content.endServerMs, end: isEnd)
                    if isEnd { unmatchedSeenLc.removeValue(forKey: c.id) }
                    await env.runner.handleDrained(keys: [c.key]); await env.runner.waitUntilIdle(); syncOracleAfterPass()
                    return "channelContent(\(c.key), end:\(isEnd))"
                }
            } else if sub == 2 {
                // Swipe a live card.
                let live = env.activityKit.liveSnapshot()
                if !live.isEmpty {
                    let c = live[rng.below(live.count)]
                    unmatchedSeenLc.removeValue(forKey: c.id)
                    _ = env.activityKit.swipe(cardID: c.id)
                    await env.runner.handleActivityEvent(.stateChanged(cardID: c.id, key: c.key, dismissedOrEnded: true))
                    await env.runner.waitUntilIdle()
                    syncOracleAfterPass()
                    return "swipe(\(c.id))"
                }
            } else if sub == 3, await env.activityKit.areActivitiesEnabled() {
                // Reorder + drop buffered ActivityKit events, then deliver remaining.
                env.activityKit.deferEvents = true
                let end = CountdownEffectsPropertyTests.baseNowMs + 500_000
                let s1 = nextStamp()
                let s2 = nextStamp()
                let k1 = "stray-ev-\(s1)"
                let k2 = "stray-ev-\(s2)"
                let c1 = env.activityKit.deliverPushToStart(
                    accountTag: acct, key: k1,
                    content: CountdownCardContent(endServerMs: end, zero: false, stamp: s1), staleWallMs: end
                )
                let c2 = env.activityKit.deliverPushToStart(
                    accountTag: acct, key: k2,
                    content: CountdownCardContent(endServerMs: end, zero: false, stamp: s2), staleWallMs: end
                )
                publishedServerContents[k1, default: []].insert(.init(endServerMs: end, zero: false))
                publishedServerContents[k2, default: []].insert(.init(endServerMs: end, zero: false))
                _ = env.activityKit.reorderEvent(from: 1, to: 0)
                env.activityKit.dropNextEvent = true
                _ = env.activityKit.deliverNextEvent() // dropped
                env.activityKit.deferEvents = false
                env.activityKit.deliverAllEvents()
                // A launch / drain catches up even after a dropped ActivityKit event.
                await env.runner.handleActivityEvent(.started(c1))
                await env.runner.handleActivityEvent(.started(c2))
                await env.runner.waitUntilIdle()
                syncOracleAfterPass()
                return "reorderDropEvents"
            } else {
                // Complete a full queue drain (qualifies unmatched pushed cards under row 8).
                await env.facts.completeFullQueueDrain()
                await env.runner.handleDrained(); await env.runner.waitUntilIdle(); syncOracleAfterPass()
                return "fullDrain"
            }
        }

        // 56..68: Deferred-queue fault injection (delay, reorder within one queue, drop, crash with orphan calls).
        if choice < 69 {
            return await runDeferredFaultInterleaving(key: key, rng: &rng)
        }

        // 69..79: Clock & lifecycle (sample with skew, wallJump, reboot, crash+relaunch, foreground/background).
        if choice < 80 {
            let sub = rng.below(5)
            if sub == 0 {
                let skews: [Int64] = [-5_000, 0, 5_000, 30_000]
                let skew = skews[rng.below(skews.count)]
                env.clock.sample(skewMs: skew)
                recordPastFireOrGraceCauses()
                await env.runner.handleTimeChange(); await env.runner.waitUntilIdle(); syncOracleAfterPass()
                return "sample(\(skew)ms)"
            } else if sub == 1 {
                let jumps: [Int64] = [-30_000, 30_000, 90_000]
                let jump = jumps[rng.below(jumps.count)]
                env.clock.jumpWall(byMs: jump)
                await env.runner.handleTimeChange(); await env.runner.waitUntilIdle(); syncOracleAfterPass()
                return "wallJump(\(jump)ms)"
            } else if sub == 2 {
                // Reboot: cards end, clock resets to unsampled, boot increments.
                await env.simulateProcessCrash()
                env.activityKit.reboot()
                env.clock.reboot()
                unmatchedSeenLc.removeAll()
                pushedAfterStopUnchecked.removeAll()
                lastSampledNow = nil
                lastSampledBoot = env.clock.bootSession
                await env.runner.handleLaunch(); await env.runner.waitUntilIdle()
                syncOracleAfterPass()
                return "reboot"
            } else if sub == 3 {
                // Process crash + relaunch.
                markDiedOwingIfNeeded()
                await env.simulateProcessCrash()
                await env.runner.handleLaunch(); await env.runner.waitUntilIdle()
                syncOracleAfterPass()
                return "crash+launch"
            } else {
                let fg = !snap.isForeground
                env.facts.mutate { $0.isForeground = fg }
                if fg {
                    await env.runner.handleForeground()
                } else {
                    await env.runner.handleDrained()
                }
                await env.runner.waitUntilIdle()
                syncOracleAfterPass()
                return fg ? "foreground" : "background"
            }
        }

        // 80..91: Account / chat / privacy controls (hide, unhide, mute, block, unblock, leave, rejoin, deleteConv, chatOpen, signOut/signIn).
        if choice < 92 {
            let sub = rng.below(8)
            if sub == 0, var f = snap.foldsByKey[key] {
                f.isHidden.toggle()
                env.facts.setFold(f)
                await env.runner.handleHide(key: key); await env.runner.waitUntilIdle(); syncOracleAfterPass()
                return f.isHidden ? "hide(\(key))" : "unhide(\(key))"
            } else if sub == 1, var f = snap.foldsByKey[key] {
                f.isMuted.toggle()
                env.facts.setFold(f)
                await env.runner.handleDrained(keys: [key]); await env.runner.waitUntilIdle(); syncOracleAfterPass()
                return "mute(\(key),\(f.isMuted))"
            } else if sub == 2, var f = snap.foldsByKey[key] {
                f.senderBlocked.toggle()
                env.facts.setFold(f)
                if f.senderBlocked, let tag = snap.signedInAccountTag {
                    if let entry = await env.facts.appendJournalCut(
                        accountTag: tag, scope: .sender, senderAccountID: f.senderAccountID,
                        provisionalWallMs: env.clock.wallNowMs()
                    ) {
                        env.facts.setCut(key: key, cutLc: entry.lc)
                    }
                }
                await env.runner.handleBlock(keys: [key]); await env.runner.waitUntilSettled(); syncOracleAfterPass()
                return f.senderBlocked ? "block(\(key))" : "unblock(\(key))"
            } else if sub == 3, var f = snap.foldsByKey[key] {
                f.member.toggle()
                env.facts.setFold(f)
                if !f.member, let tag = snap.signedInAccountTag {
                    if let entry = await env.facts.appendJournalCut(
                        accountTag: tag, scope: .chat, conversationServerID: f.conversationID,
                        provisionalWallMs: env.clock.wallNowMs()
                    ) {
                        env.facts.setCut(key: key, cutLc: entry.lc)
                    }
                }
                await env.runner.handleLeave(keys: [key]); await env.runner.waitUntilSettled(); syncOracleAfterPass()
                return f.member ? "rejoin(\(key))" : "leave(\(key))"
            } else if sub == 4, var f = snap.foldsByKey[key], !f.deleted {
                f.deleted = true
                env.facts.setFold(f)
                await env.runner.handleDeleteConversation(keys: [key]); await env.runner.waitUntilIdle(); syncOracleAfterPass()
                return "deleteConv(\(key))"
            } else if sub == 5, let f = snap.foldsByKey[key] {
                await env.runner.handleChatOpen(conversationID: f.conversationID)
                await env.runner.waitUntilIdle(); syncOracleAfterPass()
                return "chatOpen(\(key))"
            } else if sub == 6 {
                // Sign out or sign back in (same account A or alternate account B).
                if let tag = snap.signedInAccountTag {
                    recordPastFireOrGraceCauses()
                    savedFoldsByAccount[tag] = snap.foldsByKey
                    await env.runner.handleSignOut(accountTag: tag)
                    await env.runner.waitUntilIdle()
                    let postSnap = env.facts.currentSnapshot()
                    for (k, loc) in postSnap.localByKey {
                        if loc.rem == .consumed {
                            persistedConsumed[tag, default: []].insert(k)
                            everConsumed.insert(AccountKey(account: tag, key: k))
                        }
                        if let gb = loc.goneBoot { persistedGoneBoot[tag, default: [:]][k] = gb }
                    }
                    env.facts.mutate { s in s.foldsByKey = [:]; s.localByKey = [:]; s.leftKeys = [] }
                    env.facts.resetAccountOrderState(from: [:])
                    stopActive = stopActive.filter { $0.key.account != tag }
                    unmatchedSeenLc.removeAll()
                    pushedAfterStopUnchecked.removeAll()
                    syncOracleAfterPass()
                    return "signOut(\(tag))"
                } else {
                    let target = rng.below(3) == 0 ? CountdownEffectsPropertyTests.accountB : CountdownEffectsPropertyTests.accountA
                    let restoredFolds = savedFoldsByAccount[target] ?? [:]
                    let consumed = persistedConsumed[target] ?? []
                    let gones = persistedGoneBoot[target] ?? [:]
                    var restoredLocals: [String: CountdownLocalState] = [:]
                    for k in Set(restoredFolds.keys).union(consumed).union(gones.keys) {
                        var loc = CountdownLocalState()
                        if consumed.contains(k) { loc.rem = .consumed }
                        loc.goneBoot = gones[k]
                        restoredLocals[k] = loc
                    }
                    env.facts.mutate { s in
                        s.signedInAccountTag = target
                        s.foldsByKey = restoredFolds
                        s.localByKey = restoredLocals
                    }
                    env.facts.resetAccountOrderState(from: restoredFolds)
                    await env.runner.handleLaunch(); await env.runner.waitUntilIdle(); syncOracleAfterPass()
                    return "signIn(\(target))"
                }
            } else {
                // Toggle lock / unlock of App Group.
                let currentlyUnlocked = await env.recordStore.isUnlocked()
                env.recordStore.setUnlocked(!currentlyUnlocked)
                await env.runner.handleDrained(); await env.runner.waitUntilIdle(); syncOracleAfterPass()
                return currentlyUnlocked ? "lockAppGroup" : "unlockAppGroup"
            }
        }

        // 92..99: Auth / Show Previews / transient call failure injection.
        let sub = rng.below(4)
        if sub == 0 {
            let cur = await env.notifications.settings()
            env.notifications.setSettings(CountdownNotificationSettings(
                authorizationAllowed: !cur.authorizationAllowed, showPreviewsAlways: cur.showPreviewsAlways
            ))
            await env.runner.handleForeground(); await env.runner.waitUntilIdle(); syncOracleAfterPass()
            return "notifAuth(\(!cur.authorizationAllowed))"
        } else if sub == 1 {
            let cur = await env.notifications.settings()
            env.notifications.setSettings(CountdownNotificationSettings(
                authorizationAllowed: cur.authorizationAllowed, showPreviewsAlways: !cur.showPreviewsAlways
            ))
            await env.runner.handleForeground(); await env.runner.waitUntilIdle(); syncOracleAfterPass()
            return "showPreviews(\(!cur.showPreviewsAlways))"
        } else if sub == 2 {
            let cur = await env.activityKit.areActivitiesEnabled()
            if cur { unmatchedSeenLc.removeAll() }
            env.activityKit.setActivitiesEnabled(!cur)
            await env.runner.handleActivityEvent(.enablementChanged(!cur))
            await env.runner.waitUntilIdle(); syncOracleAfterPass()
            return "laAuth(\(!cur))"
        } else {
            if rng.below(2) == 0 {
                env.notifications.failNextAdd = true
            } else {
                env.activityKit.failNextStart = true
            }
            await env.runner.runPassAndWait()
            syncOracleAfterPass()
            return "injectFailure"
        }
    }

    /// Deterministically drives deferred notification or ActivityKit queues (delay, reorder within
    /// one queue, drop, crash with orphaned calls) in exact `runOnePass` priority order so no
    /// multi-key walk can ever deadlock.
    private mutating func runDeferredFaultInterleaving(key: String, rng: inout SplitMix64) async -> String {
        let snap = env.facts.currentSnapshot()
        guard let acct = snap.signedInAccountTag, snap.signOutOpenForAccountTag == nil else {
            await env.runner.runPassAndWait(); syncOracleAfterPass()
            return "deferred.noop"
        }

        // If the phone is currently idle on a held running eligible unarmed key, simulate a synced
        // "In" answer from another device so deferred add/start fault paths are exercised regularly.
        if let n = env.clock.sampledServerNowMs(),
           let f = snap.foldsByKey[key],
           f.held, f.state == .running, !f.isMine, !f.void, !f.senderBlocked, f.member,
           !f.deleted, !f.historyIncomplete, CountdownEffects.resolvedLifted(f),
           CountdownEffects.resolvedEffectiveAnswer(f) == nil,
           n < f.endServerMs, f.endServerMs - n >= max(env.config.minLeadReminderMs, env.config.minLeadCardMs),
           env.facts.localState(for: key).stopMark == false,
           env.facts.localState(for: key).nseMark == false {
            env.facts.mutate { s in
                s.foldsByKey[key]?.orderState.fold.ownAnswer = CountdownOrderFold.OwnAnswer(
                    answer: .going, seq: 99, atServerMs: n, fromThisDevice: false, lc: nil
                )
            }
        }

        let ctx = await currentContext()
        let allInputs = await allCurrentInputs(ctx: ctx)
        let totalLive = env.activityKit.liveSnapshot().count

        // Bail out to a clean pass if any key needs reconcile, .first work, or room eviction first.
        for inp in allInputs {
            if CountdownEffects.reconciled(inp, ctx).changed {
                await env.runner.runPassAndWait(); syncOracleAfterPass()
                return "deferred.reconcileFirst"
            }
            if CountdownEffects.effectWork(inp, ctx, totalLiveCards: totalLive, env.config, scope: .first) != nil {
                await env.runner.runPassAndWait(); syncOracleAfterPass()
                return "deferred.firstWork"
            }
        }
        if CountdownEffects.cardRoomEviction(allInputs, ctx, env.config) != nil {
            await env.runner.runPassAndWait(); syncOracleAfterPass()
            return "deferred.roomEvict"
        }

        let allowed = CountdownEffects.reminderBudgetAllowedKeys(allInputs, ctx, env.config)

        // Find the exact first non-cardStart step `runOnePass` will execute (urgent ends/removals
        // across all keys first, then normal non-start work sorted by key; L2 r2 G4).
        var firstNonStart: (input: CountdownKeyInput, work: CountdownWork)?
        for inp in allInputs {
            let inBudget = allowed.contains(inp.key)
            let d = CountdownEffects.desired(inp, ctx, totalLiveCards: totalLive, env.config, inReminderBudget: inBudget)
            if let rw = CountdownEffects.reminderStep(inp, d, ctx, env.config, inReminderBudget: inBudget) {
                switch rw {
                case .begin(.remRemove, _), .begin(.rowRemove, _):
                    firstNonStart = (inp, rw)
                default:
                    break
                }
                if firstNonStart != nil { break }
            }
            if let cw = CountdownEffects.cardStep(inp, d, ctx, env.config),
               case .begin(.cardEnd, _) = cw {
                firstNonStart = (inp, cw)
                break
            }
        }
        if firstNonStart == nil {
            for inp in allInputs {
                let inBudget = allowed.contains(inp.key)
                let d = CountdownEffects.desired(inp, ctx, totalLiveCards: totalLive, env.config, inReminderBudget: inBudget)
                if let rw = CountdownEffects.reminderStep(inp, d, ctx, env.config, inReminderBudget: inBudget) {
                    firstNonStart = (inp, rw)
                    break
                }
                if let cw = CountdownEffects.cardStep(inp, d, ctx, env.config) {
                    if case .begin(.cardStart, _) = cw { continue }
                    firstNonStart = (inp, cw)
                    break
                }
            }
        }

        if let first = firstNonStart,
           case .begin(.remAdd, _) = first.work,
           !first.input.local.stopMark, !first.input.local.nseMark, first.input.local.rem != .consumed,
           let n = ctx.serverNowMs, let f = first.input.fold, n < f.endServerMs {
            let targetKey = first.input.key
            env.notifications.deferCalls = true
            await env.runner.schedulePass()
            await env.notifications.waitForQueuedCalls(atLeast: 1)

            let fault = rng.below(4)
            let desc: String
            if fault == 0 {
                // Block (`reach: .owned`) enqueues removal behind in-flight add -> reorder removal
                // ahead of add -> post-add check catches the late-landing add and removes it at once.
                recordPastFireOrGraceCauses()
                env.facts.mutate {
                    $0.foldsByKey[targetKey]?.senderBlocked = true
                }
                if let tag = snap.signedInAccountTag, let senderID = snap.foldsByKey[targetKey]?.senderAccountID {
                    if let entry = await env.facts.appendJournalCut(
                        accountTag: tag, scope: .sender, senderAccountID: senderID,
                        provisionalWallMs: env.clock.wallNowMs()
                    ) {
                        env.facts.setCut(key: targetKey, cutLc: entry.lc)
                    }
                }
                await env.runner.handleBlock(keys: [targetKey])
                if env.notifications.queuedCallCount >= 2 {
                    _ = env.notifications.reorderCall(from: 1, to: 0)
                }
                desc = "deferAdd+block+reorder(\(targetKey))"
            } else if fault == 1 {
                // Process crash with in-flight add orphaned in iOS queue -> lands after death.
                await env.simulateProcessCrash()
                let beforeIDs = Set(env.notifications.pendingSnapshot().map(\.id))
                env.notifications.deferCalls = false
                env.notifications.calls.applyAll()
                let afterIDs = Set(env.notifications.pendingSnapshot().map(\.id))
                uncheckedPendingIDs.formUnion(afterIDs.subtracting(beforeIDs))
                await env.runner.handleLaunch()
                await env.runner.waitUntilIdle()
                syncOracleAfterPass()
                return "deferAdd+crashOrphan(\(targetKey))"
            } else if fault == 2 {
                // Delay add across clock advance so it lands late -> next pass replaces.
                env.clock.advanceServer(byMs: 30_000)
                recordPastFireOrGraceCauses()
                desc = "deferAdd+delay(\(targetKey))"
            } else {
                // Drop / fail the in-flight add call (clear deferCalls first so the in-pass retry runs).
                env.notifications.deferCalls = false
                _ = env.notifications.calls.drop(at: 0, throwing: FakeNotificationCenter.FakeError.addFailed)
                env.notifications.calls.applyAll()
                await env.runner.waitUntilIdle()
                syncOracleAfterPass()
                return "deferAdd+drop(\(targetKey))"
            }
            env.notifications.deferCalls = false
            env.notifications.calls.applyAll()
            await env.runner.waitUntilIdle()
            syncOracleAfterPass()
            return desc
        }

        if firstNonStart == nil,
           let startKey = CountdownEffects.cardStartOrder(allInputs, ctx, env.config).first,
           let startInput = allInputs.first(where: { $0.key == startKey }),
           !startInput.local.stopMark,
           await env.activityKit.areActivitiesEnabled(), !env.activityKit.refuseStarts {
            env.activityKit.deferCalls = true
            await env.runner.schedulePass()
            await env.activityKit.waitForQueuedCalls(atLeast: 1)

            let fault = rng.below(4)
            let desc: String
            if fault == 0, await env.runner.isLocalStartInFlight(for: startKey) {
                // R5: Can't arrives while local start is in flight -> queues behind start, then ends it.
                recordPastFireOrGraceCauses()
                if env.notifications.deliveredSnapshot().contains(where: { $0.key == startKey }) {
                    consumeCauseSeen[AccountKey(account: acct, key: startKey), default: []].insert("fired")
                }
                await env.runner.handleCant(key: startKey)
                desc = "deferStart+cantWaitR5(\(startKey))"
            } else if fault == 1 {
                // Wall jump past stamp margin while start is in flight -> unverified local card ended.
                env.clock.jumpWall(byMs: 120_000)
                desc = "deferStart+wallJumpUnverified(\(startKey))"
            } else if fault == 2 {
                // Crash while local start is in flight -> orphaned start lands after death -> launch ends/reconciles.
                await env.simulateProcessCrash()
                env.activityKit.deferCalls = false
                env.activityKit.calls.applyAll()
                await env.runner.handleLaunch()
                await env.runner.waitUntilIdle()
                syncOracleAfterPass()
                return "deferStart+crashOrphan(\(startKey))"
            } else {
                // Drop / fail the in-flight card start -> sets startRefused until next foreground.
                env.activityKit.deferCalls = false
                _ = env.activityKit.calls.drop(at: 0, throwing: FakeActivityKit.FakeError.startFailed)
                env.activityKit.calls.applyAll()
                await env.runner.waitUntilIdle()
                syncOracleAfterPass()
                return "deferStart+drop(\(startKey))"
            }
            env.activityKit.deferCalls = false
            env.activityKit.calls.applyAll()
            await env.runner.waitUntilSettled()
            stopActive[AccountKey(account: acct, key: startKey)] = env.facts.localState(for: startKey).stopMark
            syncOracleAfterPass()
            return desc
        }

        // Otherwise run a normal pass.
        await env.runner.runPassAndWait()
        syncOracleAfterPass()
        return "deferred.pass"
    }

    // MARK: - Oracle Bookkeeping

    private mutating func firePendingWithOracle(_ req: CountdownRequestSnapshot) async {
        let snap = env.facts.currentSnapshot()
        let acct = req.accountTag ?? snap.signedInAccountTag ?? CountdownEffectsPropertyTests.accountA
        let ak = AccountKey(account: acct, key: req.key)
        let settings = await env.notifications.settings()
        let inFlight = await env.notifications.inFlightNotifications()[req.key]
        let ctx = await currentContext()
        let fold = snap.foldsByKey[req.key]
        let local = env.facts.localState(for: req.key)

        let isWrong: String? = {
            guard settings.authorizationAllowed else { return nil }
            guard let f = fold else { return nil }
            if f.isHidden && !req.redacted { return "rang unredacted for hidden \(req.key)" }
            if local.stopMark || (f.held && !CountdownEffects.wants(f, local, ctx)) {
                return "rang after stop or Wants ended for \(req.key)"
            }
            if f.held && req.endServerMs < f.endServerMs && (ctx.serverNowMs.map { $0 < f.endServerMs } ?? true) {
                return "rang early after +5 extension for \(req.key)"
            }
            if (ringsByAcctKey[ak] ?? 0) >= 1 { return "rang twice for \(req.key)" }
            if f.held, let n = ctx.serverNowMs, n >= f.endServerMs + env.config.lateReminderGraceMs {
                return "rang past late grace for \(req.key)"
            }
            if everConsumed.contains(ak) { return "rang after consumed for \(req.key)" }
            return nil
        }()

        consumeCauseSeen[ak, default: []].insert("fired")
        let fired = env.notifications.fire(id: req.id)
        guard fired, settings.authorizationAllowed else { return }

        if let reason = isWrong {
            if inFlight?.hasRemovalInFlight == true {
                lateRemovalRings[ak, default: 0] += 1
            } else if uncheckedPendingIDs.contains(req.id) || diedOwingPendingIDs.contains(req.id) {
                orphanRings[ak, default: 0] += 1
            } else if badRing == nil {
                badRing = reason
            }
        }
        ringsByAcctKey[ak, default: 0] += 1
        uncheckedPendingIDs.remove(req.id)
        diedOwingPendingIDs.remove(req.id)
    }

    private mutating func markDiedOwingIfNeeded() {
        let snap = env.facts.currentSnapshot()
        for req in env.notifications.pendingSnapshot() {
            let local = env.facts.localState(for: req.key)
            if local.stopMark || snap.foldsByKey[req.key]?.state != .running {
                diedOwingPendingIDs.insert(req.id)
            }
        }
    }

    private mutating func recordPastFireOrGraceCauses() {
        let snap = env.facts.currentSnapshot()
        guard let acct = snap.signedInAccountTag, let n = env.clock.sampledServerNowMs() else { return }
        for (k, loc) in snap.localByKey {
            let ak = AccountKey(account: acct, key: k)
            if let fire = loc.remFireServerMs, fire <= n {
                consumeCauseSeen[ak, default: []].insert("pastFire")
            }
            if let f = snap.foldsByKey[k], f.held,
               n + max(1, env.config.lateGraceStepMs) >= f.endServerMs + env.config.lateReminderGraceMs {
                consumeCauseSeen[ak, default: []].insert("pastGrace")
            }
        }
    }

    private mutating func syncOracleAfterPass(cleanPass: Bool = true) {
        uncheckedPendingIDs.removeAll()
        diedOwingPendingIDs.removeAll()
        let snap = env.facts.currentSnapshot()
        let liveCards = env.activityKit.liveSnapshot()
        let liveIDs = Set(liveCards.map(\.id))

        // Check `unmatchedKeptUntilRead`: any unmatched pushed card that vanished while fullReadLc < seenLc.
        // Keys that became held now belong to Row 7, keys with stopMark belong to Row 8a, keys in a
        // left conversation belong to Row 8left, and a second pushed card on the same key belongs to Row 14.
        for (cardID, info) in unmatchedSeenLc where !liveIDs.contains(cardID) {
            let fold = snap.foldsByKey[info.key]
            let leftChat = snap.leftKeys.contains(info.key)
                || (fold.map { !$0.member || ($0.isMine && $0.senderLeft) } ?? false)
            if snap.fullReadLc < info.seenLc,
               snap.signOutOpenForAccountTag == nil,
               snap.signedInAccountTag != nil,
               fold?.held != true,
               !leftChat,
               snap.localByKey[info.key]?.stopMark != true,
               !liveCards.contains(where: { $0.isPushed && $0.key == info.key && $0.accountTag == snap.signedInAccountTag }),
               unmatchedEndedEarly == nil {
                unmatchedEndedEarly = "unmatched card \(cardID) (\(info.key)) ended at fullReadLc=\(snap.fullReadLc) < seenLc=\(info.seenLc)"
            }
        }
        unmatchedSeenLc = unmatchedSeenLc.filter { liveIDs.contains($0.key) && snap.foldsByKey[$0.value.key]?.held != true }

        // Track newly seen unmatched pushed cards belonging to the signed-in account.
        for c in liveCards where c.isPushed && c.accountTag == snap.signedInAccountTag && snap.foldsByKey[c.key]?.held != true {
            let fold = snap.foldsByKey[c.key]
            let leftChat = snap.leftKeys.contains(c.key)
                || (fold.map { !$0.member || ($0.isMine && $0.senderLeft) } ?? false)
            guard !leftChat else { continue }
            if let seenLc = snap.localByKey[c.key]?.seenLcByCardID[c.id] {
                unmatchedSeenLc[c.id] = (key: c.key, seenLc: seenLc)
            }
        }

        // After a clean pass, any pushed card that arrived under stop must have been checked & ended.
        if cleanPass {
            for id in pushedAfterStopUnchecked where liveIDs.contains(id) {
                if localCardAfterStop == nil {
                    localCardAfterStop = "pushed card \(id) survived first finished pass under stopMark"
                }
            }
            pushedAfterStopUnchecked.removeAll()
        }

        // Record consumed state transitions & stop marks for the active account.
        if let acct = snap.signedInAccountTag {
            for (k, loc) in snap.localByKey {
                let ak = AccountKey(account: acct, key: k)
                if loc.rem == .consumed { everConsumed.insert(ak) }
                stopActive[ak] = loc.stopMark
            }
            // Also check no local card appeared while stopMark is held.
            for c in liveCards where !c.isPushed && c.accountTag == acct {
                let ak = AccountKey(account: acct, key: c.key)
                if stopActive[ak] == true && localCardAfterStop == nil {
                    localCardAfterStop = "local card \(c.id) live for \(c.key) under stopMark"
                }
            }
        }

        // Update monotonic clock oracle.
        if env.clock.bootSession != lastSampledBoot {
            lastSampledBoot = env.clock.bootSession
            lastSampledNow = env.clock.sampledServerNowMs()
        } else if let n = env.clock.sampledServerNowMs() {
            if let prev = lastSampledNow, n < prev {
                // Caught in checkAlways.
            } else {
                lastSampledNow = n
            }
        }
    }

    // MARK: - Property Assertions (Plan §4.2)

    mutating func checkAlways(step: Int, trace: [String]) async -> String? {
        let snap = env.facts.currentSnapshot()
        let liveCards = env.activityKit.liveSnapshot()
        let pending = env.notifications.pendingSnapshot()
        let (_, records) = env.recordStore.snapshot()

        // 1. `serverNowNeverBack` (G2)
        if env.clock.bootSession == lastSampledBoot, let prev = lastSampledNow, let cur = env.clock.sampledServerNowMs(), cur < prev {
            return "serverNowNeverBack: \(cur) < \(prev)"
        }

        // 2. `ringsAtMostOnce` & `noRingAfterStopOrCancel`
        if let badRing { return "noRingAfterStopOrCancel: \(badRing)" }
        for (ak, count) in ringsByAcctKey {
            let exempt = (lateRemovalRings[ak] ?? 0) + (orphanRings[ak] ?? 0)
            if count - exempt > 1 {
                return "ringsAtMostOnce: \(ak) rang \(count) times (exempt \(exempt))"
            }
        }

        // 3. `noCardAfterCant` (R5)
        if let err = localCardAfterStop { return "noCardAfterCant: \(err)" }
        if let acct = snap.signedInAccountTag {
            for c in liveCards where c.accountTag == acct && !c.isPushed {
                if stopActive[AccountKey(account: acct, key: c.key)] == true {
                    return "noCardAfterCant: local card \(c.id) live under stop for \(c.key)"
                }
            }
        }

        // 4. `unmatchedCardSendsNothing` & `unmatchedKeptUntilRead`
        if let err = unmatchedEndedEarly { return "unmatchedKeptUntilRead: \(err)" }
        for c in liveCards where snap.foldsByKey[c.key]?.held != true {
            if c.drawn?.buttons == true {
                return "unmatchedCardSendsNothing: card \(c.id) for unheld \(c.key) draws buttons"
            }
        }

        // 5. `staleHidesButtons`
        for c in liveCards {
            if c.drawn?.buttons == true, let drawnWall = c.drawnWallMs, let stale = c.staleWallMs, drawnWall >= stale {
                return "staleHidesButtons: card \(c.id) drawn with buttons at wall \(drawnWall) >= stale \(stale)"
            }
        }

        // 6. `atMostOneCardPerCountdown` (pushed always <= 1 per key for signed-in account)
        if let acct = snap.signedInAccountTag {
            let pushedByKey = Dictionary(grouping: liveCards.filter { $0.isPushed && $0.accountTag == acct }, by: \.key)
            for (k, list) in pushedByKey where list.count > 1 {
                return "atMostOneCardPerCountdown: \(list.count) pushed cards for \(k)"
            }
        }

        // 7. `consumedStaysConsumed` (G8)
        if let acct = snap.signedInAccountTag {
            for (k, loc) in snap.localByKey {
                let ak = AccountKey(account: acct, key: k)
                if everConsumed.contains(ak) && loc.rem != .consumed {
                    return "consumedStaysConsumed: \(k) left .consumed to \(loc.rem)"
                }
                if loc.rem == .consumed && !everConsumed.contains(ak) {
                    recordPastFireOrGraceCauses()
                    if (consumeCauseSeen[ak] ?? []).isEmpty {
                        return "consumedStaysConsumed: \(k) entered .consumed with no cause"
                    }
                    everConsumed.insert(ak)
                }
                if everConsumed.contains(ak),
                   pending.contains(where: { $0.key == k && $0.accountTag == acct && !uncheckedPendingIDs.contains($0.id) }) {
                    // Only flag if no pending removal is queued for it.
                    let inFlight = await env.notifications.inFlightNotifications()[k]
                    if inFlight?.hasRemovalInFlight != true && !env.facts.localState(for: k).stopMark {
                        return "consumedStaysConsumed: pending reminder exists after .consumed for \(k)"
                    }
                }
            }
        }

        // 8. `pushedTimeFromServer` (L8)
        for c in liveCards where c.isPushed {
            let keySet = publishedServerContents[c.key] ?? []
            if !keySet.contains(.init(endServerMs: c.content.endServerMs, zero: c.content.zero)) {
                return "pushedTimeFromServer: pushed card \(c.id) shows (\(c.content.endServerMs), z:\(c.content.zero)) never published"
            }
        }

        // 9. `tapShowsAtOnce` & `tapDrawnAtOnce`
        if let badTap { return "tapShowsAtOnce: \(badTap)" }
        if await env.recordStore.isUnlocked(), env.activityKit.queuedCallCount == 0 {
            for (k, expected) in tapRevExpected {
                if records[k] != nil {
                    for c in liveCards where c.key == k && expected.cards.contains(c.id) {
                        if let drawn = c.drawn, drawn.rev < expected.rev {
                            return "tapDrawnAtOnce: card \(c.id) draws rev \(drawn.rev) < tap rev \(expected.rev)"
                        }
                    }
                }
            }
            tapRevExpected.removeAll()
        }

        // 10. `stopActsAtOnce` (when idle and queues empty)
        if env.notifications.queuedCallCount == 0 && env.activityKit.queuedCallCount == 0,
           let acct = snap.signedInAccountTag {
            for (ak, stopped) in stopActive where stopped && ak.account == acct {
                if pending.contains(where: { $0.key == ak.key && $0.accountTag == acct && !uncheckedPendingIDs.contains($0.id) }) {
                    return "stopActsAtOnce: pending reminder stays under stop for \(ak.key)"
                }
                if liveCards.contains(where: { $0.key == ak.key && $0.accountTag == acct && !pushedAfterStopUnchecked.contains($0.id) }) {
                    return "stopActsAtOnce: live card stays under stop for \(ak.key)"
                }
            }
        }

        // 11. `nothingReadsTheWallClock` (checked periodically for speed)
        if step.isMultiple(of: 5) {
            if let err = await checkNothingReadsTheWallClock() { return err }
        }

        _ = trace
        return nil
    }

    /// Matches model `World.quiescent` (`Properties.swift:227-233`): running and unlocked (`runs`),
    /// sampled (`sampled`), no open sign-out (`!signOutOpen`), no pending or deferred system calls
    /// or events (`!removalInFlight && nCalls.isEmpty && aCalls.isEmpty`), and no waiting taps
    /// (`waiting.isEmpty`). Intentionally does not gate on `effectWork == nil` because `waitUntilIdle`
    /// already converged the pass; any leftover work must be caught by `checkQuiescent()`.
    func isQuiescent() async -> Bool {
        let snap = env.facts.currentSnapshot()
        let waitingTaps = await env.runner.waitingTapCount
        let storeUnlocked = await env.recordStore.isUnlocked()
        return env.notifications.queuedCallCount == 0
            && env.activityKit.queuedCallCount == 0
            && env.activityKit.bufferedEventCount == 0
            && !env.notifications.deferCalls
            && !env.activityKit.deferCalls
            && !env.activityKit.deferEvents
            && env.notifications.hiddenRingsSnapshot().isEmpty
            && env.clock.sampledServerNowMs() != nil
            && snap.signOutOpenForAccountTag == nil
            && waitingTaps == 0
            && storeUnlocked
    }

    func checkQuiescent() async -> String? {
        let snap = env.facts.currentSnapshot()
        let ctx = await currentContext()
        let pending = env.notifications.pendingSnapshot()
        let delivered = env.notifications.deliveredSnapshot()
        let liveCards = env.activityKit.liveSnapshot()
        let (_, records) = env.recordStore.snapshot()

        // `signedOutClean` (`Properties.swift:245-251`)
        guard let acct = snap.signedInAccountTag else {
            if !pending.isEmpty { return "signedOutClean: pending reminders left (\(pending.count))" }
            if !delivered.isEmpty { return "signedOutClean: delivered rows left (\(delivered.count))" }
            if !liveCards.isEmpty { return "signedOutClean: live cards left (\(liveCards.count))" }
            if !records.isEmpty { return "signedOutClean: records left (\(records.count))" }
            return nil
        }

        // `cardOnlyForSignedInAccount` & `signedOutClean` for another account (`Properties.swift:243-250`):
        // nothing belonging to a non-signed-in account may stay when signed in as `acct`.
        for c in liveCards where c.accountTag != acct {
            return "cardOnlyForSignedInAccount: card \(c.id) has account \(String(describing: c.accountTag)) != \(acct)"
        }
        for req in pending where req.accountTag != acct {
            return "signedOutClean: foreign pending reminder \(req.id) has account \(String(describing: req.accountTag)) != \(acct)"
        }
        for row in delivered where row.accountTag != acct {
            return "signedOutClean: foreign delivered row \(row.id) has account \(String(describing: row.accountTag)) != \(acct)"
        }
        for (k, rec) in records where rec.accountTag != acct {
            return "signedOutClean: foreign App Group record for \(k) has account \(rec.accountTag) != \(acct)"
        }

        // `cardRoomRespected`
        if liveCards.count > env.config.maxActivities && !liveCards.allSatisfy(\.isPushed) {
            return "cardRoomRespected: \(liveCards.count) cards live with a local card still alive"
        }

        guard let n = ctx.serverNowMs else { return nil }
        let allInputs = await allCurrentInputs(ctx: ctx)
        let allowedKeys = CountdownEffects.reminderBudgetAllowedKeys(allInputs, ctx, env.config)

        // `reminderBudgetRespected`
        let duePendingCount = pending.filter { CountdownEffects.isDue($0, ctx, env.config) }.count
        let budgetLimit = max(env.config.reminderBudget, duePendingCount)
        if pending.count > budgetLimit {
            return "reminderBudgetRespected: \(pending.count) pending > limit \(budgetLimit)"
        }

        let startRefused = await env.runner.isStartRefused

        for input in allInputs {
            let key = input.key
            let fold = input.fold
            let local = input.local
            let wanted = CountdownEffects.wants(fold, local, ctx)
            let mine = CountdownEffects.cardsForSignedInAccount(input, ctx)

            // `blockReachesEveryPhone` (`Properties.swift:256-263`): only for a countdown held;
            // a pushed card of one not held is unmatched, kept until a qualifying drain (§13.4 row 8).
            if let f = fold, f.held, f.senderBlocked {
                if input.pendingRequest != nil { return "blockReachesEveryPhone: pending reminder for blocked \(key)" }
                if input.deliveredRow != nil { return "blockReachesEveryPhone: delivered row for blocked \(key)" }
                if !mine.isEmpty { return "blockReachesEveryPhone: card live for blocked \(key)" }
            }

            // `voidAnswersNothing` (`Properties.swift:312-318`)
            if let f = fold, f.held, f.void {
                if input.pendingRequest != nil { return "voidAnswersNothing: pending reminder for void \(key)" }
                if mine.contains(where: { !$0.isPushed }) { return "voidAnswersNothing: local card for void \(key)" }
                if local.stopMark { return "voidAnswersNothing: stopMark on void \(key)" }
            }

            // `senderLeavesNoEffects` & `leftChatNoCard` (`Properties.swift:256-262, 381-387`;
            // lead ruling 2026-12-13): a user who left a chat never keeps a live card for it
            // (pushed or local, held or not; rule `13.4#8left`), nor a reminder or delivered row.
            if let f = fold, f.isMine, f.senderLeft {
                if input.pendingRequest != nil { return "senderLeavesNoEffects: pending reminder after sender left \(key)" }
                if input.deliveredRow != nil { return "senderLeavesNoEffects: delivered row after sender left \(key)" }
                if !mine.isEmpty { return "senderLeavesNoEffects: card live after sender left \(key)" }
            }
            if CountdownEffects.conversationLeft(input), !mine.isEmpty {
                return "leftChatNoCard: card live for left conversation \(key)"
            }

            // `provisionalCardEnds` (`Properties.swift:390`): after the send fails (`!held`), no
            // local sender card may stay (an unmatched pushed card is governed by §13.4 row 8).
            if serverFailed, let f = fold, f.isMine, mine.contains(where: { !$0.isPushed }) {
                return "provisionalCardEnds: local sender card stays after send failed for \(key)"
            }

            // Reminder properties (`Properties.swift:281-297, 380-386`)
            if let req = input.pendingRequest {
                if !wanted { return "reminderOnlyWhileWanted: pending reminder while wants=false for \(key)" }
                if local.nseMark { return "reminderOnlyWhileWanted: pending reminder under nseMark for \(key)" }
                if let f = fold, f.isHidden && !req.redacted { return "hiddenWordsNeverShown: unredacted pending reminder for hidden \(key)" }
                if let f = fold, n >= f.endServerMs + env.config.lateReminderGraceMs {
                    return "endedShowsEnded: pending reminder past late grace for \(key)"
                }
                if local.rem != .armed { return "recordsMatchSystem: pending reminder has rem=\(local.rem) for \(key)" }
                if let f = fold, n < f.endServerMs, !CountdownEffects.isDue(req, ctx, env.config) {
                    if let fv = CountdownEffects.fireViewServerMs(req, ctx) {
                        let diff = fv >= f.endServerMs ? fv - f.endServerMs : f.endServerMs - fv
                        if diff > env.config.dueWindowMs {
                            return "reminderAtTheEnd: fireView \(fv) differs from end \(f.endServerMs) by \(diff)ms for \(key)"
                        }
                    }
                    if f.isMine && !req.redacted {
                        let expectedSub = CountdownWords.senderNow(names: f.goingNames)
                        if req.subtitle != expectedSub {
                            return "senderNamesCurrent: subtitle '\(req.subtitle)' != '\(expectedSub)' for \(key)"
                        }
                    }
                }
            } else if CountdownEffects.armable(input, ctx, env.config),
                      allowedKeys.contains(key),
                      !local.nseMark {
                return "reminderWhileWanted: armable & in-budget \(key) has no pending reminder"
            }

            // `consumedStaysConsumed` (`Properties.swift:294-297`): a reminder that rang is consumed.
            if (ringsByAcctKey[AccountKey(account: acct, key: key)] ?? 0) > 0, local.rem != .consumed {
                return "consumedStaysConsumed: \(key) rang and rem=\(local.rem)"
            }

            // Delivered row properties (`Properties.swift:239-242, 319-327`)
            if let row = input.deliveredRow {
                if local.rowAnsweredNothing { return "rowGoesWhenActionAnswersNothing: delivered row stays for \(key)" }
                if local.chatOpened { return "deliveredRowOnlyWhileWanted: row stays after chatOpen for \(key)" }
                if !wanted { return "deliveredRowOnlyWhileWanted: row stays while wants=false for \(key)" }
                if let f = fold, f.isHidden && row.words == .full {
                    return "hiddenWordsNeverShown: unredacted delivered row for hidden \(key)"
                }
                if let f = fold, n >= f.endServerMs + env.config.settleAfterMs {
                    return "deliveredRowOnlyWhileWanted: delivered row stays past settle for \(key)"
                }
                let delEnd = row.endServerMs > 0 ? row.endServerMs : (local.deliveredEndServerMs ?? 0)
                if let f = fold, delEnd > 0, f.endServerMs > delEnd {
                    return "deliveredRowOnlyWhileWanted: delivered row stays after extension for \(key)"
                }
            }

            // Card properties (`Properties.swift:268-277, 329-346, 391-399`)
            if mine.count > 1 { return "atMostOneCardPerCountdown: \(mine.count) cards live for \(key)" }
            for c in mine {
                if let f = fold, f.held {
                    if !CountdownEffects.cardKept(input, pushed: c.isPushed, ctx, env.config) {
                        return "cardOnlyWhileKept: card \(c.id) live while cardKept=false for \(key)"
                    }
                    if f.isMine && f.provisional && n >= f.endServerMs {
                        return "provisionalCardEnds: provisional sender card \(c.id) outlived end"
                    }
                } else {
                    if !c.isPushed { return "cardOnlyWhileKept: local card \(c.id) for unheld \(key)" }
                    // `unmatchedCardEnds` & `unmatchedEndsAfterRead` (`Properties.swift:268-277`):
                    // an unmatched pushed card waiting for a qualifying drain must have been
                    // recorded on its first pass, must have requested catch-up, and must end once
                    // a drain started after sighting completes.
                    guard let seenLc = local.seenLcByCardID[c.id] else {
                        return "unmatchedCardEnds: unmatched pushed card \(c.id) missing seenLc after pass"
                    }
                    if ctx.fullReadLc >= seenLc {
                        return "unmatchedEndsAfterRead: unmatched pushed card \(c.id) survived qualifying read"
                    }
                    if env.facts.catchUpRequests == 0 {
                        return "unmatchedCardEnds: unmatched pushed card \(c.id) waits for drain with no catch-up requested"
                    }
                }
                if !c.isPushed, let f = fold {
                    if !local.verifiedCardIDs.contains(c.id) { return "localCardVerified: \(c.id) unverified" }
                    let expectedZ = n >= f.endServerMs
                    if c.content.endServerMs != f.endServerMs || c.content.zero != expectedZ {
                        return "localCardFollowsFold: card \(c.id) shows (\(c.content.endServerMs), \(c.content.zero)), fold (\(f.endServerMs), \(expectedZ))"
                    }
                }
                if !c.content.zero, let expectedStale = CountdownEffects.staleWallMs(ctx, endServerMs: c.content.endServerMs) {
                    let diff = c.staleWallMs.map { expectedStale >= $0 ? expectedStale - $0 : $0 - expectedStale } ?? UInt64.max
                    if diff > env.config.dueWindowMs {
                        return "staleDateFollowsClock: card \(c.id) staleWall \(String(describing: c.staleWallMs)) vs \(expectedStale)"
                    }
                }
            }

            if !startRefused,
               CountdownEffects.cardStartable(input, totalLiveCards: liveCards.count, ctx, env.config) {
                return "cardWhileStartable: \(key) is startable (totalLive=\(liveCards.count)) with no card"
            }

            // Record & drawing properties (`Properties.swift:348-360`)
            if let f = fold, f.held, !mine.isEmpty {
                if !CountdownEffects.recordMatches(input, ctx, offsetToleranceMs: Int64(env.config.dueWindowMs)) {
                    return "recordFollowsFacts: App Group record stale for \(key)"
                }
                for c in mine where !CountdownEffects.cardDrawsCurrentRecord(c, input, ctx) {
                    return "cardDrawsRecord: card \(c.id) does not draw current record for \(key)"
                }
            }
            if fold?.isHidden == true {
                for c in mine where c.drawn?.words == .full {
                    return "hiddenWordsNeverShown: card \(c.id) draws full words for hidden \(key)"
                }
            }
            let isRunningHeld = fold.map { $0.held && $0.state == .running && n < $0.endServerMs } ?? false
            if !isRunningHeld {
                if input.record?.buttons == true { return "endedShowsEnded: record has buttons after end for \(key)" }
                for c in mine where c.drawn?.buttons == true { return "endedShowsEnded: card \(c.id) draws buttons after end for \(key)" }
            }
        }
        return nil
    }

    /// Eventual convergence check (`progress`, `signOutFinishes`, `unmatchedCardEnds`, and all
    /// quiescent properties after deterministic settlement; `Properties.swift:805-880`).
    mutating func settleAndCheckEventual() async -> String? {
        env.notifications.deferCalls = false
        env.activityKit.deferCalls = false
        env.activityKit.deferEvents = false
        env.notifications.calls.applyAll()
        env.activityKit.calls.applyAll()
        env.activityKit.deliverAllEvents()
        _ = env.notifications.revealDelayedRings()
        env.recordStore.setUnlocked(true)
        if env.clock.sampledServerNowMs() == nil { env.clock.sample(skewMs: 0) }
        env.facts.mutate { s in s.isForeground = true }
        recordPastFireOrGraceCauses()
        // First pass reconciles any newly delivered/unlocked cards so `seenLc` is recorded.
        await env.runner.handleForeground()
        await env.runner.waitUntilSettled()
        // Qualifying full queue drain after sighting ends every unmatched pushed card (§13.4 row 8).
        await env.facts.completeFullQueueDrain()
        await env.runner.handleDrained()
        await env.runner.waitUntilSettled()
        // Final pass confirms idempotence / convergence (no livelock).
        await env.runner.runPassAndWait()
        await env.runner.waitUntilSettled()
        syncOracleAfterPass(cleanPass: true)

        let snap = env.facts.currentSnapshot()
        if snap.signOutOpenForAccountTag != nil {
            return "signOutFinishes: signOutOpen stayed set for \(String(describing: snap.signOutOpenForAccountTag))"
        }
        if let acct = snap.signedInAccountTag {
            let live = env.activityKit.liveSnapshot()
            for c in live where c.isPushed && snap.foldsByKey[c.key]?.held != true {
                return "unmatchedCardEnds: unmatched pushed card \(c.id) stayed after post-sighting drain"
            }
            for (k, f) in snap.foldsByKey where f.isMine && f.senderLeft {
                if live.contains(where: { $0.key == k && $0.accountTag == acct }) {
                    return "senderLeavesNoEffects: card for \(k) stayed after post-sighting drain"
                }
            }
        }
        if let err = await checkAlways(step: 0, trace: ["settle"]) { return err }
        return await checkQuiescent()
    }

    private func checkNothingReadsTheWallClock() async -> String? {
        let ctx = await currentContext()
        let allInputs = await allCurrentInputs(ctx: ctx)
        let totalLive = env.activityKit.liveSnapshot().count
        let shiftMs: UInt64 = 30_000
        let shiftSigned = Int64(shiftMs)
        var shiftedCtx = ctx
        shiftedCtx.wallNowMs = ctx.wallNowMs &+ shiftMs

        func normalize(_ w: CountdownWork?) -> CountdownWork? {
            guard let w else { return nil }
            switch w {
            case .begin(.cardStart(let k, let e, _, _), let rule):
                return .begin(.cardStart(key: k, endServerMs: e, staleWallMs: 0, verificationStamp: 0), rule: rule)
            case .begin(.cardRedraw(let k, let id, let c, let st, _), let rule):
                return .begin(.cardRedraw(key: k, cardID: id, content: c, stamp: st, staleWallMs: 0), rule: rule)
            case .writeRecord(let k, var rec):
                rec.serverMinusWallMs = 0
                return .writeRecord(key: k, content: rec)
            default:
                return w
            }
        }

        for input in allInputs {
            var shiftedInput = input
            if var req = shiftedInput.pendingRequest {
                req.fireWallMs = req.fireWallMs &+ shiftMs
                shiftedInput.pendingRequest = req
            }
            if ctx.serverNowMs != nil, var rec = shiftedInput.record {
                rec.serverMinusWallMs &-= shiftSigned
                shiftedInput.record = rec
            }
            shiftedInput.liveCards = shiftedInput.liveCards.map { card in
                var c = card
                if let sw = c.staleWallMs { c.staleWallMs = sw &+ shiftMs }
                if ctx.serverNowMs != nil, var dr = c.drawn {
                    dr.serverMinusWallMs &-= shiftSigned
                    c.drawn = dr
                }
                if let dw = c.drawnWallMs { c.drawnWallMs = dw &+ shiftMs }
                return c
            }
            let base = normalize(CountdownEffects.effectWork(input, ctx, totalLiveCards: totalLive, env.config))
            let moved = normalize(CountdownEffects.effectWork(shiftedInput, shiftedCtx, totalLiveCards: totalLive, env.config))
            if base != moved {
                return "nothingReadsTheWallClock: key \(input.key) changed from \(String(describing: base)) to \(String(describing: moved))"
            }
        }
        return nil
    }

    // MARK: - Snapshot Helpers for Oracle

    private func currentContext() async -> CountdownPhoneContext {
        let snap = env.facts.currentSnapshot()
        let settings = await env.notifications.settings()
        let laEnabled = await env.activityKit.areActivitiesEnabled()
        let unlocked = await env.recordStore.isUnlocked()
        let refused = await env.runner.isStartRefused
        return CountdownPhoneContext(
            signedInAccountTag: snap.signedInAccountTag,
            signOutOpenForAccountTag: snap.signOutOpenForAccountTag,
            serverNowMs: env.clock.sampledServerNowMs(),
            wallNowMs: env.clock.wallNowMs(),
            bootSession: env.clock.bootSession,
            isForeground: snap.isForeground,
            unlocked: unlocked,
            notifAuth: settings.authorizationAllowed,
            laAuth: laEnabled,
            showPreviewsAlways: settings.showPreviewsAlways,
            startRefused: refused,
            readLc: snap.readLc,
            fullReadLc: snap.fullReadLc,
            nextLc: snap.nextLc,
            openConversationID: snap.openConversationID
        )
    }

    private func allCurrentInputs(ctx: CountdownPhoneContext) async -> [CountdownKeyInput] {
        let snap = env.facts.currentSnapshot()
        let pendingList = env.notifications.pendingSnapshot()
        let deliveredList = env.notifications.deliveredSnapshot()
        let liveCards = env.activityKit.liveSnapshot()
        let (_, records) = env.recordStore.snapshot()
        let inFlight = await env.notifications.inFlightNotifications()

        var allKeys = Set(snap.foldsByKey.keys)
        allKeys.formUnion(snap.localByKey.keys)
        allKeys.formUnion(records.keys)
        allKeys.formUnion(pendingList.map(\.key))
        allKeys.formUnion(deliveredList.map(\.key))
        allKeys.formUnion(liveCards.map(\.key))

        return allKeys.sorted().map { key in
            CountdownKeyInput(
                key: key,
                fold: snap.foldsByKey[key],
                local: snap.localByKey[key] ?? CountdownLocalState(),
                pendingRequest: pendingList.first { $0.key == key },
                deliveredRow: deliveredList.first { $0.key == key },
                liveCards: liveCards.filter { $0.key == key },
                record: records[key],
                inFlightNotifications: inFlight[key] ?? CountdownInFlightNotifications(),
                conversationLeft: snap.leftKeys.contains(key)
            )
        }
    }
}
