import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// End-to-end integration tests driving the real `MessagesEngine` + `EngineCountdownFacts` +
/// `CountdownEffectsRunner` + `CountdownAccountEffectsStore` with deterministic port fakes
/// (build/l2-design-plan.md §5.2, §5.6).
@Suite(.serialized, .timeLimit(.minutes(3))) struct CountdownEffectsIntegrationTests {
    private func makePerson(
        _ name: String, server: FakeServer, directory: URL? = nil
    ) async throws -> (device: TestDevice, secrets: InMemorySecretStore) {
        let secrets = InMemorySecretStore()
        let device = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: secrets,
            directory: directory, sleep: CountdownEngineTests.fastSleep
        )
        try await device.signUp(name: name, handle: name)
        await device.engine.setActive(true)
        try await eventually("stream") {
            let conn = await device.probe.connection
            return conn == .connected
        }
        return (device, secrets)
    }

    private func makeGroup(of ana: TestDevice, with others: [TestDevice]) async throws -> String {
        var ids = [String]()
        for d in others {
            let id = await d.accountID
            ids.append(id)
            _ = try await ana.engine.openConversation(withAccount: id)
        }
        let group = try await ana.engine.createGroup(name: "Game night", memberAccountIDs: ids)
        for d in others {
            try await eventually("group arrives") {
                let convs = await d.probe.conversations
                return convs.contains { $0.id == group }
            }
        }
        return group
    }

    private func sendCountdown(_ d: TestDevice, _ text: String, seconds: Int, in conversation: String) async -> String {
        let now = await d.engine.nowMs
        let id = Identifiers.makeClientID(nowMs: now).uuidString
        let countdown = OutgoingCountdown(durationS: seconds, words: "\(seconds / 60) min", emptyText: "On in \(seconds / 60) min")
        await d.engine.send(OutgoingMessage(text: text, countdown: countdown), id: id, sentAt: Date(), conversationID: conversation)
        return id
    }

    private func countdown(_ d: TestDevice, _ id: String, in conversation: String) async -> MessageCountdown? {
        let items = await d.engine.messages(conversationID: conversation, limit: 200).items
        return items.first { $0.id == id }?.countdown
    }

    /// Real engine + `EngineCountdownFacts` + `CountdownEffectsRunner` + port fakes (L2 r1 F4, Ruling A):
    /// 1. Countdown arrives -> In arms reminder with 3-part ID `countdown.<accountTag>.<key>` and
    ///    starts local Live Activity card + writes App Group record.
    /// 2. Can't stalls answer processing and system calls -> intermediate durable stop (`stopMark`,
    ///    `stopRemoveOpen`, `stopEndOpen`) and lock-free reminder/card removal land BEFORE
    ///    `recordAnswer` completes, then settle cleanly.
    /// 3. Real `engine.signOut()` with stalled system calls opens the durable `signOutOpen` intent
    ///    (erasing prior consumed/goneBoot per Ruling A); a restart finishes removing every reminder
    ///    (3-part and legacy 2-part), card, and App Group record and deletes the effects store entry;
    ///    signing back in starts clean with a fresh tag and no leftover state per Ruling A.
    @Test func arriveArmCantAndSignOutCleanThroughRealEngineAndRunner() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-int-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])

        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let effectsStore = CountdownAccountEffectsStore(storeDirectory: benDir)
        let baseFacts = EngineCountdownFacts(
            engine: ben.engine,
            effectsStore: effectsStore,
            clock: clock,
            isForeground: { true }
        )
        let stallingFacts = StallingEngineFacts(base: baseFacts)
        let lock = CountdownEffectLock()
        let runner = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: recordStore,
            clock: clock,
            lock: lock,
            facts: stallingFacts,
            scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(runner)

        // 1. Countdown #1 arrives on Ben -> In arms 3-part reminder + starts verified local card.
        let id1 = await sendCountdown(ana, "Dinner", seconds: 600, in: group)
        try await eventually("countdown 1 reaches Ben") {
            let item = await countdown(ben, id1, in: group)
            return item?.phase == .running
        }
        let cd1Raw = await countdown(ben, id1, in: group)
        let cd1 = try #require(cd1Raw)
        let key1 = cd1.key
        #expect(!key1.isEmpty)

        await runner.handleAnswer(.going, for: key1, fromRow: false)
        await runner.waitUntilIdle()

        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, readingFrom: benPair.secrets))
        let expectedID1 = CountdownNotifications.reminderID(accountTag: benTag, key: key1)

        let pending1 = notifications.pendingSnapshot()
        #expect(pending1.count == 1)
        #expect(pending1.first?.id == expectedID1)
        #expect(pending1.first?.accountTag == benTag)
        #expect(pending1.first?.key == key1)
        #expect(pending1.first?.body == "ana: Dinner")

        let cards1 = activityKit.liveSnapshot()
        #expect(cards1.count == 1)
        let card1 = try #require(cards1.first)
        #expect(card1.key == key1 && card1.accountTag == benTag)
        #expect(recordStore.record(for: key1)?.label == "Dinner")
        let afterIn = await countdown(ben, id1, in: group)
        #expect(afterIn?.myAnswer == CountdownAnswer.going)

        // 2. Can't (F4): stall BOTH system calls AND `recordAnswer`, inspect intermediate durable
        //    stop & lock-free removal before answer processing completes, then settle.
        let (answerEnteredStream, answerEnteredCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        stallingFacts.setBeforeAnswerHook { answer, key, _ in
            guard answer == .out, key == key1 else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            answerEnteredCont.yield(releaseCont)
            answerEnteredCont.finish()
            for await _ in releaseStream { break }
        }
        notifications.deferCalls = true
        activityKit.deferCalls = true

        let cantTask = Task { await runner.handleCant(key: key1, fromRow: false) }
        await activityKit.waitForQueuedCalls(atLeast: 1)

        // Inspect intermediate durable stop BEFORE system calls apply or answer runs.
        let midStopSnap = await baseFacts.snapshot()
        #expect(midStopSnap.localByKey[key1]?.stopMark == true)
        #expect(midStopSnap.localByKey[key1]?.stopRemoveOpen == true)
        #expect(midStopSnap.localByKey[key1]?.stopEndOpen == [card1.id])
        #expect(notifications.queuedCallCount >= 1)
        let answerWhileCallsStalled = await countdown(ben, id1, in: group)
        #expect(answerWhileCallsStalled?.myAnswer == CountdownAnswer.going)

        // Release system calls; Can't ends card & removes reminder and then stalls inside `recordAnswer`.
        notifications.deferCalls = false
        _ = notifications.calls.applyAll()
        activityKit.deferCalls = false
        _ = activityKit.calls.applyAll()

        var answerIter = answerEnteredStream.makeAsyncIterator()
        let nextAnswerCont = await answerIter.next()
        let releaseAnswer = try #require(nextAnswerCont)
        stallingFacts.setBeforeAnswerHook(nil)

        // While answer processing is stalled, reminder and card are ALREADY gone under durable stop.
        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)
        let preAnswerSnap = await baseFacts.snapshot()
        #expect(preAnswerSnap.localByKey[key1]?.stopMark == true)
        let stillGoingWhileAnswerStalled = await countdown(ben, id1, in: group)
        #expect(stillGoingWhileAnswerStalled?.myAnswer == CountdownAnswer.going)

        releaseAnswer.yield()
        releaseAnswer.finish()
        await cantTask.value
        await runner.waitUntilIdle()

        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(recordStore.record(for: key1) == nil)
        let afterCant = await countdown(ben, id1, in: group)
        #expect(afterCant?.myAnswer == CountdownAnswer.out)

        // 3. Sign Out (F4 + Ruling A): arm countdown #2 + legacy 2-part reminder + prior consumed/
        //    goneBoot entries, stall system calls, assert `signOutOpen` OPENED, then restart to
        //    finish cleanup and sign back in verifying Ruling A final state.
        let id2 = await sendCountdown(ana, "Leave now", seconds: 600, in: group)
        try await eventually("countdown 2 reaches Ben") {
            let item = await countdown(ben, id2, in: group)
            return item?.phase == .running
        }
        let cd2Raw = await countdown(ben, id2, in: group)
        let cd2 = try #require(cd2Raw)
        let key2 = cd2.key

        await runner.handleAnswer(.going, for: key2, fromRow: false)
        await runner.waitUntilIdle()

        let expectedID2 = CountdownNotifications.reminderID(accountTag: benTag, key: key2)
        #expect(notifications.pendingSnapshot().map(\CountdownRequestSnapshot.id) == [expectedID2])
        #expect(activityKit.liveSnapshot().count == 1)
        #expect(recordStore.record(for: key2)?.label == "Leave now")

        // Seed prior consumed & goneBoot entries in effectsStore and a legacy 2-part notification.
        await effectsStore.recordConsumed(key: "k-prior-consumed", accountTag: benTag, nowMs: baseNowMs)
        await effectsStore.recordGoneBoot(key: "k-prior-gone", boot: 1, accountTag: benTag, nowMs: baseNowMs)
        try await notifications.add(CountdownReminderPayload(
            id: "countdown.legacyOld", key: "legacyOld", accountTag: "", fireServerMs: baseNowMs + 300_000,
            intervalSeconds: 300, redacted: false, endServerMs: baseNowMs + 300_000,
            title: "Ana", subtitle: "Now", body: "Legacy", isMine: false,
            conversationID: group, thread: nil, senderAccountID: "s1", seq: 1
        ))
        #expect(notifications.pendingSnapshot().count == 2)

        // Stall system calls during real `ben.engine.signOut()` so we can inspect the open intent.
        notifications.deferCalls = true
        activityKit.deferCalls = true
        let signOutTask = Task { try await ben.engine.signOut() }
        await activityKit.waitForQueuedCalls(atLeast: 1)

        // Intermediate assertion: `signOutOpen` ACTUALLY OPENED on disk (with consumed & goneBoot
        // already erased per Ruling A), App Group records cleared, while card & deferred calls remain.
        let openWhileStalled = await effectsStore.openSignOutAccountTag(preferred: benTag)
        #expect(openWhileStalled == benTag)
        let stalledSnap = await baseFacts.snapshot()
        #expect(stalledSnap.signedInAccountTag == nil)
        #expect(stalledSnap.signOutOpenForAccountTag == benTag)
        let stalledEntry = await effectsStore.entry(for: benTag, nowMs: baseNowMs)
        #expect(stalledEntry.signOutOpen == true)
        #expect(stalledEntry.consumed.isEmpty)
        #expect(stalledEntry.goneBoot.isEmpty)
        #expect(recordStore.snapshot().records.isEmpty)
        #expect(activityKit.liveSnapshot().count == 1)

        // Simulate crash/restart BEFORE the stalled card end or deferred notification removals apply.
        await runner.stop()
        while activityKit.calls.drop(at: 0, throwing: FakeActivityKit.FakeError.orphaned) {}
        while notifications.calls.drop(at: 0) {}
        activityKit.deferCalls = false
        notifications.deferCalls = false
        _ = try? await signOutTask.value
        await ben.engine.setActive(false)

        // Fresh process on the same directory & secrets sees the surviving open intent and finishes cleanup.
        let ben2 = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: benPair.secrets,
            directory: benDir, sleep: CountdownEngineTests.fastSleep
        )
        await ben2.engine.boot()
        let effectsStore2 = CountdownAccountEffectsStore(storeDirectory: benDir)
        let openOnRestart = await effectsStore2.openSignOutAccountTag(preferred: benTag)
        #expect(openOnRestart == benTag)
        #expect(activityKit.liveSnapshot().count == 1)
        #expect(notifications.pendingSnapshot().count == 2)

        let facts2 = EngineCountdownFacts(
            engine: ben2.engine,
            effectsStore: effectsStore2,
            clock: clock,
            isForeground: { true }
        )
        let runner2 = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: recordStore,
            clock: clock,
            lock: CountdownEffectLock(),
            facts: facts2,
            scheduleBoundaryTimer: false
        )
        await ben2.engine.attachCountdownEffects(runner2)
        await runner2.handleLaunch()
        await runner2.waitUntilIdle()

        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(notifications.deliveredSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(recordStore.snapshot().records.isEmpty)
        let openAfterCleanup = await effectsStore2.openSignOutAccountTag(preferred: benTag)
        #expect(openAfterCleanup == nil)
        let hasOldEntry = await effectsStore2.hasEntry(for: benTag)
        #expect(hasOldEntry == false)
        let effectsFileURL = CountdownAccountEffectsStore.fileURL(forStoreDirectory: benDir)
        #expect(!FileManager.default.fileExists(atPath: effectsFileURL.path))

        // Sign Ben back in and verify final state per Ruling A: fresh tag, no surviving entry or
        // consumed/goneBoot from the previous sign-in.
        try await ben2.engine.signInForDevelopment(name: "ben")
        await ben2.engine.setActive(true)
        try await eventually("ben2 ready after re-sign-in") {
            let acc = await ben2.probe.account
            return acc.isReady
        }
        await runner2.handleLaunch()
        await runner2.waitUntilIdle()

        let signedBackInSnap = await facts2.snapshot()
        let newBenTag = try #require(signedBackInSnap.signedInAccountTag)
        #expect(newBenTag != benTag)
        #expect(signedBackInSnap.signOutOpenForAccountTag == nil)
        let hasOldAfterReSignIn = await effectsStore2.hasEntry(for: benTag)
        #expect(hasOldAfterReSignIn == false)
        let newEntry = await effectsStore2.entry(for: newBenTag, nowMs: baseNowMs)
        #expect(newEntry.consumed.isEmpty && newEntry.goneBoot.isEmpty && !newEntry.signOutOpen)

        await runner2.stop()
        await ben2.engine.setActive(false)
        await ana.engine.setActive(false)
    }

    /// Real engine triggers (L2 r1 F5): hold background passes to prove Hide acts through its
    /// dedicated `hide.atOnce` trigger (removing the unredacted reminder and redacting the record
    /// BEFORE any pass runs) and Leave acts through its dedicated `removeFirst` trigger (removing
    /// the pending reminder BEFORE any pass runs), then release passes to finish follow-up work.
    @Test func realEngineHideAndLeaveTriggersDriveRunner() async throws {
        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benPair = try await makePerson("ben", server: server)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])

        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let facts = EngineCountdownFacts(engine: ben.engine, clock: clock, isForeground: { true })
        let rules = RuleCollector()
        let runner = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: recordStore,
            clock: clock,
            lock: CountdownEffectLock(),
            facts: facts,
            scheduleBoundaryTimer: false,
            onRuleHit: { rule in rules.record(rule) }
        )
        await ben.engine.attachCountdownEffects(runner)

        let id = await sendCountdown(ana, "Secret spot", seconds: 600, in: group)
        try await eventually("countdown reaches Ben") {
            let item = await countdown(ben, id, in: group)
            return item?.phase == .running
        }
        let cdRaw = await countdown(ben, id, in: group)
        let cd = try #require(cdRaw)
        await runner.handleAnswer(.going, for: cd.key, fromRow: false)
        let setupDelivery = await ben.engine.countdownDeliveryTask
        await setupDelivery?.value
        await runner.waitUntilIdle()
        #expect(notifications.pendingSnapshot().first?.redacted == false)
        #expect(recordStore.record(for: cd.key)?.words == .full)
        #expect(activityKit.liveSnapshot().count == 1)

        // 1. Hold background passes so only Hide's dedicated `handleHide` trigger can act.
        await runner.setPassesHeld(true)
        let passesBeforeHide = await runner.passesRunCount
        rules.clear()

        let hid = await ben.engine.setHidden(true, messageID: id, conversationID: group)
        #expect(hid == true)
        let hideDelivery = await ben.engine.countdownDeliveryTask
        await hideDelivery?.value

        // Observe `hide.atOnce` removal & record redaction BEFORE any background pass runs.
        let passesAfterHideTrigger = await runner.passesRunCount
        #expect(passesAfterHideTrigger == passesBeforeHide)
        #expect(rules.snapshot().contains(CountdownEffectsRule.hideAtOnce))
        #expect(notifications.pendingSnapshot().isEmpty)
        let recAfterHide = recordStore.record(for: cd.key)
        #expect(recAfterHide?.words == .redacted && recAfterHide?.label == nil)

        // Release passes -> pass re-arms the redacted reminder cleanly.
        await runner.setPassesHeld(false)
        await runner.waitUntilIdle()
        #expect(notifications.pendingSnapshot().first?.redacted == true)
        #expect(activityKit.liveSnapshot().count == 1)

        // 2. Hold background passes again so only Leave's dedicated `handleLeave` -> `removeFirst` can act.
        await runner.setPassesHeld(true)
        let passesBeforeLeave = await runner.passesRunCount
        rules.clear()

        try await ben.engine.changeGroup(conversationID: group, change: .leave)
        let leaveDelivery = await ben.engine.countdownDeliveryTask
        await leaveDelivery?.value

        // Observe Leave's at-once `removeFirst` (`13.3#3`) BEFORE any background pass runs;
        // the live card stays live until the pass is released, confirming no pass ran.
        let passesAfterLeaveTrigger = await runner.passesRunCount
        #expect(passesAfterLeaveTrigger == passesBeforeLeave)
        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(rules.snapshot().contains(CountdownEffectsRule.wantsEndedRemoved))
        #expect(activityKit.liveSnapshot().count == 1)

        // Release passes -> pass finishes ending the live card and deleting the record.
        await runner.setPassesHeld(false)
        await runner.waitUntilIdle()
        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(recordStore.record(for: cd.key) == nil)

        await runner.stop()
        await ana.engine.setActive(false)
        await ben.engine.setActive(false)
    }

    /// L2 r1 #10: a countdown change committed from the stream notifies the runner immediately
    /// alongside `messagesCommitted`, BEFORE `ackCommitted`, `flushReceipts`, and publication.
    /// With `POST /v1/queue/ack` stalled, a committed cancel still removes the pending reminder
    /// and live card immediately while the ack remains held.
    @Test func streamCommittedCancelRemovesReminderWhileAckStalled() async throws {
        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benPair = try await makePerson("ben", server: server)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])

        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let facts = EngineCountdownFacts(engine: ben.engine, clock: clock, isForeground: { true })
        let runner = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: recordStore,
            clock: clock,
            lock: CountdownEffectLock(),
            facts: facts,
            scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(runner)

        let id = await sendCountdown(ana, "Board games", seconds: 600, in: group)
        try await eventually("countdown reaches Ben") {
            let item = await countdown(ben, id, in: group)
            return item?.phase == .running
        }
        let cdRaw = await countdown(ben, id, in: group)
        let cd = try #require(cdRaw)
        await runner.handleAnswer(.going, for: cd.key, fromRow: false)
        await runner.waitUntilIdle()
        #expect(notifications.pendingSnapshot().count == 1)
        #expect(activityKit.liveSnapshot().count == 1)

        // Hold Ben's queue ack on the server, then have Ana cancel the countdown.
        await server.hold("POST /v1/queue/ack", of: "ben")
        try await ana.engine.changeCountdown(messageID: id, conversationID: group, change: .cancel, words: "Cancelled")

        try await eventually("ack is stalled on server") {
            let waiting = await server.waitingCount("POST /v1/queue/ack")
            return waiting > 0
        }
        try await eventually("committed cancel removes reminder while ack is still stalled") {
            await runner.waitUntilIdle()
            return notifications.pendingSnapshot().isEmpty && activityKit.liveSnapshot().isEmpty
        }
        let stillHeld = await server.waitingCount("POST /v1/queue/ack")
        #expect(stillHeld > 0)

        await server.release("POST /v1/queue/ack")
        await runner.stop()
        await ana.engine.setActive(false)
        await ben.engine.setActive(false)
    }

    /// L2 r1 #8, F1 & Ruling B: real `MessagesEngine` + disk SQLite + `EngineCountdownFacts` +
    /// runner row 8 boundary:
    /// (a) a seen countdown in a left conversation lands in `EngineCountdownFacts.leftKeys` and a
    ///     pushed card for it ends immediately via `13.4#8left`, while a never-stored stray key
    ///     is absent from `leftKeys`;
    /// (b) a drain already in progress when that never-stored stray pushed card appears does NOT
    ///     qualify;
    /// (c) relaunching on the same SQLite store normalizes prior sightings so a new drain started
    ///     AFTER launch is still required;
    /// (d) once a post-launch drain starts and completes, the never-stored stray card ends via
    ///     `13.4#8end` (and NOT `13.4#8left`).
    @Test func unmatchedPushedCardRow8InProgressDrainAndRelaunch() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-row8-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)

        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])

        // Ben sees one countdown in `group` and then leaves `group`, so real `EngineCountdownFacts`
        // populates `leftKeys` for that seen key while `"unmatched-k1"` stays a never-stored stray.
        let seenID = await sendCountdown(ana, "Seen before leave", seconds: 600, in: group)
        try await eventually("seen countdown reaches Ben") {
            let item = await countdown(ben, seenID, in: group)
            return item?.phase == .running
        }
        let seenRaw = await countdown(ben, seenID, in: group)
        let seenKey = try #require(seenRaw).key
        try await ben.engine.changeGroup(conversationID: group, change: .leave)

        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, ensuringIn: benPair.secrets))

        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let effectsStore = CountdownAccountEffectsStore(storeDirectory: benDir)
        let rules1 = RuleCollector()
        let facts1 = EngineCountdownFacts(
            engine: ben.engine, effectsStore: effectsStore, clock: clock, isForeground: { true }
        )
        let runner1 = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts1, scheduleBoundaryTimer: false,
            onRuleHit: { rule in rules1.record(rule) }
        )
        await ben.engine.attachCountdownEffects(runner1)

        // Verify real adapter populates `leftKeys` for the seen left key only, and ends its pushed
        // card immediately via `13.4#8left`.
        let preSnap = await facts1.snapshot()
        #expect(preSnap.leftKeys.contains(seenKey))
        #expect(!preSnap.leftKeys.contains("unmatched-k1"))
        let seenLeftCard = activityKit.deliverPushToStart(
            accountTag: benTag, key: seenKey,
            content: CountdownCardContent(endServerMs: baseNowMs + 600_000, zero: false, stamp: 9),
            staleWallMs: baseNowMs + 600_000
        )
        await runner1.handleActivityEvent(.started(seenLeftCard))
        await runner1.waitUntilIdle()
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(rules1.snapshot().contains(CountdownEffectsRule.cardConversationLeft))
        rules1.clear()

        // Start a drain and stall it in flight (`GET /v1/queue` held).
        await server.hold("GET /v1/queue", of: "ben")
        let inFlightDrain = Task { await ben.engine.runCountdownCatchUp() }
        try await eventually("in-flight drain reaches server") {
            let waiting = await server.waitingCount("GET /v1/queue")
            return waiting > 0
        }
        let genWhileDraining = await ben.engine.queueDrainStartGeneration
        let completedWhileDraining = await ben.engine.queueCompletedDrainStartGeneration
        #expect(genWhileDraining > completedWhileDraining)

        // Never-stored stray card appears WHILE that drain is already in progress.
        let pushed = activityKit.deliverPushToStart(
            accountTag: benTag, key: "unmatched-k1",
            content: CountdownCardContent(endServerMs: baseNowMs + 600_000, zero: false, stamp: 10),
            staleWallMs: baseNowMs + 600_000
        )
        await runner1.handleActivityEvent(.started(pushed))
        await runner1.waitUntilIdle()

        let snapAfterSighting = await facts1.snapshot()
        #expect(snapAfterSighting.localByKey["unmatched-k1"]?.seenDrainByCardID[pushed.id] == genWhileDraining)
        #expect(activityKit.liveSnapshot().map(\.id) == [pushed.id])
        #expect(!rules1.snapshot().contains(CountdownEffectsRule.cardUnmatchedEnded))
        #expect(!rules1.snapshot().contains(CountdownEffectsRule.cardConversationLeft))

        // Detach runner1 before releasing the in-flight drain so it finishes cleanly without
        // automatically firing a follow-up drain before we inspect the boundary.
        await ben.engine.attachCountdownEffects(nil)
        await server.release("GET /v1/queue")
        let inFlightResult = await inFlightDrain.value
        #expect(inFlightResult == true)

        // Fail any new catch-up drain, then run a pass: the drain that started BEFORE sighting
        // completed (`completed == genWhileDraining == seenDrain`), which MUST NOT qualify!
        await server.fail("/v1/queue", times: 10, of: "ben")
        await runner1.runPassAndWait()

        let completedAfterInFlight = await ben.engine.queueCompletedDrainStartGeneration
        #expect(completedAfterInFlight == genWhileDraining)
        #expect(activityKit.liveSnapshot().map(\.id) == [pushed.id])
        #expect(!rules1.snapshot().contains(CountdownEffectsRule.cardUnmatchedEnded))

        // Stop process #1 and relaunch process #2 against the SAME SQLite directory & secrets.
        await runner1.stop()
        await ben.engine.setActive(false)

        let ben2 = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: benPair.secrets,
            directory: benDir, sleep: CountdownEngineTests.fastSleep
        )
        await ben2.engine.boot()
        let rules2 = RuleCollector()
        let facts2 = EngineCountdownFacts(
            engine: ben2.engine, effectsStore: effectsStore, clock: clock, isForeground: { true }
        )
        let runner2 = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts2, scheduleBoundaryTimer: false,
            onRuleHit: { rule in rules2.record(rule) }
        )
        await ben2.engine.attachCountdownEffects(runner2)

        // Prior sighting was normalized to 0 at launch before any drain starts in this process.
        let snapBeforeLaunch = await facts2.snapshot()
        #expect(snapBeforeLaunch.drainStartGeneration == 0)
        #expect(snapBeforeLaunch.completedDrainStartGeneration == 0)
        #expect(snapBeforeLaunch.localByKey["unmatched-k1"]?.seenDrainByCardID[pushed.id] == 0)
        #expect(snapBeforeLaunch.leftKeys.contains(seenKey))
        #expect(!snapBeforeLaunch.leftKeys.contains("unmatched-k1"))

        // With new drains still failing, the launch pass does NOT end the card.
        await runner2.handleLaunch()
        await runner2.waitUntilIdle()

        let snapAfterLaunch = await facts2.snapshot()
        #expect(snapAfterLaunch.completedDrainStartGeneration == 0)
        #expect(snapAfterLaunch.localByKey["unmatched-k1"]?.seenDrainByCardID[pushed.id] == 0)
        #expect(activityKit.liveSnapshot().map(\.id) == [pushed.id])
        #expect(!rules2.snapshot().contains(CountdownEffectsRule.cardUnmatchedEnded))

        // Now allow drains and run a fresh drain that STARTED after relaunch -> qualifies and ends
        // the never-stored stray card via `13.4#8end` (and NOT `13.4#8left`).
        await server.fail("/v1/queue", times: 0, of: "ben")
        let postLaunchDrainOK = await ben2.engine.runCountdownCatchUp()
        #expect(postLaunchDrainOK == true)
        try await eventually("post-launch drain ends unmatched card") {
            await runner2.waitUntilIdle()
            return activityKit.liveSnapshot().isEmpty
        }
        #expect(rules2.snapshot().contains(CountdownEffectsRule.cardUnmatchedEnded))
        #expect(!rules2.snapshot().contains(CountdownEffectsRule.cardConversationLeft))

        await runner2.stop()
        await ben2.engine.setActive(false)
        await ana.engine.setActive(false)
    }

    /// L2 r1 #15: `MessagesService.attachCountdownEffects` installs the runner onto `MessagesEngine`
    /// via the engine actor executor (no `CountdownEffectsHolder` lock on the main thread), and
    /// `CountdownEffectsRunner.observeServerTime` registers `ServerTime.onSample` off the main
    /// actor and triggers `handleTimeChange()` when a server-time sample arrives.
    @Test func attachCountdownEffectsAndObserveServerTimeWorkOffMainThread() async throws {
        let server = FakeServer()
        let benPair = try await makePerson("ben", server: server)
        let ben = benPair.device

        let clock = FakeClock(serverNowMs: 10_000_000, sampled: false, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let facts = FakeFactsSource(initial: CountdownFactsSnapshot(signedInAccountTag: "acctA", isForeground: true, drainsCompleted: 1))
        facts.setFold(CountdownFoldSnapshot(
            key: "k1", conversationID: "c1", messageID: "m1", thread: "t1", title: "Ana",
            senderName: "Ana", senderAccountID: "s1", isGroup: false, label: "Ready", seq: 1,
            startServerMs: 9_940_000, endServerMs: 10_600_000, state: .running,
            held: true, void: false, member: true, deleted: false, isMine: false, provisional: false,
            senderLeft: false, goingNames: [], effectiveAnswer: .going, selectionAnswer: .going,
            isHidden: false, isMuted: false, senderBlocked: false, isSuppressed: false, historyIncomplete: false
        ))
        let runner = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts, scheduleBoundaryTimer: false
        )

        // 1. Main-actor `MessagesService.attachCountdownEffects` dispatches installation onto the
        //    engine's actor executor with no synchronous lock on the main thread.
        let service = await MainActor.run {
            let s = MessagesService(backend: ben.engine)
            s.attachCountdownEffects(runner)
            return s
        }
        try await eventually("engine receives runner via actor executor") {
            let attached = await ben.engine.countdownEffects
            return attached === runner
        }
        let serviceRunner = await MainActor.run { service.countdownEffects }
        #expect(serviceRunner === runner)

        // 2. `observeServerTime` registers `onSample` on the runner's actor executor (off main
        //    thread) and a server sample drives `handleTimeChange()` to arm the waiting countdown.
        let serverTime = ServerTime(continuousNs: { 1_000_000_000 }, bootSession: { 1 })
        await runner.observeServerTime(serverTime)
        await runner.runPassAndWait()
        #expect(notifications.pendingSnapshot().isEmpty)

        clock.sample(skewMs: 0)
        serverTime.observe(serverMs: 10_000_000)
        try await eventually("serverTime sample drives runner.handleTimeChange()") {
            await runner.waitUntilIdle()
            return notifications.pendingSnapshot().count == 1
        }

        // 3. Guard against reintroducing main-thread locks in AppMessages / MessagesEngine.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // MessagesTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // PlainKit
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // worktree root
        let appMessagesSource = try String(contentsOf: repoRoot.appending(path: "Plain/AppMessages.swift"), encoding: .utf8)
        let engineCountdownSource = try String(contentsOf: repoRoot.appending(path: "Packages/PlainKit/Sources/Messages/Engine/MessagesEngine+Countdown.swift"), encoding: .utf8)
        #expect(!appMessagesSource.contains("ServerTime.shared.onSample ="))
        #expect(!engineCountdownSource.contains("class CountdownEffectsHolder"))

        await runner.stop()
        await ben.engine.setActive(false)
    }

    // MARK: L2 Review Round 1 — Part D Attach-Gap Buffer, Replay & ServerTime Tests (#15)

    private static func makeFold(
        key: String, conversationID: String, label: String,
        startServerMs: UInt64, endServerMs: UInt64, answer: CountdownAnswer? = .going
    ) -> CountdownFoldSnapshot {
        CountdownFoldSnapshot(
            key: key, conversationID: conversationID, messageID: "m-" + key, thread: "t-" + conversationID,
            title: "Ana", senderName: "Ana", senderAccountID: "s1", isGroup: false, label: label,
            seq: 1, startServerMs: startServerMs, endServerMs: endServerMs, state: .running,
            held: true, void: false, member: true, deleted: false, isMine: false, provisional: false,
            senderLeft: false, goingNames: [], effectiveAnswer: answer, selectionAnswer: answer,
            isHidden: false, isMuted: false, senderBlocked: false, isSuppressed: false, historyIncomplete: false
        )
    }

    private final class RuleCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var rules: [String] = []

        func record(_ rule: String) {
            lock.lock(); defer { lock.unlock() }
            rules.append(rule)
        }

        func snapshot() -> [String] {
            lock.lock(); defer { lock.unlock() }
            return rules
        }

        func clear() {
            lock.lock(); defer { lock.unlock() }
            rules.removeAll()
        }
    }

    private final class StallingEngineFacts: CountdownFactsSource, @unchecked Sendable {
        typealias BeforeAnswerHook = @Sendable (CountdownAnswer?, String, Bool) async -> Void
        private let base: EngineCountdownFacts
        private let lock = NSLock()
        private var beforeAnswerHook: BeforeAnswerHook?

        init(base: EngineCountdownFacts) {
            self.base = base
        }

        func setBeforeAnswerHook(_ hook: BeforeAnswerHook?) {
            lock.lock(); defer { lock.unlock() }
            beforeAnswerHook = hook
        }

        func snapshot() async -> CountdownFactsSnapshot {
            await base.snapshot()
        }

        func saveLocalState(
            _ state: CountdownLocalState,
            for key: String,
            accountTag: String?,
            expectedGeneration: UInt64?
        ) async {
            await base.saveLocalState(state, for: key, accountTag: accountTag, expectedGeneration: expectedGeneration)
        }

        func setSignOutOpen(for accountTag: String) async throws {
            try await base.setSignOutOpen(for: accountTag)
        }

        func completeSignOut(for accountTag: String) async throws {
            try await base.completeSignOut(for: accountTag)
        }

        func recordAnswer(
            _ answer: CountdownAnswer?,
            for key: String,
            fromRow: Bool,
            expectedOwnership: CountdownOpOwnership?
        ) async -> CountdownAnswerOutcome {
            let hook: BeforeAnswerHook? = {
                lock.lock(); defer { lock.unlock() }
                return beforeAnswerHook
            }()
            if let hook {
                await hook(answer, key, fromRow)
            }
            return await base.recordAnswer(answer, for: key, fromRow: fromRow, expectedOwnership: expectedOwnership)
        }

        @discardableResult
        func requestCatchUp() async -> Bool {
            await base.requestCatchUp()
        }

        func isFoldHiddenSync(for key: String) -> Bool {
            base.isFoldHiddenSync(for: key)
        }
    }

    private final class OrderLog: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []

        func append(_ entry: String) {
            lock.lock(); defer { lock.unlock() }
            entries.append(entry)
        }

        func snapshot() -> [String] {
            lock.lock(); defer { lock.unlock() }
            return entries
        }
    }

    private final class OneShotGate: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false

        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if claimed { return false }
            claimed = true
            return true
        }
    }

    private final class OrderRecordingFacts: CountdownFactsSource, @unchecked Sendable {
        private let base: FakeFactsSource
        private let log: OrderLog
        private let watchedChatOpenKey: String
        private let watchedChatOpenLabel: String
        private let lock = NSLock()
        private var chatOpenedAtSignOut: Bool?

        init(
            base: FakeFactsSource,
            log: OrderLog,
            watchedChatOpenKey: String,
            watchedChatOpenLabel: String
        ) {
            self.base = base
            self.log = log
            self.watchedChatOpenKey = watchedChatOpenKey
            self.watchedChatOpenLabel = watchedChatOpenLabel
        }

        var watchedChatOpenedAtSignOut: Bool? {
            lock.lock(); defer { lock.unlock() }
            return chatOpenedAtSignOut
        }

        private func recordChatOpenedAtSignOut(_ value: Bool) {
            lock.lock(); defer { lock.unlock() }
            chatOpenedAtSignOut = value
        }

        func snapshot() async -> CountdownFactsSnapshot {
            await base.snapshot()
        }

        func saveLocalState(
            _ state: CountdownLocalState,
            for key: String,
            accountTag: String?,
            expectedGeneration: UInt64?
        ) async {
            let wasOpened = base.localState(for: key).chatOpened
            await base.saveLocalState(state, for: key, accountTag: accountTag, expectedGeneration: expectedGeneration)
            if key == watchedChatOpenKey, !wasOpened, state.chatOpened {
                log.append(watchedChatOpenLabel)
            }
        }

        func setSignOutOpen(for accountTag: String) async throws {
            // Capture `watchedChatOpenKey.chatOpened` as Sign Out begins (before Sign Out removes
            // the delivered row and erases account local state per lead ruling A).
            recordChatOpenedAtSignOut(base.localState(for: watchedChatOpenKey).chatOpened)
            log.append("signOut:\(accountTag)")
            try await base.setSignOutOpen(for: accountTag)
        }

        func completeSignOut(for accountTag: String) async throws {
            try await base.completeSignOut(for: accountTag)
        }

        func recordAnswer(
            _ answer: CountdownAnswer?,
            for key: String,
            fromRow: Bool,
            expectedOwnership: CountdownOpOwnership?
        ) async -> CountdownAnswerOutcome {
            await base.recordAnswer(answer, for: key, fromRow: fromRow, expectedOwnership: expectedOwnership)
        }

        @discardableResult
        func requestCatchUp() async -> Bool {
            await base.requestCatchUp()
        }

        func isFoldHiddenSync(for key: String) -> Bool {
            base.isFoldHiddenSync(for: key)
        }
    }

    /// L2 r1 #15a: a stop event (`leave`) emitted by `MessagesEngine` while no runner is attached
    /// is buffered and replayed once the runner attaches, ending the live card and removing the
    /// pending reminder.
    @Test func eventBeforeAttachIsApplied() async throws {
        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benPair = try await makePerson("ben", server: server)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])

        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let facts = EngineCountdownFacts(engine: ben.engine, clock: clock, isForeground: { true })
        let runner = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: recordStore,
            clock: clock,
            lock: CountdownEffectLock(),
            facts: facts,
            scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(runner)

        let id = await sendCountdown(ana, "Late night", seconds: 600, in: group)
        try await eventually("countdown reaches Ben") {
            let item = await countdown(ben, id, in: group)
            return item?.phase == .running
        }
        let cdRaw = await countdown(ben, id, in: group)
        let cd = try #require(cdRaw)
        await runner.handleAnswer(.going, for: cd.key, fromRow: false)
        let setupDelivery = await ben.engine.countdownDeliveryTask
        await setupDelivery?.value
        await runner.waitUntilIdle()

        #expect(notifications.pendingSnapshot().count == 1)
        #expect(activityKit.liveSnapshot().count == 1)
        #expect(recordStore.record(for: cd.key) != nil)

        // Detach runner so `leave` is emitted while `countdownEffects == nil`.
        await ben.engine.attachCountdownEffects(nil)
        let detachedRunner = await ben.engine.countdownEffects
        #expect(detachedRunner == nil)

        try await ben.engine.changeGroup(conversationID: group, change: .leave)
        await ben.engine.setActive(false)

        // While detached, card and pending reminder still exist; leave is buffered on the engine.
        #expect(notifications.pendingSnapshot().count == 1)
        #expect(activityKit.liveSnapshot().count == 1)

        // Attaching the runner replays the buffered leave and clears the card, reminder, and record.
        await ben.engine.attachCountdownEffects(runner)
        let replay = await ben.engine.countdownDeliveryTask
        await replay?.value
        await runner.waitUntilIdle()

        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(recordStore.record(for: cd.key) == nil)

        await runner.stop()
        await ana.engine.setActive(false)
    }

    /// L2 r1 #15b: sign-out emitted before attach is buffered (preserving its `accountTag` captured
    /// before Keychain erasure), replayed on attach, sets `lastCountdownSignOutTask`, and clears
    /// every card, pending reminder, and App Group record of that account before the task finishes.
    @Test func signOutBeforeAttachIsAppliedAndAwaited() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-signout-attach-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])

        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let effectsStore = CountdownAccountEffectsStore(storeDirectory: benDir)
        let facts = EngineCountdownFacts(
            engine: ben.engine,
            effectsStore: effectsStore,
            clock: clock,
            isForeground: { true }
        )
        let runner = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: recordStore,
            clock: clock,
            lock: CountdownEffectLock(),
            facts: facts,
            scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(runner)

        let id = await sendCountdown(ana, "Flight", seconds: 600, in: group)
        try await eventually("countdown reaches Ben") {
            let item = await countdown(ben, id, in: group)
            return item?.phase == .running
        }
        let cdRaw = await countdown(ben, id, in: group)
        let cd = try #require(cdRaw)
        await runner.handleAnswer(.going, for: cd.key, fromRow: false)
        let setupDelivery = await ben.engine.countdownDeliveryTask
        await setupDelivery?.value
        await runner.waitUntilIdle()

        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, readingFrom: benPair.secrets))

        #expect(notifications.pendingSnapshot().count == 1)
        #expect(activityKit.liveSnapshot().count == 1)
        #expect(recordStore.record(for: cd.key) != nil)

        // Detach runner before sign-out so sign-out buffers instead of running live.
        await ben.engine.attachCountdownEffects(nil)
        try await ben.engine.signOut()

        let taskBeforeAttach = await ben.engine.lastCountdownSignOutTask
        #expect(taskBeforeAttach == nil)
        #expect(notifications.pendingSnapshot().count == 1)
        #expect(activityKit.liveSnapshot().count == 1)

        // Attaching the runner replays sign-out and sets `lastCountdownSignOutTask` synchronously.
        await ben.engine.attachCountdownEffects(runner)
        let signOutTaskRaw = await ben.engine.lastCountdownSignOutTask
        let signOutTask = try #require(signOutTaskRaw)
        await signOutTask.value

        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(notifications.deliveredSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(recordStore.snapshot().records.isEmpty)
        let openAfterSignOut = await effectsStore.openSignOutAccountTag(preferred: benTag)
        #expect(openAfterSignOut == nil)

        await runner.stop()
        await ana.engine.setActive(false)
    }

    /// L2 r1 #15c: buffered events replay sequentially in original order inside a single task, and
    /// a live event emitted immediately after attach while replay is running waits behind the
    /// replay instead of overtaking it.
    @Test func replayKeepsOrderAndLiveEventsDoNotOvertake() async throws {
        let server = FakeServer()
        let ben = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: InMemorySecretStore(),
            sleep: CountdownEngineTests.fastSleep
        )

        let nowMs: UInt64 = 10_000_000
        let clock = FakeClock(serverNowMs: nowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let baseFacts = FakeFactsSource(initial: CountdownFactsSnapshot(signedInAccountTag: "acctA", isForeground: true, drainsCompleted: 1))
        baseFacts.setFold(Self.makeFold(
            key: "k1", conversationID: "c1", label: "First",
            startServerMs: nowMs - 60_000, endServerMs: nowMs + 600_000
        ))
        baseFacts.setFold(Self.makeFold(
            key: "k2", conversationID: "c2", label: "Second",
            startServerMs: nowMs - 60_000, endServerMs: nowMs + 900_000
        ))
        let orderLog = OrderLog()
        let recordingFacts = OrderRecordingFacts(
            base: baseFacts,
            log: orderLog,
            watchedChatOpenKey: "k2",
            watchedChatOpenLabel: "chatOpen:c2"
        )
        let runner = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: recordStore,
            clock: clock,
            lock: CountdownEffectLock(),
            facts: recordingFacts,
            scheduleBoundaryTimer: false
        )

        // Arm both countdowns, then fire k2's reminder so k2 holds a delivered row awaiting chatOpen.
        await runner.runPassAndWait()
        #expect(recordStore.record(for: "k1")?.words == .full)
        let k2ReminderID = CountdownEffects.reminderID(accountTag: "acctA", key: "k2")
        #expect(notifications.fire(id: k2ReminderID))
        await runner.runPassAndWait()
        #expect(notifications.deliveredSnapshot().contains { $0.key == "k2" })
        #expect(baseFacts.localState(for: "k2").chatOpened == false)

        // Mark k1 hidden so buffered event #1 (`hide("k1")`) redacts k1's record via `recordStore.update`.
        baseFacts.mutate { s in s.foldsByKey["k1"]?.isHidden = true }

        // Pause buffered event #1 mid-execution so we can prove buffered #2 and live #3 both wait.
        let gate = OneShotGate()
        let (enteredStream, enteredCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        recordStore.setBeforeUpdateHook {
            guard gate.claim() else { return }
            orderLog.append("hide:k1")
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            enteredCont.yield(releaseCont)
            enteredCont.finish()
            for await _ in releaseStream { break }
        }

        // Buffer two ordered events while detached: hide(k1) then chatOpen(c2).
        let bufferedInitially = await ben.engine.pendingCountdownEffects
        #expect(bufferedInitially.isEmpty)
        await ben.engine.notifyCountdownHide(key: "k1")
        await ben.engine.notifyCountdownChatOpen(conversationID: "c2")
        #expect(orderLog.snapshot().isEmpty)

        // Attach starts one replay task; wait until event #1 is actively paused inside replay.
        await ben.engine.attachCountdownEffects(runner)
        let deliveryTaskRaw = await ben.engine.countdownDeliveryTask
        _ = try #require(deliveryTaskRaw)
        var iter = enteredStream.makeAsyncIterator()
        let nextCont = await iter.next()
        let releaseFirst = try #require(nextCont)
        recordStore.setBeforeUpdateHook(nil)

        // Neither buffered #2 nor any later event has run while #1 is in flight.
        #expect(orderLog.snapshot() == ["hide:k1"])

        // Emit live event #3 (`signOut`) right after attach while replay is still running.
        // If live #3 overtook replay, it would clear the account before `chatOpen(c2)` could mark k2.
        await ben.engine.notifyCountdownSignOut(accountTag: "acctA")
        for _ in 0..<5 {
            await Task.yield()
        }
        #expect(orderLog.snapshot() == ["hide:k1"])
        #expect(baseFacts.currentSnapshot().signOutOpenForAccountTag == nil)
        #expect(baseFacts.localState(for: "k2").chatOpened == false)

        // Hold background passes across the replay-to-sign-out handoff so a pass scheduled by
        // `hide:k1` / `chatOpen:c2` cannot remove `k2`'s row and clear `k2.chatOpened` before
        // `setSignOutOpen` runs and captures it.
        await runner.setPassesHeld(true)

        // Release #1 and wait for the serialized replay + live sign-out to complete.
        releaseFirst.yield()
        releaseFirst.finish()
        let signOutTaskRaw = await ben.engine.lastCountdownSignOutTask
        let signOutTask = try #require(signOutTaskRaw)
        await signOutTask.value
        await runner.setPassesHeld(false)
        await runner.waitUntilIdle()

        #expect(orderLog.snapshot() == ["hide:k1", "chatOpen:c2", "signOut:acctA"])
        // Ordering proof: buffered `chatOpen(c2)` had already marked `k2.chatOpened == true` at
        // the moment live `signOut(acctA)` began.
        #expect(recordingFacts.watchedChatOpenedAtSignOut == true)
        // Lead ruling A (2026-12-13: nothing about the account survives Sign Out on the device)
        // and `CountdownEffects.reconciled` (`CountdownEffects.swift:1010-1013`): once Sign Out
        // removes `k2`'s delivered row and completes, `k2`'s row/card local state is cleared.
        #expect(baseFacts.localState(for: "k2").chatOpened == false)
        #expect(baseFacts.localState(for: "k2").seenCardIDs.isEmpty)
        #expect(baseFacts.localState(for: "k2").seenDrainByCardID.isEmpty)
        #expect(baseFacts.currentSnapshot().signedInAccountTag == nil)
        #expect(baseFacts.currentSnapshot().signOutOpenForAccountTag == nil)
        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(notifications.deliveredSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(recordStore.snapshot().records.isEmpty)
        #expect(baseFacts.signOutCompletions == ["acctA"])

        await runner.stop()
    }

    /// L2 r1 #15d: filling the pre-attach buffer past `CountdownChoices.maxBufferedEffectsBeforeAttach`
    /// collapses droppable triggers into a single `.schedulePass` marker while preserving every
    /// stop event in original order, so stop events still apply once the runner attaches.
    @Test func bufferOverflowKeepsStopEvents() async throws {
        // Pure compaction invariants: stop events keep order; droppable events collapse to one marker.
        var compacted: [PendingCountdownEffect] = []
        let smallCap = 4
        MessagesEngine.appendBufferedCountdownEffect(.drained(keys: ["d1"]), to: &compacted, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.hide(key: "h1"), to: &compacted, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.chatOpen(conversationID: "c1"), to: &compacted, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.signOut(accountTag: "t1"), to: &compacted, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.plainReaction(key: "p1"), to: &compacted, limit: smallCap)
        #expect(compacted == [.hide(key: "h1"), .signOut(accountTag: "t1"), .schedulePass])
        MessagesEngine.appendBufferedCountdownEffect(.block(keys: ["b1"]), to: &compacted, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.deleteConversation(keys: ["x1"]), to: &compacted, limit: smallCap)
        #expect(compacted == [
            .hide(key: "h1"),
            .signOut(accountTag: "t1"),
            .schedulePass,
            .block(keys: ["b1"]),
            .deleteConversation(keys: ["x1"]),
        ])

        // End-to-end through the real engine and runner: flood past the bound before and after a leave.
        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benPair = try await makePerson("ben", server: server)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])

        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let facts = EngineCountdownFacts(engine: ben.engine, clock: clock, isForeground: { true })
        let runner = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: recordStore,
            clock: clock,
            lock: CountdownEffectLock(),
            facts: facts,
            scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(runner)

        let id = await sendCountdown(ana, "Boardwalk", seconds: 600, in: group)
        try await eventually("countdown reaches Ben") {
            let item = await countdown(ben, id, in: group)
            return item?.phase == .running
        }
        let cdRaw = await countdown(ben, id, in: group)
        let cd = try #require(cdRaw)
        await runner.handleAnswer(.going, for: cd.key, fromRow: false)
        let setupDelivery = await ben.engine.countdownDeliveryTask
        await setupDelivery?.value
        await runner.waitUntilIdle()

        #expect(notifications.pendingSnapshot().count == 1)
        #expect(activityKit.liveSnapshot().count == 1)
        #expect(recordStore.record(for: cd.key) != nil)

        await ben.engine.attachCountdownEffects(nil)
        let bound = CountdownChoices.maxBufferedEffectsBeforeAttach
        #expect(bound > 0)

        for i in 0..<(bound + 10) {
            switch i % 4 {
            case 0: await ben.engine.notifyCountdownDrained(keys: ["drop-\(i)"])
            case 1: await ben.engine.notifyCountdownSchedulePass()
            case 2: await ben.engine.notifyCountdownChatOpen(conversationID: "conv-\(i)")
            default: await ben.engine.notifyCountdownPlainReaction(key: "drop-\(i)")
            }
        }
        try await ben.engine.changeGroup(conversationID: group, change: .leave)
        await ben.engine.setActive(false)
        for i in 0..<(bound + 10) {
            switch i % 4 {
            case 0: await ben.engine.notifyCountdownDrained(keys: ["after-\(i)"])
            case 1: await ben.engine.notifyCountdownSchedulePass()
            case 2: await ben.engine.notifyCountdownChatOpen(conversationID: "after-conv-\(i)")
            default: await ben.engine.notifyCountdownPlainReaction(key: "after-\(i)")
            }
        }

        let buffered = await ben.engine.pendingCountdownEffects
        #expect(buffered.count <= bound)
        #expect(buffered.contains(.leave(keys: nil)))

        await ben.engine.attachCountdownEffects(runner)
        let replay = await ben.engine.countdownDeliveryTask
        await replay?.value
        await runner.waitUntilIdle()

        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(recordStore.record(for: cd.key) == nil)

        await runner.stop()
        await ana.engine.setActive(false)
    }

    /// L2 r1 #15e: a `ServerTime` sample recorded BEFORE `CountdownEffectsRunner.observeServerTime`
    /// is applied immediately upon registration without waiting for another sample.
    @Test func sampleBeforeObserveIsApplied() async throws {
        let wallMs: UInt64 = 10_000_000
        let sampleOffsetMs: Int64 = 45_000
        let sampledServerMs: UInt64 = 10_045_000
        let endServerMs: UInt64 = 10_645_000

        let serverTime = ServerTime(continuousNs: { 1_000_000_000 }, bootSession: { 1 })
        let systemClock = SystemCountdownClock(serverTime: serverTime, wallNow: { wallMs })
        let fakeWallClock = FakeClock(serverNowMs: wallMs, wallOffsetMs: 0, sampled: false, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: fakeWallClock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: fakeWallClock, recordStore: recordStore)
        let facts = FakeFactsSource(initial: CountdownFactsSnapshot(signedInAccountTag: "acctA", isForeground: true, drainsCompleted: 1))
        facts.setFold(Self.makeFold(
            key: "k1", conversationID: "c1", label: "Kickoff",
            startServerMs: sampledServerMs - 60_000, endServerMs: endServerMs
        ))
        let runner = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: recordStore,
            clock: systemClock,
            lock: CountdownEffectLock(),
            facts: facts,
            scheduleBoundaryTimer: false
        )

        // Before any sample, an ordinary pass cannot arm reminders or write records.
        await runner.runPassAndWait()
        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(recordStore.record(for: "k1") == nil)
        #expect(activityKit.liveSnapshot().isEmpty)

        // Take a ServerTime sample BEFORE `observeServerTime` registers `onSample`.
        serverTime.observe(serverMs: sampledServerMs)
        await runner.waitUntilIdle()
        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(recordStore.record(for: "k1") == nil)

        // Registering the observer calls `handleTimeChange()` once so the earlier sample applies.
        await runner.observeServerTime(serverTime)
        await runner.waitUntilIdle()

        let pending = notifications.pendingSnapshot()
        #expect(pending.count == 1)
        let req = try #require(pending.first)
        #expect(req.endServerMs == endServerMs)
        #expect(req.fireWallMs == wallMs + 600_000)

        let record = try #require(recordStore.record(for: "k1"))
        #expect(record.serverMinusWallMs == sampleOffsetMs)
        #expect(activityKit.liveSnapshot().count == 1)

        await runner.stop()
    }

    // MARK: L2 Review Round 1 — Part C Ruling A & Sign-Out Ordering Pin Tests (4d, #5)

    /// Lead Ruling A (4d): through the real engine sign-out path with fake system ports:
    /// 1. Completed Sign Out erases all account state in `CountdownAccountEffectsStore` (consumed,
    ///    goneBoot, legacy file, and the sibling JSON file itself), App Group records, pending &
    ///    delivered reminders, live cards, and the open sign-out intent once cleanup finishes.
    /// 2. A crash after the open sign-out intent is written and before cleanup runs preserves ONLY
    ///    the open sign-out intent (consumed/goneBoot already gone) so the next launch finishes
    ///    cleanup and then removes the intent and file completely.
    @Test func signOutLeavesNothingOfAccountAndCrashAfterIntentFinishesCleanupOnNextLaunch() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-ruling-a-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let ana = anaPair.device

        // --- Part 1: completed real Sign Out leaves zero account residue on disk or in fakes ---
        let benDir = tempDir.appending(path: "ben1", directoryHint: .isDirectory)
        let benPair = try await makePerson("ben1", server: server, directory: benDir)
        let ben = benPair.device
        let group1 = try await makeGroup(of: ana, with: [ben])

        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let effectsStore = CountdownAccountEffectsStore(storeDirectory: benDir)
        let facts = EngineCountdownFacts(
            engine: ben.engine, effectsStore: effectsStore, clock: clock, isForeground: { true }
        )
        let runner = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts, scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(runner)

        // Countdown #1: arm, fire (consumed in effectsStore), and swipe card (goneBoot in effectsStore).
        let id1 = await sendCountdown(ana, "First", seconds: 600, in: group1)
        try await eventually("countdown 1 reaches ben1") {
            let item = await countdown(ben, id1, in: group1)
            return item?.phase == .running
        }
        let cd1Raw = await countdown(ben, id1, in: group1)
        let cd1 = try #require(cd1Raw)
        await runner.handleAnswer(.going, for: cd1.key, fromRow: false)
        await runner.waitUntilIdle()

        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, readingFrom: benPair.secrets))
        let remID1 = CountdownEffects.reminderID(accountTag: benTag, key: cd1.key)
        let card1ID = try #require(activityKit.liveSnapshot().first?.id)
        #expect(notifications.fire(id: remID1))
        #expect(activityKit.swipe(cardID: card1ID))
        await runner.runPassAndWait()

        // Countdown #2: active pending reminder + live card + App Group record.
        let id2 = await sendCountdown(ana, "Second", seconds: 600, in: group1)
        try await eventually("countdown 2 reaches ben1") {
            let item = await countdown(ben, id2, in: group1)
            return item?.phase == .running
        }
        let cd2Raw = await countdown(ben, id2, in: group1)
        let cd2 = try #require(cd2Raw)
        await runner.handleAnswer(.going, for: cd2.key, fromRow: false)
        await runner.waitUntilIdle()

        let entryBefore = await effectsStore.entry(for: benTag, nowMs: baseNowMs)
        #expect(entryBefore.consumed.keys.contains(cd1.key))
        #expect(entryBefore.goneBoot.keys.contains(cd1.key))
        #expect(notifications.pendingSnapshot().count == 1)
        #expect(activityKit.liveSnapshot().count == 1)
        #expect(recordStore.record(for: cd2.key) != nil)

        // Seed an unmigrated legacy `<dir>.countdowns.json` right before Sign Out so Sign Out itself
        // must remove it rather than leaving it for a subsequent account.
        let legacyURL = CountdownAccountEffectsStore.legacyTombstonesURL(forStoreDirectory: benDir)
        let effectsURL = CountdownAccountEffectsStore.fileURL(forStoreDirectory: benDir)
        try Data("{\"consumed\":{\"k_legacy\":\(baseNowMs + 600_000)}}".utf8).write(to: legacyURL, options: .atomic)
        #expect(FileManager.default.fileExists(atPath: legacyURL.path))

        try await ben.engine.signOut()
        await runner.waitUntilIdle()

        // Ruling A assertions: ZERO entries, ZERO files, ZERO reminders, ZERO cards, ZERO records.
        let reloadedEffects = CountdownAccountEffectsStore(storeDirectory: benDir)
        let hasEntryAfter = await reloadedEffects.hasEntry(for: benTag)
        let openAfter = await reloadedEffects.openSignOutAccountTag(preferred: benTag)
        let entryAfter = await reloadedEffects.entry(for: benTag, nowMs: baseNowMs)
        #expect(hasEntryAfter == false)
        #expect(openAfter == nil)
        #expect(entryAfter == CountdownAccountEffectsEntry())
        #expect(!FileManager.default.fileExists(atPath: effectsURL.path))
        #expect(!FileManager.default.fileExists(atPath: legacyURL.path))
        #expect(recordStore.snapshot().records.isEmpty)
        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(notifications.deliveredSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)

        await runner.stop()
        await ben.engine.setActive(false)

        // --- Part 2: crash right after open sign-out intent is written, BEFORE cleanup runs ---
        let crashDir = tempDir.appending(path: "benCrash", directoryHint: .isDirectory)
        let crashPair = try await makePerson("benCrash", server: server, directory: crashDir)
        let benCrash = crashPair.device
        let group2 = try await makeGroup(of: ana, with: [benCrash])

        let crashNotifications = FakeNotificationCenter(clock: clock)
        let crashRecordStore = FakeRecordStore()
        let crashActivityKit = FakeActivityKit(clock: clock, recordStore: crashRecordStore)
        let crashEffectsStore = CountdownAccountEffectsStore(storeDirectory: crashDir)
        let crashFacts = EngineCountdownFacts(
            engine: benCrash.engine, effectsStore: crashEffectsStore, clock: clock, isForeground: { true }
        )
        let crashRunner = CountdownEffectsRunner(
            notifications: crashNotifications, activityKit: crashActivityKit, recordStore: crashRecordStore,
            clock: clock, lock: CountdownEffectLock(), facts: crashFacts, scheduleBoundaryTimer: false
        )
        await benCrash.engine.attachCountdownEffects(crashRunner)

        let id3 = await sendCountdown(ana, "Crash test", seconds: 600, in: group2)
        try await eventually("countdown 3 reaches benCrash") {
            let item = await countdown(benCrash, id3, in: group2)
            return item?.phase == .running
        }
        let cd3Raw = await countdown(benCrash, id3, in: group2)
        let cd3 = try #require(cd3Raw)
        await crashRunner.handleAnswer(.going, for: cd3.key, fromRow: false)
        await crashRunner.waitUntilIdle()

        let crashAccountStr = await benCrash.accountID
        let crashAccountID = try #require(ID16(uuidString: crashAccountStr))
        let crashTag = try #require(CountdownAccountTag.make(account: crashAccountID, readingFrom: crashPair.secrets))
        await crashEffectsStore.recordConsumed(key: "k_prior", accountTag: crashTag, nowMs: baseNowMs)
        #expect(crashNotifications.pendingSnapshot().count == 1)
        #expect(crashActivityKit.liveSnapshot().count == 1)
        #expect(crashRecordStore.record(for: cd3.key) != nil)

        // Detach runner to simulate process termination immediately after `performEraseLocal`
        // persists the open sign-out intent and removes the store, BEFORE cleanup executes.
        await benCrash.engine.attachCountdownEffects(nil)
        await crashRunner.stop()
        try await benCrash.engine.signOut()
        await benCrash.engine.setActive(false)

        // Open sign-out intent survives the crash (with consumed already erased), while system
        // artifacts still await cleanup by the next launch.
        let crashEffectsURL = CountdownAccountEffectsStore.fileURL(forStoreDirectory: crashDir)
        #expect(FileManager.default.fileExists(atPath: crashEffectsURL.path))
        let freshEffectsStore = CountdownAccountEffectsStore(storeDirectory: crashDir)
        let openAfterCrash = await freshEffectsStore.openSignOutAccountTag(preferred: crashTag)
        let entryAfterCrash = await freshEffectsStore.entry(for: crashTag, nowMs: baseNowMs)
        #expect(openAfterCrash == crashTag)
        #expect(entryAfterCrash == CountdownAccountEffectsEntry(signOutOpen: true))
        #expect(crashNotifications.pendingSnapshot().count == 1)
        #expect(crashActivityKit.liveSnapshot().count == 1)
        #expect(crashRecordStore.record(for: cd3.key) != nil)

        // Next launch finishes the cleanup and then removes the open sign-out intent & file.
        let benNextLaunch = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: crashPair.secrets,
            directory: crashDir, sleep: CountdownEngineTests.fastSleep
        )
        await benNextLaunch.engine.boot()
        let nextFacts = EngineCountdownFacts(
            engine: benNextLaunch.engine, effectsStore: freshEffectsStore, clock: clock, isForeground: { true }
        )
        let nextRunner = CountdownEffectsRunner(
            notifications: crashNotifications, activityKit: crashActivityKit, recordStore: crashRecordStore,
            clock: clock, lock: CountdownEffectLock(), facts: nextFacts, scheduleBoundaryTimer: false
        )
        await benNextLaunch.engine.attachCountdownEffects(nextRunner)
        await nextRunner.handleLaunch()
        await nextRunner.waitUntilIdle()

        #expect(crashNotifications.pendingSnapshot().isEmpty)
        #expect(crashNotifications.deliveredSnapshot().isEmpty)
        #expect(crashActivityKit.liveSnapshot().isEmpty)
        #expect(crashRecordStore.snapshot().records.isEmpty)
        let openAfterNextLaunch = await freshEffectsStore.openSignOutAccountTag(preferred: crashTag)
        let hasEntryAfterNextLaunch = await freshEffectsStore.hasEntry(for: crashTag)
        #expect(openAfterNextLaunch == nil)
        #expect(hasEntryAfterNextLaunch == false)
        #expect(!FileManager.default.fileExists(atPath: crashEffectsURL.path))

        await nextRunner.stop()
        await benNextLaunch.engine.setActive(false)
        await ana.engine.setActive(false)
    }

    /// L2 r1 #5: Sign-out ordering:
    /// 1. When writing the durable open sign-out intent fails, `signOut()` propagates the
    ///    persistence error BEFORE any destructive lifecycle step (store files and `.countdownTagKey`
    ///    stay intact) while keeping pending sign-out recovery work queued.
    /// 2. When persistence succeeds, the open sign-out intent is ALREADY durably on disk BEFORE
    ///    `removeStoreFiles()` deletes `messages.sqlite` (asserted inside a `beforeRemoveStoreFiles`
    ///    hook reading directly from disk), and armed records are reconciled against what rang while
    ///    Plain was away (`13.3#5`) BEFORE deletion.
    @Test func signOutPersistsIntentBeforeStoreRemovalPropagatesFailuresAndReconcilesArmedRings() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-order-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])

        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let rules = RuleCollector()
        let facts = EngineCountdownFacts(engine: ben.engine, clock: clock, isForeground: { true })
        let runner = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts, scheduleBoundaryTimer: false,
            onRuleHit: { rule in rules.record(rule) }
        )
        await ben.engine.attachCountdownEffects(runner)

        let id = await sendCountdown(ana, "Catch flight", seconds: 600, in: group)
        try await eventually("countdown reaches Ben") {
            let item = await countdown(ben, id, in: group)
            return item?.phase == .running
        }
        let cdRaw = await countdown(ben, id, in: group)
        let cd = try #require(cdRaw)
        await runner.handleAnswer(.going, for: cd.key, fromRow: false)
        await runner.waitUntilIdle()

        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, readingFrom: benPair.secrets))
        let remID = CountdownEffects.reminderID(accountTag: benTag, key: cd.key)
        let storeFile = benDir.appending(path: "messages.sqlite")
        let effectsURL = CountdownAccountEffectsStore.fileURL(forStoreDirectory: benDir)

        // Seed a prior consumed entry so we can also assert it is cleared on disk before store removal.
        await ben.engine.countdownEffectsStore.recordConsumed(key: "k-old", accountTag: benTag, nowMs: baseNowMs)
        #expect(FileManager.default.fileExists(atPath: storeFile.path))
        #expect(notifications.pendingSnapshot().map(\CountdownRequestSnapshot.id) == [remID])

        // 1. Inject persistence failure: `signOut()` MUST propagate the error, leave store & secrets
        //    intact, and keep pending sign-out recovery queued.
        ben.engine.countdownEffectsStore.setFailWrites(true)
        var signOutThrewWriteFailed = false
        do {
            try await ben.engine.signOut()
        } catch let err as CountdownAccountEffectsStore.PersistenceError {
            signOutThrewWriteFailed = (err == .writeFailed)
        }
        #expect(signOutThrewWriteFailed == true)
        #expect(FileManager.default.fileExists(atPath: storeFile.path))
        #expect(try benPair.secrets.read(.countdownTagKey) != nil)
        let pendingAfterFailure = await ben.engine.pendingSignOutIDs()
        #expect(pendingAfterFailure.count == 1)
        let sessionAfterFailure = await ben.engine.session
        #expect(sessionAfterFailure != nil)

        // 2. Clear write failure; fire the armed reminder while Plain is "away" (no pass runs before
        //    Sign Out) and install a fake/hooked store removal asserting the open sign-out intent is
        //    ALREADY durably on disk BEFORE `messages.sqlite` is removed or secrets deleted.
        ben.engine.countdownEffectsStore.setFailWrites(false)
        #expect(notifications.fire(id: remID))
        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(notifications.deliveredSnapshot().count == 1)
        rules.clear()

        struct OnDiskFile: Decodable {
            var accounts: [String: CountdownAccountEffectsEntry]
        }
        final class RemovalProbe: @unchecked Sendable {
            private let lock = NSLock()
            var called = false
            var storeStillExisted = false
            var tagKeyStillExisted = false
            var intentAlreadyOpenOnDisk = false
            var consumedAlreadyClearedOnDisk = false

            func record(
                storeExists: Bool,
                tagKeyExists: Bool,
                intentOpen: Bool,
                consumedCleared: Bool
            ) {
                lock.lock(); defer { lock.unlock() }
                called = true
                storeStillExisted = storeExists
                tagKeyStillExisted = tagKeyExists
                intentAlreadyOpenOnDisk = intentOpen
                consumedAlreadyClearedOnDisk = consumedCleared
            }

            func snapshot() -> (called: Bool, store: Bool, tagKey: Bool, intentOpen: Bool, consumedCleared: Bool) {
                lock.lock(); defer { lock.unlock() }
                return (called, storeStillExisted, tagKeyStillExisted, intentAlreadyOpenOnDisk, consumedAlreadyClearedOnDisk)
            }
        }
        let probe = RemovalProbe()
        let secretsRef = benPair.secrets
        await ben.engine.setBeforeRemoveStoreFiles {
            let storeExists = FileManager.default.fileExists(atPath: storeFile.path)
            let tagKeyExists = (try? secretsRef.read(.countdownTagKey)) != nil
            let decoded: OnDiskFile? = (try? Data(contentsOf: effectsURL)).flatMap {
                try? JSONDecoder().decode(OnDiskFile.self, from: $0)
            }
            let entry = decoded?.accounts[benTag]
            probe.record(
                storeExists: storeExists,
                tagKeyExists: tagKeyExists,
                intentOpen: entry?.signOutOpen == true,
                consumedCleared: entry?.consumed.isEmpty == true
            )
        }

        try await ben.engine.signOut()
        await runner.waitUntilIdle()

        // Hook ran BEFORE store removal and saw the open sign-out intent ALREADY on disk (with
        // prior consumed cleared) while `messages.sqlite` and `.countdownTagKey` still existed.
        let observed = probe.snapshot()
        #expect(observed.called == true)
        #expect(observed.store == true)
        #expect(observed.tagKey == true)
        #expect(observed.intentOpen == true)
        #expect(observed.consumedCleared == true)

        // Armed reminder that rang while Plain was away was reconciled (`13.3#5`) BEFORE deletion.
        #expect(rules.snapshot().contains(CountdownEffectsRule.consumedReadback))

        // After cleanup completed: store gone, notifications/cards/records empty, no effects entry.
        #expect(!FileManager.default.fileExists(atPath: storeFile.path))
        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(notifications.deliveredSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(recordStore.snapshot().records.isEmpty)
        let hasEntryAfter = await ben.engine.countdownEffectsStore.hasEntry(for: benTag)
        #expect(hasEntryAfter == false)
        #expect(!FileManager.default.fileExists(atPath: effectsURL.path))

        await runner.stop()
        await ana.engine.setActive(false)
    }

    // MARK: L2 Review Round 2 — Part F (F1, F4a) Real-Engine Regression Tests

    /// L2 r2 F1 (B1): through the real `MessagesEngine` + `EngineCountdownFacts` + runner:
    /// 1. When session epoch changes AFTER `EngineCountdownFacts.recordAnswer` looked up the
    ///    target and right before `MessagesEngine.answerCountdown`, the actor-turn ownership check
    ///    refuses to write or send the answer even though the countdown is still running in SQLite.
    /// 2. When the phone switches from account A (Ben) to account B (Cy) between Can't acceptance
    ///    and `recordAnswer`, nothing is recorded or sent under Cy.
    @Test func accountSwitchOrEpochChangeBeforeEngineRecordAnswerRefusesWriteAndSend() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-f1-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benDir = tempDir.appending(path: "phone", directoryHint: .isDirectory)
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ana = anaPair.device, phone = benPair.device
        let group = try await makeGroup(of: ana, with: [phone])

        let baseNowMs = await phone.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let baseFacts = EngineCountdownFacts(engine: phone.engine, clock: clock, isForeground: { true })
        let stallingFacts = StallingEngineFacts(base: baseFacts)
        let runner = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: stallingFacts, scheduleBoundaryTimer: false
        )
        await phone.engine.attachCountdownEffects(runner)

        let id = await sendCountdown(ana, "Ready", seconds: 600, in: group)
        try await eventually("countdown reaches Ben") {
            let item = await countdown(phone, id, in: group)
            return item?.phase == .running
        }
        let cdRaw = await countdown(phone, id, in: group)
        let cd = try #require(cdRaw)
        let key = cd.key

        // Part 1: stall right before `engine.answerCountdown` (after DB target lookup succeeded),
        // then re-sign in so `sessionEpoch` advances while the same SQLite store still holds the
        // running countdown. The engine actor must refuse to record or send the answer.
        let gate1 = OneShotGate()
        let (entered1, entered1Cont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        baseFacts.setBeforeEngineAnswerHook {
            guard gate1.claim() else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            entered1Cont.yield(releaseCont)
            entered1Cont.finish()
            for await _ in releaseStream { break }
        }

        let inTask = Task { await runner.handleAnswer(.going, for: key, fromRow: false) }
        var iter1 = entered1.makeAsyncIterator()
        let nextCont1 = await iter1.next()
        let release1 = try #require(nextCont1)
        baseFacts.setBeforeEngineAnswerHook(nil)

        let epochBefore = await baseFacts.snapshot().sessionEpoch
        try await phone.engine.signInForDevelopment(name: "ben")
        try await eventually("ben re-enrolled with new epoch") {
            let acc = await phone.probe.account
            let ep = await baseFacts.snapshot().sessionEpoch
            return acc.isReady && ep > epochBefore
        }

        release1.yield()
        release1.finish()
        await inTask.value
        await runner.waitUntilIdle()

        let benAfterEpochSwitch = await countdown(phone, id, in: group)
        #expect(benAfterEpochSwitch?.myAnswer == nil)
        let anaAfterEpochSwitch = await countdown(ana, id, in: group)
        #expect(anaAfterEpochSwitch?.answers.isEmpty == true)

        // Part 2: stall Can't between acceptance and `recordAnswer`, then switch accounts from Ben
        // to Cy on the same phone; nothing is recorded in Cy's store or sent under Cy.
        let gate2 = OneShotGate()
        let (entered2, entered2Cont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        stallingFacts.setBeforeAnswerHook { _, _, _ in
            guard gate2.claim() else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            entered2Cont.yield(releaseCont)
            entered2Cont.finish()
            for await _ in releaseStream { break }
        }

        let cantTask = Task { await runner.handleCant(key: key, fromRow: false) }
        var iter2 = entered2.makeAsyncIterator()
        let nextCont2 = await iter2.next()
        let release2 = try #require(nextCont2)
        stallingFacts.setBeforeAnswerHook(nil)

        try await phone.engine.signOut()
        try await phone.signUp(name: "cy", handle: "cy")
        await phone.engine.setActive(true)
        try await eventually("cy signed in on phone") {
            let acc = await phone.probe.account
            return acc.isReady
        }

        release2.yield()
        release2.finish()
        await cantTask.value
        await runner.waitUntilIdle()

        let cyStore = await phone.engine.store
        let cyStoreUnwrapped = try #require(cyStore)
        let cyReactions = try await cyStoreUnwrapped.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM reaction") ?? 0
        }
        let cyOutboxReactions = try await cyStoreUnwrapped.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM outbox WHERE kind = 3") ?? 0
        }
        #expect(cyReactions == 0)
        #expect(cyOutboxReactions == 0)
        let anaFinal = await countdown(ana, id, in: group)
        #expect(anaFinal?.answers.isEmpty == true)

        await runner.stop()
        await phone.engine.setActive(false)
        await ana.engine.setActive(false)
    }

    /// L2 r2 F4a (#5): when `.countdownTagKey` cannot be read (so `accountTag` cannot be computed
    /// at Sign Out), `performEraseLocal` still persists a durable fail-closed wildcard (`*`) sign-out
    /// intent BEFORE store removal; a crash/restart recovers it, removes every card, pending/delivered
    /// reminder, and App Group record not belonging to a signed-in account, and deletes the effects
    /// file once clean. Also verifies a newly signed-in account's own artifacts survive wildcard cleanup.
    @Test func signOutWithoutComputableTagPersistsWildcardIntentAndCleansUpOnRestart() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-f4a-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])

        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let effectsStore = CountdownAccountEffectsStore(storeDirectory: benDir)
        let facts = EngineCountdownFacts(
            engine: ben.engine, effectsStore: effectsStore, clock: clock, isForeground: { true }
        )
        let runner = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts, scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(runner)

        let id = await sendCountdown(ana, "Dinner", seconds: 600, in: group)
        try await eventually("countdown arrives") {
            let item = await countdown(ben, id, in: group)
            return item?.phase == .running
        }
        let cdRaw = await countdown(ben, id, in: group)
        let cd = try #require(cdRaw)
        await runner.handleAnswer(.going, for: cd.key, fromRow: false)
        await runner.waitUntilIdle()

        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, readingFrom: benPair.secrets))
        let effectsURL = CountdownAccountEffectsStore.fileURL(forStoreDirectory: benDir)
        await effectsStore.recordConsumed(key: "k-old-consumed", accountTag: benTag, nowMs: baseNowMs)
        // Add a legacy 2-part reminder too.
        try await notifications.add(CountdownReminderPayload(
            id: "countdown.legacyStray", key: "legacyStray", accountTag: "", fireServerMs: baseNowMs + 300_000,
            intervalSeconds: 300, redacted: false, endServerMs: baseNowMs + 300_000,
            title: "Ana", subtitle: "Now", body: "Legacy", isMine: false,
            conversationID: group, thread: nil, senderAccountID: "s1", seq: 1
        ))
        #expect(notifications.pendingSnapshot().count == 2)
        #expect(activityKit.liveSnapshot().count == 1)
        #expect(recordStore.record(for: cd.key) != nil)

        // Detach runner to simulate crash right after `performEraseLocal`, and make
        // `.countdownTagKey` unreadable so `signOutTag` cannot be computed at Sign Out.
        await ben.engine.attachCountdownEffects(nil)
        await runner.stop()
        benPair.secrets.refusesRead = { $0 == .countdownTagKey }

        struct OnDiskFile: Decodable {
            var accounts: [String: CountdownAccountEffectsEntry]
        }
        final class WildcardProbe: @unchecked Sendable {
            private let lock = NSLock()
            var sawWildcardOpen = false
            var sawPriorConsumedErased = false

            func record(wildcardOpen: Bool, consumedErased: Bool) {
                lock.lock(); defer { lock.unlock() }
                sawWildcardOpen = wildcardOpen
                sawPriorConsumedErased = consumedErased
            }

            func snapshot() -> (wildcardOpen: Bool, consumedErased: Bool) {
                lock.lock(); defer { lock.unlock() }
                return (sawWildcardOpen, sawPriorConsumedErased)
            }
        }
        let probe = WildcardProbe()
        await ben.engine.setBeforeRemoveStoreFiles {
            let decoded: OnDiskFile? = (try? Data(contentsOf: effectsURL)).flatMap {
                try? JSONDecoder().decode(OnDiskFile.self, from: $0)
            }
            let wildcardOpen = decoded?.accounts[CountdownAccountEffectsStore.anyAccountSignOutTag]?.signOutOpen == true
            let consumedErased = decoded?.accounts[benTag] == nil
            probe.record(wildcardOpen: wildcardOpen, consumedErased: consumedErased)
        }

        try await ben.engine.signOut()
        benPair.secrets.refusesRead = nil
        await ben.engine.setActive(false)

        let probed = probe.snapshot()
        #expect(probed.wildcardOpen == true)
        #expect(probed.consumedErased == true)

        // Fresh process after crash sees the durable wildcard sign-out intent and removes every
        // leftover card, pending reminder, legacy reminder, and App Group record, then closes cleanly.
        let ben2 = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: benPair.secrets,
            directory: benDir, sleep: CountdownEngineTests.fastSleep
        )
        await ben2.engine.boot()
        let effectsStore2 = CountdownAccountEffectsStore(storeDirectory: benDir)
        let openTagOnRestart = await effectsStore2.openSignOutAccountTag()
        #expect(openTagOnRestart == CountdownAccountEffectsStore.anyAccountSignOutTag)

        let facts2 = EngineCountdownFacts(
            engine: ben2.engine, effectsStore: effectsStore2, clock: clock, isForeground: { true }
        )
        let runner2 = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts2, scheduleBoundaryTimer: false
        )
        await ben2.engine.attachCountdownEffects(runner2)
        await runner2.handleLaunch()
        await runner2.waitUntilIdle()

        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(notifications.deliveredSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(recordStore.snapshot().records.isEmpty)
        let openAfterCleanup = await effectsStore2.openSignOutAccountTag()
        #expect(openAfterCleanup == nil)
        #expect(!FileManager.default.fileExists(atPath: effectsURL.path))

        await runner2.stop()
        await ben2.engine.setActive(false)
        await ana.engine.setActive(false)
    }
}
