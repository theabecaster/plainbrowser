import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// End-to-end integration tests driving the real `MessagesEngine` + `EngineCountdownFacts` +
/// `CountdownEffectsRunner` + `CountdownAccountEffectsStore` with deterministic port fakes
/// (build/l2-design-plan.md §5.2, §5.6).
@Suite(.serialized, .timeLimit(.minutes(1))) struct CountdownEffectsIntegrationTests {
    private func makePerson(
        _ name: String,
        server: FakeServer,
        directory: URL? = nil,
        now: (@Sendable () -> UInt64)? = nil,
        serverTime: ServerTime = ServerTime(),
        countdownLabelShortener: (any CountdownLabelShortening)? = nil
    ) async throws -> (device: TestDevice, secrets: InMemorySecretStore) {
        let secrets = InMemorySecretStore()
        let device = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: secrets,
            directory: directory, sleep: CountdownEngineTests.fastSleep,
            now: now, serverTime: serverTime, countdownLabelShortener: countdownLabelShortener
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

    private struct StoredMessageAck: Sendable {
        let seq: Int64?
        let serverAt: Int64?
        let state: Int64?

        var isAcked: Bool {
            (seq ?? 0) > 0 && serverAt != nil && state == StoredMessageState.sent.rawValue
        }

        var isFailed: Bool {
            state == 2
        }
    }

    private func storedMessageAck(_ d: TestDevice, clientID: ID16) async -> StoredMessageAck {
        guard let store = await d.engine.store else {
            return StoredMessageAck(seq: nil, serverAt: nil, state: nil)
        }
        return (try? await store.base.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT seq, server_at, state FROM message WHERE client_id = ?",
                arguments: [clientID.bytes]
            ) else {
                return StoredMessageAck(seq: nil, serverAt: nil, state: nil)
            }
            return StoredMessageAck(
                seq: row["seq"] as Int64?,
                serverAt: row["server_at"] as Int64?,
                state: row["state"] as Int64?
            )
        }) ?? StoredMessageAck(seq: nil, serverAt: nil, state: nil)
    }

    private final class LastWaitState: @unchecked Sendable {
        private let lock = NSLock()
        private var summary = "condition never ran"

        func record(_ value: String) {
            lock.lock(); defer { lock.unlock() }
            summary = value
        }

        func read() -> String {
            lock.lock(); defer { lock.unlock() }
            return summary
        }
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
        await runner.waitUntilSettled()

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

        // Inspect intermediate durable stop BEFORE system calls apply or journal drain runs.
        // Journal selection already reflects `.out` (`tapShowsAtOnce`), while SQLite `countdown_action`
        // still holds only the earlier `.going` action until `drainJournalEntry` unblocks.
        let midStopSnap = await baseFacts.snapshot()
        #expect(midStopSnap.localByKey[key1]?.stopMark == true)
        #expect(midStopSnap.localByKey[key1]?.stopRemoveOpen == true)
        #expect(midStopSnap.localByKey[key1]?.stopEndOpen == [card1.id])
        #expect(notifications.queuedCallCount >= 1)
        let benStoreOpt = await ben.engine.store
        let benStore = try #require(benStoreOpt)
        let actionsWhileCallsStalled = try await CountdownActionStore.readActions(accountTag: benTag, key: key1, from: benStore.base)
        let valuesWhileCallsStalled = actionsWhileCallsStalled.map { $0.value }
        #expect(valuesWhileCallsStalled == [.going])

        // Release system calls; Can't ends card & removes reminder and then stalls inside `drainJournalEntry`.
        notifications.deferCalls = false
        _ = notifications.calls.applyAll()
        activityKit.deferCalls = false
        _ = activityKit.calls.applyAll()

        var answerIter = answerEnteredStream.makeAsyncIterator()
        let nextAnswerCont = await answerIter.next()
        let releaseAnswer = try #require(nextAnswerCont)
        stallingFacts.setBeforeAnswerHook(nil)

        // While journal drain is stalled, reminder and card are ALREADY gone under durable stop,
        // and SQLite still holds only the earlier `.going` action until the drain commits.
        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)
        let preAnswerSnap = await baseFacts.snapshot()
        #expect(preAnswerSnap.localByKey[key1]?.stopMark == true)
        let actionsWhileDrainStalled = try await CountdownActionStore.readActions(accountTag: benTag, key: key1, from: benStore.base)
        let valuesWhileDrainStalled = actionsWhileDrainStalled.map { $0.value }
        #expect(valuesWhileDrainStalled == [.going])

        releaseAnswer.yield()
        releaseAnswer.finish()
        await cantTask.value
        await runner.waitUntilSettled()

        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(recordStore.record(for: key1) == nil)
        let afterCant = await countdown(ben, id1, in: group)
        #expect(afterCant?.myAnswer == CountdownAnswer.out)
        let actionsAfterCant = try await CountdownActionStore.readActions(accountTag: benTag, key: key1, from: benStore.base)
        let valuesAfterCant = actionsAfterCant.map { $0.value }
        #expect(valuesAfterCant == [.going, .out])

        // 3. Sign Out (F4 + Ruling A): arm countdown #2 + legacy 2-part reminder + prior consumed/
        //    goneBoot entries, stall system calls, assert `signOutOpen` OPENED, then restart to
        //    finish cleanup and sign back in verifying Ruling A final state.
        // One running countdown per chat (owner, 2026-12-14): end countdown #1 before starting #2.
        try await ana.engine.changeCountdown(messageID: id1, conversationID: group, change: .cancel, words: "Cancelled")
        try await eventually("countdown 1 cancelled on Ben") {
            let item = await countdown(ben, id1, in: group)
            return item?.phase == .cancelled
        }
        await runner.waitUntilSettled()
        let id2 = await sendCountdown(ana, "Leave now", seconds: 600, in: group)
        try await eventually("countdown 2 reaches Ben") {
            let item = await countdown(ben, id2, in: group)
            return item?.phase == .running
        }
        let cd2Raw = await countdown(ben, id2, in: group)
        let cd2 = try #require(cd2Raw)
        let key2 = cd2.key

        await runner.handleAnswer(.going, for: key2, fromRow: false)
        await runner.waitUntilSettled()

        let expectedID2 = CountdownNotifications.reminderID(accountTag: benTag, key: key2)
        let pendingIDs2 = notifications.pendingSnapshot().map { $0.id }
        #expect(pendingIDs2 == [expectedID2])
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

    /// Owner, 2026-12-14: a countdown message too long for its Live Activity is shortened by the
    /// device's model once, off the main thread; meanwhile the card has the words cut at a word,
    /// then the model's text, kept with the countdown. A message that fits is never sent to the
    /// model, and an answer too long for the card is not used.
    @Test func longCountdownMessageIsShortenedOnceOffTheMainThread() async throws {
        let server = FakeServer()
        let model = FakeShortener(answer: "RL at 9, snacks")
        let anaPair = try await makePerson("ana", server: server)
        let benPair = try await makePerson("ben", server: server, countdownLabelShortener: model)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])
        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let facts = EngineCountdownFacts(engine: ben.engine, clock: clock, isForeground: { true })

        let long = "Rocket League at nine, bring snacks and the good controller"
        let id = await sendCountdown(ana, long, seconds: 600, in: group)
        try await eventually("countdown reaches Ben") { await countdown(ben, id, in: group)?.phase == .running }
        let first = await facts.snapshot().foldsByKey.values.first { $0.messageID.lowercased() == id.lowercased() }
        #expect(first?.shortLabel == CountdownCardLabel.truncate(long))
        try await eventually("the model's text is kept") {
            let fold = await facts.snapshot().foldsByKey.values.first { $0.messageID.lowercased() == id.lowercased() }
            return fold?.shortLabel == "RL at 9, snacks"
        }
        _ = await facts.snapshot()
        #expect(model.calls == [long])
        #expect(model.calledOnMain == false)

        // A message that fits is never sent to the model (it also cannot start while the first
        // runs, so it is plain text; a fitting label is checked by the facts directly).
        try await ana.engine.changeCountdown(messageID: id, conversationID: group, change: .cancel, words: "Cancelled the countdown")
        let shortID = await sendCountdown(ana, "I'm on", seconds: 600, in: group)
        try await eventually("second reaches Ben") { await countdown(ben, shortID, in: group)?.phase == .running }
        let fits = await facts.snapshot().foldsByKey.values.first { $0.messageID.lowercased() == shortID.lowercased() }
        #expect(fits != nil)
        #expect(fits?.shortLabel == nil)
        #expect(model.calls == [long])
        await ana.engine.setActive(false)
        await ben.engine.setActive(false)
    }

    /// The model's answer longer than the card is dropped: the words stay cut at a word.
    @Test func modelAnswerTooLongKeepsTheCut() async throws {
        let server = FakeServer()
        let model = FakeShortener(answer: String(repeating: "word ", count: 20))
        let anaPair = try await makePerson("ana", server: server)
        let benPair = try await makePerson("ben", server: server, countdownLabelShortener: model)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])
        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let facts = EngineCountdownFacts(engine: ben.engine, clock: clock, isForeground: { true })
        let long = "Rocket League at nine, bring snacks and the good controller"
        let id = await sendCountdown(ana, long, seconds: 600, in: group)
        try await eventually("countdown reaches Ben") { await countdown(ben, id, in: group)?.phase == .running }
        _ = await facts.snapshot()
        try await eventually("the model answered") {
            let busy = await ben.engine.countdownShortLabelsInFlightForTest
            return model.calls.count == 1 && !busy
        }
        let fold = await facts.snapshot().foldsByKey.values.first { $0.messageID.lowercased() == id.lowercased() }
        #expect(fold?.shortLabel == CountdownCardLabel.truncate(long))
        // The attempt is kept: later passes never ask again for the same words.
        _ = await facts.snapshot()
        let busy = await ben.engine.countdownShortLabelsInFlightForTest
        #expect(!busy)
        #expect(model.calls.count == 1)
        await ana.engine.setActive(false)
        await ben.engine.setActive(false)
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
        await runner.waitUntilSettled()
        let setupDelivery = await ben.engine.countdownDeliveryTask
        await setupDelivery?.value
        await runner.waitUntilSettled()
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
        await runner.waitUntilSettled()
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
        let snapBeforeInFlight = await facts1.snapshot()
        await server.hold("GET /v1/queue", of: "ben")
        let inFlightDrain = Task { await ben.engine.runCountdownCatchUp() }
        try await eventually("in-flight drain reaches server") {
            let waiting = await server.waitingCount("GET /v1/queue")
            return waiting > 0
        }
        let snapWhileDraining = await facts1.snapshot()
        let nextLcWhileDraining = snapWhileDraining.nextLc
        #expect(nextLcWhileDraining > snapBeforeInFlight.nextLc)
        #expect(snapWhileDraining.fullReadLc < nextLcWhileDraining)

        // Never-stored stray card appears WHILE that drain is already in progress.
        let pushed = activityKit.deliverPushToStart(
            accountTag: benTag, key: "unmatched-k1",
            content: CountdownCardContent(endServerMs: baseNowMs + 600_000, zero: false, stamp: 10),
            staleWallMs: baseNowMs + 600_000
        )
        await runner1.handleActivityEvent(.started(pushed))
        await runner1.waitUntilIdle()

        let snapAfterSighting = await facts1.snapshot()
        let sightedLc = snapAfterSighting.localByKey["unmatched-k1"]?.seenLcByCardID[pushed.id]
        #expect(sightedLc == nextLcWhileDraining)
        #expect(snapAfterSighting.fullReadLc < nextLcWhileDraining)
        let liveIDsAfterSighting = activityKit.liveSnapshot().map { $0.id }
        #expect(liveIDsAfterSighting == [pushed.id])
        #expect(!rules1.snapshot().contains(CountdownEffectsRule.cardUnmatchedEnded))
        #expect(!rules1.snapshot().contains(CountdownEffectsRule.cardConversationLeft))

        // Detach runner1 before releasing the in-flight drain so it finishes cleanly without
        // automatically firing a follow-up drain before we inspect the boundary.
        await ben.engine.attachCountdownEffects(nil)
        await server.release("GET /v1/queue")
        let inFlightResult = await inFlightDrain.value
        #expect(inFlightResult == true)

        // Fail any new catch-up drain, then run a pass: the drain that started BEFORE sighting
        // completed (`fullReadLc < seenLc`), which MUST NOT qualify!
        await server.fail("/v1/queue", times: 10, of: "ben")
        await runner1.runPassAndWait()

        let snapAfterInFlight = await facts1.snapshot()
        #expect(snapAfterInFlight.fullReadLc >= snapBeforeInFlight.nextLc)
        #expect(snapAfterInFlight.fullReadLc < nextLcWhileDraining)
        let liveIDsAfterInFlight = activityKit.liveSnapshot().map { $0.id }
        #expect(liveIDsAfterInFlight == [pushed.id])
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

        // Durable `seen_lc` and `full_read_lc` survive relaunch untouched (no reset to 0);
        // `fullReadLc < seenLc` still holds before a post-launch drain starts.
        let snapBeforeLaunch = await facts2.snapshot()
        #expect(snapBeforeLaunch.fullReadLc == snapAfterInFlight.fullReadLc)
        #expect(snapBeforeLaunch.localByKey["unmatched-k1"]?.seenLcByCardID[pushed.id] == nextLcWhileDraining)
        #expect(snapBeforeLaunch.fullReadLc < nextLcWhileDraining)
        #expect(snapBeforeLaunch.nextLc > nextLcWhileDraining)
        #expect(snapBeforeLaunch.leftKeys.contains(seenKey))
        #expect(!snapBeforeLaunch.leftKeys.contains("unmatched-k1"))

        // With new drains still failing, the launch pass does NOT end the card.
        await runner2.handleLaunch()
        await runner2.waitUntilIdle()

        let snapAfterLaunch = await facts2.snapshot()
        #expect(snapAfterLaunch.fullReadLc == snapAfterInFlight.fullReadLc)
        #expect(snapAfterLaunch.localByKey["unmatched-k1"]?.seenLcByCardID[pushed.id] == nextLcWhileDraining)
        let liveIDsAfterLaunch = activityKit.liveSnapshot().map { $0.id }
        #expect(liveIDsAfterLaunch == [pushed.id])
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
        let facts = FakeFactsSource(initial: CountdownFactsSnapshot(signedInAccountTag: "acctA", isForeground: true, readLc: 0, fullReadLc: 0, nextLc: 1))
        facts.setFold(CountdownFoldSnapshot(
            key: "k1", conversationID: "c1", messageID: "m1", thread: "t1", title: "Ana",
            senderName: "Ana", senderAccountID: "s1", isGroup: false, label: "Ready", seq: 1,
            startServerMs: 9_940_000, endServerMs: 10_600_000, state: .running,
            held: true, void: false, member: true, deleted: false, isMine: false, provisional: false,
            senderLeft: false, goingNames: [],
            isHidden: false, isMuted: false, senderBlocked: false, historyIncomplete: false,
            orderState: .synthetic(held: true, state: .running, endServerMs: 10_600_000, answer: .going)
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
            senderLeft: false, goingNames: [],
            isHidden: false, isMuted: false, senderBlocked: false, historyIncomplete: false,
            orderState: .synthetic(held: true, state: .running, endServerMs: endServerMs, answer: answer)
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

        func setSignOutOpen(for accountTag: String, keepingAccountTag: String?) async throws {
            try await base.setSignOutOpen(for: accountTag, keepingAccountTag: keepingAccountTag)
        }

        func completeSignOut(for accountTag: String) async throws {
            try await base.completeSignOut(for: accountTag)
        }

        func completeSignOut(for accountTag: String, keepingAccountTag: String?) async throws {
            try await base.completeSignOut(for: accountTag, keepingAccountTag: keepingAccountTag)
        }

        @discardableResult
        func sweepOrphanJournalBuckets(
            expectedIdentity: CountdownAccountIdentityState,
            expectedSessionEpoch: Int
        ) async -> Bool {
            await base.sweepOrphanJournalBuckets(
                expectedIdentity: expectedIdentity,
                expectedSessionEpoch: expectedSessionEpoch
            )
        }

        func allocateTapLc(
            for accountTag: String,
            expectedOwnership: CountdownOpOwnership?
        ) async -> Int64? {
            await base.allocateTapLc(for: accountTag, expectedOwnership: expectedOwnership)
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
            cantReminderRemoval: CountdownCantReminderRemoval?,
            expectedOwnership: CountdownOpOwnership?
        ) async -> CountdownJournalEntry? {
            await base.appendJournalTap(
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
                cantReminderRemoval: cantReminderRemoval,
                expectedOwnership: expectedOwnership
            )
        }

        func headJournalEntry(for accountTag: String) async -> CountdownJournalEntry? {
            await base.headJournalEntry(for: accountTag)
        }

        @discardableResult
        func removeJournalEntry(accountTag: String, lc: Int64) async -> Bool {
            await base.removeJournalEntry(accountTag: accountTag, lc: lc)
        }

        func drainJournalEntry(
            _ entry: CountdownJournalEntry,
            accountTag: String,
            expectedOwnership: CountdownOpOwnership?,
            hasOwnDeliveredRow: Bool
        ) async -> CountdownJournalDrainOutcome {
            if case .tap(let tap) = entry.kind {
                let currentSnap = await base.snapshot()
                if currentSnap.readLc > entry.lc {
                    let hook: BeforeAnswerHook? = {
                        lock.lock(); defer { lock.unlock() }
                        return beforeAnswerHook
                    }()
                    if let hook {
                        await hook(tap.answer.countdownAnswer, tap.key, tap.fromRow)
                    }
                }
            }
            return await base.drainJournalEntry(
                entry,
                accountTag: accountTag,
                expectedOwnership: expectedOwnership,
                hasOwnDeliveredRow: hasOwnDeliveredRow
            )
        }

        @discardableResult
        func promotePendingUnread(for accountTag: String) async -> Bool {
            await base.promotePendingUnread(for: accountTag)
        }

        @discardableResult
        func processPendingLeaveCuts(for accountTag: String) async -> Bool {
            await base.processPendingLeaveCuts(for: accountTag)
        }

        @discardableResult
        func catchUpForTap(throughLc: Int64) async -> Bool {
            await base.catchUpForTap(throughLc: throughLc)
        }

        @discardableResult
        func requestCatchUp() async -> Bool {
            await base.requestCatchUp()
        }

        @discardableResult
        func runRetentionMaintenance(sampledNowMs: UInt64?) async -> CountdownRetentionResult {
            await base.runRetentionMaintenance(sampledNowMs: sampledNowMs)
        }

        func isFoldHiddenSync(for key: String) -> Bool {
            base.isFoldHiddenSync(for: key)
        }

        func isCountdownWorkLive() async -> Bool {
            await base.isCountdownWorkLive()
        }

        func markCountdownWorkLive() async {
            await base.markCountdownWorkLive()
        }

        func hasDurableCountdownWorkOnDisk() async -> Bool {
            await base.hasDurableCountdownWorkOnDisk()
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

    private final class CompletionFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false

        func markFinished() {
            lock.lock(); defer { lock.unlock() }
            finished = true
        }

        func isFinished() -> Bool {
            lock.lock(); defer { lock.unlock() }
            return finished
        }
    }

    private final class RecordingRecordStore: CountdownRecordStoreLike, Sendable {
        private let base: FakeRecordStore
        private let log: OrderLog
        private let updateLabel: String

        init(base: FakeRecordStore, log: OrderLog, updateLabel: String) {
            self.base = base
            self.log = log
            self.updateLabel = updateLabel
        }

        func readAll() async -> (revCounter: Int, records: [String: CountdownRecordContent]) {
            await base.readAll()
        }

        func write(revCounter: Int, records: [String: CountdownRecordContent]) async throws {
            try await base.write(revCounter: revCounter, records: records)
        }

        @discardableResult
        func update<T: Sendable>(
            _ transform: @Sendable (_ revCounter: inout Int, _ records: inout [String: CountdownRecordContent]) -> T
        ) async throws -> T {
            log.append(updateLabel)
            return try await base.update(transform)
        }

        func removeRecordsForSignOut(signOutTag: String, keepingAccountTag: String?) async throws {
            try await base.removeRecordsForSignOut(signOutTag: signOutTag, keepingAccountTag: keepingAccountTag)
        }

        func isUnlocked() async -> Bool {
            await base.isUnlocked()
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

        func setSignOutOpen(for accountTag: String, keepingAccountTag: String?) async throws {
            // Capture `watchedChatOpenKey.chatOpened` as Sign Out begins (before Sign Out removes
            // the delivered row and erases account local state per lead ruling A).
            recordChatOpenedAtSignOut(base.localState(for: watchedChatOpenKey).chatOpened)
            log.append("signOut:\(accountTag)")
            try await base.setSignOutOpen(for: accountTag, keepingAccountTag: keepingAccountTag)
        }

        func completeSignOut(for accountTag: String) async throws {
            try await base.completeSignOut(for: accountTag)
        }

        func completeSignOut(for accountTag: String, keepingAccountTag: String?) async throws {
            try await base.completeSignOut(for: accountTag, keepingAccountTag: keepingAccountTag)
        }

        @discardableResult
        func sweepOrphanJournalBuckets(
            expectedIdentity: CountdownAccountIdentityState,
            expectedSessionEpoch: Int
        ) async -> Bool {
            await base.sweepOrphanJournalBuckets(
                expectedIdentity: expectedIdentity,
                expectedSessionEpoch: expectedSessionEpoch
            )
        }

        func allocateTapLc(
            for accountTag: String,
            expectedOwnership: CountdownOpOwnership?
        ) async -> Int64? {
            await base.allocateTapLc(for: accountTag, expectedOwnership: expectedOwnership)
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
            cantReminderRemoval: CountdownCantReminderRemoval?,
            expectedOwnership: CountdownOpOwnership?
        ) async -> CountdownJournalEntry? {
            await base.appendJournalTap(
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
                cantReminderRemoval: cantReminderRemoval,
                expectedOwnership: expectedOwnership
            )
        }

        func headJournalEntry(for accountTag: String) async -> CountdownJournalEntry? {
            await base.headJournalEntry(for: accountTag)
        }

        @discardableResult
        func removeJournalEntry(accountTag: String, lc: Int64) async -> Bool {
            await base.removeJournalEntry(accountTag: accountTag, lc: lc)
        }

        func drainJournalEntry(
            _ entry: CountdownJournalEntry,
            accountTag: String,
            expectedOwnership: CountdownOpOwnership?,
            hasOwnDeliveredRow: Bool
        ) async -> CountdownJournalDrainOutcome {
            await base.drainJournalEntry(
                entry,
                accountTag: accountTag,
                expectedOwnership: expectedOwnership,
                hasOwnDeliveredRow: hasOwnDeliveredRow
            )
        }

        @discardableResult
        func promotePendingUnread(for accountTag: String) async -> Bool {
            await base.promotePendingUnread(for: accountTag)
        }

        @discardableResult
        func processPendingLeaveCuts(for accountTag: String) async -> Bool {
            await base.processPendingLeaveCuts(for: accountTag)
        }

        @discardableResult
        func catchUpForTap(throughLc: Int64) async -> Bool {
            await base.catchUpForTap(throughLc: throughLc)
        }

        @discardableResult
        func requestCatchUp() async -> Bool {
            await base.requestCatchUp()
        }

        @discardableResult
        func runRetentionMaintenance(sampledNowMs: UInt64?) async -> CountdownRetentionResult {
            await base.runRetentionMaintenance(sampledNowMs: sampledNowMs)
        }

        func isFoldHiddenSync(for key: String) -> Bool {
            base.isFoldHiddenSync(for: key)
        }

        func isCountdownWorkLive() async -> Bool {
            await base.isCountdownWorkLive()
        }

        func markCountdownWorkLive() async {
            await base.markCountdownWorkLive()
        }

        func hasDurableCountdownWorkOnDisk() async -> Bool {
            await base.hasDurableCountdownWorkOnDisk()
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
        await runner.waitUntilSettled()
        let setupDelivery = await ben.engine.countdownDeliveryTask
        await setupDelivery?.value
        await runner.waitUntilSettled()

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
        await runner.waitUntilSettled()
        let setupDelivery = await ben.engine.countdownDeliveryTask
        await setupDelivery?.value
        await runner.waitUntilSettled()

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
        // Defer ActivityKit end so we observe the pending task before it completes and clears itself.
        activityKit.deferCalls = true
        var activityReleased = false
        defer {
            if !activityReleased {
                activityKit.deferCalls = false
                _ = activityKit.calls.applyAll()
            }
        }
        await ben.engine.attachCountdownEffects(runner)
        await activityKit.waitForQueuedCalls(atLeast: 1)
        let signOutTaskRaw = await ben.engine.lastCountdownSignOutTask
        let signOutTask = try #require(signOutTaskRaw)
        activityReleased = true
        activityKit.deferCalls = false
        _ = activityKit.calls.applyAll()
        await signOutTask.value
        let taskAfterSignOut = await ben.engine.lastCountdownSignOutTask
        #expect(taskAfterSignOut == nil)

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
        let baseFacts = FakeFactsSource(initial: CountdownFactsSnapshot(signedInAccountTag: "acctA", isForeground: true, readLc: 0, fullReadLc: 0, nextLc: 1))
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
        let hasDeliveredK2 = notifications.deliveredSnapshot().contains { $0.key == "k2" }
        #expect(hasDeliveredK2)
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
        await ben.engine.setCountdownWorkLiveForTesting(true)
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

        // Grab the pending sign-out task before releasing #1, then wait for serialized replay + live sign-out.
        let signOutTaskRaw = await ben.engine.lastCountdownSignOutTask
        let signOutTask = try #require(signOutTaskRaw)
        releaseFirst.yield()
        releaseFirst.finish()
        await signOutTask.value
        let clearedSignOutTask = await ben.engine.lastCountdownSignOutTask
        #expect(clearedSignOutTask == nil)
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
        #expect(baseFacts.localState(for: "k2").seenLcByCardID.isEmpty)
        #expect(baseFacts.currentSnapshot().signedInAccountTag == nil)
        #expect(baseFacts.currentSnapshot().signOutOpenForAccountTag == nil)
        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(notifications.deliveredSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(recordStore.snapshot().records.isEmpty)
        #expect(baseFacts.signOutCompletions == ["acctA"])

        await runner.stop()
    }

    /// L2 r1 #15d, L2 r2 G3a & L2 r2 part G follow-up 2:
    /// 1. Before overflow, stop events merge ONLY when adjacently identical; `chatOpen` merges when
    ///    no stop intervened; `plainReaction` merges when no stop for that key and no `signOut`
    ///    intervened; adjacent `leave`/`block`/`deleteConversation` merge only for the same key set.
    /// 2. End-to-end through the real engine and runner: overflowing past
    ///    `CountdownChoices.maxBufferedEffectsBeforeAttach` (256) sets `needsFullReconcile = true`,
    ///    drops full-reconcile-derivable stops (`leave`, `drained`, `schedulePass`) while retaining
    ///    `chatOpen` and `plainReaction`, and on attach replays the kept events and runs one full
    ///    reconcile pass so `leave`, `chatOpen` (chat already closed), and `plainReaction` all take
    ///    effect and `needsFullReconcile` clears to `false`.
    @Test func bufferOverflowKeepsStopEvents() async throws {
        // Part 1: pre-overflow coalescing invariants (within cap, so `needsFullReconcile` stays false).
        var compacted: [PendingCountdownEffect] = []
        var needsReconcile = false
        let preOverflowCap = 32
        MessagesEngine.appendBufferedCountdownEffect(.drained(keys: ["d1"]), to: &compacted, needsFullReconcile: &needsReconcile, limit: preOverflowCap)
        MessagesEngine.appendBufferedCountdownEffect(.hide(key: "h1"), to: &compacted, needsFullReconcile: &needsReconcile, limit: preOverflowCap)
        MessagesEngine.appendBufferedCountdownEffect(.hide(key: "h1"), to: &compacted, needsFullReconcile: &needsReconcile, limit: preOverflowCap)
        MessagesEngine.appendBufferedCountdownEffect(.chatOpen(conversationID: "c1"), to: &compacted, needsFullReconcile: &needsReconcile, limit: preOverflowCap)
        MessagesEngine.appendBufferedCountdownEffect(.drained(keys: ["d2"]), to: &compacted, needsFullReconcile: &needsReconcile, limit: preOverflowCap)
        MessagesEngine.appendBufferedCountdownEffect(.chatOpen(conversationID: "c1"), to: &compacted, needsFullReconcile: &needsReconcile, limit: preOverflowCap)
        MessagesEngine.appendBufferedCountdownEffect(.plainReaction(key: "p1"), to: &compacted, needsFullReconcile: &needsReconcile, limit: preOverflowCap)
        MessagesEngine.appendBufferedCountdownEffect(.hide(key: "h2"), to: &compacted, needsFullReconcile: &needsReconcile, limit: preOverflowCap)
        // Stops for other keys do not block `plainReaction(p1)` from merging with an earlier one.
        MessagesEngine.appendBufferedCountdownEffect(.plainReaction(key: "p1"), to: &compacted, needsFullReconcile: &needsReconcile, limit: preOverflowCap)
        MessagesEngine.appendBufferedCountdownEffect(.leave(keys: ["other"]), to: &compacted, needsFullReconcile: &needsReconcile, limit: preOverflowCap)
        MessagesEngine.appendBufferedCountdownEffect(.plainReaction(key: "p1"), to: &compacted, needsFullReconcile: &needsReconcile, limit: preOverflowCap)
        MessagesEngine.appendBufferedCountdownEffect(.signOut(accountTag: "t1"), to: &compacted, needsFullReconcile: &needsReconcile, limit: preOverflowCap)
        MessagesEngine.appendBufferedCountdownEffect(.signOut(accountTag: "t1"), to: &compacted, needsFullReconcile: &needsReconcile, limit: preOverflowCap)
        // `signOut` blocks both `chatOpen` and `plainReaction` merges; non-adjacent `hide(h1)` stays distinct.
        MessagesEngine.appendBufferedCountdownEffect(.chatOpen(conversationID: "c1"), to: &compacted, needsFullReconcile: &needsReconcile, limit: preOverflowCap)
        MessagesEngine.appendBufferedCountdownEffect(.plainReaction(key: "p1"), to: &compacted, needsFullReconcile: &needsReconcile, limit: preOverflowCap)
        MessagesEngine.appendBufferedCountdownEffect(.hide(key: "h1"), to: &compacted, needsFullReconcile: &needsReconcile, limit: preOverflowCap)
        // A stop specifically naming `p1` blocks a subsequent `plainReaction(p1)` from merging.
        MessagesEngine.appendBufferedCountdownEffect(.hide(key: "p1"), to: &compacted, needsFullReconcile: &needsReconcile, limit: preOverflowCap)
        MessagesEngine.appendBufferedCountdownEffect(.plainReaction(key: "p1"), to: &compacted, needsFullReconcile: &needsReconcile, limit: preOverflowCap)
        MessagesEngine.appendBufferedCountdownEffect(.drained(keys: ["d3"]), to: &compacted, needsFullReconcile: &needsReconcile, limit: preOverflowCap)
        MessagesEngine.appendBufferedCountdownEffect(.schedulePass, to: &compacted, needsFullReconcile: &needsReconcile, limit: preOverflowCap)
        #expect(needsReconcile == false)
        #expect(compacted == [
            .drained(keys: ["d1"]),
            .hide(key: "h1"),
            .chatOpen(conversationID: "c1"),
            .drained(keys: ["d2"]),
            .plainReaction(key: "p1"),
            .hide(key: "h2"),
            .leave(keys: ["other"]),
            .signOut(accountTag: "t1"),
            .chatOpen(conversationID: "c1"),
            .plainReaction(key: "p1"),
            .hide(key: "h1"),
            .hide(key: "p1"),
            .plainReaction(key: "p1"),
            .drained(keys: ["d3"]),
            .schedulePass,
        ])
        // Adjacent leave/block/deleteConversation merge ONLY for the same key set.
        MessagesEngine.appendBufferedCountdownEffect(.block(keys: ["b1", "b2"]), to: &compacted, needsFullReconcile: &needsReconcile, limit: preOverflowCap)
        MessagesEngine.appendBufferedCountdownEffect(.block(keys: ["b2", "b1"]), to: &compacted, needsFullReconcile: &needsReconcile, limit: preOverflowCap)
        MessagesEngine.appendBufferedCountdownEffect(.block(keys: ["b1"]), to: &compacted, needsFullReconcile: &needsReconcile, limit: preOverflowCap)
        MessagesEngine.appendBufferedCountdownEffect(.deleteConversation(keys: ["x1"]), to: &compacted, needsFullReconcile: &needsReconcile, limit: preOverflowCap)
        MessagesEngine.appendBufferedCountdownEffect(.deleteConversation(keys: nil), to: &compacted, needsFullReconcile: &needsReconcile, limit: preOverflowCap)
        MessagesEngine.appendBufferedCountdownEffect(.deleteConversation(keys: nil), to: &compacted, needsFullReconcile: &needsReconcile, limit: preOverflowCap)
        #expect(needsReconcile == false)
        #expect(compacted == [
            .drained(keys: ["d1"]),
            .hide(key: "h1"),
            .chatOpen(conversationID: "c1"),
            .drained(keys: ["d2"]),
            .plainReaction(key: "p1"),
            .hide(key: "h2"),
            .leave(keys: ["other"]),
            .signOut(accountTag: "t1"),
            .chatOpen(conversationID: "c1"),
            .plainReaction(key: "p1"),
            .hide(key: "h1"),
            .hide(key: "p1"),
            .plainReaction(key: "p1"),
            .drained(keys: ["d3"]),
            .schedulePass,
            .block(keys: ["b1", "b2"]),
            .block(keys: ["b1"]),
            .deleteConversation(keys: ["x1"]),
            .deleteConversation(keys: nil),
        ])

        // Part 2: End-to-end through the real engine and runner: flood past the hard cap (256)
        // around a leave, a chat-open (already closed before attach), and a plain reaction, and
        // assert lossless overflow sets `needsFullReconcile`, retains `chatOpen` & `plainReaction`,
        // re-derives `leave` on attach via full reconcile, and clears `needsFullReconcile`.
        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benPair = try await makePerson("ben", server: server)
        let ana = anaPair.device, ben = benPair.device
        let groupLeave = try await makeGroup(of: ana, with: [ben])
        let groupOpen = try await makeGroup(of: ana, with: [ben])
        let groupReact = try await makeGroup(of: ana, with: [ben])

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

        let idLeave = await sendCountdown(ana, "Boardwalk", seconds: 600, in: groupLeave)
        let idOpen = await sendCountdown(ana, "Coffee", seconds: 700, in: groupOpen)
        let idReact = await sendCountdown(ana, "Arcade", seconds: 800, in: groupReact)
        try await eventually("countdowns reach Ben") {
            let c1 = await countdown(ben, idLeave, in: groupLeave)
            let c2 = await countdown(ben, idOpen, in: groupOpen)
            let c3 = await countdown(ben, idReact, in: groupReact)
            return c1?.phase == .running && c2?.phase == .running && c3?.phase == .running
        }
        let cdLeaveRaw = await countdown(ben, idLeave, in: groupLeave)
        let cdOpenRaw = await countdown(ben, idOpen, in: groupOpen)
        let cdReactRaw = await countdown(ben, idReact, in: groupReact)
        let cdLeave = try #require(cdLeaveRaw)
        let cdOpen = try #require(cdOpenRaw)
        let cdReact = try #require(cdReactRaw)

        await runner.handleAnswer(.going, for: cdLeave.key, fromRow: false)
        await runner.handleAnswer(.going, for: cdOpen.key, fromRow: false)
        await runner.handleAnswer(.going, for: cdReact.key, fromRow: false)
        await runner.waitUntilSettled()
        let setupDelivery = await ben.engine.countdownDeliveryTask
        await setupDelivery?.value
        await runner.waitUntilSettled()

        // Fire cdOpen's reminder so Ben holds a delivered reminder row awaiting chatOpen.
        let benTagRaw = await ben.engine.countdownAccountTag()
        let benTag = try #require(benTagRaw)
        let openRemID = CountdownEffects.reminderID(accountTag: benTag, key: cdOpen.key)
        #expect(notifications.fire(id: openRemID))
        await runner.runPassAndWait()
        let hasDeliveredOpen = notifications.deliveredSnapshot().contains { $0.key == cdOpen.key }
        let hasPendingLeave = notifications.pendingSnapshot().contains { $0.key == cdLeave.key }
        let hasPendingReact = notifications.pendingSnapshot().contains { $0.key == cdReact.key }
        let hasLiveLeave = activityKit.liveSnapshot().contains { $0.key == cdLeave.key }
        #expect(hasDeliveredOpen)
        #expect(hasPendingLeave)
        #expect(hasPendingReact)
        #expect(hasLiveLeave)
        #expect(recordStore.record(for: cdLeave.key) != nil)

        // Detach the runner and flood well past `bound` (256) before and after leave, chatOpen
        // (with chat closed again before attach), and plainReaction.
        await ben.engine.attachCountdownEffects(nil)
        let bound = CountdownChoices.maxBufferedEffectsBeforeAttach
        #expect(bound == 256)

        for i in 0..<(bound + 20) {
            await ben.engine.notifyCountdownDrained(keys: ["drop-\(i)"])
            await ben.engine.notifyCountdownSchedulePass()
            if i % 8 == 0 {
                await ben.engine.notifyCountdownChatOpen(conversationID: "conv-\(i % 4)")
                await ben.engine.notifyCountdownPlainReaction(key: "react-\(i % 4)")
            }
        }
        try await ben.engine.changeGroup(conversationID: groupLeave, change: .leave)
        // Stop active outbox/stream loops before recording the plain reaction so it stays
        // deterministically visible in the local outbox without racing server echo.
        await ben.engine.setActive(false)
        await ben.engine.setVisible(true, conversationID: groupOpen)
        await ben.engine.setVisible(false, conversationID: groupOpen)
        try await ben.engine.react(emoji: "❤️", messageID: idReact, conversationID: groupReact)
        for i in 0..<(bound + 20) {
            await ben.engine.notifyCountdownDrained(keys: ["after-\(i)"])
            await ben.engine.notifyCountdownSchedulePass()
        }

        let needsBeforeAttach = await ben.engine.needsFullReconcile
        #expect(needsBeforeAttach == true)
        let buffered = await ben.engine.pendingCountdownEffects
        #expect(!buffered.contains(.leave(keys: nil)))
        #expect(buffered.contains(.chatOpen(conversationID: groupOpen)))
        #expect(buffered.contains(.plainReaction(key: cdReact.key)))
        let allBufferedRetained = buffered.allSatisfy { $0.isRetainedOnOverflow }
        #expect(allBufferedRetained)

        // Re-attach: replays retained chatOpen/plainReaction, runs one full reconcile pass from
        // durable state (cleaning up `groupLeave`), and clears `needsFullReconcile`.
        await ben.engine.attachCountdownEffects(runner)
        let replay = await ben.engine.countdownDeliveryTask
        await replay?.value
        await runner.waitUntilIdle()

        let needsAfterAttach = await ben.engine.needsFullReconcile
        #expect(needsAfterAttach == false)
        let hasPendingLeaveAfter = notifications.pendingSnapshot().contains { $0.key == cdLeave.key }
        let hasLiveLeaveAfter = activityKit.liveSnapshot().contains { $0.key == cdLeave.key }
        #expect(!hasPendingLeaveAfter)
        #expect(!hasLiveLeaveAfter)
        #expect(recordStore.record(for: cdLeave.key) == nil)
        let hasDeliveredOpenAfter = notifications.deliveredSnapshot().contains { $0.key == cdOpen.key }
        let hasPendingReactAfter = notifications.pendingSnapshot().contains { $0.key == cdReact.key }
        #expect(!hasDeliveredOpenAfter)
        #expect(!hasPendingReactAfter)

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
        let facts = FakeFactsSource(initial: CountdownFactsSnapshot(signedInAccountTag: "acctA", isForeground: true, readLc: 0, fullReadLc: 0, nextLc: 1))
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
        await runner.waitUntilSettled()

        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, readingFrom: benPair.secrets))
        let remID1 = CountdownEffects.reminderID(accountTag: benTag, key: cd1.key)
        let card1ID = try #require(activityKit.liveSnapshot().first?.id)
        #expect(notifications.fire(id: remID1))
        #expect(activityKit.swipe(cardID: card1ID))
        await runner.runPassAndWait()

        // Countdown #2: active pending reminder + live card + App Group record.
        // One running countdown per chat (owner, 2026-12-14): end countdown #1 before starting #2.
        try await ana.engine.changeCountdown(messageID: id1, conversationID: group1, change: .cancel, words: "Cancelled")
        try await eventually("countdown 1 cancelled on ben1") {
            let item = await countdown(ben, id1, in: group1)
            return item?.phase == .cancelled
        }
        await runner.waitUntilSettled()
        let id2 = await sendCountdown(ana, "Second", seconds: 600, in: group1)
        try await eventually("countdown 2 reaches ben1") {
            let item = await countdown(ben, id2, in: group1)
            return item?.phase == .running
        }
        let cd2Raw = await countdown(ben, id2, in: group1)
        let cd2 = try #require(cd2Raw)
        await runner.handleAnswer(.going, for: cd2.key, fromRow: false)
        await runner.waitUntilSettled()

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
        await crashRunner.waitUntilSettled()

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
        await runner.waitUntilSettled()

        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, readingFrom: benPair.secrets))
        let remID = CountdownEffects.reminderID(accountTag: benTag, key: cd.key)
        let storeFile = benDir.appending(path: "messages.sqlite")
        let effectsURL = CountdownAccountEffectsStore.fileURL(forStoreDirectory: benDir)

        // Seed a prior consumed entry so we can also assert it is cleared on disk before store removal.
        await ben.engine.countdownEffectsStore.recordConsumed(key: "k-old", accountTag: benTag, nowMs: baseNowMs)
        #expect(FileManager.default.fileExists(atPath: storeFile.path))
        let pendingIDs = notifications.pendingSnapshot().map { $0.id }
        #expect(pendingIDs == [remID])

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
        let pendingAfterFailure = try await ben.engine.readPendingSignOutIDs()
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
        let runner = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: baseFacts, scheduleBoundaryTimer: false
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

        // Part 1: stall right before `engine.drainCountdownJournalEntry` (after post-tap read
        // raised `read_lc > entry.lc`), then re-sign in so `sessionEpoch` advances while the same
        // SQLite store still holds the running countdown. The engine actor must refuse to drain.
        let gate1 = OneShotGate()
        let (entered1, entered1Cont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        baseFacts.setBeforeJournalDrainHook { entry in
            guard case .tap = entry.kind else { return }
            let snap = await baseFacts.snapshot()
            guard snap.readLc > entry.lc, gate1.claim() else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            entered1Cont.yield(releaseCont)
            entered1Cont.finish()
            for await _ in releaseStream { break }
        }

        let inTask = Task { await runner.handleAnswer(.going, for: key, fromRow: false) }
        let nextCont1Raw = try await awaitBounded("Part 1 Ben In enters beforeJournalDrainHook") {
            var iter1 = entered1.makeAsyncIterator()
            return await iter1.next()
        }
        guard let nextCont1 = nextCont1Raw else {
            inTask.cancel()
            await runner.stop()
            await phone.engine.setActive(false)
            await ana.engine.setActive(false)
            return
        }
        let release1 = try #require(nextCont1)
        var released1 = false
        defer {
            if !released1 {
                release1.yield()
                release1.finish()
            }
        }
        baseFacts.setBeforeJournalDrainHook(nil)

        let epochBefore = await baseFacts.snapshot().sessionEpoch
        try await phone.engine.signInForDevelopment(name: "ben")
        try await eventually("ben re-enrolled with new epoch") {
            let acc = await phone.probe.account
            let ep = await baseFacts.snapshot().sessionEpoch
            return acc.isReady && ep > epochBefore
        }

        released1 = true
        release1.yield()
        release1.finish()
        let inFinished = try await awaitBounded("Part 1 Ben inTask finishes after epoch switch") {
            await withTaskCancellationHandler {
                await inTask.value
            } onCancel: {
                inTask.cancel()
            }
        }
        guard inFinished != nil else {
            await runner.stop()
            await phone.engine.setActive(false)
            await ana.engine.setActive(false)
            return
        }
        let part1Idle = try await awaitBounded("Part 1 runner settled after epoch switch") {
            await runner.waitUntilSettled()
        }
        guard part1Idle != nil else {
            await runner.stop()
            await phone.engine.setActive(false)
            await ana.engine.setActive(false)
            return
        }

        let benAfterEpochSwitch = await countdown(phone, id, in: group)
        #expect(benAfterEpochSwitch?.myAnswer == nil)
        let anaAfterEpochSwitch = await countdown(ana, id, in: group)
        #expect(anaAfterEpochSwitch?.answers.isEmpty == true)

        // Part 2: stall Can't between acceptance and `recordAnswer`, then switch accounts from Ben
        // to Cy on the same phone and give Cy the EXACT same conversation (`group`) and message
        // key (`id` / `key`) with Cy's own In answer, pending reminder, live card, and App Group
        // record (so ONLY the ownership/session-epoch check keeps Ben's stalled op from touching
        // Cy). Assert Cy's reminder, card, record, and answer are completely untouched.
        struct SeededCountdownRow: Sendable {
            let seq: Int64
            let sentAt: Int64
            let serverAt: Int64
            let body: String?
            let senderAccount: String
            let clientIDBytes: Data
            let durationS: Int64
            let line: Int64?
        }
        let benStore = await phone.engine.store
        let benStoreUnwrapped = try #require(benStore)
        let countdownClientID = try #require(ID16(uuidString: id))
        let benRowOpt: SeededCountdownRow? = try await benStoreUnwrapped.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT m.seq, m.sent_at, m.server_at, m.body, d.sender_account, d.client_id, d.duration_s, d.line
                    FROM countdown d
                    JOIN message m ON m.id = d.message_id
                    WHERE d.client_id = ?
                    LIMIT 1
                    """,
                arguments: [countdownClientID.bytes]
            ),
                  let seq = row["seq"] as Int64?,
                  let serverAt = row["server_at"] as Int64?
            else { return nil }
            return SeededCountdownRow(
                seq: seq,
                sentAt: row["sent_at"] as Int64,
                serverAt: serverAt,
                body: row["body"] as String?,
                senderAccount: row["sender_account"] as String,
                clientIDBytes: row["client_id"] as Data,
                durationS: row["duration_s"] as Int64,
                line: row["line"] as Int64?
            )
        }
        let benRow = try #require(benRowOpt)

        let benSnapBeforeCant = await baseFacts.snapshot()
        let benTag = try #require(benSnapBeforeCant.signedInAccountTag)
        let benOwnership = CountdownOpOwnership(benSnapBeforeCant)

        // Stall Ben's Can't inside `takeCant` right before `facts.appendJournalTap` (outside
        // `runner`'s serial pass loop so Sign Out's runner handshake and Cy's passes never
        // deadlock against the parked tap), then switch the phone from Ben to Cy.
        let gate2 = OneShotGate()
        let (entered2, entered2Cont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        await runner.setBeforeCantJournalAppendHook { _, _ in
            guard gate2.claim() else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            entered2Cont.yield(releaseCont)
            entered2Cont.finish()
            for await _ in releaseStream { break }
        }

        let cantTask = Task { await runner.handleCant(key: key, fromRow: false) }
        let nextCont2Raw = try await awaitBounded("Part 2 Ben Can't enters beforeCantJournalAppendHook") {
            var iter2 = entered2.makeAsyncIterator()
            return await iter2.next()
        }
        await runner.setBeforeCantJournalAppendHook(nil)
        guard let nextCont2 = nextCont2Raw else {
            cantTask.cancel()
            await runner.stop()
            await phone.engine.setActive(false)
            await ana.engine.setActive(false)
            return
        }
        let release2 = try #require(nextCont2)
        var released2 = false
        defer {
            if !released2 {
                release2.yield()
                release2.finish()
            }
        }

        try await phone.engine.signOut()
        try await phone.signUp(name: "cy", handle: "cy")
        await phone.engine.setActive(true)
        try await eventually("cy signed in and connected on phone") {
            let acc = await phone.probe.account
            let conn = await phone.probe.connection
            return acc.isReady && conn == .connected
        }
        let signOutIdle = try await awaitBounded("Ben sign-out settles before seeding Cy") {
            await runner.waitUntilIdle()
        }
        guard signOutIdle != nil else {
            await runner.stop()
            await phone.engine.setActive(false)
            await ana.engine.setActive(false)
            return
        }

        // Add Cy to the SAME conversation (`group`) and give Cy the SAME countdown message (`id` /
        // `key`) with Cy's own In answer, pending reminder, live card, and App Group record.
        let cyAccountID = await phone.accountID
        _ = try await ana.engine.openConversation(withAccount: cyAccountID)
        try await ana.engine.changeGroup(conversationID: group, change: .add([cyAccountID]))
        try await eventually("group reaches Cy") {
            let convs = await phone.probe.conversations
            return convs.contains { $0.id == group }
        }

        let cyStore = await phone.engine.store
        let cyStoreUnwrapped = try #require(cyStore)
        let anaAccountStr = await ana.accountID
        let anaAccountID = try #require(ID16(uuidString: anaAccountStr))
        try await cyStoreUnwrapped.write { db in
            guard let convRow = try db.int("SELECT id FROM conversation WHERE server_id = ?", [group]) else {
                throw MessagesError.notFound
            }
            try db.execute(sql: "UPDATE conversation SET state = 0 WHERE id = ?", arguments: [convRow])
            let authorRow = try db.contactID(anaAccountID, nowMs: UInt64(max(0, benRow.sentAt)))
            try db.execute(
                sql: """
                    INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind, state, body)
                    VALUES (?, ?, ?, ?, ?, 1, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    convRow, authorRow, benRow.clientIDBytes, benRow.seq, benRow.seq,
                    benRow.sentAt, benRow.serverAt, StoredMessageKind.text.rawValue,
                    StoredMessageState.received.rawValue, benRow.body,
                ]
            )
            let msgRow = db.lastInsertedRowID
            try db.execute(
                sql: """
                    INSERT INTO countdown (message_id, conversation_id, sender_account, client_id, duration_s, line, void)
                    VALUES (?, ?, ?, ?, ?, ?, 0)
                    """,
                arguments: [
                    msgRow, convRow, benRow.senderAccount, benRow.clientIDBytes, benRow.durationS, benRow.line,
                ]
            )
        }
        await phone.engine.setCountdownWorkLiveForTesting(true)
        let cyCountdownSeeded = await countdown(phone, id, in: group)
        #expect(cyCountdownSeeded?.phase == .running)
        #expect(cyCountdownSeeded?.key == key)

        // Answer In directly on the engine so Cy's self-copy lands in Cy's fold.
        try await phone.engine.answerCountdown(.going, messageID: id, conversationID: group)
        try await eventually("Ana and Cy's self-copy see Cy's In answer and Cy's outbox drains") {
            let item = await countdown(ana, id, in: group)
            let cyItem = await countdown(phone, id, in: group)
            let pendingOutboxOpt = try? await cyStoreUnwrapped.read { db in
                try Int.fetchOne(db, sql: "SELECT count(*) FROM outbox WHERE kind = 3") ?? 0
            }
            let pendingOutbox = pendingOutboxOpt ?? 1
            return item?.answers.count == 1
                && item?.answers.first?.answer == .going
                && cyItem?.myAnswer == .going
                && pendingOutbox == 0
        }
        let cyArmedPass = try await awaitBounded("Cy pass arms reminder and starts live card") {
            await runner.runPassAndWait()
        }
        guard cyArmedPass != nil else {
            await runner.stop()
            await phone.engine.setActive(false)
            await ana.engine.setActive(false)
            return
        }

        let cySnapBefore = await baseFacts.snapshot()
        let cyTag = try #require(cySnapBefore.signedInAccountTag)
        let cyPendingBefore = notifications.pendingSnapshot()
        let cyCardsBefore = activityKit.liveSnapshot()
        let cyRecordBefore = recordStore.record(for: key)
        #expect(cyPendingBefore.count == 1)
        #expect(cyPendingBefore.first?.key == key)
        #expect(cyPendingBefore.first?.accountTag == cyTag)
        #expect(cyCardsBefore.count == 1)
        #expect(cyCardsBefore.first?.key == key)
        #expect(cyCardsBefore.first?.accountTag == cyTag)
        #expect(cyRecordBefore?.accountTag == cyTag)
        #expect(cySnapBefore.localByKey[key]?.rem == .armed)
        #expect(cySnapBefore.localByKey[key]?.stopMark == false)

        // Release Ben's stalled Can't: ownership/session-epoch check must drop it completely without
        // touching Cy's reminder, live card, App Group record, local state, or In answer.
        released2 = true
        release2.yield()
        release2.finish()
        let cantFinished = try await awaitBounded("Part 2 Ben cantTask finishes after release") {
            await withTaskCancellationHandler {
                await cantTask.value
            } onCancel: {
                cantTask.cancel()
            }
        }
        guard cantFinished != nil else {
            await runner.stop()
            await phone.engine.setActive(false)
            await ana.engine.setActive(false)
            return
        }
        let postCantIdle = try await awaitBounded("Part 2 runner settled after Ben cantTask") {
            await runner.waitUntilSettled()
        }
        guard postCantIdle != nil else {
            await runner.stop()
            await phone.engine.setActive(false)
            await ana.engine.setActive(false)
            return
        }

        // Also verify the engine-level journal drain ownership gate rejects a stale Ben `.tap(.out)`
        // under Cy's signed-in session (whether presented under Ben's tag or Cy's tag).
        let staleBenTap = CountdownJournalEntry(
            lc: max(cySnapBefore.nextLc, benSnapBeforeCant.nextLc),
            kind: .tap(CountdownJournalTap(
                key: key,
                answer: .out,
                momentServerMs: clock.sampledServerNowMs(),
                fromRow: false,
                postEnd: false,
                unread: false,
                unreadTarget: nil,
                tappedWallMs: clock.wallNowMs()
            )),
            lost: false
        )
        let drainWithBenTag = await baseFacts.drainJournalEntry(
            staleBenTap,
            accountTag: benTag,
            expectedOwnership: benOwnership,
            hasOwnDeliveredRow: false
        )
        let drainWithCyTag = await baseFacts.drainJournalEntry(
            staleBenTap,
            accountTag: cyTag,
            expectedOwnership: benOwnership,
            hasOwnDeliveredRow: false
        )
        #expect(drainWithBenTag == .ownershipMismatch)
        #expect(drainWithCyTag == .ownershipMismatch)

        let cyPendingAfter = notifications.pendingSnapshot()
        let cyCardsAfter = activityKit.liveSnapshot()
        let cyRecordAfter = recordStore.record(for: key)
        let cySnapAfter = await baseFacts.snapshot()
        let cyCountdownAfter = await countdown(phone, id, in: group)
        let cyReactionAnswers: [String?] = try await cyStoreUnwrapped.read { db in
            try Row.fetchAll(db, sql: "SELECT answer FROM reaction").map { $0["answer"] as String? }
        }
        let cyOutboxReactions = try await cyStoreUnwrapped.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM outbox WHERE kind = 3") ?? 0
        }
        let anaFinal = await countdown(ana, id, in: group)

        #expect(cyPendingAfter == cyPendingBefore)
        #expect(cyCardsAfter == cyCardsBefore)
        #expect(cyRecordAfter == cyRecordBefore)
        #expect(cySnapAfter.localByKey[key]?.rem == .armed)
        #expect(cySnapAfter.localByKey[key]?.stopMark == false)
        #expect(cyCountdownAfter?.myAnswer == .going)
        #expect(cyReactionAnswers == [CountdownAnswer.going.rawValue])
        #expect(cyOutboxReactions == 0)
        #expect(anaFinal?.answers.count == 1)
        #expect(anaFinal?.answers.first?.answer == .going)
        #expect(anaFinal?.answers.first?.person.handle == "cy")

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
        await runner.waitUntilSettled()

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

    /// L2 r2 G3c: detaching or replacing the runner mid-replay keeps every undelivered event at the
    /// front of the engine buffer in original order and replays all stops to the next runner.
    @Test func detachOrReplaceMidReplayReplaysUndeliveredStopsToNextRunner() async throws {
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
        let baseFacts = FakeFactsSource(initial: CountdownFactsSnapshot(signedInAccountTag: "acctA", isForeground: true, readLc: 0, fullReadLc: 0, nextLc: 1))
        baseFacts.setFold(Self.makeFold(
            key: "k1", conversationID: "c1", label: "First",
            startServerMs: nowMs - 60_000, endServerMs: nowMs + 600_000
        ))
        baseFacts.setFold(Self.makeFold(
            key: "k2", conversationID: "c2", label: "Second",
            startServerMs: nowMs - 60_000, endServerMs: nowMs + 900_000
        ))

        let log1 = OrderLog()
        let facts1 = OrderRecordingFacts(base: baseFacts, log: log1, watchedChatOpenKey: "k2", watchedChatOpenLabel: "r1:chatOpen:c2")
        let runner1 = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts1, scheduleBoundaryTimer: false
        )
        let log2 = OrderLog()
        let facts2 = OrderRecordingFacts(base: baseFacts, log: log2, watchedChatOpenKey: "k2", watchedChatOpenLabel: "r2:chatOpen:c2")
        let runner2 = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts2, scheduleBoundaryTimer: false
        )

        // Arm both countdowns and fire k2's reminder so chatOpen(c2) has a delivered row to mark.
        await runner1.runPassAndWait()
        let k2RemID = CountdownEffects.reminderID(accountTag: "acctA", key: "k2")
        #expect(notifications.fire(id: k2RemID))
        await runner1.runPassAndWait()
        let hasDeliveredK2 = notifications.deliveredSnapshot().contains { $0.key == "k2" }
        #expect(hasDeliveredK2)
        #expect(recordStore.record(for: "k1")?.words == .full)

        baseFacts.mutate { s in s.foldsByKey["k1"]?.isHidden = true }

        // Pause buffered event #1 (`hide("k1")`) mid-replay on runner1.
        let gate = OneShotGate()
        let (enteredStream, enteredCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        recordStore.setBeforeUpdateHook {
            guard gate.claim() else { return }
            log1.append("r1:hide:k1")
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            enteredCont.yield(releaseCont)
            enteredCont.finish()
            for await _ in releaseStream { break }
        }

        // Buffer ordered events including stops before attaching runner1.
        await ben.engine.setCountdownWorkLiveForTesting(true)
        await ben.engine.notifyCountdownHide(key: "k1")
        await ben.engine.notifyCountdownChatOpen(conversationID: "c2")
        await ben.engine.notifyCountdownLeave(keys: ["k1"])
        await ben.engine.notifyCountdownSignOut(accountTag: "acctA")

        await ben.engine.attachCountdownEffects(runner1)
        var iter = enteredStream.makeAsyncIterator()
        let nextCont = await iter.next()
        let releaseRunner1 = try #require(nextCont)
        var released = false
        defer {
            if !released {
                releaseRunner1.yield()
                releaseRunner1.finish()
            }
        }
        recordStore.setBeforeUpdateHook(nil)

        // Detach runner1 mid-replay while event #1 is still in flight.
        await ben.engine.attachCountdownEffects(nil)
        let remainingAfterDetach = await ben.engine.pendingCountdownEffects
        #expect(remainingAfterDetach == [
            .chatOpen(conversationID: "c2"),
            .leave(keys: ["k1"]),
            .signOut(accountTag: "acctA"),
        ])

        // An event emitted while detached appends AFTER the undelivered stops.
        await ben.engine.notifyCountdownHide(key: "k2")
        let remainingWithExtra = await ben.engine.pendingCountdownEffects
        #expect(remainingWithExtra == [
            .chatOpen(conversationID: "c2"),
            .leave(keys: ["k1"]),
            .signOut(accountTag: "acctA"),
            .hide(key: "k2"),
        ])

        // Replayed sign-out is still in the buffer after detach, so `lastCountdownSignOutTask`
        // remains non-nil and awaitable across detach/replace until runner2 applies it.
        let signOutTaskRaw = await ben.engine.lastCountdownSignOutTask
        let signOutTask = try #require(signOutTaskRaw)

        // Attach runner2 and release runner1 while holding passes so runner2 replays every
        // undelivered event in order (including signOut) before passes run, while runner1 never
        // receives the undelivered events.
        await runner1.setPassesHeld(true)
        await runner2.setPassesHeld(true)
        await ben.engine.attachCountdownEffects(runner2)
        released = true
        releaseRunner1.yield()
        releaseRunner1.finish()

        await signOutTask.value
        let delivery2 = await ben.engine.countdownDeliveryTask
        await delivery2?.value
        let clearedAfterSignOut = await ben.engine.lastCountdownSignOutTask
        #expect(clearedAfterSignOut == nil)
        await runner1.stop()
        await runner2.setPassesHeld(false)
        await runner2.waitUntilIdle()

        #expect(log1.snapshot() == ["r1:hide:k1"])
        #expect(log2.snapshot() == ["r2:chatOpen:c2", "signOut:acctA"])
        #expect(facts2.watchedChatOpenedAtSignOut == true)
        #expect(baseFacts.signOutCompletions == ["acctA"])
        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(notifications.deliveredSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(recordStore.snapshot().records.isEmpty)

        await runner2.stop()
    }

    /// L2 r2 G3b / L2 I2 #3:
    /// 1. Adjacent identical stop events coalesce without overflowing.
    /// 2. Below the cap, non-adjacent repeated stops (and adjacent stops with different key sets)
    ///    are kept in order.
    /// 3. Flooding non-adjacent stops (alternating stop events for different keys, and
    ///    stop/chat-open/stop for one key) past `countdownEffectsBufferLimit` sets
    ///    `needsFullReconcile`, keeps `pendingCountdownEffects.count <= limit + distinctSignOutTags`
    ///    at every step, and after attach leaves every flooded key in the exact state an in-order
    ///    replay gives (cards ended, reminders gone).
    @Test func longStopOnlyStreamCoalescesWithinBufferBound() async throws {
        let server = FakeServer()
        let ben = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: InMemorySecretStore(),
            sleep: CountdownEngineTests.fastSleep
        )

        let bound = CountdownChoices.maxBufferedEffectsBeforeAttach
        #expect(bound > 0)

        let floodCount = bound + 40
        // 1. Flood ADJACENT identical stops of every kind well past `bound`.
        for _ in 0..<floodCount {
            await ben.engine.notifyCountdownHide(key: "h-0")
        }
        for _ in 0..<floodCount {
            await ben.engine.notifyCountdownHide(key: "h-1")
        }
        for i in 0..<floodCount {
            let keys = i % 2 == 0 ? ["l-0", "l-1"] : ["l-1", "l-0", "l-0"]
            await ben.engine.notifyCountdownLeave(keys: keys)
        }
        for _ in 0..<floodCount {
            await ben.engine.notifyCountdownBlock(keys: ["b-0"])
        }
        for _ in 0..<floodCount {
            await ben.engine.notifyCountdownDeleteConversation(keys: nil)
        }
        for _ in 0..<floodCount {
            await ben.engine.notifyCountdownSignOut(accountTag: "acctA")
        }
        // Adjacent wildcard sign-out variants (`nil`, `""`, `"*"`) coalesce into one entry.
        for i in 0..<floodCount {
            let tag: String? = switch i % 3 {
            case 0: nil
            case 1: ""
            default: CountdownChoices.wildcardSignOutTag
            }
            await ben.engine.notifyCountdownSignOut(accountTag: tag)
        }

        let buffered = await ben.engine.pendingCountdownEffects
        #expect(buffered.count <= bound)
        #expect(buffered == [
            .hide(key: "h-0"),
            .hide(key: "h-1"),
            .leave(keys: ["l-0", "l-1"]),
            .block(keys: ["b-0"]),
            .deleteConversation(keys: nil),
            .signOut(accountTag: "acctA"),
            .signOut(accountTag: nil),
        ])

        // 2. Non-adjacent repeated stops (and adjacent stops with different key sets) below the
        //    cap are all kept in order.
        let ben2 = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: InMemorySecretStore(),
            sleep: CountdownEngineTests.fastSleep
        )
        await ben2.engine.notifyCountdownSignOut(accountTag: "acctA")
        await ben2.engine.notifyCountdownHide(key: "k1")
        await ben2.engine.notifyCountdownSignOut(accountTag: "acctA")
        await ben2.engine.notifyCountdownLeave(keys: ["l1"])
        await ben2.engine.notifyCountdownLeave(keys: ["l2"])
        await ben2.engine.notifyCountdownLeave(keys: ["l1"])
        await ben2.engine.notifyCountdownBlock(keys: ["b1"])
        await ben2.engine.notifyCountdownDeleteConversation(keys: ["d1"])
        await ben2.engine.notifyCountdownBlock(keys: ["b1"])
        await ben2.engine.notifyCountdownDeleteConversation(keys: ["d1"])
        await ben2.engine.notifyCountdownHide(key: "k1")

        let nonAdjacent = await ben2.engine.pendingCountdownEffects
        #expect(nonAdjacent == [
            .signOut(accountTag: "acctA"),
            .hide(key: "k1"),
            .signOut(accountTag: "acctA"),
            .leave(keys: ["l1"]),
            .leave(keys: ["l2"]),
            .leave(keys: ["l1"]),
            .block(keys: ["b1"]),
            .deleteConversation(keys: ["d1"]),
            .block(keys: ["b1"]),
            .deleteConversation(keys: ["d1"]),
            .hide(key: "k1"),
        ])

        // 3a. Flood ONLY stop / chat-open / stop for one key (0 sign-out tags) past
        //     `countdownEffectsBufferLimit`: sets `needsFullReconcile` and stays <= `limit` at
        //     every single step.
        let chatStopDev = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: InMemorySecretStore(),
            sleep: CountdownEngineTests.fastSleep
        )
        await chatStopDev.engine.setCountdownWorkLiveForTesting(true)
        let chatStopLimit = await chatStopDev.engine.countdownEffectsBufferLimit
        for _ in 0..<(chatStopLimit / 2 + 20) {
            await chatStopDev.engine.notifyCountdownLeave(keys: ["k-chat-only"])
            let count1 = await chatStopDev.engine.pendingCountdownEffects.count
            #expect(count1 <= chatStopLimit)

            await chatStopDev.engine.notifyCountdownChatOpen(conversationID: "c-chat-only")
            let count2 = await chatStopDev.engine.pendingCountdownEffects.count
            #expect(count2 <= chatStopLimit)

            await chatStopDev.engine.notifyCountdownLeave(keys: ["k-chat-only"])
            let count3 = await chatStopDev.engine.pendingCountdownEffects.count
            #expect(count3 <= chatStopLimit)
        }
        let chatStopNeedsReconcile = await chatStopDev.engine.needsFullReconcile
        let chatStopBufferedCount = await chatStopDev.engine.pendingCountdownEffects.count
        #expect(chatStopNeedsReconcile == true)
        #expect(chatStopBufferedCount <= chatStopLimit)

        // 3b. Flood alternating non-adjacent stops across different keys AND stop/chat-open/stop
        //     for one key AND alternating sign-outs past `countdownEffectsBufferLimit`, asserting
        //     `needsFullReconcile` and `count <= limit + distinctSignOutTags` at every step, then
        //     attach and verify every flooded key matches an in-order replay (cards ended,
        //     reminders gone).
        let nowMs: UInt64 = 10_000_000
        let signedInTag = "acctSignedIn"
        let oldTagA = "acctOldA"
        let oldTagB = "acctOldB"

        struct StopFloodHarness {
            let device: TestDevice
            let notifications: FakeNotificationCenter
            let recordStore: FakeRecordStore
            let activityKit: FakeActivityKit
            let facts: FakeFactsSource
            let runner: CountdownEffectsRunner
        }

        func makeStopFloodHarness() async throws -> StopFloodHarness {
            let device = await TestDevice.make(
                transport: server, baseURL: Pair.base, secret: "x", secrets: InMemorySecretStore(),
                sleep: CountdownEngineTests.fastSleep
            )
            await device.engine.setCountdownWorkLiveForTesting(true)
            let clock = FakeClock(serverNowMs: nowMs, sampled: true, bootSession: 1)
            let notifications = FakeNotificationCenter(clock: clock)
            let recordStore = FakeRecordStore()
            let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
            let facts = FakeFactsSource(initial: CountdownFactsSnapshot(
                signedInAccountTag: signedInTag, isForeground: true, readLc: 0, fullReadLc: 0, nextLc: 1
            ))
            facts.setCatchUpHandler { _ in false }
            let runner = CountdownEffectsRunner(
                notifications: notifications,
                activityKit: activityKit,
                recordStore: recordStore,
                clock: clock,
                lock: CountdownEffectLock(),
                facts: facts,
                scheduleBoundaryTimer: false
            )
            let ctx = CountdownPhoneContext(
                signedInAccountTag: signedInTag, signOutOpenForAccountTag: nil,
                serverNowMs: nowMs, wallNowMs: nowMs, bootSession: 1,
                isForeground: true, unlocked: true, notifAuth: true, laAuth: true,
                showPreviewsAlways: true, startRefused: false, readLc: 0, fullReadLc: 0, nextLc: 1, openConversationID: nil
            )

            let ownStopSpecs: [(key: String, conv: String, label: String, offsetMs: UInt64)] = [
                ("k-leave-a", "c-leave-a", "Leave A", 600_000),
                ("k-leave-b", "c-leave-b", "Leave B", 610_000),
                ("k-block-a", "c-block-a", "Block A", 620_000),
                ("k-block-b", "c-block-b", "Block B", 630_000),
                ("k-delete-a", "c-delete-a", "Delete A", 640_000),
                ("k-delete-b", "c-delete-b", "Delete B", 650_000),
                ("k-chat-stop", "c-chat-stop", "Chat Stop", 660_000),
                ("k-keep", "c-keep", "Keep Active", 700_000),
            ]
            var nextRev = 0
            for spec in ownStopSpecs {
                let fold = Self.makeFold(
                    key: spec.key, conversationID: spec.conv, label: spec.label,
                    startServerMs: nowMs - 60_000, endServerMs: nowMs + spec.offsetMs, answer: .going
                )
                facts.setFold(fold)
                nextRev += 1
                let rec = CountdownEffects.computeRecord(fold, ctx, rev: nextRev)
                let rev = nextRev
                try await recordStore.update { revCounter, records in
                    revCounter = rev
                    records[fold.key] = rec
                }
                let cardID = "card-\(fold.key)"
                activityKit.seedCard(CountdownCardSnapshot(
                    id: cardID, key: fold.key, accountTag: signedInTag, isPushed: true,
                    content: CountdownCardContent(endServerMs: fold.endServerMs, zero: false, stamp: 10),
                    appliedStamp: 10, staleWallMs: fold.endServerMs, drawn: rec
                ))
                try await notifications.add(CountdownReminderPayload(
                    id: CountdownEffects.reminderID(accountTag: signedInTag, key: fold.key),
                    key: fold.key, accountTag: signedInTag, fireServerMs: fold.endServerMs,
                    intervalSeconds: Double(spec.offsetMs) / 1_000.0,
                    redacted: false, endServerMs: fold.endServerMs,
                    title: fold.title, subtitle: CountdownWords.now, body: fold.label,
                    isMine: false, conversationID: fold.conversationID, thread: fold.thread,
                    senderAccountID: fold.senderAccountID, seq: fold.seq
                ))
                facts.setLocalState(
                    CountdownLocalState(
                        rem: .armed, remFireServerMs: fold.endServerMs, remRedacted: false,
                        verificationEndServerMs: fold.endServerMs, seenCardIDs: [cardID],
                        seenBoot: 1, seenLcByCardID: [cardID: 1]
                    ),
                    for: fold.key
                )
            }

            // Delivered reminder row on `c-chat-stop` for the stop/chat-open/stop key.
            let chatRowID = CountdownEffects.reminderID(accountTag: signedInTag, key: "k-chat-stop-row")
            try await notifications.add(CountdownReminderPayload(
                id: chatRowID, key: "k-chat-stop-row", accountTag: signedInTag,
                fireServerMs: nowMs - 5_000, intervalSeconds: 1, redacted: false,
                endServerMs: nowMs - 5_000, title: "Ana", subtitle: CountdownWords.now,
                body: "Chat Stop Row", isMine: false, conversationID: "c-chat-stop",
                thread: nil, senderAccountID: "s1", seq: 2
            ))
            let firedChatRow = notifications.fire(id: chatRowID)
            #expect(firedChatRow == true)
            let chatRowFold = Self.makeFold(
                key: "k-chat-stop-row", conversationID: "c-chat-stop", label: "Chat Stop Row",
                startServerMs: nowMs - 600_000, endServerMs: nowMs - 5_000, answer: .going
            )
            facts.setFold(chatRowFold)
            facts.setLocalState(
                CountdownLocalState(
                    rem: .consumed, remFireServerMs: chatRowFold.endServerMs,
                    verificationEndServerMs: chatRowFold.endServerMs,
                    seenBoot: 1, deliveredEndServerMs: chatRowFold.endServerMs
                ),
                for: "k-chat-stop-row"
            )

            // Seed foreign signed-out artifacts for two distinct sign-out tags.
            for (tag, key, conv) in [(oldTagA, "k-signout-a", "c-old-a"), (oldTagB, "k-signout-b", "c-old-b")] {
                nextRev += 1
                let rev = nextRev
                let rec = CountdownRecordContent(
                    rev: rev, accountTag: tag, key: key, conversationID: conv, messageID: "m-\(key)",
                    words: .full, label: "Old \(tag)", senderName: "Ana", startServerMs: nowMs - 60_000,
                    selection: .going, buttons: true, serverMinusWallMs: 0, goingNames: [], isMine: false
                )
                try await recordStore.update { revCounter, records in
                    revCounter = rev
                    records[key] = rec
                }
                activityKit.seedCard(CountdownCardSnapshot(
                    id: "card-\(key)", key: key, accountTag: tag, isPushed: true,
                    content: CountdownCardContent(endServerMs: nowMs + 500_000, zero: false, stamp: 10),
                    appliedStamp: 10, staleWallMs: nowMs + 500_000, drawn: rec
                ))
                try await notifications.add(CountdownReminderPayload(
                    id: CountdownEffects.reminderID(accountTag: tag, key: key),
                    key: key, accountTag: tag, fireServerMs: nowMs + 500_000,
                    intervalSeconds: 500, redacted: false, endServerMs: nowMs + 500_000,
                    title: "Ana", subtitle: CountdownWords.now, body: "Old \(tag)",
                    isMine: false, conversationID: conv, thread: nil, senderAccountID: "s-old", seq: 1
                ))
            }

            return StopFloodHarness(
                device: device, notifications: notifications, recordStore: recordStore,
                activityKit: activityKit, facts: facts, runner: runner
            )
        }

        let overflowH = try await makeStopFloodHarness()
        let replayH = try await makeStopFloodHarness()
        let limit = await overflowH.device.engine.countdownEffectsBufferLimit
        #expect(limit == bound)
        await replayH.device.engine.setCountdownEffectsBufferLimit(limit * 4 + 200)

        // Apply durable stop state to both harnesses before flooding detached stop triggers.
        for h in [overflowH, replayH] {
            h.facts.mutate { s in
                for k in ["k-leave-a", "k-leave-b", "k-chat-stop"] {
                    s.foldsByKey.removeValue(forKey: k)
                    s.leftKeys.insert(k)
                }
                for k in ["k-block-a", "k-block-b"] {
                    s.foldsByKey[k]?.senderBlocked = true
                    s.blockedKeys.insert(k)
                }
                for (k, c) in [("k-delete-a", "c-delete-a"), ("k-delete-b", "c-delete-b")] {
                    s.foldsByKey.removeValue(forKey: k)
                    s.deletedKeys.insert(k)
                    s.deletedConversationIDs.insert(c)
                }
            }
        }

        var distinctSignOutTags = Set<String>()
        func checkOverflowBound(signOutTagCount: Int) async {
            let count = await overflowH.device.engine.pendingCountdownEffects.count
            #expect(count <= limit + signOutTagCount)
        }

        // Interleave alternating sign-outs before and after non-adjacent stop floods.
        for tag in [oldTagA, oldTagB] {
            distinctSignOutTags.insert(tag)
            await overflowH.device.engine.notifyCountdownSignOut(accountTag: tag)
            await replayH.device.engine.notifyCountdownSignOut(accountTag: tag)
            await checkOverflowBound(signOutTagCount: distinctSignOutTags.count)
        }

        // Flood alternating non-adjacent stops for different keys past `limit`.
        let rounds = limit / 6 + 10
        for _ in 0..<rounds {
            await overflowH.device.engine.notifyCountdownLeave(keys: ["k-leave-a"])
            await replayH.device.engine.notifyCountdownLeave(keys: ["k-leave-a"])
            await checkOverflowBound(signOutTagCount: distinctSignOutTags.count)

            await overflowH.device.engine.notifyCountdownBlock(keys: ["k-block-a"])
            await replayH.device.engine.notifyCountdownBlock(keys: ["k-block-a"])
            await checkOverflowBound(signOutTagCount: distinctSignOutTags.count)

            await overflowH.device.engine.notifyCountdownDeleteConversation(keys: ["k-delete-a"])
            await replayH.device.engine.notifyCountdownDeleteConversation(keys: ["k-delete-a"])
            await checkOverflowBound(signOutTagCount: distinctSignOutTags.count)

            await overflowH.device.engine.notifyCountdownLeave(keys: ["k-leave-b"])
            await replayH.device.engine.notifyCountdownLeave(keys: ["k-leave-b"])
            await checkOverflowBound(signOutTagCount: distinctSignOutTags.count)

            await overflowH.device.engine.notifyCountdownBlock(keys: ["k-block-b"])
            await replayH.device.engine.notifyCountdownBlock(keys: ["k-block-b"])
            await checkOverflowBound(signOutTagCount: distinctSignOutTags.count)

            await overflowH.device.engine.notifyCountdownDeleteConversation(keys: ["k-delete-b"])
            await replayH.device.engine.notifyCountdownDeleteConversation(keys: ["k-delete-b"])
            await checkOverflowBound(signOutTagCount: distinctSignOutTags.count)
        }

        // Also flood non-adjacent stop / chat-open / stop for one key (`k-chat-stop`) plus
        // repeated alternating sign-outs after overflow.
        for _ in 0..<12 {
            await overflowH.device.engine.notifyCountdownLeave(keys: ["k-chat-stop"])
            await replayH.device.engine.notifyCountdownLeave(keys: ["k-chat-stop"])
            await checkOverflowBound(signOutTagCount: distinctSignOutTags.count)

            await overflowH.device.engine.notifyCountdownChatOpen(conversationID: "c-chat-stop")
            await replayH.device.engine.notifyCountdownChatOpen(conversationID: "c-chat-stop")
            await checkOverflowBound(signOutTagCount: distinctSignOutTags.count)

            await overflowH.device.engine.notifyCountdownLeave(keys: ["k-chat-stop"])
            await replayH.device.engine.notifyCountdownLeave(keys: ["k-chat-stop"])
            await checkOverflowBound(signOutTagCount: distinctSignOutTags.count)
        }
        for tag in [oldTagA, oldTagB] {
            distinctSignOutTags.insert(tag)
            await overflowH.device.engine.notifyCountdownSignOut(accountTag: tag)
            await replayH.device.engine.notifyCountdownSignOut(accountTag: tag)
            await checkOverflowBound(signOutTagCount: distinctSignOutTags.count)
        }

        let overflowFlagBefore = await overflowH.device.engine.needsFullReconcile
        let replayFlagBefore = await replayH.device.engine.needsFullReconcile
        let overflowCountBefore = await overflowH.device.engine.pendingCountdownEffects.count
        #expect(overflowFlagBefore == true)
        #expect(replayFlagBefore == false)
        #expect(overflowCountBefore <= limit + distinctSignOutTags.count)

        // Attach both runners and wait until delivery, sign-outs, and passes settle.
        let overflowEngine = overflowH.device.engine
        let replayEngine = replayH.device.engine
        let overflowRunner = overflowH.runner
        let replayRunner = replayH.runner
        await overflowEngine.attachCountdownEffects(overflowRunner)
        await replayEngine.attachCountdownEffects(replayRunner)

        let overflowSettled = try await awaitBounded("stop-flood overflow attach settles") { () async -> Void in
            let delivery = await overflowEngine.countdownDeliveryTask
            await delivery?.value
            let signOutTask = await overflowEngine.lastCountdownSignOutTask
            await signOutTask?.value
            await overflowRunner.waitUntilIdle()
        }
        guard overflowSettled != nil else {
            await overflowRunner.stop()
            await replayRunner.stop()
            return
        }
        let replaySettled = try await awaitBounded("stop-flood in-order replay attach settles") { () async -> Void in
            let delivery = await replayEngine.countdownDeliveryTask
            await delivery?.value
            let signOutTask = await replayEngine.lastCountdownSignOutTask
            await signOutTask?.value
            await replayRunner.waitUntilIdle()
        }
        guard replaySettled != nil else {
            await overflowRunner.stop()
            await replayRunner.stop()
            return
        }

        let overflowFlagAfter = await overflowEngine.needsFullReconcile
        #expect(overflowFlagAfter == false)

        let overflowCardKeys = overflowH.activityKit.liveSnapshot().map { $0.key }.sorted()
        let replayCardKeys = replayH.activityKit.liveSnapshot().map { $0.key }.sorted()
        let overflowPendingKeys = overflowH.notifications.pendingSnapshot().map { $0.key }.sorted()
        let replayPendingKeys = replayH.notifications.pendingSnapshot().map { $0.key }.sorted()
        let overflowDeliveredKeys = overflowH.notifications.deliveredSnapshot().map { $0.key }.sorted()
        let replayDeliveredKeys = replayH.notifications.deliveredSnapshot().map { $0.key }.sorted()
        let overflowRecordKeys = overflowH.recordStore.snapshot().records.keys.sorted()
        let replayRecordKeys = replayH.recordStore.snapshot().records.keys.sorted()

        // Every flooded key has its card ended, reminder gone, delivered row gone, and record gone,
        // matching the in-order replay identically (only `k-keep` survives).
        #expect(overflowCardKeys == ["k-keep"])
        #expect(overflowCardKeys == replayCardKeys)
        #expect(overflowPendingKeys == ["k-keep"])
        #expect(overflowPendingKeys == replayPendingKeys)
        #expect(overflowDeliveredKeys.isEmpty)
        #expect(overflowDeliveredKeys == replayDeliveredKeys)
        #expect(overflowRecordKeys == ["k-keep"])
        #expect(overflowRecordKeys == replayRecordKeys)

        await overflowRunner.stop()
        await replayRunner.stop()
    }

    /// L2 r2 G2 (end-to-end with real `MessagesEngine` + `EngineCountdownFacts`): In then Can't on
    /// the same countdown with the In write delayed before `engine.answerCountdown` drops the stale
    /// In write and leaves Can't (`.out`) as the final persisted answer.
    @Test func engineInThenCantWithDelayedInWriteKeepsCantAsFinalAnswer() async throws {
        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benPair = try await makePerson("ben", server: server)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])

        let id = await sendCountdown(ana, "Kickoff", seconds: 600, in: group)
        try await eventually("countdown reaches Ben") {
            let item = await countdown(ben, id, in: group)
            return item?.phase == .running
        }
        let cdRaw = await countdown(ben, id, in: group)
        let cd = try #require(cdRaw)

        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let baseFacts = EngineCountdownFacts(engine: ben.engine, clock: clock, isForeground: { true })
        let stallingFacts = StallingEngineFacts(base: baseFacts)
        let runner = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: stallingFacts, scheduleBoundaryTimer: false
        )

        let inGate = OneShotGate()
        let (inPaused, inPausedCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        stallingFacts.setBeforeAnswerHook { answer, _, _ in
            guard answer == .going, inGate.claim() else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            inPausedCont.yield(releaseCont)
            inPausedCont.finish()
            for await _ in releaseStream { break }
        }

        let inTask = Task { await runner.handleAnswer(.going, for: cd.key) }
        var iter = inPaused.makeAsyncIterator()
        let nextCont = await iter.next()
        let releaseIn = try #require(nextCont)
        var inReleased = false
        defer {
            if !inReleased {
                releaseIn.yield()
                releaseIn.finish()
            }
        }
        stallingFacts.setBeforeAnswerHook(nil)

        // Can't arrives while In's drain is delayed; Can't appends `.out` at a higher lc and sets stop.
        await runner.handleCant(key: cd.key)

        // Release delayed In: journal drains In (lc 1) then Can't (lc 2) in strict lc order;
        // Can't wins as final answer with stopMark set.
        inReleased = true
        releaseIn.yield()
        releaseIn.finish()
        await inTask.value
        await runner.waitUntilSettled()

        let finalItem = await countdown(ben, id, in: group)
        #expect(finalItem?.myAnswer == .out)
        let finalSnap = await baseFacts.snapshot()
        let finalEffective = finalSnap.foldsByKey[cd.key].flatMap { CountdownEffects.resolvedEffectiveAnswer($0) }
        #expect(finalEffective == .out)
        #expect(finalSnap.localByKey[cd.key]?.stopMark == true)
        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)

        await runner.stop()
        await ben.engine.setActive(false)
        await ana.engine.setActive(false)
    }

    /// Lead ruling (L2 r2 part G follow-up #1): `attachCountdownEffects` must NEVER clear
    /// `lastCountdownSignOutTask` while a sign-out (live or replayed) is still pending in the
    /// buffer or in flight; callers awaiting it resume only after a runner has applied the
    /// sign-out, after which the task clears `lastCountdownSignOutTask` if it is still current.
    @Test func attachSignOutPendingKeepsSignOutAwaitable() async throws {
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
        let baseFacts = FakeFactsSource(initial: CountdownFactsSnapshot(signedInAccountTag: "acctA", isForeground: true, readLc: 0, fullReadLc: 0, nextLc: 1))
        baseFacts.setFold(Self.makeFold(
            key: "k1", conversationID: "c1", label: "First",
            startServerMs: nowMs - 60_000, endServerMs: nowMs + 600_000
        ))

        let runner1 = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: baseFacts, scheduleBoundaryTimer: false
        )
        let runner2 = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: baseFacts, scheduleBoundaryTimer: false
        )

        // Part 1: buffer signOut(acctA) while detached, attach runner1 which stalls mid-signOut,
        // then re-attach runner1, replace with runner2, and detach while sign-out is still stalled.
        // The awaited sign-out task must stay non-nil and NOT finish until runner1 applies sign-out.
        await runner1.runPassAndWait()
        #expect(notifications.pendingSnapshot().count == 1)
        #expect(activityKit.liveSnapshot().count == 1)
        #expect(recordStore.record(for: "k1") != nil)

        await ben.engine.notifyCountdownSignOut(accountTag: "acctA")
        let taskBeforeAttach = await ben.engine.lastCountdownSignOutTask
        #expect(taskBeforeAttach == nil)

        let signOutGate1 = OneShotGate()
        let (stalled1, stalled1Cont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        recordStore.setBeforeUpdateHook {
            guard signOutGate1.claim() else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            stalled1Cont.yield(releaseCont)
            stalled1Cont.finish()
            for await _ in releaseStream { break }
        }

        await ben.engine.attachCountdownEffects(runner1)
        var iter1 = stalled1.makeAsyncIterator()
        let next1 = await iter1.next()
        let releaseSignOut1 = try #require(next1)
        var released1 = false
        defer {
            if !released1 {
                releaseSignOut1.yield()
                releaseSignOut1.finish()
            }
        }
        recordStore.setBeforeUpdateHook(nil)

        let signOutTask1Raw = await ben.engine.lastCountdownSignOutTask
        let signOutTask1 = try #require(signOutTask1Raw)
        let done1 = CompletionFlag()
        let waiter1 = Task {
            await signOutTask1.value
            done1.markFinished()
        }

        // Re-attach same runner, replace with runner2, and detach while signOut(acctA) is stalled.
        await ben.engine.attachCountdownEffects(runner1)
        let afterSameRunner = await ben.engine.lastCountdownSignOutTask
        #expect(afterSameRunner != nil)
        await ben.engine.attachCountdownEffects(runner2)
        let afterNewRunner = await ben.engine.lastCountdownSignOutTask
        #expect(afterNewRunner != nil)
        await ben.engine.attachCountdownEffects(nil)
        let afterDetach1 = await ben.engine.lastCountdownSignOutTask
        #expect(afterDetach1 != nil)

        for _ in 0..<10 {
            await Task.yield()
        }
        // Negative-check pause: prove the stalled sign-out task does not finish early (slow load only makes it pass).
        try? await Task.sleep(for: .milliseconds(20))
        #expect(done1.isFinished() == false)
        #expect(baseFacts.signOutCompletions.isEmpty)
        #expect(recordStore.record(for: "k1") != nil)

        // Release runner1's stalled sign-out -> runner1 applies sign-out, task completes and clears.
        released1 = true
        releaseSignOut1.yield()
        releaseSignOut1.finish()
        await waiter1.value

        #expect(done1.isFinished() == true)
        #expect(baseFacts.signOutCompletions == ["acctA"])
        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(recordStore.snapshot().records.isEmpty)
        let clearedAfter1 = await ben.engine.lastCountdownSignOutTask
        #expect(clearedAfter1 == nil)

        // Part 2: buffer [hide(k2), signOut(acctB)] while detached; stall runner1 on hide(k2) so
        // signOut(acctB) is STILL in the buffer when runner1 is detached and replaced by runner2.
        // The awaited sign-out task must NOT finish when runner1 exits or while runner2 stalls
        // signOut(acctB), and must finish only after runner2 applies signOut(acctB).
        baseFacts.mutate { s in
            s.signedInAccountTag = "acctB"
            s.signOutOpenForAccountTag = nil
            s.foldsByKey = [
                "k2": Self.makeFold(
                    key: "k2", conversationID: "c2", label: "Second",
                    startServerMs: nowMs - 60_000, endServerMs: nowMs + 600_000
                ),
            ]
            s.localByKey = [:]
        }
        await runner1.runPassAndWait()
        #expect(notifications.pendingSnapshot().count == 1)
        #expect(activityKit.liveSnapshot().count == 1)
        #expect(recordStore.record(for: "k2")?.words == .full)
        baseFacts.mutate { s in s.foldsByKey["k2"]?.isHidden = true }

        await ben.engine.notifyCountdownHide(key: "k2")
        await ben.engine.notifyCountdownSignOut(accountTag: "acctB")

        let hideGate = OneShotGate()
        let (hideStalled, hideStalledCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        recordStore.setBeforeUpdateHook {
            guard hideGate.claim() else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            hideStalledCont.yield(releaseCont)
            hideStalledCont.finish()
            for await _ in releaseStream { break }
        }

        await ben.engine.attachCountdownEffects(runner1)
        var hideIter = hideStalled.makeAsyncIterator()
        let nextHide = await hideIter.next()
        let releaseHide = try #require(nextHide)
        var hideReleased = false
        defer {
            if !hideReleased {
                releaseHide.yield()
                releaseHide.finish()
            }
        }
        recordStore.setBeforeUpdateHook(nil)

        let signOutTask2Raw = await ben.engine.lastCountdownSignOutTask
        let signOutTask2 = try #require(signOutTask2Raw)
        let done2 = CompletionFlag()
        let waiter2 = Task {
            await signOutTask2.value
            done2.markFinished()
        }

        // Detach runner1 mid-replay while signOut(acctB) is still in `pendingCountdownEffects`,
        // hold runner1 passes so it cannot race runner2's record-store hook, and release hide(k2)
        // so runner1's superseded delivery loop exits.
        let delivery1Raw = await ben.engine.countdownDeliveryTask
        let delivery1 = try #require(delivery1Raw)
        await ben.engine.attachCountdownEffects(nil)
        await runner1.setPassesHeld(true)
        hideReleased = true
        releaseHide.yield()
        releaseHide.finish()
        try await within("runner1's superseded delivery loop exits after hide(k2)") {
            await delivery1.value
            await runner1.waitUntilIdle()
        }
        #expect(recordStore.record(for: "k2")?.words == .redacted)

        let bufferedWhileDetached = await ben.engine.pendingCountdownEffects
        #expect(bufferedWhileDetached == [.signOut(accountTag: "acctB")])
        let taskWhileDetached = await ben.engine.lastCountdownSignOutTask
        #expect(taskWhileDetached != nil)
        #expect(done2.isFinished() == false)
        #expect(baseFacts.signOutCompletions == ["acctA"])

        // Attach runner2 with a stall inside ActivityKit card end during signOut(acctB) so we
        // verify the awaited task still waits until runner2 has actually applied signOut(acctB)
        // (and cannot race runner1's hide redraw on `recordStore`).
        await runner1.stop()
        let signOutGate2 = OneShotGate()
        let (stalled2, stalled2Cont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        activityKit.setBeforeEndHook { _ in
            guard signOutGate2.claim() else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            stalled2Cont.yield(releaseCont)
            stalled2Cont.finish()
            for await _ in releaseStream { break }
        }

        await ben.engine.attachCountdownEffects(runner2)
        var iter2 = stalled2.makeAsyncIterator()
        let next2 = await iter2.next()
        let releaseSignOut2 = try #require(next2)
        var released2 = false
        defer {
            if !released2 {
                releaseSignOut2.yield()
                releaseSignOut2.finish()
            }
        }
        activityKit.setBeforeEndHook(nil)

        for _ in 0..<10 {
            await Task.yield()
        }
        // Negative-check pause: prove the sign-out task stays pending while runner2 is stalled (slow load only makes it pass).
        try? await Task.sleep(for: .milliseconds(20))
        let taskWhileRunner2Stalled = await ben.engine.lastCountdownSignOutTask
        #expect(taskWhileRunner2Stalled != nil)
        #expect(done2.isFinished() == false)
        #expect(baseFacts.signOutCompletions == ["acctA"])
        #expect(activityKit.liveSnapshot().count == 1)

        // Release runner2 -> signOut(acctB) applies, awaited task completes and clears.
        released2 = true
        releaseSignOut2.yield()
        releaseSignOut2.finish()
        await waiter2.value

        #expect(done2.isFinished() == true)
        #expect(baseFacts.signOutCompletions == ["acctA", "acctB"])
        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(recordStore.snapshot().records.isEmpty)
        let clearedAfter2 = await ben.engine.lastCountdownSignOutTask
        #expect(clearedAfter2 == nil)

        await runner2.stop()
    }

    /// Lead ruling (L2 r2 part G follow-up #2): buffering `signOut(A)`, `hide(k)`, `signOut(A)`
    /// while detached keeps all three (never merging non-adjacent stops) and delivers all three
    /// to the runner in exact order on attach.
    @Test func signOutEventSignOutKeepsBothInOrder() async throws {
        let server = FakeServer()
        let ben = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: InMemorySecretStore(),
            sleep: CountdownEngineTests.fastSleep
        )

        let nowMs: UInt64 = 10_000_000
        let clock = FakeClock(serverNowMs: nowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let baseRecordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: baseRecordStore)
        let baseFacts = FakeFactsSource(initial: CountdownFactsSnapshot(signedInAccountTag: "acctA", isForeground: true, readLc: 0, fullReadLc: 0, nextLc: 1))
        var hiddenFold = Self.makeFold(
            key: "k", conversationID: "c1", label: "Secret",
            startServerMs: nowMs - 60_000, endServerMs: nowMs + 600_000
        )
        hiddenFold.isHidden = true
        baseFacts.setFold(hiddenFold)

        let orderLog = OrderLog()
        let recordingFacts = OrderRecordingFacts(
            base: baseFacts,
            log: orderLog,
            watchedChatOpenKey: "unused",
            watchedChatOpenLabel: "unused"
        )
        let recordingRecordStore = RecordingRecordStore(
            base: baseRecordStore,
            log: orderLog,
            updateLabel: "hide:k"
        )
        let runner = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: recordingRecordStore,
            clock: clock,
            lock: CountdownEffectLock(),
            facts: recordingFacts,
            scheduleBoundaryTimer: false
        )

        // Buffer signOut(A), hide(k), signOut(A) while detached.
        await ben.engine.notifyCountdownSignOut(accountTag: "acctA")
        await ben.engine.notifyCountdownHide(key: "k")
        await ben.engine.notifyCountdownSignOut(accountTag: "acctA")

        let buffered = await ben.engine.pendingCountdownEffects
        #expect(buffered == [
            .signOut(accountTag: "acctA"),
            .hide(key: "k"),
            .signOut(accountTag: "acctA"),
        ])

        // Attach runner and wait for replay to complete; runner receives all three in order.
        await ben.engine.attachCountdownEffects(runner)
        let deliveryTask = await ben.engine.countdownDeliveryTask
        await deliveryTask?.value
        let signOutTask = await ben.engine.lastCountdownSignOutTask
        await signOutTask?.value
        await runner.waitUntilIdle()

        #expect(orderLog.snapshot() == ["signOut:acctA", "hide:k", "signOut:acctA"])
        #expect(baseFacts.signOutCompletions == ["acctA", "acctA"])
        let remaining = await ben.engine.pendingCountdownEffects
        #expect(remaining.isEmpty)
        let clearedSignOut = await ben.engine.lastCountdownSignOutTask
        #expect(clearedSignOut == nil)

        await runner.stop()
    }

    /// Lead ruling (L2 r2 part G follow-up 2 — unit test):
    /// 1. Overflow past the cap sets `needsFullReconcile = true`, drops only events the full
    ///    reconcile re-derives (`leave`, `block`, `deleteConversation`, `hide`, `drained`,
    ///    `schedulePass` — including ones already in the buffer), keeps every `.signOut` in order
    ///    (merging only adjacent identical ones), and keeps the latest `.chatOpen` per conversation
    ///    and latest `.plainReaction` per key within each sign-out segment in order without ever
    ///    merging across a `.signOut`.
    /// 2. `needsFullReconcile` is engine state that survives detach/replace mid-reconcile (and
    ///    paused/stopped runners) and clears only after `handleFullReconcile()` completes on an
    ///    attached runner.
    @Test func overflowKeepsSignOutsAndLatestChatOpenAndPlainReactionPerSegment() async throws {
        #expect(CountdownChoices.maxBufferedEffectsBeforeAttach == 256)

        // Part 1: pure buffer overflow compaction across sign-out segments.
        var buffer: [PendingCountdownEffect] = []
        var needsReconcile = false
        let smallCap = 6

        // Fill right up to `smallCap` (6) with mixed events before triggering overflow.
        MessagesEngine.appendBufferedCountdownEffect(.hide(key: "h1"), to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.leave(keys: ["l1"]), to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.chatOpen(conversationID: "c1"), to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.plainReaction(key: "r1"), to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.block(keys: ["b1"]), to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.signOut(accountTag: "acctA"), to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)
        #expect(buffer.count == smallCap)
        #expect(needsReconcile == false)

        // 7th event exceeds `smallCap` -> sets flag and compacts pre-existing buffer too.
        MessagesEngine.appendBufferedCountdownEffect(.deleteConversation(keys: ["d1"]), to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)
        #expect(needsReconcile == true)
        #expect(buffer == [
            .chatOpen(conversationID: "c1"),
            .plainReaction(key: "r1"),
            .signOut(accountTag: "acctA"),
        ])

        // In overflow mode, only the latest sign-out per account tag is kept (preserving order
        // relative to other kept events), and retained non-sign-out events stay capped at `smallCap`,
        // bounding the buffer to `smallCap + distinctSignOutTags` (lead ruling B / I1 #6).
        MessagesEngine.appendBufferedCountdownEffect(.signOut(accountTag: "acctA"), to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.drained(keys: ["x"]), to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.signOut(accountTag: "acctA"), to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)

        // Segment after `signOut("acctA")`: never merges across `signOut`, keeps latest per key in order.
        MessagesEngine.appendBufferedCountdownEffect(.chatOpen(conversationID: "c1"), to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.plainReaction(key: "r1"), to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.chatOpen(conversationID: "c2"), to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.hide(key: "h2"), to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.leave(keys: ["l2"]), to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.block(keys: ["b2"]), to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.deleteConversation(keys: ["d2"]), to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.drained(keys: nil), to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.schedulePass, to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.plainReaction(key: "r2"), to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)
        // Re-emitting `c1` and `r1` in this segment keeps their latest occurrence at the segment tail.
        MessagesEngine.appendBufferedCountdownEffect(.chatOpen(conversationID: "c1"), to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.plainReaction(key: "r1"), to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)

        // Multiple sign-outs in order: only the latest per account tag (`acctB`, `*`, `acctA`) is
        // kept in order, and total buffer count stays <= `smallCap + 3` (9).
        MessagesEngine.appendBufferedCountdownEffect(.signOut(accountTag: "acctB"), to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.signOut(accountTag: nil), to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.signOut(accountTag: ""), to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.signOut(accountTag: CountdownChoices.wildcardSignOutTag), to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.signOut(accountTag: "acctA"), to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.plainReaction(key: "r1"), to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)
        MessagesEngine.appendBufferedCountdownEffect(.chatOpen(conversationID: "c2"), to: &buffer, needsFullReconcile: &needsReconcile, limit: smallCap)

        #expect(needsReconcile == true)
        #expect(buffer.count <= smallCap + 3)
        #expect(buffer == [
            .chatOpen(conversationID: "c2"),
            .plainReaction(key: "r2"),
            .chatOpen(conversationID: "c1"),
            .plainReaction(key: "r1"),
            .signOut(accountTag: "acctB"),
            .signOut(accountTag: nil),
            .signOut(accountTag: "acctA"),
            .plainReaction(key: "r1"),
            .chatOpen(conversationID: "c2"),
        ])

        // Part 2: `needsFullReconcile` survives detach and runner replacement mid-reconcile and
        // clears ONLY once `handleFullReconcile()` completes on an attached runner.
        let server = FakeServer()
        let ben = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: InMemorySecretStore(),
            sleep: CountdownEngineTests.fastSleep
        )
        await ben.engine.setCountdownEffectsBufferLimit(4)
        await ben.engine.setCountdownWorkLiveForTesting(true)

        let nowMs: UInt64 = 10_000_000
        let clock = FakeClock(serverNowMs: nowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let facts = FakeFactsSource(initial: CountdownFactsSnapshot(signedInAccountTag: "acctA", isForeground: true, readLc: 0, fullReadLc: 0, nextLc: 1))
        var hiddenFold = Self.makeFold(
            key: "k1", conversationID: "c1", label: "Hidden",
            startServerMs: nowMs - 60_000, endServerMs: nowMs + 600_000
        )
        hiddenFold.isHidden = true
        facts.setFold(hiddenFold)
        try await recordStore.update { rev, records in
            rev += 1
            records["k1"] = CountdownRecordContent(
                rev: rev, accountTag: "acctA", key: "k1", conversationID: "c1", messageID: "m-k1",
                words: .full, label: "Hidden", senderName: "Ana", startServerMs: nowMs - 60_000,
                selection: .going, buttons: true, serverMinusWallMs: 0, goingNames: [], isMine: false
            )
        }
        activityKit.seedCard(CountdownCardSnapshot(
            id: "card-k1", key: "k1", accountTag: "acctA", isPushed: true,
            content: CountdownCardContent(endServerMs: hiddenFold.endServerMs, zero: false, stamp: 10),
            appliedStamp: 10, staleWallMs: hiddenFold.endServerMs
        ))

        // Overflow while detached with only droppable events (`pendingCountdownEffects` ends empty,
        // `needsFullReconcile == true`).
        for i in 0..<5 {
            await ben.engine.notifyCountdownDrained(keys: ["d-\(i)"])
        }
        let flagAfterOverflow = await ben.engine.needsFullReconcile
        let bufAfterOverflow = await ben.engine.pendingCountdownEffects
        #expect(flagAfterOverflow == true)
        #expect(bufAfterOverflow.isEmpty)

        let runner1 = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts, scheduleBoundaryTimer: false
        )
        let runner2 = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts, scheduleBoundaryTimer: false
        )

        // Stall runner1 inside `handleFullReconcile()`'s recordStore update, detach runner1, and
        // release it: the superseded runner1 must NOT clear `needsFullReconcile`.
        let stallGate = OneShotGate()
        let (stalled, stalledCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        recordStore.setBeforeUpdateHook {
            guard stallGate.claim() else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            stalledCont.yield(releaseCont)
            stalledCont.finish()
            for await _ in releaseStream { break }
        }

        await ben.engine.attachCountdownEffects(runner1)
        let delivery1 = await ben.engine.countdownDeliveryTask
        var iter = stalled.makeAsyncIterator()
        let nextStall = await iter.next()
        let releaseStall = try #require(nextStall)
        var released = false
        defer {
            if !released {
                releaseStall.yield()
                releaseStall.finish()
            }
        }
        recordStore.setBeforeUpdateHook(nil)

        let flagMidReconcile = await ben.engine.needsFullReconcile
        #expect(flagMidReconcile == true)

        await ben.engine.attachCountdownEffects(nil)
        let flagAfterDetach = await ben.engine.needsFullReconcile
        #expect(flagAfterDetach == true)

        released = true
        releaseStall.yield()
        releaseStall.finish()
        await delivery1?.value
        await runner1.stop()

        let flagAfterSupersededFinish = await ben.engine.needsFullReconcile
        #expect(flagAfterSupersededFinish == true)

        // Attaching runner2 while passes are held does NOT clear `needsFullReconcile` because the
        // reconcile pass has not completed yet.
        await runner2.setPassesHeld(true)
        await ben.engine.attachCountdownEffects(runner2)
        let delivery2Held = await ben.engine.countdownDeliveryTask
        await delivery2Held?.value
        let flagWhileHeld = await ben.engine.needsFullReconcile
        #expect(flagWhileHeld == true)

        // Releasing passes and re-attaching runner2 runs `handleFullReconcile()` to completion and
        // clears `needsFullReconcile`.
        await runner2.setPassesHeld(false)
        await runner2.waitUntilIdle()
        await ben.engine.attachCountdownEffects(runner2)
        let delivery2Done = await ben.engine.countdownDeliveryTask
        await delivery2Done?.value
        await runner2.waitUntilIdle()

        let flagAfterComplete = await ben.engine.needsFullReconcile
        #expect(flagAfterComplete == false)
        #expect(recordStore.record(for: "k1")?.words == .redacted)
        #expect(activityKit.liveSnapshot().first?.drawn?.words == .redacted)

        await runner2.stop()
    }

    /// Lead ruling (L2 r2 part G follow-up 2 — pin test):
    /// Two identical setups receive the exact same detached event stream past the cap containing
    /// `hide(k1)`, `leave(c2)`, `block` of `k3`'s sender, `deleteConversation(c4)` (fold gone),
    /// `signOut(A)` with A's artifacts, plus `chatOpen(c5)` (for a delivered reminder row) and
    /// `plainReaction(k6)` placed AFTER the stream has passed the cap, alongside many
    /// `drained`/`schedulePass` and repeated `chatOpen`/`plainReaction` events.
    /// Setup 1 uses the real cap (256 -> overflows, sets `needsFullReconcile`, replays kept events
    /// + full reconcile). Setup 2 injects a higher cap above the stream length (replays every event
    /// in order). After attach + idle, resulting live cards, pending reminders, delivered rows,
    /// App Group records, and durable local state are equal across all stop-affected keys AND the
    /// chat-open and reaction keys.
    @Test func overflowFullReconcileEqualsInOrderReplay() async throws {
        let nowMs: UInt64 = 10_000_000
        let cap = CountdownChoices.maxBufferedEffectsBeforeAttach
        #expect(cap == 256)

        struct Harness {
            let server: FakeServer
            let device: TestDevice
            let clock: FakeClock
            let notifications: FakeNotificationCenter
            let recordStore: FakeRecordStore
            let activityKit: FakeActivityKit
            let facts: FakeFactsSource
            let runner: CountdownEffectsRunner
        }

        func makeHarness() async throws -> Harness {
            let server = FakeServer()
            let device = await TestDevice.make(
                transport: server, baseURL: Pair.base, secret: "x", secrets: InMemorySecretStore(),
                sleep: CountdownEngineTests.fastSleep
            )
            await device.engine.setCountdownWorkLiveForTesting(true)
            let clock = FakeClock(serverNowMs: nowMs, sampled: true, bootSession: 1)
            let notifications = FakeNotificationCenter(clock: clock)
            let recordStore = FakeRecordStore()
            let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
            let facts = FakeFactsSource(initial: CountdownFactsSnapshot(
                signedInAccountTag: "acctB", isForeground: true, readLc: 0, fullReadLc: 0, nextLc: 1
            ))
            // Keep drain generation fixed so no drain can mask missing stop handling.
            facts.setCatchUpHandler { _ in false }
            let runner = CountdownEffectsRunner(
                notifications: notifications,
                activityKit: activityKit,
                recordStore: recordStore,
                clock: clock,
                lock: CountdownEffectLock(),
                facts: facts,
                scheduleBoundaryTimer: false
            )

            let ctxB = CountdownPhoneContext(
                signedInAccountTag: "acctB", signOutOpenForAccountTag: nil,
                serverNowMs: nowMs, wallNowMs: nowMs, bootSession: 1,
                isForeground: true, unlocked: true, notifAuth: true, laAuth: true,
                showPreviewsAlways: true, startRefused: false, readLc: 0, fullReadLc: 0, nextLc: 1, openConversationID: nil
            )

            let f1 = Self.makeFold(
                key: "k1", conversationID: "c1", label: "Secret dinner",
                startServerMs: nowMs - 60_000, endServerMs: nowMs + 600_000, answer: .going
            )
            let f2 = Self.makeFold(
                key: "k2", conversationID: "c2", label: "Group run",
                startServerMs: nowMs - 60_000, endServerMs: nowMs + 620_000, answer: .going
            )
            var f3 = Self.makeFold(
                key: "k3", conversationID: "c3", label: "Blocked hangout",
                startServerMs: nowMs - 60_000, endServerMs: nowMs + 640_000, answer: .going
            )
            f3.senderAccountID = "sender-blocked"
            let f4 = Self.makeFold(
                key: "k4", conversationID: "c4", label: "Deleted chat",
                startServerMs: nowMs - 60_000, endServerMs: nowMs + 660_000, answer: .going
            )
            let f5 = Self.makeFold(
                key: "k5", conversationID: "c5", label: "Delivered coffee",
                startServerMs: nowMs - 600_000, endServerMs: nowMs - 10_000, answer: .going
            )
            let f6 = Self.makeFold(
                key: "k6", conversationID: "c6", label: "Plain reaction game",
                startServerMs: nowMs - 60_000, endServerMs: nowMs + 680_000, answer: .going
            )

            for fold in [f1, f2, f3, f4, f5, f6] {
                facts.setFold(fold)
            }

            // Seed identical live pushed cards, pending reminders, App Group records, and local
            // state for active Account B countdowns (k1, k2, k3, k4, k6).
            var nextRev = 0
            for fold in [f1, f2, f3, f4, f6] {
                nextRev += 1
                let rec = CountdownEffects.computeRecord(fold, ctxB, rev: nextRev)
                let rev = nextRev
                try await recordStore.update { revCounter, records in
                    revCounter = rev
                    records[fold.key] = rec
                }
                let cardID = "card-\(fold.key)"
                activityKit.seedCard(CountdownCardSnapshot(
                    id: cardID, key: fold.key, accountTag: "acctB", isPushed: true,
                    content: CountdownCardContent(endServerMs: fold.endServerMs, zero: false, stamp: 10),
                    appliedStamp: 10, staleWallMs: fold.endServerMs, drawn: rec
                ))
                try await notifications.add(CountdownReminderPayload(
                    id: CountdownEffects.reminderID(accountTag: "acctB", key: fold.key),
                    key: fold.key, accountTag: "acctB", fireServerMs: fold.endServerMs,
                    intervalSeconds: Double(fold.endServerMs - nowMs) / 1_000.0,
                    redacted: false, endServerMs: fold.endServerMs,
                    title: fold.title, subtitle: CountdownWords.now, body: fold.label,
                    isMine: false, conversationID: fold.conversationID, thread: fold.thread,
                    senderAccountID: fold.senderAccountID, seq: fold.seq
                ))
                facts.setLocalState(
                    CountdownLocalState(
                        rem: .armed,
                        remFireServerMs: fold.endServerMs,
                        remRedacted: false,
                        verificationEndServerMs: fold.endServerMs,
                        seenCardIDs: [cardID],
                        seenBoot: 1,
                        seenLcByCardID: [cardID: 1]
                    ),
                    for: fold.key
                )
            }

            // Seed k5's delivered reminder row (awaiting chatOpen("c5"), chat not currently open).
            let k5ID = CountdownEffects.reminderID(accountTag: "acctB", key: "k5")
            try await notifications.add(CountdownReminderPayload(
                id: k5ID, key: "k5", accountTag: "acctB", fireServerMs: f5.endServerMs,
                intervalSeconds: 1, redacted: false, endServerMs: f5.endServerMs,
                title: f5.title, subtitle: CountdownWords.now, body: f5.label,
                isMine: false, conversationID: f5.conversationID, thread: f5.thread,
                senderAccountID: f5.senderAccountID, seq: f5.seq
            ))
            #expect(notifications.fire(id: k5ID))
            facts.setLocalState(
                CountdownLocalState(
                    rem: .consumed,
                    remFireServerMs: f5.endServerMs,
                    verificationEndServerMs: f5.endServerMs,
                    seenBoot: 1,
                    deliveredEndServerMs: f5.endServerMs
                ),
                for: "k5"
            )

            // Seed Account A's leftover artifacts (card, pending reminder, delivered row, record).
            nextRev += 1
            let recA = CountdownRecordContent(
                rev: nextRev, accountTag: "acctA", key: "kA", conversationID: "cA", messageID: "m-kA",
                words: .full, label: "Account A secret", senderName: "Ana", startServerMs: nowMs - 60_000,
                selection: .going, buttons: true, serverMinusWallMs: 0, goingNames: [], isMine: false
            )
            let rev = nextRev
            try await recordStore.update { revCounter, records in
                revCounter = rev
                records["kA"] = recA
            }
            activityKit.seedCard(CountdownCardSnapshot(
                id: "card-kA", key: "kA", accountTag: "acctA", isPushed: true,
                content: CountdownCardContent(endServerMs: nowMs + 500_000, zero: false, stamp: 10),
                appliedStamp: 10, staleWallMs: nowMs + 500_000, drawn: recA
            ))
            try await notifications.add(CountdownReminderPayload(
                id: CountdownEffects.reminderID(accountTag: "acctA", key: "kA"),
                key: "kA", accountTag: "acctA", fireServerMs: nowMs + 500_000,
                intervalSeconds: 500, redacted: false, endServerMs: nowMs + 500_000,
                title: "Ana", subtitle: CountdownWords.now, body: "Account A pending",
                isMine: false, conversationID: "cA", thread: nil, senderAccountID: "sA", seq: 1
            ))
            let aRowID = CountdownEffects.reminderID(accountTag: "acctA", key: "kA-row")
            try await notifications.add(CountdownReminderPayload(
                id: aRowID, key: "kA-row", accountTag: "acctA", fireServerMs: nowMs - 5_000,
                intervalSeconds: 1, redacted: false, endServerMs: nowMs - 5_000,
                title: "Ana", subtitle: CountdownWords.now, body: "Account A delivered",
                isMine: false, conversationID: "cA-row", thread: nil, senderAccountID: "sA", seq: 2
            ))
            #expect(notifications.fire(id: aRowID))

            return Harness(
                server: server, device: device, clock: clock, notifications: notifications,
                recordStore: recordStore, activityKit: activityKit, facts: facts, runner: runner
            )
        }

        func feedStream(to h: Harness, expectOverflowMidStream: Bool) async {
            // Stops recorded in durable state + emitted while detached.
            h.facts.mutate { s in s.foldsByKey["k1"]?.isHidden = true }
            await h.device.engine.notifyCountdownHide(key: "k1")

            h.facts.mutate { s in
                s.foldsByKey.removeValue(forKey: "k2")
                s.leftKeys.insert("k2")
            }
            await h.device.engine.notifyCountdownLeave(keys: ["k2"])

            h.facts.mutate { s in
                s.foldsByKey["k3"]?.senderBlocked = true
                s.blockedKeys.insert("k3")
            }
            await h.device.engine.notifyCountdownBlock(keys: ["k3"])

            h.facts.mutate { s in
                s.foldsByKey.removeValue(forKey: "k4")
                s.deletedKeys.insert("k4")
                s.deletedConversationIDs.insert("c4")
            }
            await h.device.engine.notifyCountdownDeleteConversation(keys: ["k4"])

            await h.device.engine.notifyCountdownSignOut(accountTag: "acctA")

            // Flood well past the real cap (256) with drained/schedulePass and repeated chatOpen/plainReaction.
            for i in 0..<(cap + 40) {
                await h.device.engine.notifyCountdownDrained(keys: ["noise-\(i)"])
                await h.device.engine.notifyCountdownSchedulePass()
                if i % 8 == 0 {
                    await h.device.engine.notifyCountdownChatOpen(conversationID: "noise-c-\(i % 3)")
                    await h.device.engine.notifyCountdownPlainReaction(key: "noise-k-\(i % 3)")
                }
            }

            let midFlag = await h.device.engine.needsFullReconcile
            #expect(midFlag == expectOverflowMidStream)

            // Placed AFTER the stream has already passed the cap: chatOpen(c5) for delivered row
            // and plainReaction(k6) clearing k6's answer.
            await h.device.engine.notifyCountdownChatOpen(conversationID: "c5")
            await h.device.engine.notifyCountdownDrained(keys: ["tail-1"])
            await h.device.engine.notifyCountdownChatOpen(conversationID: "c5")

            h.facts.mutate { s in
                s.foldsByKey["k6"]?.orderState.fold.ownAnswer = nil
            }
            await h.device.engine.notifyCountdownPlainReaction(key: "k6")
            await h.device.engine.notifyCountdownSchedulePass()
            await h.device.engine.notifyCountdownPlainReaction(key: "k6")
            await h.device.engine.notifyCountdownDrained(keys: ["tail-2"])
        }

        let setup1 = try await makeHarness()
        let setup2 = try await makeHarness()
        // Setup 1 uses the real cap (256); Setup 2 raises the cap above the stream length.
        await setup2.device.engine.setCountdownEffectsBufferLimit(2_000)

        await feedStream(to: setup1, expectOverflowMidStream: true)
        await feedStream(to: setup2, expectOverflowMidStream: false)

        let flag1Before = await setup1.device.engine.needsFullReconcile
        let flag2Before = await setup2.device.engine.needsFullReconcile
        #expect(flag1Before == true)
        #expect(flag2Before == false)

        let buf1 = await setup1.device.engine.pendingCountdownEffects
        let buf2 = await setup2.device.engine.pendingCountdownEffects
        let allRetained = buf1.allSatisfy { $0.isRetainedOnOverflow }
        #expect(allRetained)
        #expect(buf1.contains(.signOut(accountTag: "acctA")))
        #expect(buf1.contains(.chatOpen(conversationID: "c5")))
        #expect(buf1.contains(.plainReaction(key: "k6")))
        #expect(!buf1.contains(.hide(key: "k1")))
        #expect(!buf1.contains(.leave(keys: ["k2"])))
        #expect(!buf1.contains(.block(keys: ["k3"])))
        #expect(!buf1.contains(.deleteConversation(keys: ["k4"])))
        #expect(buf2.count > cap)

        // Attach both and wait until delivery, sign-out, and runner passes are completely idle.
        await setup1.device.engine.attachCountdownEffects(setup1.runner)
        await setup2.device.engine.attachCountdownEffects(setup2.runner)

        let runner1 = setup1.runner
        let runner2 = setup2.runner
        let delivery1 = await setup1.device.engine.countdownDeliveryTask
        if let delivery1 {
            let done = try await awaitBounded("setup1 countdownDeliveryTask completes") {
                await withTaskCancellationHandler {
                    await delivery1.value
                } onCancel: {
                    delivery1.cancel()
                }
            }
            guard done != nil else {
                await runner1.stop()
                await runner2.stop()
                return
            }
        }
        let signOut1 = await setup1.device.engine.lastCountdownSignOutTask
        if let signOut1 {
            let done = try await awaitBounded("setup1 lastCountdownSignOutTask completes") {
                await withTaskCancellationHandler {
                    await signOut1.value
                } onCancel: {
                    signOut1.cancel()
                }
            }
            guard done != nil else {
                await runner1.stop()
                await runner2.stop()
                return
            }
        }
        let idle1 = try await awaitBounded("setup1 runner waitUntilIdle") {
            await runner1.waitUntilIdle()
        }
        guard idle1 != nil else {
            await runner1.stop()
            await runner2.stop()
            return
        }

        let delivery2 = await setup2.device.engine.countdownDeliveryTask
        if let delivery2 {
            let done = try await awaitBounded("setup2 countdownDeliveryTask completes") {
                await withTaskCancellationHandler {
                    await delivery2.value
                } onCancel: {
                    delivery2.cancel()
                }
            }
            guard done != nil else {
                await runner1.stop()
                await runner2.stop()
                return
            }
        }
        let signOut2 = await setup2.device.engine.lastCountdownSignOutTask
        if let signOut2 {
            let done = try await awaitBounded("setup2 lastCountdownSignOutTask completes") {
                await withTaskCancellationHandler {
                    await signOut2.value
                } onCancel: {
                    signOut2.cancel()
                }
            }
            guard done != nil else {
                await runner1.stop()
                await runner2.stop()
                return
            }
        }
        let idle2 = try await awaitBounded("setup2 runner waitUntilIdle") {
            await runner2.waitUntilIdle()
        }
        guard idle2 != nil else {
            await runner1.stop()
            await runner2.stop()
            return
        }

        let flag1After = await setup1.device.engine.needsFullReconcile
        let flag2After = await setup2.device.engine.needsFullReconcile
        #expect(flag1After == false)
        #expect(flag2After == false)
        let rem1 = await setup1.device.engine.pendingCountdownEffects
        let rem2 = await setup2.device.engine.pendingCountdownEffects
        #expect(rem1.isEmpty && rem2.isEmpty)
        let so1 = await setup1.device.engine.lastCountdownSignOutTask
        let so2 = await setup2.device.engine.lastCountdownSignOutTask
        #expect(so1 == nil && so2 == nil)

        // Neither setup waited for or requested a queue drain.
        #expect(setup1.facts.catchUpRequests == 0)
        #expect(setup2.facts.catchUpRequests == 0)
        #expect(setup1.facts.signOutCompletions == ["acctA"])
        #expect(setup2.facts.signOutCompletions == ["acctA"])

        // 1. Live cards equal (normalizing internal App Group rev counter).
        func normalizeCard(_ card: CountdownCardSnapshot) -> CountdownCardSnapshot {
            var copy = card
            copy.drawn?.rev = 0
            return copy
        }
        let cards1 = setup1.activityKit.liveSnapshot().map(normalizeCard)
        let cards2 = setup2.activityKit.liveSnapshot().map(normalizeCard)
        #expect(cards1 == cards2)
        let cardKeys1 = cards1.map { $0.key }
        let card1K1 = cards1.first { $0.key == "k1" }
        let card1K6 = cards1.first { $0.key == "k6" }
        #expect(cardKeys1 == ["k1", "k6"])
        #expect(card1K1?.drawn?.words == .redacted)
        #expect(card1K1?.drawn?.label == nil)
        #expect(card1K6?.drawn?.selection == nil)

        // 2. Pending reminders equal (only k1 survives, redacted).
        let pending1 = setup1.notifications.pendingSnapshot()
        let pending2 = setup2.notifications.pendingSnapshot()
        #expect(pending1 == pending2)
        let pendingKeys1 = pending1.map { $0.key }
        #expect(pendingKeys1 == ["k1"])
        #expect(pending1.first?.redacted == true)
        #expect(pending1.first?.body == CountdownWords.countdown)

        // 3. Delivered rows equal (both empty: k5's chatOpen row and kA-row removed in both).
        let delivered1 = setup1.notifications.deliveredSnapshot()
        let delivered2 = setup2.notifications.deliveredSnapshot()
        #expect(delivered1 == delivered2)
        #expect(delivered1.isEmpty)
        let k5ID = CountdownEffects.reminderID(accountTag: "acctB", key: "k5")
        #expect(setup1.notifications.removedDeliveredIdentifiers.contains(k5ID))
        #expect(setup2.notifications.removedDeliveredIdentifiers.contains(k5ID))

        // 4. App Group records equal across all keys (ignoring monotonic store rev counter).
        let records1 = setup1.recordStore.snapshot().records
        let records2 = setup2.recordStore.snapshot().records
        #expect(records1.keys.sorted() == records2.keys.sorted())
        #expect(records1.keys.sorted() == ["k1", "k6"])
        for key in records1.keys {
            let r1 = try #require(records1[key])
            let r2 = try #require(records2[key])
            #expect(r1.matchesIgnoringRev(r2, offsetToleranceMs: 0))
        }
        #expect(records1["k1"]?.words == .redacted && records1["k1"]?.label == nil)
        #expect(records1["k6"]?.selection == nil)

        // 5. Durable local state equal for every stop-affected key AND chatOpen / plainReaction keys.
        let snap1 = setup1.facts.currentSnapshot()
        let snap2 = setup2.facts.currentSnapshot()
        let checkedKeys = ["k1", "k2", "k3", "k4", "k5", "k6", "kA", "kA-row"]
        for key in checkedKeys {
            #expect(snap1.localByKey[key] == snap2.localByKey[key])
        }
        // Model: leave (`Reducer.swift:467-481`, `World.swift:442, 468`), block
        // (`Reducer.swift:713-718, 898, 907`), deleteConversation (`Reducer.swift:467-481`,
        // `World.swift:470`), and a plain reaction clearing the answer (`World.swift:26`,
        // `Reducer.swift:747-749, 1498-1553`) all make `wants` false (`Derived.swift:148-162`) and
        // remove an unfired pending reminder (`Reducer.swift:40-45`) with `.fired` readback
        // (`Effects.swift:42-48, 166, 170`), which `recordResult` records as `Rem.none`
        // (`Effects.swift:404-411, 471-486`; `Reducer.swift:1674-1675`). Qualify
        // `CountdownRemState.none` explicitly because `.none` on `CountdownRemState?` resolves to
        // `Optional.none` (`nil`) in Swift.
        #expect(snap1.localByKey["k1"]?.rem == .armed && snap1.localByKey["k1"]?.remRedacted == true)
        #expect(snap1.localByKey["k2"]?.rem == CountdownRemState.none)
        #expect(snap1.localByKey["k3"]?.rem == CountdownRemState.none)
        #expect(snap1.localByKey["k4"]?.rem == CountdownRemState.none)
        #expect(snap1.localByKey["k5"]?.rem == .consumed && snap1.localByKey["k5"]?.chatOpened == false)
        #expect(snap1.localByKey["k6"]?.rem == CountdownRemState.none)

        await setup1.runner.stop()
        await setup2.runner.stop()
    }

    /// L2 r2 part G follow-up 2 (SQLite end-to-end): with real `MessagesEngine` +
    /// `EngineCountdownFacts`, deleting a conversation (`clearConversation` deletes the fold) and
    /// blocking a sender while detached and overflowing the buffer end BOTH pushed cards, pending
    /// reminders, and App Group records on attach via `handleFullReconcile()` with NO queue drain.
    @Test func fullReconcileEndsDeletedConversationAndBlockedSenderWithoutDrain() async throws {
        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benPair = try await makePerson("ben", server: server)
        let cyPair = try await makePerson("cy", server: server)
        let ana = anaPair.device, ben = benPair.device, cy = cyPair.device
        let groupDelete = try await makeGroup(of: ana, with: [ben])
        let groupBlock = try await makeGroup(of: cy, with: [ben])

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

        let idDelete = await sendCountdown(ana, "Deleting chat", seconds: 600, in: groupDelete)
        let idBlock = await sendCountdown(cy, "Blocked sender", seconds: 700, in: groupBlock)
        try await eventually("both countdowns reach Ben") {
            let c1 = await countdown(ben, idDelete, in: groupDelete)
            let c2 = await countdown(ben, idBlock, in: groupBlock)
            return c1?.phase == .running && c2?.phase == .running
        }
        let cdDeleteRaw = await countdown(ben, idDelete, in: groupDelete)
        let cdBlockRaw = await countdown(ben, idBlock, in: groupBlock)
        let cdDelete = try #require(cdDeleteRaw)
        let cdBlock = try #require(cdBlockRaw)

        await runner.handleAnswer(.going, for: cdDelete.key, fromRow: false)
        await runner.handleAnswer(.going, for: cdBlock.key, fromRow: false)
        await runner.waitUntilSettled()
        let setupDelivery = await ben.engine.countdownDeliveryTask
        await setupDelivery?.value
        await runner.waitUntilSettled()

        // Deliver pushed cards so the runner cleanly replaces the local cards via Row 3 / eviction
        // (without triggering `goneBoot`), proving pushed cards for a deleted conversation (fold
        // gone!) and blocked sender end WITHOUT waiting for a queue drain.
        let benTagRaw = await ben.engine.countdownAccountTag()
        let benTag = try #require(benTagRaw)
        let pushedDelete = activityKit.deliverPushToStart(
            accountTag: benTag, key: cdDelete.key,
            content: CountdownCardContent(endServerMs: baseNowMs + 600_000, zero: false, stamp: 10),
            staleWallMs: baseNowMs + 600_000
        )
        let pushedBlock = activityKit.deliverPushToStart(
            accountTag: benTag, key: cdBlock.key,
            content: CountdownCardContent(endServerMs: baseNowMs + 700_000, zero: false, stamp: 10),
            staleWallMs: baseNowMs + 700_000
        )
        await runner.runPassAndWait()
        let liveIDsSorted = activityKit.liveSnapshot().map { $0.id }.sorted()
        #expect(liveIDsSorted == [pushedDelete.id, pushedBlock.id].sorted())
        #expect(notifications.pendingSnapshot().count == 2)

        // Detach runner, stop active stream/drains so NO drain can happen, delete `groupDelete`,
        // block `cy`, and overflow the buffer.
        await ben.engine.attachCountdownEffects(nil)
        await ben.engine.setActive(false)
        let drainsBefore = await ben.engine.countdownDrainsCompleted()

        try await ben.engine.deleteConversation(conversationID: groupDelete)
        let cyAccountID = await cy.accountID
        try await ben.engine.setBlocked(true, accountID: cyAccountID)

        let cap = CountdownChoices.maxBufferedEffectsBeforeAttach
        for i in 0..<(cap + 20) {
            await ben.engine.notifyCountdownDrained(keys: ["flood-\(i)"])
            await ben.engine.notifyCountdownSchedulePass()
        }

        let needsBefore = await ben.engine.needsFullReconcile
        #expect(needsBefore == true)

        // Confirm durable SQLite snapshot has NO fold for `cdDelete` yet exposes it in
        // `deletedKeys` + `deletedConversationIDs`, and exposes `cdBlock` in `blockedKeys`.
        let snapBeforeAttach = await facts.snapshot()
        #expect(snapBeforeAttach.foldsByKey[cdDelete.key] == nil)
        #expect(snapBeforeAttach.deletedKeys.contains(cdDelete.key))
        #expect(snapBeforeAttach.deletedConversationIDs.contains(groupDelete))
        #expect(snapBeforeAttach.blockedKeys.contains(cdBlock.key))

        // Re-attach: full reconcile ends BOTH pushed cards, removes reminders and records with ZERO new drains.
        await ben.engine.attachCountdownEffects(runner)
        let replay = await ben.engine.countdownDeliveryTask
        await replay?.value
        await runner.waitUntilIdle()

        let needsAfter = await ben.engine.needsFullReconcile
        let drainsAfter = await ben.engine.countdownDrainsCompleted()
        #expect(needsAfter == false)
        #expect(drainsAfter == drainsBefore)
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(notifications.deliveredSnapshot().isEmpty)
        #expect(recordStore.record(for: cdDelete.key) == nil)
        #expect(recordStore.record(for: cdBlock.key) == nil)

        await runner.stop()
        await ana.engine.setActive(false)
        await cy.engine.setActive(false)
    }

    /// L2 I1 #2a: Sign Out with no runner attached (or after a runner detaches while Sign Out is
    /// queued behind an in-flight event) returns immediately within `awaitBounded` instead of
    /// hanging, and a runner attached later in the same process removes the account's cards,
    /// pending/delivered reminders, App Group records, and consumed/goneBoot history.
    @Test func signOutWithNoRunnerReturnsAndCleansUpOnNextAttach() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-i1-2a-\(UUID().uuidString)", directoryHint: .isDirectory)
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
        let recordsURL = tempDir.appending(path: "countdowns-2a.json")
        let recordStore = SystemCountdownRecordStore(url: recordsURL)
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

        // Part 1: arm a countdown + delivered row + consumed/goneBoot history, then detach the
        // runner completely BEFORE Sign Out.
        await ben.engine.attachCountdownEffects(runner)
        let id = await sendCountdown(ana, "Board games", seconds: 600, in: group)
        try await eventually("countdown reaches Ben") {
            let item = await countdown(ben, id, in: group)
            return item?.phase == .running
        }
        let cdRaw = await countdown(ben, id, in: group)
        let cd = try #require(cdRaw)
        await runner.handleAnswer(.going, for: cd.key, fromRow: false)
        let benEngine = ben.engine
        let setupDelivery = await benEngine.countdownDeliveryTask
        let setupWaited = try await awaitBounded("setup delivery finishes") { () async -> Void in
            await runner.waitUntilSettled()
            await setupDelivery?.value
            await runner.waitUntilSettled()
        }
        guard setupWaited != nil else { return }

        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, readingFrom: benPair.secrets))

        // Add a second reminder and fire it so Ben also holds a delivered reminder row, plus
        // durable consumed and goneBoot history in `effectsStore`.
        let deliveredKey = "k-delivered-2a"
        let deliveredID = CountdownEffects.reminderID(accountTag: benTag, key: deliveredKey)
        try await notifications.add(CountdownReminderPayload(
            id: deliveredID, key: deliveredKey, accountTag: benTag,
            fireServerMs: baseNowMs + 60_000, intervalSeconds: 60, redacted: false,
            endServerMs: baseNowMs + 60_000, title: "Ana", subtitle: "", body: "Ana: Earlier",
            isMine: false, conversationID: group, thread: nil, senderAccountID: "ana", seq: 1
        ))
        let firedDelivered = notifications.fire(id: deliveredID)
        #expect(firedDelivered == true)
        await effectsStore.recordConsumed(key: "k-consumed-2a", accountTag: benTag, nowMs: baseNowMs)
        await effectsStore.recordGoneBoot(key: "k-gone-2a", boot: 1, accountTag: benTag, nowMs: baseNowMs)

        let beforePending = notifications.pendingSnapshot()
        let beforeDelivered = notifications.deliveredSnapshot()
        let beforeCards = activityKit.liveSnapshot()
        let beforeRecords = await recordStore.readAll()
        let beforeEntry = await effectsStore.entry(for: benTag, nowMs: baseNowMs)
        #expect(beforePending.count == 1)
        #expect(beforeDelivered.count == 1)
        #expect(beforeCards.count == 1)
        #expect(beforeRecords.records[cd.key] != nil)
        #expect(beforeEntry.consumed["k-consumed-2a"] != nil)
        #expect(beforeEntry.goneBoot["k-gone-2a"]?.boot == 1)

        // Detach runner so NO runner is attached when Sign Out runs.
        await benEngine.attachCountdownEffects(nil)
        let signOutDone = try await awaitBounded("signOut with no runner returns") {
            try await benEngine.signOut()
        }
        guard signOutDone != nil else { return }

        // While detached, system artifacts remain until next attach, while durable sign-out intent
        // is already open and consumed/goneBoot have been erased.
        let openWhileDetached = await effectsStore.openSignOutAccountTag(preferred: benTag)
        let entryWhileDetached = await effectsStore.entry(for: benTag, nowMs: baseNowMs)
        #expect(openWhileDetached == benTag)
        #expect(entryWhileDetached.consumed.isEmpty)
        #expect(entryWhileDetached.goneBoot.isEmpty)
        #expect(activityKit.liveSnapshot().count == 1)
        #expect(notifications.pendingSnapshot().count == 1)
        #expect(notifications.deliveredSnapshot().count == 1)

        // Attaching the runner later in the same process cleans up cards, reminders, records, and
        // consumed/gone history, and clears the durable intent.
        await benEngine.attachCountdownEffects(runner)
        let attachCleaned = try await awaitBounded("attach cleans up Ben after detached sign-out") { () async -> Void in
            let delivery = await benEngine.countdownDeliveryTask
            await delivery?.value
            await runner.waitUntilIdle()
        }
        guard attachCleaned != nil else { return }

        let finalPending = notifications.pendingSnapshot()
        let finalDelivered = notifications.deliveredSnapshot()
        let finalCards = activityKit.liveSnapshot()
        let finalRecords = await recordStore.readAll()
        let hasBenEntry = await effectsStore.hasEntry(for: benTag)
        let openAfterAttach = await effectsStore.openSignOutAccountTag()
        #expect(finalPending.isEmpty)
        #expect(finalDelivered.isEmpty)
        #expect(finalCards.isEmpty)
        #expect(finalRecords.records.isEmpty)
        #expect(hasBenEntry == false)
        #expect(openAfterAttach == nil)
        await runner.stop()

        // Part 2: detaching a runner while `signOut()` is queued behind an in-flight event on
        // that runner must immediately unblock `signOut()` (never hanging forever), and attaching
        // a replacement runner finishes the cleanup.
        let cyDir = tempDir.appending(path: "cy", directoryHint: .isDirectory)
        let cyPair = try await makePerson("cy", server: server, directory: cyDir)
        let cy = cyPair.device
        let group2 = try await makeGroup(of: ana, with: [cy])
        let cyNotifs = FakeNotificationCenter(clock: clock)
        let cyRecordStore = FakeRecordStore()
        let cyActivityKit = FakeActivityKit(clock: clock, recordStore: cyRecordStore)
        let cyEffectsStore = CountdownAccountEffectsStore(storeDirectory: cyDir)
        let cyFacts = EngineCountdownFacts(engine: cy.engine, effectsStore: cyEffectsStore, clock: clock, isForeground: { true })
        let cyRunner1 = CountdownEffectsRunner(
            notifications: cyNotifs, activityKit: cyActivityKit, recordStore: cyRecordStore,
            clock: clock, lock: CountdownEffectLock(), facts: cyFacts, scheduleBoundaryTimer: false
        )
        let cyRunner2 = CountdownEffectsRunner(
            notifications: cyNotifs, activityKit: cyActivityKit, recordStore: cyRecordStore,
            clock: clock, lock: CountdownEffectLock(), facts: cyFacts, scheduleBoundaryTimer: false
        )
        await cy.engine.attachCountdownEffects(cyRunner1)
        let id2 = await sendCountdown(ana, "Late call", seconds: 600, in: group2)
        try await eventually("countdown reaches Cy") {
            let item = await countdown(cy, id2, in: group2)
            return item?.phase == .running
        }
        let cd2Raw = await countdown(cy, id2, in: group2)
        let cd2 = try #require(cd2Raw)
        await cyRunner1.handleAnswer(.going, for: cd2.key, fromRow: false)
        let cyEngine = cy.engine
        let cySetup = try await awaitBounded("Cy setup settles") { () async -> Void in
            await cyRunner1.waitUntilSettled()
            let delivery = await cyEngine.countdownDeliveryTask
            await delivery?.value
            await cyRunner1.waitUntilSettled()
        }
        guard cySetup != nil else { return }

        let cyAccountStr = await cy.accountID
        let cyAccountID = try #require(ID16(uuidString: cyAccountStr))
        let cyTag = try #require(CountdownAccountTag.make(account: cyAccountID, readingFrom: cyPair.secrets))
        await cyEffectsStore.recordConsumed(key: "k-cy-consumed", accountTag: cyTag, nowMs: baseNowMs)

        // Stall `cyRunner1` on `hide` so `cy.engine.signOut()` queues `.signOut` behind it and
        // starts waiting while `cyRunner1` is attached.
        let hideGate = OneShotGate()
        let (hideEnteredStream, hideEnteredCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        cyRecordStore.setBeforeUpdateHook {
            guard hideGate.claim() else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            hideEnteredCont.yield(releaseCont)
            hideEnteredCont.finish()
            for await _ in releaseStream { break }
        }
        let hidCyMessage = await cyEngine.setHidden(true, messageID: id2, conversationID: group2)
        #expect(hidCyMessage == true)
        let releaseHideRaw = try await awaitBounded("cyRunner1 enters stalled hide") { () async -> AsyncStream<Void>.Continuation? in
            for await cont in hideEnteredStream { return cont }
            return nil
        }
        guard let releaseHideOpt = releaseHideRaw, let releaseHide = releaseHideOpt else {
            await cyRunner1.stop()
            await cyRunner2.stop()
            return
        }
        cyRecordStore.setBeforeUpdateHook(nil)
        defer {
            releaseHide.yield()
            releaseHide.finish()
        }

        let cySignOutTask = Task { try await cyEngine.signOut() }
        do {
            try await eventually("Cy sign-out queued behind stalled hide") {
                let pending = await cyEngine.pendingCountdownEffects
                return pending.contains(where: \.isSignOut)
            }
        } catch {
            cySignOutTask.cancel()
            await cyRunner1.stop()
            await cyRunner2.stop()
            throw error
        }

        // Detach `cyRunner1`: `cy.engine.signOut()` MUST return promptly instead of hanging.
        await cyEngine.attachCountdownEffects(nil)
        let detachedSignOutReturned = try await awaitBounded("signOut returns after runner detaches mid-queue") {
            try await cySignOutTask.value
        }
        guard detachedSignOutReturned != nil else {
            await cyRunner1.stop()
            await cyRunner2.stop()
            return
        }

        // Release and stop `cyRunner1`, then attach `cyRunner2` to complete cleanup.
        await cyRunner1.setPassesHeld(true)
        releaseHide.yield()
        releaseHide.finish()
        await cyRunner1.stop()

        await cyEngine.attachCountdownEffects(cyRunner2)
        let cyCleaned = try await awaitBounded("replacement runner cleans up Cy") { () async -> Void in
            let delivery = await cyEngine.countdownDeliveryTask
            await delivery?.value
            await cyRunner2.waitUntilIdle()
        }
        guard cyCleaned != nil else {
            await cyRunner2.stop()
            return
        }

        let cyFinalPending = cyNotifs.pendingSnapshot()
        let cyFinalCards = cyActivityKit.liveSnapshot()
        let cyFinalRecords = cyRecordStore.snapshot().records
        let cyHasEntry = await cyEffectsStore.hasEntry(for: cyTag)
        let cyOpenAfter = await cyEffectsStore.openSignOutAccountTag()
        #expect(cyFinalPending.isEmpty)
        #expect(cyFinalCards.isEmpty)
        #expect(cyFinalRecords.isEmpty)
        #expect(cyHasEntry == false)
        #expect(cyOpenAfter == nil)

        await cyRunner2.stop()
        await ana.engine.setActive(false)
    }

    /// L2 I1 #2b: Sign Out with no runner attached returns promptly; after a simulated relaunch
    /// (a fresh `MessagesEngine` and fresh `CountdownEffectsRunner` over the same on-disk stores,
    /// with the in-memory trigger buffer completely empty), the very first `attachCountdownEffects`
    /// removes every card, pending/delivered reminder, App Group record, and consumed/gone history
    /// from the durable sign-out intent alone, and clears the intent.
    @Test func signOutWithNoRunnerCleansUpAfterRelaunch() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-i1-2b-\(UUID().uuidString)", directoryHint: .isDirectory)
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
        let recordsURL = tempDir.appending(path: "countdowns-2b.json")
        let recordStore1 = SystemCountdownRecordStore(url: recordsURL)
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore1)
        let effectsStore1 = CountdownAccountEffectsStore(storeDirectory: benDir)
        let facts1 = EngineCountdownFacts(
            engine: ben.engine,
            effectsStore: effectsStore1,
            clock: clock,
            isForeground: { true }
        )
        let runner1 = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: recordStore1,
            clock: clock,
            lock: CountdownEffectLock(),
            facts: facts1,
            scheduleBoundaryTimer: false
        )

        // 1. Arm countdown + delivered row + consumed/goneBoot history on disk.
        await ben.engine.attachCountdownEffects(runner1)
        let id = await sendCountdown(ana, "Train", seconds: 600, in: group)
        try await eventually("countdown reaches Ben") {
            let item = await countdown(ben, id, in: group)
            return item?.phase == .running
        }
        let cdRaw = await countdown(ben, id, in: group)
        let cd = try #require(cdRaw)
        await runner1.handleAnswer(.going, for: cd.key, fromRow: false)
        let benEngine1 = ben.engine
        let setupWaited = try await awaitBounded("relaunch setup settles") { () async -> Void in
            await runner1.waitUntilSettled()
            let delivery = await benEngine1.countdownDeliveryTask
            await delivery?.value
            await runner1.waitUntilSettled()
        }
        guard setupWaited != nil else { return }

        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, readingFrom: benPair.secrets))
        let deliveredKey = "k-delivered-2b"
        let deliveredID = CountdownEffects.reminderID(accountTag: benTag, key: deliveredKey)
        try await notifications.add(CountdownReminderPayload(
            id: deliveredID, key: deliveredKey, accountTag: benTag,
            fireServerMs: baseNowMs + 60_000, intervalSeconds: 60, redacted: false,
            endServerMs: baseNowMs + 60_000, title: "Ana", subtitle: "", body: "Ana: Earlier",
            isMine: false, conversationID: group, thread: nil, senderAccountID: "ana", seq: 1
        ))
        let firedDelivered = notifications.fire(id: deliveredID)
        #expect(firedDelivered == true)
        await effectsStore1.recordConsumed(key: "k-consumed-2b", accountTag: benTag, nowMs: baseNowMs)
        await effectsStore1.recordGoneBoot(key: "k-gone-2b", boot: 1, accountTag: benTag, nowMs: baseNowMs)

        // 2. Detach and stop runner1, then Sign Out with no runner attached.
        await benEngine1.attachCountdownEffects(nil)
        await runner1.stop()
        let signOutReturned = try await awaitBounded("signOut with no runner before relaunch") {
            try await benEngine1.signOut()
        }
        guard signOutReturned != nil else { return }

        let effectsURL = CountdownAccountEffectsStore.fileURL(forStoreDirectory: benDir)
        let openBeforeRelaunch = await effectsStore1.openSignOutAccountTag(preferred: benTag)
        let recordsBeforeRelaunch = await recordStore1.readAll()
        #expect(openBeforeRelaunch == benTag)
        #expect(FileManager.default.fileExists(atPath: effectsURL.path))
        #expect(activityKit.liveSnapshot().count == 1)
        #expect(notifications.pendingSnapshot().count == 1)
        #expect(notifications.deliveredSnapshot().count == 1)
        #expect(recordsBeforeRelaunch.records[cd.key] != nil)

        // 3. Simulate relaunch: fresh engine + fresh runner over the SAME on-disk stores, with the
        //    in-memory buffer completely empty.
        let ben2 = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: benPair.secrets,
            directory: benDir, sleep: CountdownEngineTests.fastSleep
        )
        let freshBuffer = await ben2.engine.pendingCountdownEffects
        let freshNeedsReconcile = await ben2.engine.needsFullReconcile
        #expect(freshBuffer.isEmpty)
        #expect(freshNeedsReconcile == false)

        let recordStore2 = SystemCountdownRecordStore(url: recordsURL)
        let effectsStore2 = CountdownAccountEffectsStore(storeDirectory: benDir)
        let facts2 = EngineCountdownFacts(
            engine: ben2.engine,
            effectsStore: effectsStore2,
            clock: clock,
            isForeground: { true }
        )
        let runner2 = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: recordStore2,
            clock: clock,
            lock: CountdownEffectLock(),
            facts: facts2,
            scheduleBoundaryTimer: false
        )

        // First attach ALONE (no `handleLaunch()`) must clean up from the durable intent and clear it.
        await ben2.engine.attachCountdownEffects(runner2)
        do {
            try await eventually("first attach after relaunch cleans durable sign-out intent") {
                let openTag = await effectsStore2.openSignOutAccountTag()
                let recordsNow = await recordStore2.readAll()
                let cardsNow = activityKit.liveSnapshot()
                let pendingNow = notifications.pendingSnapshot()
                let deliveredNow = notifications.deliveredSnapshot()
                return openTag == nil && recordsNow.records.isEmpty && cardsNow.isEmpty
                    && pendingNow.isEmpty && deliveredNow.isEmpty
            }
        } catch {
            await runner2.stop()
            await ben2.engine.setActive(false)
            await ana.engine.setActive(false)
            throw error
        }

        let hasBenAfterRelaunch = await effectsStore2.hasEntry(for: benTag)
        let openAfterRelaunch = await effectsStore2.openSignOutAccountTag()
        let finalRecords2 = await recordStore2.readAll()
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(notifications.deliveredSnapshot().isEmpty)
        #expect(finalRecords2.records.isEmpty)
        #expect(hasBenAfterRelaunch == false)
        #expect(openAfterRelaunch == nil)
        #expect(!FileManager.default.fileExists(atPath: effectsURL.path))

        await runner2.stop()
        await ben2.engine.setActive(false)
        await ana.engine.setActive(false)
    }

    /// L2 I1 #3 (cross-account data loss): replaying a wildcard `"*"` sign-out after account B has
    /// signed in must keep B's `consumed` and `goneBoot` history (matching the record store's
    /// `keepingAccountTag` rule) while still erasing every account that is not signed in.
    @Test func wildcardSignOutReplayKeepsSignedInAccountHistory() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-i1-3-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let devDir = tempDir.appending(path: "device", directoryHint: .isDirectory)
        let acctAPair = try await makePerson("alice", server: server, directory: devDir)
        let ana = anaPair.device, dev = acctAPair.device
        let groupA = try await makeGroup(of: ana, with: [dev])

        let baseNowMs = await dev.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordsURL = tempDir.appending(path: "countdowns-i1-3.json")
        let recordStore = SystemCountdownRecordStore(url: recordsURL)
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let effectsStore = CountdownAccountEffectsStore(storeDirectory: devDir)
        let facts = EngineCountdownFacts(
            engine: dev.engine,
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

        // 1. Account A arms a countdown (creating A's card, reminder, and record).
        await dev.engine.attachCountdownEffects(runner)
        let idA = await sendCountdown(ana, "Alice party", seconds: 600, in: groupA)
        try await eventually("countdown A reaches Alice") {
            let item = await countdown(dev, idA, in: groupA)
            return item?.phase == .running
        }
        let cdARaw = await countdown(dev, idA, in: groupA)
        let cdA = try #require(cdARaw)
        await runner.handleAnswer(.going, for: cdA.key, fromRow: false)
        let devEngine = dev.engine
        let armedA = try await awaitBounded("Alice countdown armed") { () async -> Void in
            await runner.waitUntilSettled()
            let delivery = await devEngine.countdownDeliveryTask
            await delivery?.value
            await runner.waitUntilSettled()
        }
        guard armedA != nil else { return }

        let acctAStr = await dev.accountID
        let acctAID = try #require(ID16(uuidString: acctAStr))
        let tagA = try #require(CountdownAccountTag.make(account: acctAID, readingFrom: acctAPair.secrets))

        // 2. Detach runner, make `.countdownTagKey` unreadable, and sign out A so a wildcard "*"
        //    sign-out is buffered on the engine before the runner attaches.
        await devEngine.attachCountdownEffects(nil)
        acctAPair.secrets.refusesRead = { $0 == .countdownTagKey }
        let signedOutA = try await awaitBounded("Alice signs out with unreadable tag key") {
            try await devEngine.signOut()
        }
        guard signedOutA != nil else { return }
        acctAPair.secrets.refusesRead = { _ in false }

        // 3. Before the runner re-attaches, Account B signs in on the same device, records BOTH
        //    `consumed` and `goneBoot` history, and holds a live card/reminder/record of its own.
        //    Also seed a third signed-out account C's history to verify non-signed-in accounts are erased.
        try await dev.signUp(name: "bob", handle: "bob")
        await dev.engine.setActive(true)
        try await eventually("Bob stream connects") {
            let conn = await dev.probe.connection
            return conn == .connected
        }
        // `dev.engine.countdownAccountTag()` is read-only (`readingFrom:`) and `.countdownTagKey`
        // was deleted by Alice's sign-out (`deleteDeviceItems()`), so obtain Bob's tag through
        // `facts.snapshot()`, which ensures the fresh per-install secret while the runner stays
        // detached.
        let bobSnap = await facts.snapshot()
        let tagB = try #require(bobSnap.signedInAccountTag)
        #expect(tagB != tagA)

        let staleTagC = "acctC_not_signed_in"
        await effectsStore.recordConsumed(key: "kB-consumed", accountTag: tagB, nowMs: baseNowMs)
        await effectsStore.recordGoneBoot(key: "kB-gone", boot: 1, accountTag: tagB, nowMs: baseNowMs)
        await effectsStore.recordConsumed(key: "kC-consumed", accountTag: staleTagC, nowMs: baseNowMs)
        await effectsStore.recordGoneBoot(key: "kC-gone", boot: 1, accountTag: staleTagC, nowMs: baseNowMs)

        let groupB = try await makeGroup(of: ana, with: [dev])
        let idB = await sendCountdown(ana, "Bob dinner", seconds: 700, in: groupB)
        try await eventually("countdown B reaches Bob") {
            let item = await countdown(dev, idB, in: groupB)
            return item?.phase == .running
        }
        let cdBRaw = await countdown(dev, idB, in: groupB)
        let cdB = try #require(cdBRaw)
        let bobRemID = CountdownEffects.reminderID(accountTag: tagB, key: cdB.key)
        try await notifications.add(CountdownReminderPayload(
            id: bobRemID, key: cdB.key, accountTag: tagB,
            fireServerMs: baseNowMs + 700_000, intervalSeconds: 700, redacted: false,
            endServerMs: baseNowMs + 700_000, title: "Ana", subtitle: "", body: "Ana: Bob dinner",
            isMine: false, conversationID: groupB, thread: nil, senderAccountID: "ana", seq: 2
        ))
        activityKit.seedCard(CountdownCardSnapshot(
            id: "card-bob", key: cdB.key, accountTag: tagB, isPushed: true,
            content: CountdownCardContent(endServerMs: baseNowMs + 700_000, zero: false, stamp: 10),
            appliedStamp: 10, staleWallMs: baseNowMs + 700_000
        ))
        try await recordStore.update { rev, records in
            rev += 1
            records[cdB.key] = CountdownRecordContent(
                rev: rev, accountTag: tagB, key: cdB.key, conversationID: groupB, messageID: idB,
                words: .full, label: "Bob dinner", senderName: "Ana", startServerMs: baseNowMs - 60_000,
                selection: .going, buttons: true, serverMinusWallMs: 0, goingNames: [], isMine: false
            )
        }

        // Verify the buffered wildcard sign-out is about to replay while Bob is signed in.
        let pendingBeforeAttach = await dev.engine.pendingCountdownEffects
        #expect(pendingBeforeAttach.contains(.signOut(accountTag: CountdownAccountEffectsStore.anyAccountSignOutTag)))

        // 4. Attach the runner so the buffered "*" sign-out replays while Account B is signed in.
        await devEngine.attachCountdownEffects(runner)
        let replayed = try await awaitBounded("wildcard sign-out replays with Bob signed in") { () async -> Void in
            let delivery = await devEngine.countdownDeliveryTask
            await delivery?.value
            await runner.waitUntilIdle()
        }
        guard replayed != nil else {
            await runner.stop()
            return
        }

        // Bob's consumed and goneBoot history MUST survive intact; Alice and C MUST be erased;
        // wildcard intent is cleared; Alice's artifacts are gone.
        let bobEntry = await effectsStore.entry(for: tagB, nowMs: baseNowMs)
        let hasAliceEntry = await effectsStore.hasEntry(for: tagA)
        let hasStaleCEntry = await effectsStore.hasEntry(for: staleTagC)
        let openAfterReplay = await effectsStore.openSignOutAccountTag()
        let finalRecords = await recordStore.readAll()
        let aliceCards = activityKit.liveSnapshot().filter { $0.accountTag == tagA }
        let alicePending = notifications.pendingSnapshot().filter { $0.accountTag == tagA }

        #expect(bobEntry.consumed["kB-consumed"] != nil)
        #expect(bobEntry.goneBoot["kB-gone"]?.boot == 1)
        #expect(hasAliceEntry == false)
        #expect(hasStaleCEntry == false)
        #expect(openAfterReplay == nil)
        #expect(aliceCards.isEmpty)
        #expect(alicePending.isEmpty)
        #expect(finalRecords.records[cdA.key] == nil)

        // Confirm persistence across a fresh store reload from disk too.
        let reloadedStore = CountdownAccountEffectsStore(storeDirectory: devDir)
        let reloadedBob = await reloadedStore.entry(for: tagB, nowMs: baseNowMs)
        #expect(reloadedBob.consumed["kB-consumed"] != nil)
        #expect(reloadedBob.goneBoot["kB-gone"]?.boot == 1)

        await runner.stop()
        await dev.engine.setActive(false)
        await ana.engine.setActive(false)
    }

    /// L2 I1 #6a (lead ruling B): outside overflow, two sign-outs separated by ANY other event
    /// never merge (only adjacent identical events merge); inside overflow mode, a later sign-out
    /// for the same tag replaces the earlier one at the tail (keeping its order AFTER intervening
    /// kept events, never merging backward into the earlier position), and retained non-sign-out
    /// events stay capped at `limit`.
    @Test func overflowNeverMergesSeparatedSignOuts() {
        let cap = 6

        // 1. Normal mode: sign-outs separated by any event (dropped-on-overflow or kept) NEVER merge.
        var normalBuf: [PendingCountdownEffect] = []
        var normalOverflow = false
        MessagesEngine.appendBufferedCountdownEffect(.signOut(accountTag: "acctA"), to: &normalBuf, needsFullReconcile: &normalOverflow, limit: cap)
        MessagesEngine.appendBufferedCountdownEffect(.drained(keys: ["x"]), to: &normalBuf, needsFullReconcile: &normalOverflow, limit: cap)
        MessagesEngine.appendBufferedCountdownEffect(.signOut(accountTag: "acctA"), to: &normalBuf, needsFullReconcile: &normalOverflow, limit: cap)
        MessagesEngine.appendBufferedCountdownEffect(.chatOpen(conversationID: "c1"), to: &normalBuf, needsFullReconcile: &normalOverflow, limit: cap)
        MessagesEngine.appendBufferedCountdownEffect(.signOut(accountTag: "acctA"), to: &normalBuf, needsFullReconcile: &normalOverflow, limit: cap)
        #expect(normalOverflow == false)
        #expect(normalBuf == [
            .signOut(accountTag: "acctA"),
            .drained(keys: ["x"]),
            .signOut(accountTag: "acctA"),
            .chatOpen(conversationID: "c1"),
            .signOut(accountTag: "acctA"),
        ])

        // Adjacent identical sign-outs merge in normal mode.
        MessagesEngine.appendBufferedCountdownEffect(.signOut(accountTag: "acctA"), to: &normalBuf, needsFullReconcile: &normalOverflow, limit: cap)
        #expect(normalBuf.count == 5)

        // 2. Overflow mode: separated sign-out for the same tag keeps ONLY the latest occurrence
        //    at its real position AFTER intervening kept events (never merging into the earlier slot),
        //    wildcard variants normalize as one account, and non-sign-out events stay <= cap.
        var overBuf: [PendingCountdownEffect] = []
        var overFlag = false
        for i in 0..<(cap + 1) {
            MessagesEngine.appendBufferedCountdownEffect(.drained(keys: ["d-\(i)"]), to: &overBuf, needsFullReconcile: &overFlag, limit: cap)
        }
        #expect(overFlag == true)
        #expect(overBuf.isEmpty)

        MessagesEngine.appendBufferedCountdownEffect(.signOut(accountTag: "acctA"), to: &overBuf, needsFullReconcile: &overFlag, limit: cap)
        MessagesEngine.appendBufferedCountdownEffect(.chatOpen(conversationID: "c1"), to: &overBuf, needsFullReconcile: &overFlag, limit: cap)
        MessagesEngine.appendBufferedCountdownEffect(.signOut(accountTag: "acctA"), to: &overBuf, needsFullReconcile: &overFlag, limit: cap)
        #expect(overBuf == [
            .chatOpen(conversationID: "c1"),
            .signOut(accountTag: "acctA"),
        ])

        // Wildcard variants (`nil`, `""`, `"*"`) count as one account and preserve relative order.
        MessagesEngine.appendBufferedCountdownEffect(.signOut(accountTag: nil), to: &overBuf, needsFullReconcile: &overFlag, limit: cap)
        MessagesEngine.appendBufferedCountdownEffect(.plainReaction(key: "r1"), to: &overBuf, needsFullReconcile: &overFlag, limit: cap)
        MessagesEngine.appendBufferedCountdownEffect(.signOut(accountTag: CountdownChoices.wildcardSignOutTag), to: &overBuf, needsFullReconcile: &overFlag, limit: cap)
        #expect(overBuf == [
            .chatOpen(conversationID: "c1"),
            .signOut(accountTag: "acctA"),
            .plainReaction(key: "r1"),
            .signOut(accountTag: CountdownChoices.wildcardSignOutTag),
        ])

        // Flooding distinct non-sign-out kept events stays bounded by `cap + distinctSignOutTags`.
        for i in 0..<(cap * 3) {
            MessagesEngine.appendBufferedCountdownEffect(.chatOpen(conversationID: "flood-\(i)"), to: &overBuf, needsFullReconcile: &overFlag, limit: cap)
            #expect(overBuf.count <= cap + 2)
        }
        #expect(overBuf.contains(.signOut(accountTag: "acctA")))
        #expect(overBuf.contains(.signOut(accountTag: CountdownChoices.wildcardSignOutTag)))
    }

    /// L2 I1 #6b (lead ruling B): overflow the pre-attach buffer, then queue sign-outs A, B, A, B
    /// x100 (200 events) before attach; assert `pendingCountdownEffects.count <= limit + 2` at
    /// every single step; then attach and assert both A and B end signed out with zero cards,
    /// reminders, records, or consumed/gone history left for either.
    @Test func overflowAlternatingSignOutsStayBounded() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-i1-6b-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let devDir = tempDir.appending(path: "dev", directoryHint: .isDirectory)
        let dev = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: InMemorySecretStore(),
            directory: devDir, sleep: CountdownEngineTests.fastSleep
        )
        await dev.engine.setCountdownWorkLiveForTesting(true)

        let nowMs: UInt64 = 10_000_000
        let clock = FakeClock(serverNowMs: nowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordsURL = tempDir.appending(path: "countdowns-6b.json")
        let recordStore = SystemCountdownRecordStore(url: recordsURL)
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let effectsStore = CountdownAccountEffectsStore(storeDirectory: devDir)
        let facts = EngineCountdownFacts(
            engine: dev.engine,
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

        let tagA = "acctA_overflow"
        let tagB = "acctB_overflow"

        // Seed cards, pending reminders, delivered rows, App Group records, and consumed/goneBoot
        // history for BOTH accounts A and B.
        for (tag, prefix) in [(tagA, "A"), (tagB, "B")] {
            let liveKey = "k-live-\(prefix)"
            let deliveredKey = "k-deliv-\(prefix)"
            let remID = CountdownEffects.reminderID(accountTag: tag, key: liveKey)
            let delivID = CountdownEffects.reminderID(accountTag: tag, key: deliveredKey)
            try await notifications.add(CountdownReminderPayload(
                id: remID, key: liveKey, accountTag: tag,
                fireServerMs: nowMs + 600_000, intervalSeconds: 600, redacted: false,
                endServerMs: nowMs + 600_000, title: "Ana", subtitle: "", body: "Ana: \(prefix)",
                isMine: false, conversationID: "c-\(prefix)", thread: nil, senderAccountID: "ana", seq: 1
            ))
            try await notifications.add(CountdownReminderPayload(
                id: delivID, key: deliveredKey, accountTag: tag,
                fireServerMs: nowMs + 60_000, intervalSeconds: 60, redacted: false,
                endServerMs: nowMs + 60_000, title: "Ana", subtitle: "", body: "Ana: \(prefix) rang",
                isMine: false, conversationID: "c-\(prefix)", thread: nil, senderAccountID: "ana", seq: 2
            ))
            let fired = notifications.fire(id: delivID)
            #expect(fired == true)
            activityKit.seedCard(CountdownCardSnapshot(
                id: "card-\(prefix)", key: liveKey, accountTag: tag, isPushed: true,
                content: CountdownCardContent(endServerMs: nowMs + 600_000, zero: false, stamp: 10),
                appliedStamp: 10, staleWallMs: nowMs + 600_000
            ))
            try await recordStore.update { rev, records in
                rev += 1
                records[liveKey] = CountdownRecordContent(
                    rev: rev, accountTag: tag, key: liveKey, conversationID: "c-\(prefix)", messageID: "m-\(prefix)",
                    words: .full, label: "Event \(prefix)", senderName: "Ana", startServerMs: nowMs - 60_000,
                    selection: .going, buttons: true, serverMinusWallMs: 0, goingNames: [], isMine: false
                )
            }
            await effectsStore.recordConsumed(key: "k-consumed-\(prefix)", accountTag: tag, nowMs: nowMs)
            await effectsStore.recordGoneBoot(key: "k-gone-\(prefix)", boot: 1, accountTag: tag, nowMs: nowMs)
        }

        // 1. Overflow the buffer while detached.
        let limit = await dev.engine.countdownEffectsBufferLimit
        for i in 0..<(limit + 5) {
            await dev.engine.notifyCountdownDrained(keys: ["overflow-\(i)"])
        }
        let overflowed = await dev.engine.needsFullReconcile
        #expect(overflowed == true)

        // 2. Queue alternating sign-outs A, B, A, B x100 (200 events) before attach, asserting
        //    buffer count stays <= limit + 2 at every single step.
        for _ in 0..<100 {
            await dev.engine.notifyCountdownSignOut(accountTag: tagA)
            let countAfterA = await dev.engine.pendingCountdownEffects.count
            #expect(countAfterA <= limit + 2)

            await dev.engine.notifyCountdownSignOut(accountTag: tagB)
            let countAfterB = await dev.engine.pendingCountdownEffects.count
            #expect(countAfterB <= limit + 2)
        }
        let bufferedBeforeAttach = await dev.engine.pendingCountdownEffects
        #expect(bufferedBeforeAttach == [.signOut(accountTag: tagA), .signOut(accountTag: tagB)])

        // 3. Attach runner: both A and B end signed out with zero artifacts or history left.
        let devEngine = dev.engine
        await devEngine.attachCountdownEffects(runner)
        let drained = try await awaitBounded("overflow alternating sign-outs attach cleanup") { () async -> Void in
            let delivery = await devEngine.countdownDeliveryTask
            await delivery?.value
            await runner.waitUntilIdle()
        }
        guard drained != nil else {
            await runner.stop()
            return
        }

        let finalCards = activityKit.liveSnapshot()
        let finalPending = notifications.pendingSnapshot()
        let finalDelivered = notifications.deliveredSnapshot()
        let finalRecords = await recordStore.readAll()
        let hasA = await effectsStore.hasEntry(for: tagA)
        let hasB = await effectsStore.hasEntry(for: tagB)
        let openTag = await effectsStore.openSignOutAccountTag()
        let needsReconcileAfter = await dev.engine.needsFullReconcile
        let effectsURL = CountdownAccountEffectsStore.fileURL(forStoreDirectory: devDir)

        #expect(finalCards.isEmpty)
        #expect(finalPending.isEmpty)
        #expect(finalDelivered.isEmpty)
        #expect(finalRecords.records.isEmpty)
        #expect(hasA == false)
        #expect(hasB == false)
        #expect(openTag == nil)
        #expect(needsReconcileAfter == false)
        #expect(!FileManager.default.fileExists(atPath: effectsURL.path))

        await runner.stop()
        await dev.engine.setActive(false)
    }

    // MARK: L3b Step 4 — Real-Engine Pins (Q1, Orphan Sweep, Unread Promotion, Cut-by-LC)

    /// L3b Step 4 Q1 pin (Ruling A): In -> Can't -> Sign Out -> sign in again to the SAME account:
    /// no effect (reminder, card, or App Group record) runs before that account's history lands,
    /// and the Can't stop/answer stays after history lands (still zero reminders/cards/records).
    @Test func q1InThenCantThenSignOutThenReSignInNoEffectBeforeHistoryAndStopStaysAfter() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-q1-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let journalDir = tempDir.appending(path: "journal", directoryHint: .isDirectory)
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])

        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let journal = CountdownIntakeJournal(directory: journalDir)
        let effectsStore = ben.engine.countdownEffectsStore
        await ben.engine.attachCountdownIntakeJournal(journal)
        let facts = EngineCountdownFacts(
            engine: ben.engine, intakeJournal: journal,
            clock: clock, isForeground: { true }
        )
        let runner = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts, scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(runner)

        // 1. Ana sends countdown; Ben receives it.
        let id = await sendCountdown(ana, "Movie night", seconds: 600, in: group)
        try await eventually("countdown reaches Ben") {
            let item = await countdown(ben, id, in: group)
            return item?.phase == .running
        }
        let cdRaw = await countdown(ben, id, in: group)
        let cd = try #require(cdRaw)
        let key = cd.key

        // 2. Ben taps In -> armed reminder + live card + self-copy lands.
        await runner.handleAnswer(.going, for: key, fromRow: false)
        await runner.waitUntilSettled()
        try await eventually("In reaches Ana and Ben self-copy") {
            let anaCd = await countdown(ana, id, in: group)
            let benCd = await countdown(ben, id, in: group)
            return anaCd?.answers.first?.answer == .going && benCd?.myAnswer == .going
        }
        #expect(notifications.pendingSnapshot().count == 1)
        #expect(activityKit.liveSnapshot().count == 1)

        // 3. Ben taps Can't -> reminder & card gone, stopMark durable, Can't self-copy lands & uploads to history.
        await runner.handleCant(key: key, fromRow: false)
        await runner.waitUntilSettled()
        try await eventually("Can't reaches Ana and Ben self-copy") {
            let anaCd = await countdown(ana, id, in: group)
            let benCd = await countdown(ben, id, in: group)
            return anaCd?.answers.first?.answer == .out && benCd?.myAnswer == .out
        }
        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(recordStore.record(for: key) == nil)
        await ben.engine.flushHistory()

        // 4. Ben Signs Out -> bucket dropped, local store erased, zero artifacts left.
        try await ben.engine.signOut()
        await runner.waitUntilIdle()
        let tagsAfterSignOut = try await journal.accountTags()
        #expect(tagsAfterSignOut.isEmpty)
        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(recordStore.snapshot().records.isEmpty)
        await runner.stop()
        await ben.engine.setActive(false)

        // 5. Hold history download while Ben signs in again to the SAME account on a fresh process.
        await server.hold("GET /v1/history/records", of: "ben")
        let ben2 = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: benPair.secrets,
            directory: benDir, sleep: CountdownEngineTests.fastSleep
        )
        let journal2 = CountdownIntakeJournal(directory: journalDir)
        let effectsStore2 = CountdownAccountEffectsStore(storeDirectory: benDir)
        await ben2.engine.attachCountdownIntakeJournal(journal2)
        let facts2 = EngineCountdownFacts(
            engine: ben2.engine, effectsStore: effectsStore2, intakeJournal: journal2,
            clock: clock, isForeground: { true }
        )
        let runner2 = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts2, scheduleBoundaryTimer: false
        )
        await ben2.engine.attachCountdownEffects(runner2)

        try await ben2.engine.signInForDevelopment(name: "ben")
        await ben2.engine.setActive(true)
        try await eventually("ben2 enrolled and connected") {
            let acc = await ben2.probe.account
            let conn = await ben2.probe.connection
            return acc.isReady && conn == .connected
        }
        await runner2.handleLaunch()
        await runner2.waitUntilIdle()

        // BEFORE history lands: ZERO effects run (no reminder, no live card, no App Group record).
        let beforeHistoryCd = await countdown(ben2, id, in: group)
        #expect(beforeHistoryCd == nil)
        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(recordStore.snapshot().records.isEmpty)

        // 6. Release history -> countdown & Ben's Can't reaction land from history; stop holds (zero effects).
        await server.release("GET /v1/history/records")
        try await eventually("Ben's history lands with countdown and Can't answer") {
            let item = await countdown(ben2, id, in: group)
            return item?.phase == .running && item?.myAnswer == .out
        }
        await runner2.runPassAndWait()

        let finalSnap = await facts2.snapshot()
        let finalFold = try #require(finalSnap.foldsByKey[key])
        let finalEffective = CountdownEffects.resolvedEffectiveAnswer(finalFold)
        #expect(finalEffective == .out)
        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(recordStore.record(for: key) == nil)

        await runner2.stop()
        await ben2.engine.setActive(false)
        await ana.engine.setActive(false)
    }

    /// L3b Step 4 orphan pin: injecting a failure on `markAllTapsLostSync` during the `account_banned`
    /// path leaves the journal bucket on disk across a crash, yet the next launch sweeps all orphan
    /// buckets whose account tag is not signed in — leaving NO bucket on disk and NEVER sending
    /// that pending tap to the server.
    @Test func orphanJournalBucketSweptAtNextLaunchWhenBanMarkLostFailsAndTapNeverSends() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-orphan-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let journalDir = tempDir.appending(path: "journal", directoryHint: .isDirectory)
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])

        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let journal1 = CountdownIntakeJournal(directory: journalDir)
        await ben.engine.attachCountdownIntakeJournal(journal1)
        let facts1 = EngineCountdownFacts(
            engine: ben.engine, intakeJournal: journal1, clock: clock, isForeground: { true }
        )
        let runner1 = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts1, scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(runner1)

        let id = await sendCountdown(ana, "Late dinner", seconds: 600, in: group)
        try await eventually("countdown reaches Ben") {
            let item = await countdown(ben, id, in: group)
            return item?.phase == .running
        }
        let cdRaw = await countdown(ben, id, in: group)
        let cd = try #require(cdRaw)
        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, ensuringIn: benPair.secrets))

        // First settle initial launch sweep, then verify drain reads ONLY the signed-in account's
        // bucket and rejects a foreign account's entry with `.ownershipMismatch` (never sending it).
        await runner1.runPassAndWait()
        let foreignTap = try await journal1.appendTap(
            accountTag: "acctForeign", key: cd.key, answer: .going,
            momentServerMs: baseNowMs, tappedWallMs: baseNowMs
        )
        await runner1.runPassAndWait()
        let foreignDrainAttempt = await facts1.drainJournalEntry(
            foreignTap, accountTag: "acctForeign", expectedOwnership: nil, hasOwnDeliveredRow: false
        )
        #expect(foreignDrainAttempt == .ownershipMismatch)
        let anaCdAfterForeignAttempt = await countdown(ana, id, in: group)
        #expect(anaCdAfterForeignAttempt?.answers.isEmpty == true)
        try await journal1.dropAccountBucket(for: "acctForeign")

        // Hold runner passes so Ben's In tap stays undrained in the journal (`lost == false`).
        await runner1.setPassesHeld(true)
        await runner1.handleAnswer(.going, for: cd.key, fromRow: false)
        let entriesBeforeBan = try await journal1.entries(for: benTag)
        #expect(entriesBeforeBan.count == 1)
        #expect(entriesBeforeBan.first?.lost == false)

        // Detach runner (simulating crash before runner sign-out finishes) and inject failure on
        // `markAllTapsLostSync` right before the ban hits.
        await ben.engine.attachCountdownEffects(nil)
        await runner1.stop()
        journal1.setFailMarkAllTapsLostSync(true)
        await server.ban("ben", rule: 1)
        _ = await ben.engine.runCountdownCatchUp()
        try await eventually("Ben observes account_banned") {
            let acc = await ben.probe.account
            return acc == .banned
        }
        journal1.setFailMarkAllTapsLostSync(false)
        await ben.engine.setActive(false)

        // Because `markAllTapsLostSync` failed on the ban path and the runner was detached, the
        // unlost tap bucket is still sitting on disk before the next launch.
        let tagsBeforeRelaunch = try await journal1.accountTags()
        #expect(tagsBeforeRelaunch == [benTag])
        let entriesBeforeRelaunch = try await journal1.entries(for: benTag)
        #expect(entriesBeforeRelaunch.count == 1)
        #expect(entriesBeforeRelaunch.first?.lost == false)

        // Next launch: fresh engine + fresh runner over the same disk directory & journal.
        // Orphan-bucket sweep drops Ben's bucket at boot/launch and the tap is NEVER sent.
        let ben2 = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: benPair.secrets,
            directory: benDir, sleep: CountdownEngineTests.fastSleep
        )
        let journal2 = CountdownIntakeJournal(directory: journalDir)
        await ben2.engine.attachCountdownIntakeJournal(journal2)
        await ben2.engine.boot()
        // `bootOnce()` runs the launch orphan sweep (`dropOrphanBucketsSync`) BEFORE any runner
        // attaches or completes an open sign-out intent via `dropAccountBucketSync`.
        let tagsAfterBoot = try await journal2.accountTags()
        let hasBucketAfterBoot = try await journal2.hasAccountBucket(for: benTag)
        #expect(tagsAfterBoot.isEmpty)
        #expect(hasBucketAfterBoot == false)
        let facts2 = EngineCountdownFacts(
            engine: ben2.engine, intakeJournal: journal2, clock: clock, isForeground: { true }
        )
        let runner2 = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts2, scheduleBoundaryTimer: false
        )
        await ben2.engine.attachCountdownEffects(runner2)
        await runner2.handleLaunch()
        await runner2.waitUntilSettled()

        let tagsAfterLaunch = try await journal2.accountTags()
        let hasBucketAfterLaunch = try await journal2.hasAccountBucket(for: benTag)
        #expect(tagsAfterLaunch.isEmpty)
        #expect(hasBucketAfterLaunch == false)

        // Verify Ana still sees zero answers from Ben (the orphaned tap was never sent).
        let anaCd = await countdown(ana, id, in: group)
        #expect(anaCd?.answers.isEmpty == true)

        await runner2.stop()
        await ben2.engine.setActive(false)
        await ana.engine.setActive(false)
    }

    /// L3b Step 4 pin 6 (unread notification taps + Q2):
    /// 1. Two unread notification taps (`.going` then `.late`) on an unheld countdown store as
    ///    `unread = 1` with their target; when the countdown lands, BOTH promote in one SQLite
    ///    transaction in ascending `lc` order so `.late` wins and arms effects.
    /// 2. An unread Can't tap on a countdown that arrives `void = 1` (request chat) promotes to
    ///    `.ignored` (NOT `.refused`, Q2) and clears `stop_lc`/`stop_mark` in lockstep.
    @Test func unreadNotificationTapPromotesInOneTransactionInLcOrder() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-unread-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let cyPair = try await makePerson("cy", server: server)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let journalDir = tempDir.appending(path: "journal", directoryHint: .isDirectory)
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ana = anaPair.device, cy = cyPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])

        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let journal = CountdownIntakeJournal(directory: journalDir)
        await ben.engine.attachCountdownIntakeJournal(journal)
        // Short tap-read timeout so held-queue taps settle as unread quickly during the test.
        let facts = EngineCountdownFacts(
            engine: ben.engine, intakeJournal: journal, clock: clock,
            tapReadTimeoutSeconds: 0.05, isForeground: { true }
        )
        let runner = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts, scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(runner)

        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, ensuringIn: benPair.secrets))
        let anaAccountStr = await ana.accountID
        let anaAccountID = try #require(ID16(uuidString: anaAccountStr))
        let groupID = try #require(ID16(uuidString: group))

        // Pause Ben's queue & stream so Ana's countdown and Cy's DM-request countdown do NOT land yet.
        await ben.engine.setActive(false)
        await server.hold("GET /v1/queue", of: "ben")

        let id1 = await sendCountdown(ana, "Soccer", seconds: 600, in: group)
        try await eventually("Ana's countdown accepted by server") {
            let item = await countdown(ana, id1, in: group)
            return item?.phase == .running && item?.isProvisional == false
        }
        let msgID1 = try #require(ID16(uuidString: id1))
        let key1 = CountdownBody.key(conversation: groupID, sender: anaAccountID, clientID: msgID1)
        let target1 = CountdownUnreadTarget(
            conversationServerID: group, targetClientID: id1, targetSenderAccountID: anaAccountStr
        )

        // Cy opens a DM request with Ben and sends a countdown that will land as `void = 1` on Ben.
        await server.setDMRequestsAtCreate(true)
        let dmIDStr = try await cy.engine.openConversation(withAccount: benAccountStr)
        let idVoid = await sendCountdown(cy, "Request timer", seconds: 600, in: dmIDStr)
        try await eventually("Cy's request countdown accepted by server") {
            let item = await countdown(cy, idVoid, in: dmIDStr)
            return item?.phase == .running && item?.isProvisional == false
        }
        let cyAccountStr = await cy.accountID
        let cyAccountID = try #require(ID16(uuidString: cyAccountStr))
        let dmID = try #require(ID16(uuidString: dmIDStr))
        let msgIDVoid = try #require(ID16(uuidString: idVoid))
        let keyVoid = CountdownBody.key(conversation: dmID, sender: cyAccountID, clientID: msgIDVoid)
        let targetVoid = CountdownUnreadTarget(
            conversationServerID: dmIDStr, targetClientID: idVoid, targetSenderAccountID: cyAccountStr
        )

        // Ben taps two unread notification actions on `key1` (.going then .late) and one unread
        // Can't on `keyVoid` while neither countdown is held locally.
        await runner.handleAnswer(.going, for: key1, fromRow: true, unreadTarget: target1)
        await runner.handleAnswer(.late, for: key1, fromRow: true, unreadTarget: target1)
        await runner.handleCant(key: keyVoid, fromRow: true, unreadTarget: targetVoid)
        await runner.waitUntilSettled()

        let benStoreOpt = await ben.engine.store
        let benStore = try #require(benStoreOpt)
        let unread1 = try await benStore.read { db in
            try CountdownActionStore.readStoredActions(accountTag: benTag, key: key1, in: db)
        }
        let unreadVoid = try await benStore.read { db in
            try CountdownActionStore.readStoredActions(accountTag: benTag, key: keyVoid, in: db)
        }
        let outboxBeforePromote = try await benStore.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM outbox WHERE kind = 3") ?? 0
        }
        try #require(unread1.count == 2)
        #expect(unread1[0].action.value == .going && unread1[0].action.unread == true && unread1[0].unreadTarget == target1)
        #expect(unread1[1].action.value == .late && unread1[1].action.unread == true && unread1[1].unreadTarget == target1)
        #expect(unread1[0].action.lc < unread1[1].action.lc)
        #expect(unreadVoid.count == 1)
        let unreadVoidFirst = try #require(unreadVoid.first)
        #expect(unreadVoidFirst.action.value == .out && unreadVoidFirst.action.unread == true && unreadVoidFirst.unreadTarget == targetVoid)
        #expect(outboxBeforePromote == 0)
        let voidStopBefore = try await CountdownLocalStore.readAll(accountTag: benTag, from: benStore.base)[keyVoid]
        #expect(voidStopBefore?.stopMark == true && voidStopBefore?.stopLc == unreadVoidFirst.action.lc)

        // Release Ben's queue so both countdowns land: promotion runs in one transaction per key
        // in ascending lc order; `key1` sends `.going` then `.late` (final `.late`), while `keyVoid`
        // settles `.ignored` (Q2, never `.refused`) and clears its stop.
        // F10: capture the committed promotion state at the exact message-arrival SQLite transaction
        // boundary (via `applyAfterCommit`, BEFORE any runner `.promote` pass or outbox send runs)
        // to prove BOTH unread actions promoted atomically in ascending `lc` order.
        final class PromotionCommitBox: @unchecked Sendable {
            struct Snapshot: Sendable {
                var actionsUnread: [Bool]
                var outboxClientIDs: [ID16]
                var outboxLcs: [Int64]
            }
            private let lock = NSLock()
            private var value: Snapshot?
            var snapshot: Snapshot? { lock.lock(); defer { lock.unlock() }; return value }
            func recordIfEmpty(_ snap: Snapshot) {
                lock.lock(); defer { lock.unlock() }
                if value == nil { value = snap }
            }
        }
        let commitBox = PromotionCommitBox()
        let expectedFirstClient = unread1[0].clientID
        let expectedSecondClient = unread1[1].clientID
        let expectedFirstLc = unread1[0].action.lc
        let expectedSecondLc = unread1[1].action.lc
        await ben.engine.setApplyAfterCommit {
            guard commitBox.snapshot == nil else { return }
            let captured: PromotionCommitBox.Snapshot? = try? await benStore.read { db in
                let hasCountdown = try db.int(
                    "SELECT 1 FROM countdown WHERE client_id = ? LIMIT 1",
                    [msgID1.bytes]
                ) != nil
                guard hasCountdown else { return nil }
                let actions = try CountdownActionStore.readStoredActions(accountTag: benTag, key: key1, in: db)
                let outboxRows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT client_id, countdown_action_lc
                        FROM outbox
                        WHERE kind = 3 AND countdown_action_lc IS NOT NULL
                        ORDER BY id ASC
                        """
                )
                var outClients: [ID16] = []
                var outLcs: [Int64] = []
                for row in outboxRows {
                    if let cid = ID16(blob: row["client_id"] as Data),
                       let lc = row["countdown_action_lc"] as Int64?
                    {
                        outClients.append(cid)
                        outLcs.append(lc)
                    }
                }
                return PromotionCommitBox.Snapshot(
                    actionsUnread: actions.map { $0.action.unread },
                    outboxClientIDs: outClients,
                    outboxLcs: outLcs
                )
            }
            if let captured {
                commitBox.recordIfEmpty(captured)
            }
        }

        await server.release("GET /v1/queue")
        await ben.engine.setActive(true)
        try await eventually("Ana and Ben settle on Late for key1") {
            let anaCd = await countdown(ana, id1, in: group)
            let benCd = await countdown(ben, id1, in: group)
            return anaCd?.answers.first?.answer == .late && benCd?.myAnswer == .late
        }
        try await eventually("Void request countdown lands and promotes to ignored") {
            let actions = (try? await CountdownActionStore.readActions(accountTag: benTag, key: keyVoid, from: benStore.base)) ?? []
            return actions.first?.unread == false && actions.first?.sentState == .ignored
        }
        await runner.waitUntilSettled()
        await ben.engine.setApplyAfterCommit(nil)

        // F10 assertions:
        // 1. Both unread actions promoted atomically inside `id1`'s message-arrival SQLite
        //    transaction (already `unread == false` and both enqueued in `outbox` in ascending `lc`
        //    order at `applyAfterCommit`, before any separate runner `.promote` transaction).
        let commitSnap = try #require(commitBox.snapshot)
        #expect(commitSnap.actionsUnread == [false, false])
        #expect(commitSnap.outboxClientIDs == [expectedFirstClient, expectedSecondClient])
        #expect(commitSnap.outboxLcs == [expectedFirstLc, expectedSecondLc])

        // 2. Both `.going` and `.late` were ACTUALLY posted to `/v1/bundles` in strict `lc` order
        //    and both landed in `countdown_event` with `seq(going) < seq(late)`.
        let postedIDs = await server.postedBundleClientIDs
        let firstPostedIndexOpt = postedIDs.firstIndex(of: expectedFirstClient)
        let secondPostedIndexOpt = postedIDs.firstIndex(of: expectedSecondClient)
        let firstPostedIndex = try #require(firstPostedIndexOpt)
        let secondPostedIndex = try #require(secondPostedIndexOpt)
        #expect(firstPostedIndex < secondPostedIndex)

        let landedEvents = try await benStore.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT client_id, seq, answer
                    FROM countdown_event
                    WHERE account = ? AND target_client = ? AND seq IS NOT NULL
                    ORDER BY seq ASC
                    """,
                arguments: [benAccountStr, msgID1.bytes]
            ).compactMap { row -> (clientID: ID16, seq: Int64, answer: String?)? in
                guard let cid = ID16(blob: row["client_id"] as Data),
                      let seq = row["seq"] as Int64?
                else { return nil }
                return (cid, seq, row["answer"] as String?)
            }
        }
        try #require(landedEvents.count == 2)
        #expect(landedEvents[0].clientID == expectedFirstClient)
        #expect(landedEvents[0].answer == CountdownAnswer.going.rawValue)
        #expect(landedEvents[1].clientID == expectedSecondClient)
        #expect(landedEvents[1].answer == CountdownAnswer.late.rawValue)
        #expect(landedEvents[0].seq < landedEvents[1].seq)

        let promoted1 = try await CountdownActionStore.readActions(accountTag: benTag, key: key1, from: benStore.base)
        let promotedVoid = try await CountdownActionStore.readActions(accountTag: benTag, key: keyVoid, from: benStore.base)
        let voidStopAfter = try await CountdownLocalStore.readAll(accountTag: benTag, from: benStore.base)[keyVoid]
        let allPromoted1Read = promoted1.allSatisfy { !$0.unread }
        try #require(promoted1.count == 2)
        #expect(allPromoted1Read == true)
        #expect(promoted1[0].value == .going && promoted1[1].value == .late)
        #expect(promotedVoid.count == 1)
        let promotedVoidFirst = try #require(promotedVoid.first)
        #expect(promotedVoidFirst.unread == false)
        #expect(promotedVoidFirst.sentState == .ignored)
        #expect(voidStopAfter?.stopMark == false && voidStopAfter?.stopLc == nil)
        let cyCd = await countdown(cy, idVoid, in: dmIDStr)
        #expect(cyCd?.answers.isEmpty == true)

        await runner.stop()
        await ben.engine.setActive(false)
        await ana.engine.setActive(false)
        await cy.engine.setActive(false)
    }

    /// L3b Step 4 pin 7 (cut-by-lc suppression, lift, relock on refusal, and `.leaveCut` repair):
    /// 1. Ben answers In -> arms reminder & live card.
    /// 2. Ana removes Ben from `group` (keeping the conversation's countdown fold in `.left` state
    ///    unlike local `.leave`, which calls `clearConversation` and sets `state = 3`) -> Ben's
    ///    `saveChain` records `leaves_seen` and `.leaveCut` writes `cut_lc > firstInLc`, appends
    ///    `.cut`, and ends reminder & live card.
    /// 3. Ana adds Ben back -> Ben is an active member again (`state = 2 -> 0`), yet the cut still
    ///    suppresses his prior In in the preserved fold (`lc <= cut_lc`, no reminder/card).
    /// 4. Ben taps a newer In (`lc > cut_lc`) -> lifts the cut and re-arms reminder & live card.
    /// 5. Newer In becomes `.refused` -> cut re-locks, suppressing the old In again and removing
    ///    the reminder & card.
    @Test func cutByLcSuppressionAndLiftAndRelockOnRefusal() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-cut-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let journalDir = tempDir.appending(path: "journal", directoryHint: .isDirectory)
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])

        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let journal = CountdownIntakeJournal(directory: journalDir)
        await ben.engine.attachCountdownIntakeJournal(journal)
        let facts = EngineCountdownFacts(
            engine: ben.engine, intakeJournal: journal, clock: clock, isForeground: { true }
        )
        let runner = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts, scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(runner)

        let id = await sendCountdown(ana, "Hike", seconds: 600, in: group)
        try await eventually("countdown reaches Ben") {
            let item = await countdown(ben, id, in: group)
            return item?.phase == .running
        }
        let cdRaw = await countdown(ben, id, in: group)
        let cd = try #require(cdRaw)
        let key = cd.key
        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, ensuringIn: benPair.secrets))
        let benStoreOpt = await ben.engine.store
        let benStore = try #require(benStoreOpt)

        // 1. Ben taps In -> self-copy lands in fold, reminder armed, live card started.
        await runner.handleAnswer(.going, for: key, fromRow: false)
        await runner.waitUntilSettled()
        try await eventually("Ben's first In self-copy lands") {
            let item = await countdown(ben, id, in: group)
            return item?.myAnswer == .going
        }
        #expect(notifications.pendingSnapshot().count == 1)
        #expect(activityKit.liveSnapshot().count == 1)
        let firstActions = try await CountdownActionStore.readActions(accountTag: benTag, key: key, from: benStore.base)
        let firstInLc = try #require(firstActions.first?.lc)

        // 2. Ana removes Ben from `group`: Ben's `saveChain` transitions the group to `.left`
        //    (preserving the countdown fold) and increments `leaves_seen`; `.leaveCut` writes
        //    `cut_lc > firstInLc`, appends `.cut`, and ends reminder & live card.
        try await ana.engine.changeGroup(conversationID: group, change: .remove([benAccountStr]))
        try await eventually("Ben removed from group and leave cut recorded") {
            let snap = await facts.snapshot()
            guard snap.foldsByKey[key]?.member == false else { return false }
            let cut = try? await CountdownActionStore.readCut(accountTag: benTag, key: key, from: benStore.base)
            return cut != nil && notifications.pendingSnapshot().isEmpty && activityKit.liveSnapshot().isEmpty
        }
        await runner.waitUntilSettled()
        let cutRow = try await CountdownActionStore.readCut(accountTag: benTag, key: key, from: benStore.base)
        let cutLc = try #require(cutRow?.cutLc)
        #expect(cutLc > firstInLc)
        let pendingAfterRemove = notifications.pendingSnapshot()
        let liveAfterRemove = activityKit.liveSnapshot()
        #expect(pendingAfterRemove.isEmpty)
        #expect(liveAfterRemove.isEmpty)

        // 3. Ana adds Ben back to `group`: Ben is an active member again (`state = 2 -> 0`), yet
        //    the cut still suppresses his old In (`firstInLc <= cutLc`), so NO reminder re-arms
        //    and NO card restarts.
        try await ana.engine.changeGroup(conversationID: group, change: .add([benAccountStr]))
        try await eventually("Ben rejoins group") {
            let snap = await facts.snapshot()
            return snap.foldsByKey[key]?.member == true
        }
        await runner.runPassAndWait()

        let rejoinedSnap = await facts.snapshot()
        let rejoinedFold = try #require(rejoinedSnap.foldsByKey[key])
        let liftedAfterRejoin = CountdownEffects.resolvedLifted(rejoinedFold)
        let selectionAfterRejoin = CountdownEffects.resolvedSelectionAnswer(rejoinedFold, facts.phoneContext(from: rejoinedSnap))
        #expect(liftedAfterRejoin == false)
        #expect(selectionAfterRejoin == nil)
        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)

        // 4. Ben taps a newer In (`newInLc > cutLc`): lifts the cut and restores reminder & card.
        //    Hold POST /v1/bundles briefly so we can deterministically mark the newer In `.refused`
        //    before its self-copy could ever land in the fold.
        await server.hold("POST /v1/bundles", of: "ben")
        await runner.handleAnswer(.going, for: key, fromRow: false)
        await runner.waitUntilSettled()

        let actionsAfterNewIn = try await CountdownActionStore.readActions(accountTag: benTag, key: key, from: benStore.base)
        let newInAction = try #require(actionsAfterNewIn.last)
        #expect(newInAction.lc > cutLc)
        let liftedSnap = await facts.snapshot()
        let liftedFold = try #require(liftedSnap.foldsByKey[key])
        let liftedAfterNewIn = CountdownEffects.resolvedLifted(liftedFold)
        let selectionAfterNewIn = CountdownEffects.resolvedSelectionAnswer(liftedFold, facts.phoneContext(from: liftedSnap))
        #expect(liftedAfterNewIn == true)
        #expect(selectionAfterNewIn == .going)
        #expect(notifications.pendingSnapshot().count == 1)
        #expect(activityKit.liveSnapshot().count == 1)

        // 5. Refuse the held POST /v1/bundles on the server (so no self-copy of the newer In ever
        //    lands in the fold, and the engine's outbox `markFailed` path records `.refused` and
        //    notifies the runner) -> cut RE-LOCKS and every effect ends.
        try await eventually("Ben's newer In reaches POST /v1/bundles hold") {
            await server.waitingCount("POST /v1/bundles") >= 1
        }
        await server.refuse("POST /v1/bundles", times: 1, status: 400, code: "bad_request")
        await server.release("POST /v1/bundles")
        try await eventually("refused newer In recorded and effects ended") {
            let actions = (try? await CountdownActionStore.readActions(accountTag: benTag, key: key, from: benStore.base)) ?? []
            let refused = actions.first(where: { $0.lc == newInAction.lc })?.sentState == .refused
            return refused
                && notifications.pendingSnapshot().isEmpty
                && activityKit.liveSnapshot().isEmpty
                && recordStore.record(for: key) == nil
        }
        let relockIdle = try await awaitBounded("relock pass settles after server refusal") {
            await runner.waitUntilIdle()
        }
        if relockIdle == nil {
            await runner.stop()
            await ben.engine.setActive(false)
            await ana.engine.setActive(false)
            try #require(relockIdle != nil)
        }

        let actionsAfterRelock = try await CountdownActionStore.readActions(accountTag: benTag, key: key, from: benStore.base)
        let refusedNewInRaw = actionsAfterRelock.first { $0.lc == newInAction.lc }
        let refusedNewIn = try #require(refusedNewInRaw)
        #expect(refusedNewIn.sentState == .refused)
        let relockedSnap = await facts.snapshot()
        let relockedFold = try #require(relockedSnap.foldsByKey[key])
        let liftedAfterRelock = CountdownEffects.resolvedLifted(relockedFold)
        let selectionAfterRelock = CountdownEffects.resolvedSelectionAnswer(relockedFold, facts.phoneContext(from: relockedSnap))
        let pendingAfterRelock = notifications.pendingSnapshot()
        let liveAfterRelock = activityKit.liveSnapshot()
        let recordAfterRelock = recordStore.record(for: key)
        #expect(liftedAfterRelock == false)
        #expect(selectionAfterRelock == nil)
        #expect(pendingAfterRelock.isEmpty)
        #expect(liveAfterRelock.isEmpty)
        #expect(recordAfterRelock == nil)

        // 6. Verify `.leaveCut` crash-recovery repairs `leaves_seen > leaves_cut` in a pass.
        try await benStore.write { db in
            _ = try CountdownActionStore.recordChatLeaveSeen(
                accountTag: benTag, conversationServerID: group, in: db
            )
        }
        await runner.runPassAndWait()
        let chatCutAfter = try await benStore.read { db in
            try CountdownActionStore.readChatCut(accountTag: benTag, conversationServerID: group, in: db)
        }
        let repairedCut = try #require(chatCutAfter)
        #expect(repairedCut.leavesSeen == repairedCut.leavesCut)
        let cutRowAfterRepair = try await CountdownActionStore.readCut(accountTag: benTag, key: key, from: benStore.base)
        #expect((cutRowAfterRepair?.cutLc ?? 0) > cutLc)

        await runner.stop()
        await ben.engine.setActive(false)
        await ana.engine.setActive(false)
    }

    /// P1 (cross-account / adopt-session — `markAllTapsLostSync` in `MessagesEngine.applyAdoptedSession`):
    /// guards that adopting a new session (both same-account session re-adoption through
    /// `applyAdoptedSession` without Sign Out, and switching from account A to account B through
    /// the adopt-session `confirmAccountSwitch` path and later returning to A) marks A's pending
    /// journal taps lost so they never reach the outbox or backend under B or under A after return.
    @Test func adoptSessionMarksPendingTapLostAndNeverSendsAcrossSwitchAndReturn() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-p1-adopt-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let devDir = tempDir.appending(path: "device", directoryHint: .isDirectory)
        let journalDir = tempDir.appending(path: "journal", directoryHint: .isDirectory)
        let acctAPair = try await makePerson("alice", server: server, directory: devDir)
        let ana = anaPair.device, dev = acctAPair.device
        let groupA = try await makeGroup(of: ana, with: [dev])

        let baseNowMs = await dev.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let journal = CountdownIntakeJournal(directory: journalDir)
        let effectsStore = CountdownAccountEffectsStore(storeDirectory: devDir)
        await dev.engine.attachCountdownIntakeJournal(journal)
        let facts = EngineCountdownFacts(
            engine: dev.engine, effectsStore: effectsStore, intakeJournal: journal,
            clock: clock, isForeground: { true }
        )
        let runner = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts, scheduleBoundaryTimer: false
        )
        await dev.engine.attachCountdownEffects(runner)

        let id = await sendCountdown(ana, "Board game", seconds: 600, in: groupA)
        try await eventually("countdown reaches Alice") {
            let item = await countdown(dev, id, in: groupA)
            return item?.phase == .running
        }
        let cdRaw = await countdown(dev, id, in: groupA)
        let cd = try #require(cdRaw)
        let key = cd.key
        let initialSnap = await facts.snapshot()
        let tagA = try #require(initialSnap.signedInAccountTag)

        // Part 1: Alice taps In while the post-tap read cannot complete (tap stays pending in A's
        // journal bucket with `lost == false`), then re-adopts a session directly through
        // `applyAdoptedSession` (no Sign Out, no `performEraseLocal`). Hold runner passes across
        // the tap and re-adopt so no transient `signedInAccountTag == nil` pass during
        // re-enrollment sweeps A's bucket before we observe `applyAdoptedSession`'s effect (keeping
        // the pin sharp if `markAllTapsLostSync` is removed). `applyAdoptedSession` MUST mark A's
        // pending tap `lost = true` so subsequent reads/passes settle it `.ignored` and never
        // enqueue or send it.
        await dev.engine.setActive(false)
        await server.hold("GET /v1/queue", of: "alice")
        await runner.setPassesHeld(true)
        await runner.handleAnswer(.going, for: key, fromRow: false)

        let entriesBeforeReadopt = try await journal.entries(for: tagA)
        #expect(entriesBeforeReadopt.count == 1)
        let pendingBeforeReadopt = try #require(entriesBeforeReadopt.first)
        #expect(pendingBeforeReadopt.lost == false)

        do {
            try await dev.engine.signInForDevelopment(name: "alice")
        } catch {
            await runner.setPassesHeld(false)
            await server.release("GET /v1/queue")
            await runner.stop()
            await dev.engine.setActive(false)
            await ana.engine.setActive(false)
            throw error
        }

        let entriesImmediatelyAfterReadopt = try await journal.entries(for: tagA)
        let hasUnlostAfterReadopt = entriesImmediatelyAfterReadopt.contains { !$0.lost }
        #expect(hasUnlostAfterReadopt == false)

        await server.release("GET /v1/queue")
        try await eventually("Alice re-adopted session enrolled and connected") {
            let acc = await dev.probe.account
            let conn = await dev.probe.connection
            return acc.isReady && conn == .connected
        }
        await runner.setPassesHeld(false)
        await runner.handleDrained()
        let settledAfterReadopt = try await awaitBounded("P1 part 1 settles after read completes") {
            await runner.waitUntilSettled()
        }
        if settledAfterReadopt == nil {
            await runner.stop()
            await dev.engine.setActive(false)
            await ana.engine.setActive(false)
            try #require(settledAfterReadopt != nil)
        }

        let entriesAfterReadoptDrain = try await journal.entries(for: tagA)
        #expect(entriesAfterReadoptDrain.isEmpty)
        let aliceStore1Opt = await dev.engine.store
        let aliceStore1 = try #require(aliceStore1Opt)
        let actionsAfterReadopt = try await CountdownActionStore.readActions(accountTag: tagA, key: key, from: aliceStore1.base)
        let hasNonIgnoredAfterReadopt = actionsAfterReadopt.contains { $0.sentState != .ignored }
        let outboxAfterReadopt = try await aliceStore1.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM outbox WHERE kind = 3") ?? 0
        }
        let anaAfterReadopt = await countdown(ana, id, in: groupA)
        let aliceAfterReadopt = await countdown(dev, id, in: groupA)
        #expect(hasNonIgnoredAfterReadopt == false)
        #expect(outboxAfterReadopt == 0)
        #expect(anaAfterReadopt?.answers.isEmpty == true)
        #expect(aliceAfterReadopt?.myAnswer == nil)

        // Part 2: Alice taps In while the post-tap read cannot complete, then switches to account B
        // ("bob") through the adopt-session `confirmAccountSwitch` path (not Sign Out); reads
        // complete and passes run under B; later Alice signs back in via `confirmAccountSwitch`.
        // Assert Alice's pending tap never reaches the outbox or backend under B or under A.
        await dev.engine.setActive(false)
        await server.hold("GET /v1/queue", of: "alice")
        await runner.handleAnswer(.going, for: key, fromRow: false)
        let idleBeforeSwitch = try await awaitBounded("P1 part 2 pass finishes while queue held") {
            await runner.waitUntilIdle()
        }
        if idleBeforeSwitch == nil {
            await server.release("GET /v1/queue")
            await runner.stop()
            await dev.engine.setActive(false)
            await ana.engine.setActive(false)
            try #require(idleBeforeSwitch != nil)
        }

        let entriesBeforeSwitch = try await journal.entries(for: tagA)
        #expect(entriesBeforeSwitch.count == 1)
        let pendingBeforeSwitch = try #require(entriesBeforeSwitch.first)
        #expect(pendingBeforeSwitch.lost == false)

        var sawDifferentAccountForBob = false
        do {
            try await dev.engine.signInForDevelopment(name: "bob")
        } catch MessagesError.differentAccount {
            sawDifferentAccountForBob = true
        }
        #expect(sawDifferentAccountForBob == true)
        try await dev.engine.confirmAccountSwitch()
        await server.release("GET /v1/queue")
        try await dev.engine.setHandle("bob")
        await dev.engine.setActive(true)
        try await eventually("Bob enrolled and connected after adopt-session switch") {
            let acc = await dev.probe.account
            let conn = await dev.probe.connection
            return acc.isReady && conn == .connected
        }
        await runner.handleDrained()
        let settledUnderB = try await awaitBounded("P1 part 2 settles under Bob") {
            await runner.waitUntilSettled()
        }
        try #require(settledUnderB != nil)

        let aEntriesUnderB = try await journal.entries(for: tagA)
        let aEntriesAllLostOrGoneUnderB = aEntriesUnderB.allSatisfy { $0.lost }
        let bobStoreOpt = await dev.engine.store
        let bobStore = try #require(bobStoreOpt)
        let bobOutboxCount = try await bobStore.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM outbox WHERE kind = 3") ?? 0
        }
        let bobActionCount = try await bobStore.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM countdown_action") ?? 0
        }
        let anaUnderB = await countdown(ana, id, in: groupA)
        #expect(aEntriesAllLostOrGoneUnderB == true)
        #expect(bobOutboxCount == 0)
        #expect(bobActionCount == 0)
        #expect(anaUnderB?.answers.isEmpty == true)

        // Later, Alice signs back in through the adopt-session switch path; reads complete and
        // passes run, and Alice's earlier pending tap still never sends or queues.
        var sawDifferentAccountForAlice = false
        do {
            try await dev.engine.signInForDevelopment(name: "alice")
        } catch MessagesError.differentAccount {
            sawDifferentAccountForAlice = true
        }
        #expect(sawDifferentAccountForAlice == true)
        try await dev.engine.confirmAccountSwitch()
        await dev.engine.setActive(true)
        try await eventually("Alice returned and connected") {
            let acc = await dev.probe.account
            let conn = await dev.probe.connection
            return acc.isReady && conn == .connected
        }
        await runner.handleDrained()
        let settledAfterReturn = try await awaitBounded("P1 part 2 settles after Alice returns") {
            await runner.waitUntilSettled()
        }
        try #require(settledAfterReturn != nil)

        let aEntriesAfterReturn = try await journal.entries(for: tagA)
        let aEntriesAllLostOrGoneAfterReturn = aEntriesAfterReturn.allSatisfy { $0.lost }
        let aliceReturnStoreOpt = await dev.engine.store
        let aliceReturnStore = try #require(aliceReturnStoreOpt)
        let aliceReturnOutboxCount = try await aliceReturnStore.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM outbox WHERE kind = 3") ?? 0
        }
        let aliceReturnActionCount = try await aliceReturnStore.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM countdown_action") ?? 0
        }
        let anaAfterReturn = await countdown(ana, id, in: groupA)
        #expect(aEntriesAllLostOrGoneAfterReturn == true)
        #expect(aliceReturnOutboxCount == 0)
        #expect(aliceReturnActionCount == 0)
        #expect(anaAfterReturn?.answers.isEmpty == true)

        await runner.stop()
        await dev.engine.setActive(false)
        await ana.engine.setActive(false)
    }

    /// P3 (cross-account — `ownership.matchesSignedIn` guard before `appendJournalTap` in
    /// `CountdownEffectsRunner.takeCant`): a Can't stalled at `beforeCantJournalAppendHook` while
    /// the phone switches from account A (Ben) to account B (Cy) must neither recreate Ben's
    /// dropped journal bucket nor append/send a tap after resuming.
    @Test func stalledCantBeforeJournalAppendAcrossAccountSwitchDoesNotRecreateOldBucketOrSend() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-p3-cant-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let phoneDir = tempDir.appending(path: "phone", directoryHint: .isDirectory)
        let journalDir = tempDir.appending(path: "journal", directoryHint: .isDirectory)
        let benPair = try await makePerson("ben", server: server, directory: phoneDir)
        let ana = anaPair.device, phone = benPair.device
        let group = try await makeGroup(of: ana, with: [phone])

        let baseNowMs = await phone.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let journal = CountdownIntakeJournal(directory: journalDir)
        let effectsStore = CountdownAccountEffectsStore(storeDirectory: phoneDir)
        await phone.engine.attachCountdownIntakeJournal(journal)
        let facts = EngineCountdownFacts(
            engine: phone.engine, effectsStore: effectsStore, intakeJournal: journal,
            clock: clock, isForeground: { true }
        )
        let runner = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts, scheduleBoundaryTimer: false
        )
        await phone.engine.attachCountdownEffects(runner)

        let id = await sendCountdown(ana, "Dinner", seconds: 600, in: group)
        try await eventually("countdown reaches Ben") {
            let item = await countdown(phone, id, in: group)
            return item?.phase == .running
        }
        let cdRaw = await countdown(phone, id, in: group)
        let cd = try #require(cdRaw)
        let key = cd.key
        let benSnap = await facts.snapshot()
        let benTag = try #require(benSnap.signedInAccountTag)

        // Stall Ben's Can't at `beforeCantJournalAppendHook`, right before the pre-append
        // `ownership.matchesSignedIn` guard and `facts.appendJournalTap`.
        let gate = OneShotGate()
        let (entered, enteredCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        await runner.setBeforeCantJournalAppendHook { _, _ in
            guard gate.claim() else { return }
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            enteredCont.yield(releaseCont)
            enteredCont.finish()
            for await _ in releaseStream { break }
        }

        let cantTask = Task { await runner.handleCant(key: key, fromRow: false) }
        let nextContRaw = try await awaitBounded("P3 Ben Can't enters beforeCantJournalAppendHook") {
            var iter = entered.makeAsyncIterator()
            return await iter.next()
        }
        await runner.setBeforeCantJournalAppendHook(nil)
        guard let nextCont = nextContRaw else {
            cantTask.cancel()
            await runner.stop()
            await phone.engine.setActive(false)
            await ana.engine.setActive(false)
            return
        }
        let releaseCant = try #require(nextCont)
        var released = false
        defer {
            if !released {
                releaseCant.yield()
                releaseCant.finish()
            }
        }

        // Switch the phone from Ben to Cy and settle so Ben's bucket is dropped and `sweepOrphans`
        // has already recorded Cy as the current signed-in account.
        try await phone.engine.signOut()
        try await phone.signUp(name: "cy", handle: "cy")
        await phone.engine.setActive(true)
        try await eventually("Cy signed in and connected") {
            let acc = await phone.probe.account
            let conn = await phone.probe.connection
            return acc.isReady && conn == .connected
        }
        let cySettledBeforeRelease = try await awaitBounded("P3 Cy settles before releasing Ben Can't") {
            await runner.waitUntilIdle()
        }
        try #require(cySettledBeforeRelease != nil)

        let hasBenBucketBefore = try await journal.hasAccountBucket(for: benTag)
        #expect(hasBenBucketBefore == false)

        // Release Ben's stalled Can't: the `ownership.matchesSignedIn` guard before
        // `appendJournalTap` must drop it without recreating Ben's journal bucket or sending.
        released = true
        releaseCant.yield()
        releaseCant.finish()
        let cantDone = try await awaitBounded("P3 Ben cantTask finishes after release") {
            await withTaskCancellationHandler {
                await cantTask.value
            } onCancel: {
                cantTask.cancel()
            }
        }
        try #require(cantDone != nil)
        let settledAfterRelease = try await awaitBounded("P3 runner settles after Ben Can't release") {
            await runner.waitUntilSettled()
        }
        try #require(settledAfterRelease != nil)

        let hasBenBucketAfter = try await journal.hasAccountBucket(for: benTag)
        let benEntriesAfter = try await journal.entries(for: benTag)
        let tagsAfter = try await journal.accountTags()
        let containsBenTag = tagsAfter.contains(benTag)
        let cyStoreOpt = await phone.engine.store
        let cyStore = try #require(cyStoreOpt)
        let cyOutboxCount = try await cyStore.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM outbox WHERE kind = 3") ?? 0
        }
        let cyActionCount = try await cyStore.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM countdown_action") ?? 0
        }
        let anaFinal = await countdown(ana, id, in: group)

        #expect(hasBenBucketAfter == false)
        #expect(benEntriesAfter.isEmpty)
        #expect(containsBenTag == false)
        #expect(cyOutboxCount == 0)
        #expect(cyActionCount == 0)
        #expect(anaFinal?.answers.isEmpty == true)

        await runner.stop()
        await phone.engine.setActive(false)
        await ana.engine.setActive(false)
    }

    /// M1 pin (`CountdownIntakeJournal.dropOrphanBucketsSync`): with account A cleanly signed in
    /// and NO open sign-out intent anywhere, a foreign account's journal bucket sitting on disk is
    /// dropped by the launch orphan sweep (both `MessagesEngine.boot()` and
    /// `CountdownEffectsRunner.handleLaunch()`) while keeping A's own bucket intact.
    @Test func launchSweepDropsForeignJournalBucketWithNoSignOutOpen() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-m1-orphan-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let journalDir = tempDir.appending(path: "journal", directoryHint: .isDirectory)
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ben = benPair.device

        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, ensuringIn: benPair.secrets))
        let foreignTagBoot = "acctForeignBoot"
        let foreignTagRunner = "acctForeignRunner"
        let baseNowMs = await ben.engine.serverNowMs

        let journal1 = CountdownIntakeJournal(directory: journalDir)
        _ = try await journal1.appendTap(
            accountTag: benTag, key: "k-own", answer: .going,
            momentServerMs: baseNowMs, tappedWallMs: baseNowMs
        )
        _ = try await journal1.appendTap(
            accountTag: foreignTagBoot, key: "k-foreign-1", answer: .going,
            momentServerMs: baseNowMs, tappedWallMs: baseNowMs
        )
        let hasForeignBeforeBoot = try await journal1.hasAccountBucket(for: foreignTagBoot)
        let hasOwnBeforeBoot = try await journal1.hasAccountBucket(for: benTag)
        #expect(hasForeignBeforeBoot == true)
        #expect(hasOwnBeforeBoot == true)
        await ben.engine.setActive(false)

        // 1. Fresh launch boot (`MessagesEngine.boot()` -> `dropOrphanBucketsSync`): drops
        //    `foreignTagBoot` and keeps `benTag` with zero open sign-out intents.
        let ben2 = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: benPair.secrets,
            directory: benDir, sleep: CountdownEngineTests.fastSleep
        )
        let journal2 = CountdownIntakeJournal(directory: journalDir)
        let effectsStore2 = CountdownAccountEffectsStore(storeDirectory: benDir)
        let openSignOutBeforeBoot = await effectsStore2.openSignOutAccountTag()
        #expect(openSignOutBeforeBoot == nil)

        await ben2.engine.attachCountdownIntakeJournal(journal2)
        await ben2.engine.boot()

        let hasForeignAfterBoot = try await journal2.hasAccountBucket(for: foreignTagBoot)
        let foreignEntriesAfterBoot = try await journal2.entries(for: foreignTagBoot)
        let tagsAfterBoot = try await journal2.accountTags()
        let containsForeignAfterBoot = tagsAfterBoot.contains(foreignTagBoot)
        let hasOwnAfterBoot = try await journal2.hasAccountBucket(for: benTag)
        #expect(hasForeignAfterBoot == false)
        #expect(foreignEntriesAfterBoot.isEmpty)
        #expect(containsForeignAfterBoot == false)
        #expect(hasOwnAfterBoot == true)

        // 2. Runner launch sweep (`CountdownEffectsRunner.handleLaunch()` -> `dropOrphanBucketsSync`):
        //    seed another foreign bucket after boot and assert `handleLaunch()` drops it too.
        _ = try await journal2.appendTap(
            accountTag: foreignTagRunner, key: "k-foreign-2", answer: .late,
            momentServerMs: baseNowMs, tappedWallMs: baseNowMs
        )
        let hasForeignBeforeRunnerLaunch = try await journal2.hasAccountBucket(for: foreignTagRunner)
        #expect(hasForeignBeforeRunnerLaunch == true)

        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let facts2 = EngineCountdownFacts(
            engine: ben2.engine, effectsStore: effectsStore2, intakeJournal: journal2,
            clock: clock, isForeground: { true }
        )
        let runner2 = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts2, scheduleBoundaryTimer: false
        )
        await ben2.engine.attachCountdownEffects(runner2)
        await runner2.handleLaunch()
        let launchIdle = try await awaitBounded("M1 runner handleLaunch settles") {
            await runner2.waitUntilIdle()
        }
        if launchIdle == nil {
            await runner2.stop()
            await ben2.engine.setActive(false)
            try #require(launchIdle != nil)
        }

        let hasForeignAfterRunnerLaunch = try await journal2.hasAccountBucket(for: foreignTagRunner)
        let foreignEntriesAfterRunnerLaunch = try await journal2.entries(for: foreignTagRunner)
        let tagsAfterRunnerLaunch = try await journal2.accountTags()
        let containsForeignAfterRunnerLaunch = tagsAfterRunnerLaunch.contains(foreignTagRunner)
        #expect(hasForeignAfterRunnerLaunch == false)
        #expect(foreignEntriesAfterRunnerLaunch.isEmpty)
        #expect(containsForeignAfterRunnerLaunch == false)

        await runner2.stop()
        await ben2.engine.setActive(false)
    }

    /// M8 pin (`MessagesEngine+Groups.swift` `recordImmediateLeaveCut`): when Ben leaves a group
    /// himself while holding an In with a live reminder, live card, and App Group record,
    /// `changeGroup(.leave)` records a `countdown_cut` row immediately (before any echoed commit
    /// row arrives from the queue/stream) with `cut_lc > firstInLc` (suppressing the prior In) and
    /// ends every effect at once.
    @Test func ownLeaveRecordsImmediateCutAndEndsAllEffects() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-m8-own-leave-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let journalDir = tempDir.appending(path: "journal", directoryHint: .isDirectory)
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])

        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let journal = CountdownIntakeJournal(directory: journalDir)
        await ben.engine.attachCountdownIntakeJournal(journal)
        let facts = EngineCountdownFacts(
            engine: ben.engine, intakeJournal: journal, clock: clock, isForeground: { true }
        )
        let runner = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts, scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(runner)

        let id = await sendCountdown(ana, "Dinner run", seconds: 600, in: group)
        try await eventually("countdown reaches Ben") {
            let item = await countdown(ben, id, in: group)
            return item?.phase == .running
        }
        let cdRaw = await countdown(ben, id, in: group)
        let cd = try #require(cdRaw)
        let key = cd.key
        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, ensuringIn: benPair.secrets))
        let benStoreOpt = await ben.engine.store
        let benStore = try #require(benStoreOpt)

        // 1. Ben taps In -> self-copy lands, reminder armed, live card started, record written.
        await runner.handleAnswer(.going, for: key, fromRow: false)
        let inSettled = try await awaitBounded("M8 Ben In settles") {
            await runner.waitUntilSettled()
        }
        if inSettled == nil {
            await runner.stop()
            await ben.engine.setActive(false)
            await ana.engine.setActive(false)
            try #require(inSettled != nil)
        }
        try await eventually("Ben's In self-copy lands") {
            let actions = (try? await CountdownActionStore.readActions(accountTag: benTag, key: key, from: benStore.base)) ?? []
            guard let first = actions.first, let clientID = ID16(uuidString: first.clientID) else { return false }
            let eventLanded = (try? await benStore.read { db in
                try db.int(
                    "SELECT 1 FROM countdown_event WHERE account = ? AND client_id = ? AND seq IS NOT NULL AND at IS NOT NULL LIMIT 1",
                    [benAccountStr, clientID.bytes]
                ) != nil
            }) ?? false
            guard eventLanded else { return false }
            let snap = await facts.snapshot()
            guard let fold = snap.foldsByKey[key] else { return false }
            let outcome = CountdownOrder.outcome(action: first, fold: fold.orderState.fold)
            let item = await countdown(ben, id, in: group)
            return outcome == .landed && item?.myAnswer == .going
        }
        let pendingBefore = notifications.pendingSnapshot()
        let liveBefore = activityKit.liveSnapshot()
        let recordBefore = recordStore.record(for: key)
        #expect(pendingBefore.count == 1)
        #expect(liveBefore.count == 1)
        #expect(recordBefore != nil)

        let firstActions = try await CountdownActionStore.readActions(accountTag: benTag, key: key, from: benStore.base)
        let firstInLc = try #require(firstActions.first?.lc)
        let preLeaveSnap = await facts.snapshot()
        let preLeaveFold = try #require(preLeaveSnap.foldsByKey[key])
        let cutBefore = try await CountdownActionStore.readCut(accountTag: benTag, key: key, from: benStore.base)
        #expect(cutBefore == nil)

        // 2. Pause Ben's stream and hold GET /v1/queue so the server's echoed leave commit stays
        //    queued (cannot mask a missing `recordImmediateLeaveCut` via `handleCommit` ->
        //    `saveChain` -> `.leaveCut`). Ben leaves the group himself.
        await ben.engine.setActive(false)
        await server.hold("GET /v1/queue", of: "ben")
        let benEngine = ben.engine
        do {
            try await benEngine.changeGroup(conversationID: group, change: .leave)
            let leaveSettled = try await awaitBounded("M8 own leave settles runner") { () async -> Void in
                let delivery = await benEngine.countdownDeliveryTask
                await delivery?.value
                await runner.waitUntilSettled()
            }
            if leaveSettled == nil {
                await server.release("GET /v1/queue")
                await runner.stop()
                await ben.engine.setActive(false)
                await ana.engine.setActive(false)
                try #require(leaveSettled != nil)
            }
        } catch {
            await server.release("GET /v1/queue")
            await runner.stop()
            await ben.engine.setActive(false)
            await ana.engine.setActive(false)
            throw error
        }

        // 3. Assert `countdown_cut` was recorded immediately at own leave (`cutLc > firstInLc`,
        //    suppressing the prior In) AND every effect ended at once (no reminder, card, record).
        let cutAfter = try await CountdownActionStore.readCut(accountTag: benTag, key: key, from: benStore.base)
        let pendingAfter = notifications.pendingSnapshot()
        let liveAfter = activityKit.liveSnapshot()
        let recordAfter = recordStore.record(for: key)

        await server.release("GET /v1/queue")
        await runner.stop()
        await ben.engine.setActive(false)
        await ana.engine.setActive(false)

        let cutLc = try #require(cutAfter?.cutLc)
        #expect(cutLc > firstInLc)
        let liftedAfterOwnLeave = CountdownOrder.lifted(
            cutLc: cutLc, actions: firstActions, fold: preLeaveFold.orderState.fold
        )
        #expect(liftedAfterOwnLeave == false)
        #expect(pendingAfter.isEmpty)
        #expect(liveAfter.isEmpty)
        #expect(recordAfter == nil)
    }

    /// F6 red pin (a): the runner snapshots account A (stalling inside `captureSnapshot`), the
    /// engine switches to account B and B appends a tap to B's journal bucket, then the old pass
    /// resumes and attempts an orphan sweep from its stale snapshot of A. Because the sweep is
    /// fenced by `(expectedIdentity, expectedSessionEpoch)` and serialized under the journal lock,
    /// B's tap survives intact.
    @Test func f6_staleRunnerSnapshotOrphanSweepDoesNotDeleteNewAccountTap() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-f6a-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let phoneDir = tempDir.appending(path: "phone", directoryHint: .isDirectory)
        let journalDir = tempDir.appending(path: "journal", directoryHint: .isDirectory)
        let phonePair = try await makePerson("ben", server: server, directory: phoneDir)
        let phone = phonePair.device

        let baseNowMs = await phone.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let journal = CountdownIntakeJournal(directory: journalDir)
        await phone.engine.attachCountdownIntakeJournal(journal)
        let facts = EngineCountdownFacts(
            engine: phone.engine, intakeJournal: journal, clock: clock, isForeground: { true }
        )
        let runner = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts, scheduleBoundaryTimer: false
        )
        await phone.engine.attachCountdownEffects(runner)

        let snapA = await facts.snapshot()
        let tagA = try #require(snapA.signedInAccountTag)
        let epochA = snapA.sessionEpoch

        // Stall the runner's first pass inside `captureSnapshot()` AFTER `facts.snapshot()` has
        // captured account A (before `sweepOrphansIfNeeded` runs in `runOnePass`).
        let gate = OneShotGate()
        let (entered, enteredCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        notifications.setBeforeDeliveredHook {
            guard gate.claim() else { return }
            let (relStream, relCont) = AsyncStream<Void>.makeStream()
            enteredCont.yield(relCont)
            enteredCont.finish()
            for await _ in relStream { break }
        }

        let oldPassTask = Task { await runner.runPassAndWait() }
        let releaseRaw = try await awaitBounded("F6a: old pass enters captureSnapshot for A") {
            var iter = entered.makeAsyncIterator()
            return await iter.next()
        }
        notifications.setBeforeDeliveredHook(nil)
        guard let releaseOpt = releaseRaw else {
            oldPassTask.cancel()
            await runner.stop()
            await phone.engine.setActive(false)
            try #require(releaseRaw != nil)
            return
        }
        let releasePass = try #require(releaseOpt)

        // Detach runner during switch so signOut does not wait on the stalled pass loop, then
        // switch the engine from A ("ben") to B ("cy") and append a tap for B.
        await phone.engine.attachCountdownEffects(nil)
        try await phone.engine.signOut()
        let leaving = await phone.engine.leavingTask
        await leaving?.value
        try await phone.signUp(name: "cy", handle: "cy")
        await phone.engine.setActive(true)
        try await eventually("F6a: Cy signed in") {
            let acc = await phone.probe.account
            let conn = await phone.probe.connection
            return acc.isReady && conn == .connected
        }
        let snapB = await facts.snapshot()
        let tagB = try #require(snapB.signedInAccountTag)
        let epochB = snapB.sessionEpoch
        #expect(tagB != tagA)
        #expect(epochB > epochA)

        let tapB = await facts.appendJournalTap(
            accountTag: tagB, key: "k-b-survives", answer: .going,
            momentServerMs: baseNowMs, fromRow: false, postEnd: false,
            unread: false, unreadTarget: nil, tappedWallMs: baseNowMs,
            preallocatedLc: nil, plainReaction: nil,
            expectedOwnership: CountdownOpOwnership(accountTag: tagB, sessionEpoch: epochB)
        )
        let tapBEntry = try #require(tapB)

        // Hold passes ONLY AFTER A's stale pass has finished `captureSnapshot()` AND
        // `sweepOrphansIfNeeded(...)` (via `afterPassCaptureSnapshotHook`, which runs right after
        // the sweep in `runOnePass()`). Exact order:
        //   1. A's pass stalled inside `captureSnapshot()` AFTER `facts.snapshot()` captured
        //      `(tagA, epochA)` and BEFORE `sweepOrphansIfNeeded`.
        //   2. While stalled, the runner was detached, A signed out, B signed up (`tagB`, `epochB`),
        //      and `tapBEntry` was appended to B's journal bucket (`journal.json` holds `tagB`).
        //   3. Releasing `releasePass` runs A's `sweepOrphansIfNeeded(for: .signedIn(tagA),
        //      sessionEpoch: epochA)` unheld:
        //      - Unmutated: `sweepOrphanCountdownJournalBuckets` rejects the stale epoch/identity
        //        (and `journal.lock` fences the retired epoch), so B's bucket and `tapBEntry`
        //        survive and `sweepOrphansIfNeeded` sets `dirty = true`.
        //      - Under the F6a mutation (both fences disabled): the stale A pass calls
        //        `dropOrphanBuckets(keepingAccountTag: tagA, expectedSessionEpoch: nil)` with B's
        //        bucket present and deletes B's bucket and `tapBEntry`.
        //   4. Immediately after `sweepOrphansIfNeeded`, `afterPassCaptureSnapshotHook` calls
        //      `runner.setPassesHeld(true)`, so Step 4's `shouldAbortPass()` aborts before Step 6
        //      (`.drain`) and `runLoop()` exits without starting a fresh pass under B. No
        //      legitimate B drain or tap catch-up runs before the journal check below.
        let postSweepHookRan = CompletionFlag()
        await runner.setAfterPassCaptureSnapshotHook { [weak runner] in
            postSweepHookRan.markFinished()
            await runner?.setPassesHeld(true)
        }

        // Resume the stalled old pass of A: its stale orphan sweep MUST be rejected and B's tap
        // MUST survive intact in the journal.
        releasePass.yield()
        releasePass.finish()
        let oldPassDone = try await awaitBounded("F6a: old pass finishes after release") {
            await oldPassTask.value
        }
        await runner.setAfterPassCaptureSnapshotHook(nil)
        if oldPassDone == nil {
            oldPassTask.cancel()
            await runner.stop()
            await phone.engine.setActive(false)
            try #require(oldPassDone != nil)
            return
        }

        let didRunPostSweepHook = postSweepHookRan.isFinished()
        let passesAfterOldPass = await runner.debugPassesRunCount
        let hasBucketB = try await journal.hasAccountBucket(for: tagB)
        let entriesB = try await journal.entries(for: tagB)
        let hasEntryB = entriesB.contains { $0.lc == tapBEntry.lc }
        #expect(didRunPostSweepHook == true)
        #expect(passesAfterOldPass == 1)
        #expect(hasBucketB == true)
        #expect(hasEntryB == true)

        await runner.stop()
        await phone.engine.setActive(false)
    }

    /// F6 red pin (b): a Keychain read failure for `.countdownTagKey` while signed in produces
    /// `.unavailable` (distinct from confirmed `.signedOut`) and sweeps NOTHING on either
    /// `MessagesEngine.boot()` or `CountdownEffectsRunner.handleLaunch()` / `runPassAndWait()`.
    @Test func f6_unavailableKeychainTagReadNeverSweepsOrphanBuckets() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-f6b-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let journalDir = tempDir.appending(path: "journal", directoryHint: .isDirectory)
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ben = benPair.device

        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, ensuringIn: benPair.secrets))
        let baseNowMs = await ben.engine.serverNowMs

        let journal = CountdownIntakeJournal(directory: journalDir)
        let seeded = try await journal.appendTap(
            accountTag: benTag, key: "k-ben-keep", answer: .going,
            momentServerMs: baseNowMs, tappedWallMs: baseNowMs
        )
        await ben.engine.setActive(false)

        // Simulate Keychain read failure for `.countdownTagKey` on relaunch.
        benPair.secrets.refusesRead = { $0 == .countdownTagKey }

        let ben2 = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: benPair.secrets,
            directory: benDir, sleep: CountdownEngineTests.fastSleep
        )
        let journal2 = CountdownIntakeJournal(directory: journalDir)
        await ben2.engine.attachCountdownIntakeJournal(journal2)
        await ben2.engine.boot()

        let hasAfterBoot = try await journal2.hasAccountBucket(for: benTag)
        let entriesAfterBoot = try await journal2.entries(for: benTag)
        #expect(hasAfterBoot == true)
        #expect(entriesAfterBoot.count == 1)

        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let facts2 = EngineCountdownFacts(
            engine: ben2.engine, intakeJournal: journal2, clock: clock,
            ensureTagSecret: false, isForeground: { true }
        )
        let snapUnavailable = await facts2.snapshot()
        #expect(snapUnavailable.signedInAccountTag == nil)
        #expect(snapUnavailable.accountIdentity == .unavailable)

        let runner2 = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts2, scheduleBoundaryTimer: false
        )
        await runner2.handleLaunch()
        let launchIdle = try await awaitBounded("F6b: runner launch settles while tag unavailable") {
            await runner2.waitUntilIdle()
        }
        try #require(launchIdle != nil)
        let passIdle = try await awaitBounded("F6b: runner pass settles while tag unavailable") {
            await runner2.runPassAndWait()
        }
        try #require(passIdle != nil)

        benPair.secrets.refusesRead = nil
        let hasAfterRunner = try await journal2.hasAccountBucket(for: benTag)
        let entriesAfterRunner = try await journal2.entries(for: benTag)
        try #require(entriesAfterRunner.count == 1)
        #expect(hasAfterRunner == true)
        #expect(entriesAfterRunner[0].lc == seeded.lc)

        await runner2.stop()
        await ben2.engine.setActive(false)
    }

    /// F7 red pin: a journal append is stalled AFTER the runner's ownership check and right BEFORE
    /// `journal.lock` (`EngineCountdownFacts.setBeforeJournalAppendHook`); sign-out completes
    /// (marking taps lost and dropping bucket A); the stalled append resumes and is rejected inside
    /// `journal.lock` by the retired ownership fence. Afterwards no bucket for A exists and nothing
    /// is sent.
    @Test func f7_stalledAppendBeforeJournalLockIsRejectedAfterSignOut() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-f7-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let journalDir = tempDir.appending(path: "journal", directoryHint: .isDirectory)
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])

        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let journal = CountdownIntakeJournal(directory: journalDir)
        await ben.engine.attachCountdownIntakeJournal(journal)
        let facts = EngineCountdownFacts(
            engine: ben.engine, intakeJournal: journal, clock: clock, isForeground: { true }
        )
        let runner = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts, scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(runner)

        let id = await sendCountdown(ana, "Fence pin", seconds: 600, in: group)
        try await eventually("F7: countdown reaches Ben") {
            let item = await countdown(ben, id, in: group)
            return item?.phase == .running
        }
        let cdRaw = await countdown(ben, id, in: group)
        let cd = try #require(cdRaw)
        let key = cd.key
        let snapBefore = await facts.snapshot()
        let benTag = try #require(snapBefore.signedInAccountTag)
        let postedBefore = await server.postedBundleClientIDs.count

        // Stall Ben's In append AFTER the runner's ownership check, right BEFORE `journal.lock`.
        let gate = OneShotGate()
        let (entered, enteredCont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        facts.setBeforeJournalAppendHook { _, _ in
            guard gate.claim() else { return }
            let (relStream, relCont) = AsyncStream<Void>.makeStream()
            enteredCont.yield(relCont)
            enteredCont.finish()
            for await _ in relStream { break }
        }

        let tapTask = Task { await runner.handleAnswer(.going, for: key, fromRow: false) }
        let releaseRaw = try await awaitBounded("F7: tap enters beforeJournalAppendHook") {
            var iter = entered.makeAsyncIterator()
            return await iter.next()
        }
        facts.setBeforeJournalAppendHook(nil)
        guard let releaseOpt = releaseRaw else {
            tapTask.cancel()
            await runner.stop()
            await ben.engine.setActive(false)
            await ana.engine.setActive(false)
            try #require(releaseRaw != nil)
            return
        }
        let releaseAppend = try #require(releaseOpt)

        // Complete sign-out while the append is stalled right before `journal.lock`.
        try await ben.engine.signOut()
        let leaving = await ben.engine.leavingTask
        await leaving?.value
        let signOutDone = try await awaitBounded("F7: sign-out completes while append stalled") {
            await ben.engine.waitForCountdownSignOut()
            await runner.waitUntilIdle()
        }
        if signOutDone == nil {
            releaseAppend.yield(); releaseAppend.finish()
            tapTask.cancel()
            await runner.stop()
            await ben.engine.setActive(false)
            await ana.engine.setActive(false)
            try #require(signOutDone != nil)
            return
        }

        // Release the stalled append: `journal.lock` MUST reject the retired ownership generation.
        releaseAppend.yield()
        releaseAppend.finish()
        let tapDone = try await awaitBounded("F7: stalled tapTask finishes") {
            await tapTask.value
        }
        try #require(tapDone != nil)
        let settledAfter = try await awaitBounded("F7: runner settles after release") {
            await runner.waitUntilSettled()
        }
        try #require(settledAfter != nil)

        let hasBucketA = try await journal.hasAccountBucket(for: benTag)
        let entriesA = try await journal.entries(for: benTag)
        let allTags = try await journal.accountTags()
        let containsBenTag = allTags.contains(benTag)
        let postedAfter = await server.postedBundleClientIDs.count
        let anaFinal = await countdown(ana, id, in: group)

        #expect(hasBucketA == false)
        #expect(entriesA.isEmpty)
        #expect(containsBenTag == false)
        #expect(postedAfter == postedBefore)
        #expect(anaFinal?.answers.isEmpty == true)

        await runner.stop()
        await ben.engine.setActive(false)
        await ana.engine.setActive(false)
    }

    /// F11 red pin: an In waits in the journal for its post-tap read (`GET /v1/queue` held), then
    /// a plain emoji reaction (`ben.engine.react(emoji: "❤️", ...)`) follows. Both queue in order
    /// behind the post-tap read gate: nothing posts early, the server receives the In FIRST and
    /// the plain `"❤️"` reaction SECOND, and the final selection matches the model (`myAnswer == nil`,
    /// emoji `"❤️"`).
    @Test func f11_plainReactionFollowsJournalOrderAndPostTapReadBehindIn() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-f11-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let journalDir = tempDir.appending(path: "journal", directoryHint: .isDirectory)
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])

        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let journal = CountdownIntakeJournal(directory: journalDir)
        await ben.engine.attachCountdownIntakeJournal(journal)
        let facts = EngineCountdownFacts(
            engine: ben.engine, intakeJournal: journal, clock: clock,
            tapReadTimeoutSeconds: 10, isForeground: { true }
        )
        let runner = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts, scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(runner)

        let id = await sendCountdown(ana, "Plain order pin", seconds: 600, in: group)
        try await eventually("F11: countdown reaches Ben") {
            let item = await countdown(ben, id, in: group)
            return item?.phase == .running
        }
        let cdRaw = await countdown(ben, id, in: group)
        let cd = try #require(cdRaw)
        let key = cd.key
        let snapBefore = await facts.snapshot()
        let benTag = try #require(snapBefore.signedInAccountTag)
        let benStoreOpt = await ben.engine.store
        let benStore = try #require(benStoreOpt)

        let postedBefore = await server.postedBundleClientIDs.count

        // Hold GET /v1/queue for Ben so In enters the journal and waits for its post-tap read.
        await server.hold("GET /v1/queue", of: "ben")
        do {
            await runner.handleAnswer(.going, for: key, fromRow: false)
            try await eventually("F11: In is waiting in journal behind held GET /v1/queue") {
                let waiting = await server.waitingCount("GET /v1/queue")
                let entries = (try? await journal.entries(for: benTag)) ?? []
                return waiting >= 1 && entries.count == 1
            }

            // While In is waiting in the journal for its post-tap read, send a plain reaction "❤️".
            try await ben.engine.react(emoji: "❤️", messageID: id, conversationID: group)

            // Both taps MUST be ordered in the journal (In then ❤️), NOTHING posted to the server yet,
            // and selection reflects the newest tap (myAnswer == nil).
            let journalWhileHeld = try await journal.entries(for: benTag)
            try #require(journalWhileHeld.count == 2)
            #expect(journalWhileHeld[0].lc < journalWhileHeld[1].lc)
            if case .tap(let firstTap) = journalWhileHeld[0].kind {
                #expect(firstTap.answer == .going)
                #expect(firstTap.plainReaction == nil)
            } else {
                Issue.record("Expected first journal entry to be .tap(.going)")
            }
            if case .tap(let secondTap) = journalWhileHeld[1].kind {
                #expect(secondTap.answer == .none)
                #expect(secondTap.plainReaction == CountdownPlainReactionPayload(emoji: "❤️", remove: false))
            } else {
                Issue.record("Expected second journal entry to be .tap(.none) with plainReaction ❤️")
            }
            let postedWhileHeld = await server.postedBundleClientIDs.count
            #expect(postedWhileHeld == postedBefore)
            let benSelWhileHeld = await countdown(ben, id, in: group)?.myAnswer
            #expect(benSelWhileHeld == nil)
        } catch {
            await server.release("GET /v1/queue")
            await runner.stop()
            await ben.engine.setActive(false)
            await ana.engine.setActive(false)
            throw error
        }

        // Release GET /v1/queue so In and ❤️ drain and dispatch in strict lc order.
        await server.release("GET /v1/queue")
        let settled = try await awaitBounded("F11: runner settles after releasing queue") {
            await runner.waitUntilSettled()
        }
        if settled == nil {
            await runner.stop()
            await ben.engine.setActive(false)
            await ana.engine.setActive(false)
            try #require(settled != nil)
            return
        }

        // Wait until both actions have been posted to the server and settled.
        try await eventually("F11: both In and plain reaction sent and landed") {
            let stored = (try? await benStore.read { db in
                try CountdownActionStore.readStoredActions(accountTag: benTag, key: key, in: db)
            }) ?? []
            guard stored.count == 2 else { return false }
            let posted = await server.postedBundleClientIDs
            let has0 = posted.contains(stored[0].clientID)
            let has1 = posted.contains(stored[1].clientID)
            guard has0 && has1 else { return false }
            let anaCd = await countdown(ana, id, in: group)
            let benCd = await countdown(ben, id, in: group)
            return anaCd?.answers.isEmpty == true && benCd?.myAnswer == nil
        }

        let storedActions = try await benStore.read { db in
            try CountdownActionStore.readStoredActions(accountTag: benTag, key: key, in: db)
        }
        try #require(storedActions.count == 2)
        #expect(storedActions[0].action.value == .going)
        #expect(storedActions[1].action.value == .none)
        #expect(storedActions[0].action.lc < storedActions[1].action.lc)

        let postedIDs = await server.postedBundleClientIDs
        let inPostedIdx = try #require(postedIDs.firstIndex(of: storedActions[0].clientID))
        let plainPostedIdx = try #require(postedIDs.firstIndex(of: storedActions[1].clientID))
        // Server received In FIRST, then plain reaction "❤️" SECOND.
        #expect(inPostedIdx < plainPostedIdx)

        // Final selection and stored reaction emoji match the model.
        let benFinal = await countdown(ben, id, in: group)
        let anaFinal = await countdown(ana, id, in: group)
        #expect(benFinal?.myAnswer == nil)
        #expect(anaFinal?.answers.isEmpty == true)
        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let groupUUID = try #require(ID16(uuidString: group))
        let benReactionEmoji: String? = try await benStore.read { db in
            guard let ref = try MessagesEngine.messageRef(id, conversation: groupUUID, in: db) else { return nil }
            let me = try db.contactID(benAccountID, nowMs: baseNowMs)
            return try String.fetchOne(db, sql: "SELECT emoji FROM reaction WHERE message_id = ? AND reactor_id = ?", arguments: [ref.rowID, me])
        }
        #expect(benReactionEmoji == "❤️")

        await runner.stop()
        await ben.engine.setActive(false)
        await ana.engine.setActive(false)
    }

    /// Lead ruling pin (account switch): account A has 2 delivered countdown notifications tagged
    /// with A (`CountdownNotifications.accountTagKey`) and 1 non-countdown row (plus 1 countdown
    /// row tagged for another account); the app switches from A to B via `confirmAccountSwitch()`;
    /// A's 2 countdown rows are removed through `NotificationCenterLike`, while the non-countdown
    /// row and the other account's row stay intact.
    @Test func accountSwitchRemovesOldAccountDeliveredCountdownRowsOnly() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-switch-rows-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let phoneDir = tempDir.appending(path: "phone", directoryHint: .isDirectory)
        let journalDir = tempDir.appending(path: "journal", directoryHint: .isDirectory)
        let phonePair = try await makePerson("ben", server: server, directory: phoneDir)
        let phone = phonePair.device

        let baseNowMs = await phone.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let journal = CountdownIntakeJournal(directory: journalDir)
        await phone.engine.attachCountdownIntakeJournal(journal)
        let facts = EngineCountdownFacts(
            engine: phone.engine, intakeJournal: journal, clock: clock, isForeground: { true }
        )
        let runner = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts, scheduleBoundaryTimer: false
        )
        await phone.engine.attachCountdownEffects(runner)

        let snapA = await facts.snapshot()
        let tagA = try #require(snapA.signedInAccountTag)
        let otherAccountTag = "otherAccountTag"

        // Seed 2 delivered countdown rows tagged A, 1 non-countdown row, and 1 other-account row.
        notifications.seedDeliveredCountdownNotification(id: "cd-a-1", accountTag: tagA)
        notifications.seedDeliveredCountdownNotification(id: "cd-a-2", accountTag: tagA)
        notifications.seedDeliveredNotification(id: "non-cd-1", userInfo: [NotificationChoices.conversationKey: "c1"])
        notifications.seedDeliveredCountdownNotification(id: "cd-other-1", accountTag: otherAccountTag)

        // Switch from account A ("ben") to account B ("cy") through the engine's account-switch flow.
        var switchError: MessagesError?
        do {
            try await phone.engine.signInForDevelopment(name: "cy")
        } catch let error as MessagesError {
            switchError = error
        }
        #expect(switchError == .differentAccount)

        let switched = try await awaitBounded("account switch confirms and cleans delivered countdown rows") {
            try await phone.engine.confirmAccountSwitch()
            await runner.waitUntilIdle()
        }
        if switched == nil {
            await runner.stop()
            await phone.engine.setActive(false)
            try #require(switched != nil)
            return
        }

        try await phone.engine.setHandle("cy")
        try await eventually("account B ready after switch") {
            let acc = await phone.probe.account
            return acc.isReady
        }
        let snapB = await facts.snapshot()
        let tagB = try #require(snapB.signedInAccountTag)
        #expect(tagB != tagA)

        let remainingIDs = notifications.deliveredUserNotificationsSnapshot().map { $0.id }
        let removedIDs = notifications.removedDeliveredIdentifiers
        let removedCdA1 = removedIDs.contains("cd-a-1")
        let removedCdA2 = removedIDs.contains("cd-a-2")
        let removedNonCd = removedIDs.contains("non-cd-1")
        let removedOther = removedIDs.contains("cd-other-1")
        #expect(remainingIDs == ["non-cd-1", "cd-other-1"])
        #expect(removedCdA1 == true)
        #expect(removedCdA2 == true)
        #expect(removedNonCd == false)
        #expect(removedOther == false)

        await runner.stop()
        await phone.engine.setActive(false)
    }

    /// Lead ruling pin (sign-out): account A has 2 delivered countdown notifications tagged with A
    /// (`CountdownNotifications.accountTagKey`) and 1 non-countdown row (plus 1 countdown row
    /// tagged for another account); on sign-out, A's 2 countdown rows are removed through
    /// `NotificationCenterLike`, while the non-countdown row and the other account's row stay.
    @Test func signOutRemovesOldAccountDeliveredCountdownRowsOnly() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-signout-rows-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let phoneDir = tempDir.appending(path: "phone", directoryHint: .isDirectory)
        let journalDir = tempDir.appending(path: "journal", directoryHint: .isDirectory)
        let phonePair = try await makePerson("ben", server: server, directory: phoneDir)
        let phone = phonePair.device

        let baseNowMs = await phone.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let journal = CountdownIntakeJournal(directory: journalDir)
        await phone.engine.attachCountdownIntakeJournal(journal)
        let facts = EngineCountdownFacts(
            engine: phone.engine, intakeJournal: journal, clock: clock, isForeground: { true }
        )
        let runner = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts, scheduleBoundaryTimer: false
        )
        await phone.engine.attachCountdownEffects(runner)

        let snapA = await facts.snapshot()
        let tagA = try #require(snapA.signedInAccountTag)
        let otherAccountTag = "otherAccountTag"

        // Seed 2 delivered countdown rows tagged A, 1 non-countdown row, and 1 other-account row.
        notifications.seedDeliveredCountdownNotification(id: "cd-a-1", accountTag: tagA)
        notifications.seedDeliveredCountdownNotification(id: "cd-a-2", accountTag: tagA)
        notifications.seedDeliveredNotification(id: "non-cd-1", userInfo: [NotificationChoices.conversationKey: "c1"])
        notifications.seedDeliveredCountdownNotification(id: "cd-other-1", accountTag: otherAccountTag)

        let signedOut = try await awaitBounded("sign-out completes and cleans delivered countdown rows") {
            try await phone.engine.signOut()
            let leaving = await phone.engine.leavingTask
            await leaving?.value
            await phone.engine.waitForCountdownSignOut()
            await runner.waitUntilIdle()
        }
        if signedOut == nil {
            await runner.stop()
            await phone.engine.setActive(false)
            try #require(signedOut != nil)
            return
        }

        let remainingIDs = notifications.deliveredUserNotificationsSnapshot().map { $0.id }
        let removedIDs = notifications.removedDeliveredIdentifiers
        let removedCdA1 = removedIDs.contains("cd-a-1")
        let removedCdA2 = removedIDs.contains("cd-a-2")
        let removedNonCd = removedIDs.contains("non-cd-1")
        let removedOther = removedIDs.contains("cd-other-1")
        #expect(remainingIDs == ["non-cd-1", "cd-other-1"])
        #expect(removedCdA1 == true)
        #expect(removedCdA2 == true)
        #expect(removedNonCd == false)
        #expect(removedOther == false)

        await runner.stop()
        await phone.engine.setActive(false)
    }

    // MARK: Idle-Account Zero-Cost Pins

    /// Pin (a): with `.countdownTagKey` present and no countdown on either account, Ana sends Ben
    /// 20 ordinary messages through the real engine. Zero runner passes run on Ana or Ben, and
    /// neither intake journal file is ever opened. Then Ana sends a countdown: Ben's runner runs
    /// at least one pass and Ben's countdown reminder appears as it does today.
    /// Mutation: remove the `if !countdownWorkLive, !event.isStopEvent { return }` guard in
    /// `MessagesEngine.enqueueCountdownEffect(_:)`.
    @Test func countdownIdleAccountRunsNoPassesForOrdinaryMessages() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-idle-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaDir = tempDir.appending(path: "ana", directoryHint: .isDirectory)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let anaJournalDir = tempDir.appending(path: "ana-journal", directoryHint: .isDirectory)
        let benJournalDir = tempDir.appending(path: "ben-journal", directoryHint: .isDirectory)

        let anaPair = try await makePerson("ana", server: server, directory: anaDir)
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ana = anaPair.device, ben = benPair.device

        // Confirm `.countdownTagKey` is already present on both accounts.
        let anaTagSecret = try anaPair.secrets.read(.countdownTagKey)
        let benTagSecret = try benPair.secrets.read(.countdownTagKey)
        #expect(anaTagSecret != nil)
        #expect(benTagSecret != nil)
        let anaAccountStr = await ana.accountID
        let benAccountStr = await ben.accountID
        let anaAccountID = try #require(ID16(uuidString: anaAccountStr))
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let anaTag = try #require(CountdownAccountTag.make(account: anaAccountID, readingFrom: anaPair.secrets))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, readingFrom: benPair.secrets))
        #expect(!anaTag.isEmpty)
        #expect(!benTag.isEmpty)

        let anaJournal = CountdownIntakeJournal(directory: anaJournalDir)
        let benJournal = CountdownIntakeJournal(directory: benJournalDir)
        await ana.engine.attachCountdownIntakeJournal(anaJournal)
        await ben.engine.attachCountdownIntakeJournal(benJournal)

        let baseNowMs = await ben.engine.serverNowMs
        let anaClock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let benClock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let anaNotifications = FakeNotificationCenter(clock: anaClock)
        let benNotifications = FakeNotificationCenter(clock: benClock)
        let anaRecordStore = FakeRecordStore()
        let benRecordStore = FakeRecordStore()
        let anaActivityKit = FakeActivityKit(clock: anaClock, recordStore: anaRecordStore)
        let benActivityKit = FakeActivityKit(clock: benClock, recordStore: benRecordStore)
        let anaFacts = EngineCountdownFacts(
            engine: ana.engine, intakeJournal: anaJournal,
            clock: anaClock, isForeground: { true }
        )
        let benFacts = EngineCountdownFacts(
            engine: ben.engine, intakeJournal: benJournal,
            clock: benClock, isForeground: { true }
        )
        let anaRunner = CountdownEffectsRunner(
            notifications: anaNotifications, activityKit: anaActivityKit, recordStore: anaRecordStore,
            clock: anaClock, lock: CountdownEffectLock(), facts: anaFacts, scheduleBoundaryTimer: false
        )
        let benRunner = CountdownEffectsRunner(
            notifications: benNotifications, activityKit: benActivityKit, recordStore: benRecordStore,
            clock: benClock, lock: CountdownEffectLock(), facts: benFacts, scheduleBoundaryTimer: false
        )
        await ana.engine.attachCountdownEffects(anaRunner)
        await ben.engine.attachCountdownEffects(benRunner)

        // Passive lifecycle triggers while idle must also do zero work and never open the journal.
        await anaRunner.handleLaunch()
        await benRunner.handleLaunch()
        await anaRunner.handleForeground()
        await benRunner.handleForeground()
        await anaRunner.handleTimeChange()
        await benRunner.handleTimeChange()

        let group = try await makeGroup(of: ana, with: [ben])

        // Ana sends Ben 20 ordinary messages through the real engine.
        for i in 1...20 {
            let msgNow = await ana.engine.nowMs
            let msgID = Identifiers.makeClientID(nowMs: msgNow + UInt64(i)).uuidString
            await ana.engine.send(
                OutgoingMessage(text: "Ordinary message \(i)"),
                id: msgID,
                sentAt: Date(),
                conversationID: group
            )
        }
        try await eventually("all 20 ordinary messages reach Ben") {
            let items = await ben.engine.messages(conversationID: group, limit: 50).items
            let count = items.filter { ($0.text ?? "").hasPrefix("Ordinary message ") }.count
            return count == 20
        }
        try await eventually("Ana's outbox finishes sending all 20 ordinary messages") {
            let storeOpt = await ana.engine.store
            guard let store = storeOpt else { return false }
            let pendingOpt = try? await store.read { db in
                try db.int("SELECT count(*) FROM outbox WHERE kind = 0") ?? 0
            }
            let pending = pendingOpt ?? 1
            return pending == 0
        }

        let anaDeliveryIdle = await ana.engine.countdownDeliveryTask
        await anaDeliveryIdle?.value
        let benDeliveryIdle = await ben.engine.countdownDeliveryTask
        await benDeliveryIdle?.value
        await anaRunner.waitUntilSettled()
        await benRunner.waitUntilSettled()

        let anaPassesIdle = await anaRunner.debugPassesRunCount
        let benPassesIdle = await benRunner.debugPassesRunCount
        let anaJournalAccessIdle = anaJournal.debugFileAccessCount
        let benJournalAccessIdle = benJournal.debugFileAccessCount
        let anaLiveIdle = await ana.engine.countdownWorkLive
        let benLiveIdle = await ben.engine.countdownWorkLive

        #expect(anaPassesIdle == 0)
        #expect(benPassesIdle == 0)
        #expect(anaJournalAccessIdle == 0)
        #expect(benJournalAccessIdle == 0)
        #expect(anaLiveIdle == false)
        #expect(benLiveIdle == false)
        #expect(anaJournal.hasJournalFileOnDisk == false)
        #expect(benJournal.hasJournalFileOnDisk == false)

        // Now Ana sends a countdown message: Ben's runner wakes and runs at least one pass, and
        // Ben's countdown reminder appears as it does today.
        let cdID = await sendCountdown(ana, "Dinner", seconds: 600, in: group)
        try await eventually("countdown reaches Ben and Ben's runner runs a pass") {
            let item = await countdown(ben, cdID, in: group)
            let passes = await benRunner.debugPassesRunCount
            return item?.phase == .running && passes >= 1
        }
        let benCdRaw = await countdown(ben, cdID, in: group)
        let benCd = try #require(benCdRaw)
        let benLiveAfter = await ben.engine.countdownWorkLive
        let benPassesAfterArrive = await benRunner.debugPassesRunCount
        let anaLiveAfter = await ana.engine.countdownWorkLive
        #expect(benLiveAfter == true)
        #expect(benPassesAfterArrive >= 1)
        #expect(anaLiveAfter == true)

        try await eventually("Ana's sender reminder arms") {
            let pending = anaNotifications.pendingSnapshot()
            return pending.count == 1
        }

        await benRunner.handleAnswer(.going, for: benCd.key, fromRow: false)
        await benRunner.waitUntilSettled()

        let expectedBenRemID = CountdownNotifications.reminderID(accountTag: benTag, key: benCd.key)
        let benPending = benNotifications.pendingSnapshot()
        try #require(benPending.count == 1)
        #expect(benPending[0].id == expectedBenRemID)
        #expect(benPending[0].accountTag == benTag)
        #expect(benPending[0].key == benCd.key)
        #expect(benPending[0].body == "ana: Dinner")

        await anaRunner.stop()
        await benRunner.stop()
        await ana.engine.setActive(false)
        await ben.engine.setActive(false)
    }

    /// Pin (b): signing out while the account is idle (`countdownWorkLive == false`) still runs
    /// the full countdown sign-out cleanup, removing any stale pending/delivered countdown rows,
    /// live cards, App Group records, and durable sign-out intent while keeping non-countdown and
    /// other-account rows intact.
    /// Mutation: drop stop events too when `!countdownWorkLive` in `enqueueCountdownEffect(_:)`
    /// (changing `if !countdownWorkLive, !event.isStopEvent { return }` to `if !countdownWorkLive { return }`).
    @Test func countdownSignOutWhileIdleStillRunsCleanup() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-idle-signout-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let journalDir = tempDir.appending(path: "journal", directoryHint: .isDirectory)
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ben = benPair.device

        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, readingFrom: benPair.secrets))
        #expect(!benTag.isEmpty)

        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let journal = CountdownIntakeJournal(directory: journalDir)
        let effectsStore = ben.engine.countdownEffectsStore
        await ben.engine.attachCountdownIntakeJournal(journal)
        let facts = EngineCountdownFacts(
            engine: ben.engine, intakeJournal: journal,
            clock: clock, isForeground: { true }
        )
        let runner = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts, scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(runner)

        let liveBefore = await ben.engine.countdownWorkLive
        let passesBefore = await runner.debugPassesRunCount
        #expect(liveBefore == false)
        #expect(passesBefore == 0)

        // Seed stale OS/App Group artifacts for Ben while keeping `countdownWorkLive == false`.
        let staleKey = "k-idle-signout"
        let staleRemID = CountdownEffects.reminderID(accountTag: benTag, key: staleKey)
        try await notifications.add(CountdownReminderPayload(
            id: staleRemID, key: staleKey, accountTag: benTag,
            fireServerMs: baseNowMs + 600_000, intervalSeconds: 600, redacted: false,
            endServerMs: baseNowMs + 600_000, title: "Ana", subtitle: CountdownWords.now,
            body: "Ana: Stale", isMine: false, conversationID: "c-stale", thread: nil,
            senderAccountID: "ana", seq: 1
        ))
        notifications.seedDeliveredCountdownNotification(id: "cd-ben-idle", accountTag: benTag)
        notifications.seedDeliveredNotification(id: "non-cd-keep", userInfo: [NotificationChoices.conversationKey: "c1"])
        notifications.seedDeliveredCountdownNotification(id: "cd-other-keep", accountTag: "otherAccountTag")
        activityKit.seedCard(CountdownCardSnapshot(
            id: "card-ben-idle", key: staleKey, accountTag: benTag, isPushed: true,
            content: CountdownCardContent(endServerMs: baseNowMs + 600_000, zero: false, stamp: 10),
            appliedStamp: 10, staleWallMs: baseNowMs + 600_000
        ))
        try await recordStore.update { rev, records in
            rev += 1
            records[staleKey] = CountdownRecordContent(
                rev: rev, accountTag: benTag, key: staleKey, conversationID: "c-stale", messageID: "m-stale",
                words: .full, label: "Stale", senderName: "Ana", startServerMs: baseNowMs - 60_000,
                selection: .going, buttons: true, serverMinusWallMs: 0, goingNames: [], isMine: false
            )
        }

        let stillIdleBeforeSignOut = await ben.engine.countdownWorkLive
        #expect(stillIdleBeforeSignOut == false)

        let signedOut = try await awaitBounded("sign-out while idle runs full countdown cleanup") {
            try await ben.engine.signOut()
            let leaving = await ben.engine.leavingTask
            await leaving?.value
            await ben.engine.waitForCountdownSignOut()
            await runner.waitUntilIdle()
        }
        if signedOut == nil {
            await runner.stop()
            await ben.engine.setActive(false)
            try #require(signedOut != nil)
            return
        }

        let passesAfter = await runner.debugPassesRunCount
        let pendingAfter = notifications.pendingSnapshot()
        let liveCardsAfter = activityKit.liveSnapshot()
        let recordsAfter = recordStore.snapshot().records
        let remainingDeliveredIDs = notifications.deliveredUserNotificationsSnapshot().map { $0.id }
        let removedIDs = notifications.removedDeliveredIdentifiers
        let removedBenRow = removedIDs.contains("cd-ben-idle")
        let removedNonCd = removedIDs.contains("non-cd-keep")
        let removedOther = removedIDs.contains("cd-other-keep")
        let openSignOutAfter = await effectsStore.openSignOutAccountTag(preferred: benTag)
        let hasBenEntryAfter = await effectsStore.hasEntry(for: benTag)

        #expect(passesAfter >= 1)
        #expect(pendingAfter.isEmpty)
        #expect(liveCardsAfter.isEmpty)
        #expect(recordsAfter.isEmpty)
        #expect(remainingDeliveredIDs == ["non-cd-keep", "cd-other-keep"])
        #expect(removedBenRow == true)
        #expect(removedNonCd == false)
        #expect(removedOther == false)
        #expect(openSignOutAfter == nil)
        #expect(hasBenEntryAfter == false)

        await runner.stop()
        await ben.engine.setActive(false)
    }

    /// Pin (c): Ben is idle (`countdownWorkLive == false`), with `.countdownTagKey` present and no
    /// countdown. One receive batch, through the real engine and `FakeServer`, delivers Ana's
    /// countdown message and then Cy's In answer reaction to it. Ben's store must keep Cy's answer,
    /// `countdownWorkLive` must flip to `true`, and at least one runner pass must run.
    /// Mutation: put back the `countdownLive` guard around `recordCountdownReaction` in
    /// `MessagesEngine+Apply.swift`.
    @Test func idleBatchWithCountdownAndItsAnswerKeepsTheAnswer() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-idle-batch-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaDir = tempDir.appending(path: "ana", directoryHint: .isDirectory)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let cyDir = tempDir.appending(path: "cy", directoryHint: .isDirectory)
        let benJournalDir = tempDir.appending(path: "ben-journal", directoryHint: .isDirectory)

        let anaPair = try await makePerson("ana", server: server, directory: anaDir)
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let cyPair = try await makePerson("cy", server: server, directory: cyDir)
        let ana = anaPair.device, ben = benPair.device, cy = cyPair.device

        // Confirm `.countdownTagKey` is present on Ben and Ben has no countdown yet.
        let benTagSecret = try benPair.secrets.read(.countdownTagKey)
        #expect(benTagSecret != nil)
        let benAccountStr = await ben.accountID
        let cyAccountStr = await cy.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, readingFrom: benPair.secrets))
        #expect(!benTag.isEmpty)

        let benJournal = CountdownIntakeJournal(directory: benJournalDir)
        await ben.engine.attachCountdownIntakeJournal(benJournal)

        let baseNowMs = await ben.engine.serverNowMs
        let benClock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let benNotifications = FakeNotificationCenter(clock: benClock)
        let benRecordStore = FakeRecordStore()
        let benActivityKit = FakeActivityKit(clock: benClock, recordStore: benRecordStore)
        let benFacts = EngineCountdownFacts(
            engine: ben.engine, intakeJournal: benJournal,
            clock: benClock, isForeground: { true }
        )
        let benRunner = CountdownEffectsRunner(
            notifications: benNotifications, activityKit: benActivityKit, recordStore: benRecordStore,
            clock: benClock, lock: CountdownEffectLock(), facts: benFacts, scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(benRunner)

        let group = try await makeGroup(of: ana, with: [ben, cy])

        // Verify Ben is idle before disconnecting.
        let benLiveIdle = await ben.engine.countdownWorkLive
        let benPassesIdle = await benRunner.debugPassesRunCount
        let benJournalAccessIdle = benJournal.debugFileAccessCount
        #expect(benLiveIdle == false)
        #expect(benPassesIdle == 0)
        #expect(benJournalAccessIdle == 0)

        // Take Ben offline so Ana's countdown and Cy's In reaction accumulate in Ben's queue
        // and arrive in a single receive batch when Ben reconnects.
        await ben.engine.setActive(false)
        try await eventually("Ben disconnects before batch") {
            let conn = await ben.probe.connection
            return conn == .offline
        }

        let cdID = await sendCountdown(ana, "Dinner", seconds: 600, in: group)
        try await eventually("countdown reaches Cy") {
            let item = await countdown(cy, cdID, in: group)
            return item?.phase == .running
        }
        try await cy.engine.answerCountdown(.going, messageID: cdID, conversationID: group)
        try await eventually("Cy's In reaches Ana and both envelopes sit in Ben's queue") {
            let anaCd = await countdown(ana, cdID, in: group)
            let queued = await server.queuedEnvelopes("ben")
            let hasCyAnswer = anaCd?.answers.contains { $0.person.accountID == cyAccountStr && $0.answer == .going } == true
            return hasCyAnswer && queued >= 2
        }

        // Ben is still completely idle while offline.
        let benLiveBeforeReconnect = await ben.engine.countdownWorkLive
        let benPassesBeforeReconnect = await benRunner.debugPassesRunCount
        let benJournalAccessBeforeReconnect = benJournal.debugFileAccessCount
        #expect(benLiveBeforeReconnect == false)
        #expect(benPassesBeforeReconnect == 0)
        #expect(benJournalAccessBeforeReconnect == 0)

        // Reconnect Ben: one GET /v1/queue batch delivers Ana's countdown then Cy's In reaction.
        await ben.engine.setActive(true)
        try await eventually("Ben receives batch with countdown and Cy's answer and runs a pass") {
            let conn = await ben.probe.connection
            let benCd = await countdown(ben, cdID, in: group)
            let passes = await benRunner.debugPassesRunCount
            let live = await ben.engine.countdownWorkLive
            let hasCy = benCd?.answers.contains { $0.person.accountID == cyAccountStr && $0.answer == .going } == true
            return conn == .connected && benCd?.phase == .running && hasCy && live && passes >= 1
        }

        let settled = try await awaitBounded("Ben's delivery and runner settle after batch") {
            let delivery = await ben.engine.countdownDeliveryTask
            await delivery?.value
            await benRunner.waitUntilSettled()
        }
        if settled == nil {
            await benRunner.stop()
            await ben.engine.setActive(false)
            await ana.engine.setActive(false)
            await cy.engine.setActive(false)
            try #require(settled != nil)
            return
        }

        let benCdRaw = await countdown(ben, cdID, in: group)
        let benCd = try #require(benCdRaw)
        let benAnswers = benCd.answers
        try #require(benAnswers.count == 1)
        #expect(benAnswers[0].person.accountID == cyAccountStr)
        #expect(benAnswers[0].answer == .going)

        // Verify SQLite `countdown_event` itself recorded Cy's reaction answer.
        let benStoreOpt = await ben.engine.store
        let benStore = try #require(benStoreOpt)
        let cdClientID = try #require(ID16(uuidString: cdID))
        let storedCyAnswers: [String?] = try await benStore.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT answer FROM countdown_event
                    WHERE account = ? AND target_client = ? AND kind = ?
                    """,
                arguments: [cyAccountStr, cdClientID.bytes, StoredCountdownEvent.reaction.rawValue]
            ).map { $0["answer"] as String? }
        }
        try #require(storedCyAnswers.count == 1)
        #expect(storedCyAnswers[0] == CountdownAnswer.going.rawValue)

        let benLiveAfter = await ben.engine.countdownWorkLive
        let benPassesAfter = await benRunner.debugPassesRunCount
        #expect(benLiveAfter == true)
        #expect(benPassesAfter >= 1)

        await benRunner.stop()
        await ben.engine.setActive(false)
        await ana.engine.setActive(false)
        await cy.engine.setActive(false)
    }

    /// Pin (d): ordinary-to-live tap test. Ben starts idle (`countdownWorkLive == false`, so his
    /// reconnecting `drainQueue()` skips `allocateCountdownLc` and leaves `read_lc == -1`) and
    /// receives Ana's countdown in that drain. Ben taps In *within* the drain that made the account
    /// live. The bounded catch-up read allocates a fresh `read_lc` past the tap and Ben's In answer
    /// is sent and lands on Ana within the bounded wait.
    @Test func ordinaryToLiveTapDuringDrainSendsAnswer() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-idle-tap-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaDir = tempDir.appending(path: "ana", directoryHint: .isDirectory)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let benJournalDir = tempDir.appending(path: "ben-journal", directoryHint: .isDirectory)

        let anaPair = try await makePerson("ana", server: server, directory: anaDir)
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ana = anaPair.device, ben = benPair.device

        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, readingFrom: benPair.secrets))
        #expect(!benTag.isEmpty)

        let benJournal = CountdownIntakeJournal(directory: benJournalDir)
        await ben.engine.attachCountdownIntakeJournal(benJournal)

        let baseNowMs = await ben.engine.serverNowMs
        let benClock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let benNotifications = FakeNotificationCenter(clock: benClock)
        let benRecordStore = FakeRecordStore()
        let benActivityKit = FakeActivityKit(clock: benClock, recordStore: benRecordStore)
        let benFacts = EngineCountdownFacts(
            engine: ben.engine, intakeJournal: benJournal,
            clock: benClock, tapReadTimeoutSeconds: 10, isForeground: { true }
        )
        let benRunner = CountdownEffectsRunner(
            notifications: benNotifications, activityKit: benActivityKit, recordStore: benRecordStore,
            clock: benClock, lock: CountdownEffectLock(), facts: benFacts, scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(benRunner)

        let group = try await makeGroup(of: ana, with: [ben])

        let benStoreOpt = await ben.engine.store
        let benStore = try #require(benStoreOpt)
        try await eventually("Ben acknowledges setup queue rows") {
            let marksOpt = try? await benStore.read { db -> (committed: Int64, acked: Int64)? in
                guard let row = try Row.fetchOne(db, sql: "SELECT queue_committed, queue_acked FROM account WHERE id = 1") else { return nil }
                return (row["queue_committed"], row["queue_acked"])
            }
            guard let marks = marksOpt ?? nil else { return false }
            let queued = await server.queuedEnvelopes("ben")
            return queued == 0 && marks.acked >= marks.committed
        }

        // Confirm Ben starts idle with `read_lc == -1` and zero journal accesses.
        let benLiveIdle = await ben.engine.countdownWorkLive
        let benPassesIdle = await benRunner.debugPassesRunCount
        let benJournalAccessIdle = benJournal.debugFileAccessCount
        let metaIdle = try await CountdownActionStore.readMeta(accountTag: benTag, from: benStore.base)
        #expect(benLiveIdle == false)
        #expect(benPassesIdle == 0)
        #expect(benJournalAccessIdle == 0)
        #expect(metaIdle.readLc == -1)
        #expect(metaIdle.fullReadLc == -1)

        // Disconnect Ben so Ana's countdown arrives in Ben's next idle `drainQueue()`.
        await ben.engine.setActive(false)
        try await eventually("Ben disconnects before countdown") {
            let conn = await ben.probe.connection
            return conn == .offline
        }

        let cdID = await sendCountdown(ana, "Dinner", seconds: 600, in: group)
        try await eventually("Ana's countdown is queued for Ben") {
            let anaCd = await countdown(ana, cdID, in: group)
            let queued = await server.queuedEnvelopes("ben")
            return anaCd?.phase == .running && queued >= 1
        }

        // Hold `POST /v1/queue/ack` for Ben so Ben's idle drain commits Ana's countdown and flips
        // `countdownWorkLive = true` while remaining inside `drainQueue()` (`queueDrains >= 1`).
        var tapLc: Int64 = -1
        await server.hold("POST /v1/queue/ack", of: "ben")
        do {
            await ben.engine.setActive(true)
            try await eventually("Ben is mid-drain after countdown flipped account live") {
                let waitingAck = await server.waitingCount("POST /v1/queue/ack")
                let activeDrains = await ben.engine.queueDrains
                let live = await ben.engine.countdownWorkLive
                let benCd = await countdown(ben, cdID, in: group)
                return waitingAck >= 1 && activeDrains >= 1 && live && benCd?.phase == .running
            }

            // The idle drain skipped `allocateCountdownLc`, so `read_lc` is still `-1`.
            let metaMidDrain = try await CountdownActionStore.readMeta(accountTag: benTag, from: benStore.base)
            #expect(metaMidDrain.readLc == -1)
            let benCdRaw = await countdown(ben, cdID, in: group)
            let benCd = try #require(benCdRaw)

            // Ben taps In *within* the drain that made the account live.
            let accepted = await benRunner.handleAnswer(.going, for: benCd.key, fromRow: false)
            #expect(accepted == true)

            try await eventually("Ben's tap lands in the journal while the initial drain is still open") {
                let entries = (try? await benJournal.entries(for: benTag)) ?? []
                let activeDrains = await ben.engine.queueDrains
                return entries.count == 1 && activeDrains >= 1
            }
            let journalWhileMidDrain = try await benJournal.entries(for: benTag)
            try #require(journalWhileMidDrain.count == 1)
            tapLc = journalWhileMidDrain[0].lc
        } catch {
            await server.release("POST /v1/queue/ack")
            await benRunner.stop()
            await ben.engine.setActive(false)
            await ana.engine.setActive(false)
            throw error
        }

        // Release `POST /v1/queue/ack`: the initial idle drain finishes (leaving `read_lc` untouched)
        // and the tap's bounded catch-up read allocates a fresh `read_lc > tapLc`, drains the tap,
        // and posts Ben's In answer.
        await server.release("POST /v1/queue/ack")

        let tapLcFinal = tapLc
        try await eventually("Ben's In answer is sent via catch-up read and lands on Ana") {
            let entries = (try? await benJournal.entries(for: benTag)) ?? []
            let meta = try? await CountdownActionStore.readMeta(accountTag: benTag, from: benStore.base)
            let anaCd = await countdown(ana, cdID, in: group)
            let benCd = await countdown(ben, cdID, in: group)
            let anaHasBenIn = anaCd?.answers.contains { $0.person.accountID == benAccountStr && $0.answer == .going } == true
            return entries.isEmpty
                && (meta?.readLc ?? -1) > tapLcFinal
                && benCd?.myAnswer == .going
                && anaHasBenIn
        }

        let settled = try await awaitBounded("Ben's runner settles after ordinary-to-live tap") {
            await benRunner.waitUntilSettled()
        }
        if settled == nil {
            await benRunner.stop()
            await ben.engine.setActive(false)
            await ana.engine.setActive(false)
            try #require(settled != nil)
            return
        }

        let metaAfter = try await CountdownActionStore.readMeta(accountTag: benTag, from: benStore.base)
        let journalAfter = try await benJournal.entries(for: benTag)
        let anaCdAfterRaw = await countdown(ana, cdID, in: group)
        let anaCdAfter = try #require(anaCdAfterRaw)
        let anaAnswers = anaCdAfter.answers
        let benCdAfter = await countdown(ben, cdID, in: group)
        let benLiveAfter = await ben.engine.countdownWorkLive
        let benPassesAfter = await benRunner.debugPassesRunCount

        try #require(anaAnswers.count == 1)
        #expect(metaAfter.readLc > tapLc)
        #expect(metaAfter.fullReadLc > tapLc)
        #expect(journalAfter.isEmpty)
        #expect(anaAnswers[0].person.accountID == benAccountStr)
        #expect(anaAnswers[0].answer == .going)
        #expect(benCdAfter?.myAnswer == .going)
        #expect(benLiveAfter == true)
        #expect(benPassesAfter >= 1)

        await benRunner.stop()
        await ben.engine.setActive(false)
        await ana.engine.setActive(false)
    }

    /// F1 red pin: retention maintenance (`pruneExpired` and `raiseProvisionalCutTime`) runs at
    /// launch, on clock sample, and at the scheduled retention expiry boundary; the retention
    /// deadline uses the original tap time (`tapped_at_ms`) even when drained later; and when an
    /// unread action whose countdown never arrives expires, maintenance removes the barrier and
    /// wakes the outbox so a later held answer sends.
    @Test func f1_unreadActionExpiresAtRetentionDeadlineAndUnblocksLaterAnswer() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "plain-cd-f1-retention-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaDir = tempDir.appending(path: "ana", directoryHint: .isDirectory)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let benJournalDir = tempDir.appending(path: "ben-journal", directoryHint: .isDirectory)

        let anaPair = try await makePerson("ana", server: server, directory: anaDir)
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ana = anaPair.device, ben = benPair.device

        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, readingFrom: benPair.secrets))
        let benStoreOpt = await ben.engine.store
        let benStore = try #require(benStoreOpt)

        let benJournal = CountdownIntakeJournal(directory: benJournalDir)
        await ben.engine.attachCountdownIntakeJournal(benJournal)

        let baseNowMs = await ben.engine.serverNowMs
        let benClock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let benNotifications = FakeNotificationCenter(clock: benClock)
        let benRecordStore = FakeRecordStore()
        let benActivityKit = FakeActivityKit(clock: benClock, recordStore: benRecordStore)
        let benFacts = EngineCountdownFacts(
            engine: ben.engine, intakeJournal: benJournal,
            clock: benClock, tapReadTimeoutSeconds: 10, isForeground: { true }
        )
        let benRunner = CountdownEffectsRunner(
            notifications: benNotifications, activityKit: benActivityKit, recordStore: benRecordStore,
            clock: benClock, lock: CountdownEffectLock(), facts: benFacts, scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(benRunner)
        defer {
            Task {
                await benRunner.stop()
                await ben.engine.setActive(false)
                await ana.engine.setActive(false)
            }
        }

        let group = try await makeGroup(of: ana, with: [ben])
        let cdID = await sendCountdown(ana, "Held after unread", seconds: 600, in: group)
        try await eventually("Ben holds Ana's countdown") {
            let phase = await countdown(ben, cdID, in: group)?.phase
            return phase == .running
        }
        let benCdRaw = await countdown(ben, cdID, in: group)
        let benCd = try #require(benCdRaw)

        // Original tap happened 28h29m50s ago (10 seconds before its G12 retention deadline) while
        // the clock was unsampled (`momentServerMs == nil`), for a countdown that never arrives.
        let leadBeforeExpiryMs: UInt64 = 10_000
        let originalTapMs = baseNowMs - CountdownChoices.unreadAndCutRetentionMs + leadBeforeExpiryMs
        let expectedUnreadExpiryMs = originalTapMs + CountdownChoices.unreadAndCutRetentionMs
        let missingKey = "missing-unread-\(UUID().uuidString)"
        let provCutKey = "provisional-cut-\(UUID().uuidString)"

        // Seed a provisional cut (created while unsampled) so retention maintenance must anchor it
        // via `raiseProvisionalCutTime`.
        _ = try await CountdownActionStore.upsertCut(
            accountTag: benTag,
            key: provCutKey,
            cutLc: 1,
            provisionalAtMs: originalTapMs,
            expiresAtMs: expectedUnreadExpiryMs,
            in: benStore.base
        )

        // Append an offline unread tap (`momentServerMs: nil`, `tappedWallMs: originalTapMs`) to
        // Ben's journal and let the runner drain it while `benClock` is at `baseNowMs`.
        let appendedUnread = await benFacts.appendJournalTap(
            accountTag: benTag,
            key: missingKey,
            answer: .going,
            momentServerMs: nil,
            fromRow: false,
            postEnd: false,
            unread: true,
            unreadTarget: CountdownUnreadTarget(
                conversationServerID: group,
                targetClientID: UUID().uuidString,
                targetSenderAccountID: benAccountStr
            ),
            tappedWallMs: originalTapMs,
            preallocatedLc: nil,
            plainReaction: nil,
            expectedOwnership: nil
        )
        let unreadEntry = try #require(appendedUnread)
        _ = try await CountdownActionStore.recordQueueReadCompletion(
            accountTag: benTag, readLc: unreadEntry.lc + 1, reachedHead: true, in: benStore.base
        )

        await benRunner.runPassAndWait()

        // Original tap timestamp (`originalTapMs`) must govern `tapped_at_ms` and `expires_at_ms`
        // (NOT the drain-time `baseNowMs`), and the provisional cut must have been anchored.
        let unreadStored = try await benStore.read { db in
            try CountdownActionStore.readStoredActions(accountTag: benTag, key: missingKey, in: db)
        }
        try #require(unreadStored.count == 1)
        #expect(unreadStored[0].action.unread == true)
        #expect(unreadStored[0].tappedAtMs == originalTapMs)
        #expect(unreadStored[0].expiresAtMs == expectedUnreadExpiryMs)

        let refreshedCut = try await CountdownActionStore.readCut(accountTag: benTag, key: provCutKey, from: benStore.base)
        #expect(refreshedCut?.provisionalAtMs == nil)
        #expect(refreshedCut?.expiresAtMs == baseNowMs + CountdownChoices.unreadAndCutRetentionMs)

        // Runner's boundary scheduling must pick up the unread action's retention expiry boundary.
        let scheduledBeforeExpiry = await benRunner.scheduledBoundaryServerMs
        #expect(scheduledBeforeExpiry == expectedUnreadExpiryMs)

        // Ben answers the real held countdown (`cdID`) at a higher `lc`: it must stay blocked
        // behind the unread barrier while before `expectedUnreadExpiryMs`.
        let acceptedLater = await benRunner.handleAnswer(.going, for: benCd.key, fromRow: false)
        #expect(acceptedLater == true)
        await benRunner.waitUntilSettled()

        let heldActionsBlocked = try await benStore.read { db in
            try CountdownActionStore.readStoredActions(accountTag: benTag, key: benCd.key, in: db)
        }
        try #require(heldActionsBlocked.count == 1)
        let laterAction = heldActionsBlocked[0]
        #expect(laterAction.action.lc > unreadStored[0].action.lc)
        #expect(laterAction.action.sentState == .queued)
        // Negative-check pause: give the outbox a beat to prove the later action stays blocked behind the unread barrier (slow load only makes it pass).
        try await Task.sleep(for: .milliseconds(120))
        let postedWhileBlocked = await server.postedBundleClientIDs
        #expect(!postedWhileBlocked.contains(laterAction.clientID))

        // Advance sampled server time to the retention expiry boundary and fire `handleBoundary()`:
        // maintenance prunes the expired unread barrier, wakes the outbox, and the later answer sends.
        benClock.advanceServer(byMs: leadBeforeExpiryMs)
        await benRunner.handleBoundary()
        await benRunner.waitUntilSettled()

        let unreadAfterExpiry = try await benStore.read { db in
            try CountdownActionStore.readStoredActions(accountTag: benTag, key: missingKey, in: db)
        }
        #expect(unreadAfterExpiry.isEmpty)

        try await eventually("later held answer dispatches and lands on Ana after unread barrier expires") {
            let states = (try? await benStore.read { db in
                try CountdownActionStore.readStoredActions(accountTag: benTag, key: benCd.key, in: db)
            }) ?? []
            guard states.count == 1 else { return false }
            let sent: Bool
            if case .sent(let seq) = states[0].action.sentState { sent = seq > 0 } else { sent = false }
            let anaCd = await countdown(ana, cdID, in: group)
            let anaHasBenIn = anaCd?.answers.contains { $0.person.accountID == benAccountStr && $0.answer == .going } == true
            return sent && anaHasBenIn
        }
        let postedAfterExpiry = await server.postedBundleClientIDs
        #expect(postedAfterExpiry.contains(laterAction.clientID))

        await benRunner.stop()
        await ben.engine.setActive(false)
        await ana.engine.setActive(false)
    }

    /// F3 cross-platform pin: a cold background engine that was NEVER active (`active == false`,
    /// `outboxTask == nil`, fresh unsampled `ServerTime`) answering In via `CountdownEffectsRunner`
    /// waits for bounded intake + drain (`waitUntilSettled(within:)`) and then sends via
    /// `sendDueNow(within:)` under `CountdownChoices.notificationAnswerBudgetSeconds`, POSTing the
    /// bundle before the handler sequence returns.
    @Test func f3_coldNeverActiveEngineDrainsAndPostsAnswerUnderSharedBudget() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "plain-cd-f3-cold-engine-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaDir = tempDir.appending(path: "ana", directoryHint: .isDirectory)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let benJournalDir = tempDir.appending(path: "ben-journal", directoryHint: .isDirectory)

        let anaPair = try await makePerson("ana", server: server, directory: anaDir)
        let benWarmPair = try await makePerson("ben", server: server, directory: benDir)
        let ana = anaPair.device, benWarm = benWarmPair.device

        let benAccountStr = await benWarm.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, readingFrom: benWarmPair.secrets))
        let group = try await makeGroup(of: ana, with: [benWarm])
        let cdID = await sendCountdown(ana, "Cold engine F3", seconds: 600, in: group)
        try await eventually("warm Ben receives countdown") {
            let phase = await countdown(benWarm, cdID, in: group)?.phase
            return phase == .running
        }
        let benCdRaw = await countdown(benWarm, cdID, in: group)
        let benCd = try #require(benCdRaw)
        let baseNowMs = await benWarm.engine.serverNowMs

        try await benWarm.engine.closeForTest()
        await benWarm.engine.closeStore()

        let coldServerTime = ServerTime()
        let coldConfig = MessagesEngineConfiguration(
            server: .dev,
            baseURL: Pair.base,
            directory: benDir,
            clientHeader: "ios/1/1",
            secrets: benWarmPair.secrets,
            transport: server,
            shared: nil,
            trustNotification: nil,
            devAuthSecret: "x",
            sleep: CountdownEngineTests.fastSleep,
            countdownJournalDirectory: benJournalDir,
            serverTime: coldServerTime
        )
        let coldEngine = MessagesEngine(coldConfig)
        let coldJournal = CountdownIntakeJournal(directory: benJournalDir)
        await coldEngine.attachCountdownIntakeJournal(coldJournal)

        let coldClock = SystemCountdownClock(serverTime: coldServerTime)
        let fakePortClock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let coldRecordStore = FakeRecordStore()
        let coldFacts = EngineCountdownFacts(
            engine: coldEngine,
            intakeJournal: coldJournal,
            clock: coldClock,
            tapReadTimeoutSeconds: 10,
            isForeground: { false }
        )
        let coldRunner = CountdownEffectsRunner(
            notifications: FakeNotificationCenter(clock: fakePortClock),
            activityKit: FakeActivityKit(clock: fakePortClock, recordStore: coldRecordStore),
            recordStore: coldRecordStore,
            clock: coldClock,
            lock: CountdownEffectLock(),
            facts: coldFacts,
            scheduleBoundaryTimer: false
        )
        await coldEngine.attachCountdownEffects(coldRunner)
        defer {
            Task {
                await coldRunner.stop()
                await coldEngine.closeStore()
                await ana.engine.setActive(false)
            }
        }

        let activeBefore = await coldEngine.active
        let outboxBefore = await coldEngine.outboxTask
        #expect(activeBefore == false)
        #expect(outboxBefore == nil)

        let postedBeforeIDs = await server.postedBundleClientIDs
        let postedBefore = Set(postedBeforeIDs)
        let deadline = ContinuousClock.now + .seconds(CountdownChoices.notificationAnswerBudgetSeconds)
        let accepted = await coldRunner.handleAnswer(
            .going,
            for: benCd.key,
            fromRow: false,
            expectedAccountTag: benTag,
            requireAccountTag: true
        )
        #expect(accepted == true)

        let drainRemaining = ContinuousClock.now.duration(to: deadline)
        let (dSec, dAtto) = drainRemaining.components
        let drainBudget = max(0, TimeInterval(dSec) + TimeInterval(dAtto) / 1_000_000_000_000_000_000)
        let drained = await coldRunner.waitUntilSettled(within: drainBudget)
        #expect(drained == true)

        let sendRemaining = ContinuousClock.now.duration(to: deadline)
        let (sSec, sAtto) = sendRemaining.components
        let sendBudget = max(0, TimeInterval(sSec) + TimeInterval(sAtto) / 1_000_000_000_000_000_000)
        let sent = await coldEngine.sendDueNow(within: sendBudget)
        #expect(sent == true)

        let postedAfterIDs = await server.postedBundleClientIDs
        let postedAfter = Set(postedAfterIDs)
        let coldStoreOpt = await coldEngine.store
        let coldStore = try #require(coldStoreOpt)
        let actions = try await CountdownActionStore.readActions(
            accountTag: benTag,
            key: benCd.key,
            from: coldStore.base
        )
        try #require(actions.count == 1)
        let action = actions[0]
        #expect(action.value == .going)
        let sentSeq: UInt64
        if case .sent(let seq) = action.sentState { sentSeq = seq } else { sentSeq = 0 }
        #expect(sentSeq > 0)
        let clientID = try #require(ID16(uuidString: action.clientID))
        #expect(postedAfter.contains(clientID))
        #expect(!postedBefore.contains(clientID))

        let activeAfter = await coldEngine.active
        let outboxAfter = await coldEngine.outboxTask
        #expect(activeAfter == false)
        #expect(outboxAfter == nil)

        await coldRunner.stop()
        await coldEngine.closeStore()
        await ana.engine.setActive(false)
    }

    /// F3 cold-path fallback pin: a cold, never-active engine (`active == false`, `outboxTask == nil`,
    /// fresh unsampled `ServerTime`) whose countdown action is already drained and promoted in SQLite
    /// (`unread == false`, `sentState == .queued`, queued in `outbox`) with `read_lc` already past it
    /// (so no tap catch-up runs) must sample `ServerTime` via the `drainQueue()` fallback inside
    /// `sendDueNow(within:)` and POST the answer bundle within the bounded budget while staying
    /// inactive.
    /// Mutation: remove the `if sampledServerNowMs == nil` `drainQueue()` fallback in
    /// `MessagesEngine+Outbox.swift` lines 83-88 so `sendDueNow(within:)` returns with the action
    /// still held by the clock gate.
    @Test func f3_coldSendDueNowSamplesClockWhenUnsampledAndSendsQueuedAnswer() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "plain-cd-f3-cold-sendduenow-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaDir = tempDir.appending(path: "ana", directoryHint: .isDirectory)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)

        let anaPair = try await makePerson("ana", server: server, directory: anaDir)
        let benWarmPair = try await makePerson("ben", server: server, directory: benDir)
        let ana = anaPair.device, benWarm = benWarmPair.device

        let benAccountStr = await benWarm.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, readingFrom: benWarmPair.secrets))
        let group = try await makeGroup(of: ana, with: [benWarm])
        let cdID = await sendCountdown(ana, "Cold sendDueNow F3", seconds: 600, in: group)
        try await eventually("warm Ben receives countdown") {
            let phase = await countdown(benWarm, cdID, in: group)?.phase
            return phase == .running
        }
        let benCdRaw = await countdown(benWarm, cdID, in: group)
        let benCd = try #require(benCdRaw)

        let warmStoreOpt = await benWarm.engine.store
        let warmStore = try #require(warmStoreOpt)
        try await eventually("warm Ben outbox is empty and queue is acknowledged") {
            let marksOpt = try? await warmStore.read { db -> (outbox: Int64, committed: Int64, acked: Int64)? in
                let outbox = try db.int("SELECT count(*) FROM outbox") ?? 1
                guard let row = try Row.fetchOne(db, sql: "SELECT queue_committed, queue_acked FROM account WHERE id = 1") else { return nil }
                return (outbox, row["queue_committed"], row["queue_acked"])
            }
            guard let marks = marksOpt ?? nil else { return false }
            let queued = await server.queuedEnvelopes("ben")
            return marks.outbox == 0 && queued == 0 && marks.acked >= marks.committed
        }

        try await benWarm.engine.closeForTest()
        await benWarm.engine.closeStore()

        // Stage a drained, promoted countdown answer in Ben's outbox with `read_lc` past it so no
        // catch-up runs, without posting to the server (`stagingEngine` stays inactive).
        let stagingConfig = MessagesEngineConfiguration(
            server: .dev,
            baseURL: Pair.base,
            directory: benDir,
            clientHeader: "ios/1/1",
            secrets: benWarmPair.secrets,
            transport: server,
            shared: nil,
            trustNotification: nil,
            devAuthSecret: "x",
            sleep: CountdownEngineTests.fastSleep,
            serverTime: ServerTime()
        )
        let stagingEngine = MessagesEngine(stagingConfig)
        let stagedAction: CountdownActionRecord
        let actionClientID: ID16
        do {
            try await stagingEngine.answerCountdown(.going, messageID: cdID, conversationID: group)
            let stagingStoreOpt = await stagingEngine.store
            let stagingStore = try #require(stagingStoreOpt)
            let stagedActions = try await CountdownActionStore.readActions(
                accountTag: benTag,
                key: benCd.key,
                from: stagingStore.base
            )
            try #require(stagedActions.count == 1)
            stagedAction = stagedActions[0]
            actionClientID = try #require(ID16(uuidString: stagedAction.clientID))
            #expect(stagedAction.value == .going)
            #expect(stagedAction.unread == false)
            #expect(stagedAction.sentState == .queued)

            _ = try await CountdownActionStore.recordQueueReadCompletion(
                accountTag: benTag,
                readLc: stagedAction.lc + 1,
                reachedHead: true,
                in: stagingStore.base
            )
            let metaBefore = try await CountdownActionStore.readMeta(accountTag: benTag, from: stagingStore.base)
            let outboxCountBefore = try await stagingStore.read { db in
                try db.int("SELECT count(*) FROM outbox") ?? 0
            }
            let countdownOutboxCountBefore = try await stagingStore.read { db in
                try db.int("SELECT count(*) FROM outbox WHERE countdown_action_lc = ? AND state = 1", [stagedAction.lc]) ?? 0
            }
            #expect(metaBefore.readLc > stagedAction.lc)
            #expect(outboxCountBefore == 1)
            #expect(countdownOutboxCountBefore == 1)
            await stagingEngine.closeStore()
        } catch {
            await stagingEngine.closeStore()
            await ana.engine.setActive(false)
            throw error
        }

        // Launch the cold, never-active engine with a fresh unsampled `ServerTime`.
        let coldServerTime = ServerTime()
        let coldConfig = MessagesEngineConfiguration(
            server: .dev,
            baseURL: Pair.base,
            directory: benDir,
            clientHeader: "ios/1/1",
            secrets: benWarmPair.secrets,
            transport: server,
            shared: nil,
            trustNotification: nil,
            devAuthSecret: "x",
            sleep: CountdownEngineTests.fastSleep,
            serverTime: coldServerTime
        )
        let coldEngine = MessagesEngine(coldConfig)
        defer {
            Task {
                await coldEngine.closeStore()
                await ana.engine.setActive(false)
            }
        }

        let activeBefore = await coldEngine.active
        let outboxBefore = await coldEngine.outboxTask
        let sampledBefore = await coldEngine.sampledServerNowMs
        let drainsBefore = await coldEngine.queueDrainsCompleted
        let postedBeforeIDs = await server.postedBundleClientIDs
        let postedBefore = Set(postedBeforeIDs)
        let wasPostedBefore = postedBefore.contains(actionClientID)
        #expect(activeBefore == false)
        #expect(outboxBefore == nil)
        #expect(sampledBefore == nil)
        #expect(drainsBefore == 0)
        #expect(wasPostedBefore == false)

        let budget: TimeInterval = 5
        let sent = await coldEngine.sendDueNow(within: budget)
        #expect(sent == true)

        let sampledAfter = await coldEngine.sampledServerNowMs
        let drainsAfter = await coldEngine.queueDrainsCompleted
        let postedAfterIDs = await server.postedBundleClientIDs
        let postedAfter = Set(postedAfterIDs)
        let wasPostedAfter = postedAfter.contains(actionClientID)
        #expect(sampledAfter != nil)
        #expect(drainsAfter >= 1)
        #expect(wasPostedAfter == true)

        let coldStoreOpt = await coldEngine.store
        let coldStore = try #require(coldStoreOpt)
        let actionsAfter = try await CountdownActionStore.readActions(
            accountTag: benTag,
            key: benCd.key,
            from: coldStore.base
        )
        try #require(actionsAfter.count == 1)
        let sentAction = actionsAfter[0]
        #expect(sentAction.value == .going)
        let sentSeq: UInt64
        if case .sent(let seq) = sentAction.sentState { sentSeq = seq } else { sentSeq = 0 }
        #expect(sentSeq > 0)
        let remainingOutbox = try await coldStore.read { db in
            try db.int("SELECT count(*) FROM outbox WHERE countdown_action_lc = ?", [stagedAction.lc]) ?? -1
        }
        #expect(remainingOutbox == 0)

        let activeAfter = await coldEngine.active
        let outboxAfter = await coldEngine.outboxTask
        #expect(activeAfter == false)
        #expect(outboxAfter == nil)

        await coldEngine.closeStore()
        await ana.engine.setActive(false)
    }

    /// F8 pin: when SQLite commits a drained journal tap and the process crashes before trimming
    /// the journal entry, replaying `drainCountdownJournalEntry` with the same `(account_tag, lc)`
    /// MUST check idempotency before mutating `reaction` so `reaction.client_id`, `outbox.client_id`,
    /// and `countdown_action.client_id` all keep the original client ID.
    @Test func f8_crashReplayDoesNotOverwriteReactionClientID() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-f8-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let journalDir = tempDir.appending(path: "journal", directoryHint: .isDirectory)
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])

        let journal = CountdownIntakeJournal(directory: journalDir)
        await ben.engine.attachCountdownIntakeJournal(journal)

        let id = await sendCountdown(ana, "Replay idempotency", seconds: 600, in: group)
        try await eventually("F8 countdown reaches Ben") {
            let item = await countdown(ben, id, in: group)
            return item?.phase == .running
        }
        let cdOpt = await countdown(ben, id, in: group)
        let cd = try #require(cdOpt)
        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, ensuringIn: benPair.secrets))
        let benStoreOpt = await ben.engine.store
        let benStore = try #require(benStoreOpt)

        // Keep the outbox stopped so the first drain's reaction and outbox rows stay inspectable.
        // Inactive alone leaves the outbox loop running, and the drain wakes it: it sent the row
        // and removed it before the check (1 of 30 runs under load, 2026-12-15). Closed, its loops
        // have ended (docs/testing.md, "Stop what the test does not test").
        try await ben.engine.closeForTest()
        let nowMs = await ben.engine.serverNowMs
        let entry = try await journal.appendTap(
            accountTag: benTag,
            key: cd.key,
            answer: .going,
            momentServerMs: nowMs,
            tappedWallMs: nowMs
        )
        _ = try await CountdownActionStore.recordQueueReadCompletion(
            accountTag: benTag,
            readLc: entry.lc + 1,
            reachedHead: true,
            in: benStore.base
        )

        // 1. First drain commits `countdown_action`, `outbox`, and `reaction` under one client ID.
        let firstOutcome = await ben.engine.drainCountdownJournalEntry(
            entry,
            accountTag: benTag,
            expectedOwnership: nil,
            hasOwnDeliveredRow: false
        )
        var firstAccepted = false
        if case .drained(_, let accepted, _, let enqueued) = firstOutcome {
            firstAccepted = accepted && enqueued
        }
        #expect(firstAccepted == true)

        let originalAction = try await benStore.read { db in
            try CountdownActionStore.readStoredAction(accountTag: benTag, lc: entry.lc, in: db)
        }
        let storedAction = try #require(originalAction)
        let originalClientID = storedAction.clientID

        let reactionClientBefore = try await benStore.read { db -> ID16? in
            let blob = try Data.fetchOne(
                db,
                sql: "SELECT client_id FROM reaction WHERE answer = ? LIMIT 1",
                arguments: [CountdownAnswer.going.rawValue]
            )
            return ID16(blob: blob)
        }
        #expect(reactionClientBefore == originalClientID)

        // 2. Crash before journal trim -> replay the exact same journal entry.
        let replayOutcome = await ben.engine.drainCountdownJournalEntry(
            entry,
            accountTag: benTag,
            expectedOwnership: nil,
            hasOwnDeliveredRow: false
        )
        var replayDrainedWithoutEnqueue = false
        if case .drained(_, let accepted, _, let enqueued) = replayOutcome {
            replayDrainedWithoutEnqueue = accepted && !enqueued
        }
        #expect(replayDrainedWithoutEnqueue == true)

        let reactionClientAfter = try await benStore.read { db -> ID16? in
            let blob = try Data.fetchOne(
                db,
                sql: "SELECT client_id FROM reaction WHERE answer = ? LIMIT 1",
                arguments: [CountdownAnswer.going.rawValue]
            )
            return ID16(blob: blob)
        }
        let outboxClientsAfter = try await benStore.read { db in
            try Data.fetchAll(db, sql: "SELECT client_id FROM outbox WHERE countdown_action_lc = ?", arguments: [entry.lc])
                .compactMap(ID16.init(blob:))
        }
        let actionCountAfter = try await benStore.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM countdown_action WHERE account_tag = ?", arguments: [benTag]) ?? -1
        }
        #expect(reactionClientAfter == originalClientID)
        #expect(outboxClientsAfter == [originalClientID])
        #expect(actionCountAfter == 1)

        await ana.engine.setActive(false)
    }

    /// F13 pin: a remote `.block` queue row commits `INSERT INTO block`, `commitQueue`, and the
    /// sender suppression cut (`countdown_cut`) in ONE atomic SQLite transaction. Capturing the
    /// database immediately at `applyAfterCommit` (simulating process death right after SQLite
    /// commits and before post-commit code runs), reopening, and unblocking the sender MUST keep
    /// the prior `In` suppressed without re-arming a reminder.
    @Test func f13_committedBlockPreservesSuppressionCutAcrossCrashBeforePostCommit() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-f13-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let crashDir = tempDir.appending(path: "ben-crash", directoryHint: .isDirectory)
        let journalDir = tempDir.appending(path: "journal", directoryHint: .isDirectory)
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ana = anaPair.device, ben = benPair.device

        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let anaAccountStr = await ana.accountID

        // Ensure Ana and Ben share both a DM (so `affectedDMs` triggers `applyAfterCommit` on
        // `.block`) and a group hosting Ana's countdown.
        let dmID = try await ana.engine.openConversation(withAccount: benAccountStr)
        let anaNow = await ana.engine.nowMs
        let dmPingID = Identifiers.makeClientID(nowMs: anaNow).uuidString
        await ana.engine.send(OutgoingMessage(text: "dm ping"), id: dmPingID, sentAt: Date(), conversationID: dmID)
        try await eventually("F13 DM arrives on Ben") {
            let items = await ben.engine.messages(conversationID: dmID, limit: 50).items
            return !items.isEmpty
        }

        let group = try await makeGroup(of: ana, with: [ben])
        let baseNowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let journal = CountdownIntakeJournal(directory: journalDir)
        await ben.engine.attachCountdownIntakeJournal(journal)
        let facts = EngineCountdownFacts(
            engine: ben.engine, intakeJournal: journal, clock: clock, isForeground: { true }
        )
        let runner = CountdownEffectsRunner(
            notifications: notifications, activityKit: activityKit, recordStore: recordStore,
            clock: clock, lock: CountdownEffectLock(), facts: facts, scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(runner)

        let id = await sendCountdown(ana, "Block cut atomicity", seconds: 600, in: group)
        try await eventually("F13 countdown reaches Ben") {
            let item = await countdown(ben, id, in: group)
            return item?.phase == .running
        }
        let cdOpt = await countdown(ben, id, in: group)
        let cd = try #require(cdOpt)
        let key = cd.key
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, ensuringIn: benPair.secrets))
        let benStoreOpt = await ben.engine.store
        let benStore = try #require(benStoreOpt)

        // 1. Ben taps In and its self-copy lands.
        await runner.handleAnswer(.going, for: key, fromRow: false)
        await runner.waitUntilSettled()
        try await eventually("F13 Ben's In self-copy lands") {
            let actions = (try? await CountdownActionStore.readActions(accountTag: benTag, key: key, from: benStore.base)) ?? []
            guard let first = actions.first, let cid = ID16(uuidString: first.clientID) else { return false }
            let landed = (try? await benStore.read { db in
                try db.int(
                    "SELECT 1 FROM countdown_event WHERE account = ? AND client_id = ? AND seq IS NOT NULL LIMIT 1",
                    [benAccountStr, cid.bytes]
                ) != nil
            }) ?? false
            return landed
        }
        let firstActions = try await CountdownActionStore.readActions(accountTag: benTag, key: key, from: benStore.base)
        let firstInLc = try #require(firstActions.first?.lc)

        // 2. Install `applyAfterCommit` on `ben.engine` to snapshot the committed SQLite DB via
        //    `VACUUM INTO` at the EXACT moment `.block` commits (BEFORE `typingEnded` or any
        //    post-commit work runs), simulating an instant crash right after `store.write`.
        try FileManager.default.createDirectory(at: crashDir, withIntermediateDirectories: true)
        let crashDBPath = crashDir.appending(path: "messages.sqlite").path
        final class CrashSnapBox: @unchecked Sendable {
            private let lock = NSLock()
            private var captured = false
            private var cutLcAtCommit: Int64?
            private var vacuumFailure: String?
            func claim() -> Bool {
                lock.lock(); defer { lock.unlock() }
                if captured { return false }
                captured = true
                return true
            }
            func setCut(_ lc: Int64?) { lock.lock(); cutLcAtCommit = lc; lock.unlock() }
            func setVacuumError(_ message: String) { lock.lock(); vacuumFailure = message; lock.unlock() }
            var cutLc: Int64? { lock.lock(); defer { lock.unlock() }; return cutLcAtCommit }
            var vacuumError: String? { lock.lock(); defer { lock.unlock() }; return vacuumFailure }
            var didCapture: Bool { lock.lock(); defer { lock.unlock() }; return captured }
        }
        let crashBox = CrashSnapBox()
        await ben.engine.setApplyAfterCommit {
            let isBlockedNow: Bool = (try? await benStore.read { db in
                try db.int("SELECT 1 FROM block WHERE account_id = ? LIMIT 1", [anaAccountStr]) != nil
            }) ?? false
            guard isBlockedNow, crashBox.claim() else { return }
            let cutAtCommit = try? await CountdownActionStore.readCut(accountTag: benTag, key: key, from: benStore.base)
            crashBox.setCut(cutAtCommit?.cutLc)
            do {
                // `VACUUM INTO` cannot run inside a transaction (`benStore.read` wraps in
                // `BEGIN DEFERRED`); run on the writer outside any transaction to capture the
                // exact committed WAL state at `applyAfterCommit`.
                try await benStore.base.writer.writeWithoutTransaction { db in
                    try db.execute(sql: "VACUUM INTO ?", arguments: [crashDBPath])
                }
            } catch {
                crashBox.setVacuumError(String(describing: error))
            }
        }

        // 3. Deliver a remote `.block` queue row for Ana to Ben -> commits on Ben.
        await server.inject(
            ["kind": "block", "at": baseNowMs, "account_id": anaAccountStr, "blocked": true],
            to: "ben"
        )
        try await eventually("F13 block transaction commits and crash snapshot captured") {
            crashBox.didCapture
        }
        await ben.engine.setApplyAfterCommit(nil)
        await runner.stop()
        await ben.engine.setActive(false)

        // Crash snapshot MUST have succeeded on disk, and the cut MUST already be committed in the
        // exact same transaction as the block.
        #expect(crashBox.vacuumError == nil)
        try #require(FileManager.default.fileExists(atPath: crashDBPath))
        let cutLcAtCommit = try #require(crashBox.cutLc)
        #expect(cutLcAtCommit > firstInLc)

        // 4. Copy Ben's non-SQLite metadata files beside the crash DB snapshot, reopen a fresh
        //    engine from `crashDir` (with a fresh empty journal — no post-commit journal cut ever
        //    ran!), unblock Ana, and verify the old In stays suppressed.
        let benEntries = (try? FileManager.default.contentsOfDirectory(at: benDir, includingPropertiesForKeys: nil)) ?? []
        for entry in benEntries where !entry.lastPathComponent.hasPrefix("messages.sqlite") {
            let dst = crashDir.appending(path: entry.lastPathComponent)
            if !FileManager.default.fileExists(atPath: dst.path) {
                try? FileManager.default.copyItem(at: entry, to: dst)
            }
        }
        let benReopened = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: benPair.secrets,
            directory: crashDir, sleep: CountdownEngineTests.fastSleep
        )
        await benReopened.engine.setActive(true)
        try await eventually("F13 reopened Ben connected") {
            let conn = await benReopened.probe.connection
            return conn == .connected
        }

        // Unblock Ana on the reopened post-crash device (model `Reducer.swift:719-720, 880-907`,
        // `Derived.swift:115-137`: unblock clears `blocked` without lifting the committed cut).
        try await benReopened.engine.setBlocked(false, accountID: anaAccountStr)
        let reopenedStoreOpt = await benReopened.engine.store
        let reopenedStore = try #require(reopenedStoreOpt)
        let cutAfterUnblock = try await CountdownActionStore.readCut(accountTag: benTag, key: key, from: reopenedStore.base)
        let cutLcAfterUnblock = try #require(cutAfterUnblock?.cutLc)
        #expect(cutLcAfterUnblock == cutLcAtCommit)
        #expect(cutLcAfterUnblock > firstInLc)

        let itemAfterUnblock = await countdown(benReopened, id, in: group)
        let cdAfterUnblock = try #require(itemAfterUnblock)
        #expect(cdAfterUnblock.myAnswer == nil)

        // Reconciling with a fresh runner after unblock MUST NOT re-arm a reminder for the old In.
        let postNotifs = FakeNotificationCenter(clock: clock)
        let postRecords = FakeRecordStore()
        let postAK = FakeActivityKit(clock: clock, recordStore: postRecords)
        let postJournalDir = tempDir.appending(path: "journal-post", directoryHint: .isDirectory)
        let postJournal = CountdownIntakeJournal(directory: postJournalDir)
        await benReopened.engine.attachCountdownIntakeJournal(postJournal)
        let postFacts = EngineCountdownFacts(
            engine: benReopened.engine, intakeJournal: postJournal, clock: clock, isForeground: { true }
        )
        let postRunner = CountdownEffectsRunner(
            notifications: postNotifs, activityKit: postAK, recordStore: postRecords,
            clock: clock, lock: CountdownEffectLock(), facts: postFacts, scheduleBoundaryTimer: false
        )
        await postRunner.runPassAndWait()
        let pendingAfterUnblock = postNotifs.pendingSnapshot()
        #expect(pendingAfterUnblock.isEmpty)

        await postRunner.stop()
        await benReopened.engine.setActive(false)
        await ana.engine.setActive(false)
    }

    private func assertSenderCountdownCardStaysLive(
        isGroup: Bool,
        label: String
    ) async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "plain-cd-sender-live-\(UUID().uuidString)", directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaDir = tempDir.appending(path: "ana", directoryHint: .isDirectory)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let journalDir = tempDir.appending(path: "ana-journal", directoryHint: .isDirectory)
        let anaPair = try await makePerson("ana", server: server, directory: anaDir)
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ana = anaPair.device
        let ben = benPair.device

        let conversationID: String
        if isGroup {
            conversationID = try await makeGroup(of: ana, with: [ben])
        } else {
            let benAccountStr = await ben.accountID
            conversationID = try await ana.engine.openConversation(withAccount: benAccountStr)
        }

        let baseNowMs = await ana.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let effectsStore = CountdownAccountEffectsStore(storeDirectory: anaDir)
        let journal = CountdownIntakeJournal(directory: journalDir)
        await ana.engine.attachCountdownIntakeJournal(journal)
        let facts = EngineCountdownFacts(
            engine: ana.engine,
            effectsStore: effectsStore,
            intakeJournal: journal,
            clock: clock,
            isForeground: { true }
        )
        let rules = RuleCollector()
        let endedCards = RuleCollector()
        activityKit.setBeforeEndHook { cardID in
            endedCards.record(cardID)
        }
        let runner = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: recordStore,
            clock: clock,
            lock: CountdownEffectLock(),
            facts: facts,
            scheduleBoundaryTimer: false,
            onRuleHit: { rules.record($0) }
        )
        await ana.engine.attachCountdownEffects(runner)
        await runner.startObservingActivityEvents()

        let anaAccountStr = await ana.accountID
        let anaAccountID = try #require(ID16(uuidString: anaAccountStr))
        let convID16 = try #require(ID16(uuidString: conversationID))

        // Hold Ana's bundle post briefly so the test deterministically observes the sender's
        // provisional local Live Activity start before the outbox posts and the server acks.
        await server.hold("POST /v1/bundles", of: "ana")
        let countdownID: String
        let key: String
        let initialCard: CountdownCardSnapshot
        do {
            countdownID = await sendCountdown(ana, label, seconds: 600, in: conversationID)
            let clientID16 = try #require(ID16(uuidString: countdownID))
            key = CountdownBody.key(conversation: convID16, sender: anaAccountID, clientID: clientID16)

            try await eventually("sender provisional local card starts") {
                let cards = activityKit.liveSnapshot()
                return cards.contains { !$0.isPushed && $0.key == key }
            }
            let provisionalCards = activityKit.liveSnapshot()
            let provisionalCardOpt = provisionalCards.first { !$0.isPushed && $0.key == key }
            initialCard = try #require(provisionalCardOpt)
        } catch {
            await server.release("POST /v1/bundles")
            await runner.stop()
            await ana.engine.setActive(false)
            await ben.engine.setActive(false)
            throw error
        }

        // Release the hold so the outbox posts the bundle, the server acks, Ana's self-copy
        // returns on the stream/queue, Ben receives it, and the runner runs every follow-up pass.
        await server.release("POST /v1/bundles")

        try await eventually("sender countdown acks and becomes non-provisional") {
            let snap = await facts.snapshot()
            guard let fold = snap.foldsByKey[key] else { return false }
            let item = await countdown(ana, countdownID, in: conversationID)
            return !fold.provisional && fold.seq > 0 && item?.phase == .running
        }
        try await eventually("recipient receives sender countdown") {
            let item = await countdown(ben, countdownID, in: conversationID)
            return item?.phase == .running
        }
        try await eventually("sender self-copy drains from queue") {
            let queued = await server.queuedEnvelopes("ana")
            return queued == 0
        }
        let settledAfterAck = await runner.waitUntilSettled(within: 10)
        #expect(settledAfterAck)

        // Send one more ordinary message from Ana, wait for delivery + self-copy, advance fake
        // server time by a few hundred ms, and run another pass.
        let followUpNow = await ana.engine.nowMs
        let followUpID = Identifiers.makeClientID(nowMs: followUpNow).uuidString
        await ana.engine.send(
            OutgoingMessage(text: "On my way"), id: followUpID, sentAt: Date(), conversationID: conversationID
        )
        try await eventually("follow-up message reaches recipient and drains on sender") {
            let benItems = await ben.engine.messages(conversationID: conversationID, limit: 200).items
            let queued = await server.queuedEnvelopes("ana")
            return benItems.contains { $0.id == followUpID } && queued == 0
        }
        clock.advanceServer(byMs: 500)
        await runner.schedulePass()
        let settledAfterFollowUp = await runner.waitUntilSettled(within: 10)
        #expect(settledAfterFollowUp)

        let allRules = rules.snapshot()
        let endedCardIDs = endedCards.snapshot()
        let cardEndRuleSet: Set<String> = [
            CountdownEffectsRule.cardWrongAccountOrStop,
            CountdownEffectsRule.cardConversationLeft,
            CountdownEffectsRule.cardUnmatchedEnded,
            CountdownEffectsRule.cardLocalUnderPushed,
            CountdownEffectsRule.cardSecondPushed,
            CountdownEffectsRule.cardNotKept,
            CountdownEffectsRule.cardUnverifiedEnded,
            CountdownEffectsRule.cardRoomEvicted,
            CountdownEffectsRule.cardGoneForBoot,
            CountdownEffectsRule.signOutEnd,
            CountdownEffectsRule.queueClosesStop,
            CountdownEffectsRule.cantEndsCardsFirst,
        ]
        let recordedEndRules = allRules.filter { cardEndRuleSet.contains($0) }
        let endRuleSummary = recordedEndRules.isEmpty ? "none" : recordedEndRules.joined(separator: ", ")

        let liveAfter = activityKit.liveSnapshot()
        let survivingCardOpt = liveAfter.first { $0.key == key }
        let anaTag = try #require(CountdownAccountTag.make(account: anaAccountID, readingFrom: anaPair.secrets))
        let finalRecord = recordStore.record(for: key)

        #expect(
            endedCardIDs.isEmpty,
            "Sender's local card was ended (endedCardIDs=\(endedCardIDs), endRules=\(endRuleSummary), allRules=\(allRules))"
        )
        #expect(
            recordedEndRules.isEmpty,
            "Card-end rule fired for sender's countdown: \(endRuleSummary) (allRules=\(allRules))"
        )
        #expect(
            liveAfter.count == 1,
            "Expected 1 live local card for sender's countdown, found \(liveAfter.count) (endRules=\(endRuleSummary), allRules=\(allRules))"
        )
        let survivingCard = try #require(
            survivingCardOpt,
            "Sender's local Live Activity card disappeared (endRules=\(endRuleSummary), allRules=\(allRules))"
        )
        let survivingCardID = survivingCard.id
        let initialCardID = initialCard.id
        let survivingIsPushed = survivingCard.isPushed
        let survivingAccountTag = survivingCard.accountTag
        let finalRecordIsMine = finalRecord?.isMine
        let finalRecordLabel = finalRecord?.label

        #expect(survivingCardID == initialCardID)
        #expect(!survivingIsPushed)
        #expect(survivingAccountTag == anaTag)
        #expect(finalRecord != nil)
        #expect(finalRecordIsMine == true)
        #expect(finalRecordLabel == label)

        await runner.stop()
        await ana.engine.setActive(false)
        await ben.engine.setActive(false)
    }

    /// Sender's own countdown Live Activity in a DM stays live and is never ended across
    /// provisional start, outbox post, server ack, self-copy arrival, a follow-up message, and a
    /// subsequent pass after fake time advances.
    @Test func senderCountdownCardStaysLiveInDM() async throws {
        try await assertSenderCountdownCardStaysLive(isGroup: false, label: "Coffee soon")
    }

    /// Group variant of `senderCountdownCardStaysLiveInDM`.
    @Test func senderCountdownCardStaysLiveInGroup() async throws {
        try await assertSenderCountdownCardStaysLive(isGroup: true, label: "Leaving soon")
    }

    /// Sender's 5th countdown in the same chat within an hour is over-cap even before the server
    /// acks it: it never produces a provisional fold or countdown item and never starts a Live
    /// Activity card (neither provisionally nor after ack).
    @Test func fifthCountdownInAnHourNeverStartsCard() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "plain-cd-fifth-cap-\(UUID().uuidString)", directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaDir = tempDir.appending(path: "ana", directoryHint: .isDirectory)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let journalDir = tempDir.appending(path: "ana-journal", directoryHint: .isDirectory)
        let anaPair = try await makePerson("ana", server: server, directory: anaDir)
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ana = anaPair.device
        let ben = benPair.device

        let benAccountStr = await ben.accountID
        let conversationID = try await ana.engine.openConversation(withAccount: benAccountStr)

        let baseNowMs = await ana.engine.serverNowMs
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let effectsStore = CountdownAccountEffectsStore(storeDirectory: anaDir)
        let journal = CountdownIntakeJournal(directory: journalDir)
        await ana.engine.attachCountdownIntakeJournal(journal)
        let facts = EngineCountdownFacts(
            engine: ana.engine,
            effectsStore: effectsStore,
            intakeJournal: journal,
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
        await ana.engine.attachCountdownEffects(runner)
        await runner.startObservingActivityEvents()

        let anaAccountStr = await ana.accountID
        let anaAccountID = try #require(ID16(uuidString: anaAccountStr))
        let convID16 = try #require(ID16(uuidString: conversationID))

        // Send 4 countdowns in the same chat within an hour and wait for each to ack, cancelling
        // #1–#3 so each next one is non-void under the one-running-per-chat rule (owner, 2026-12-14).
        var fourthKey = ""
        for idx in 1...4 {
            let cdID = await sendCountdown(ana, "Countdown \(idx)", seconds: 600, in: conversationID)
            let clientID16 = try #require(ID16(uuidString: cdID))
            let key = CountdownBody.key(conversation: convID16, sender: anaAccountID, clientID: clientID16)
            if idx == 4 { fourthKey = key }
            try await eventually("countdown \(idx) acks and drains") {
                let snap = await facts.snapshot()
                guard let fold = snap.foldsByKey[key] else { return false }
                let queued = await server.queuedEnvelopes("ana")
                return !fold.provisional && fold.seq > 0 && queued == 0
            }
            if idx < 4 {
                try await ana.engine.changeCountdown(messageID: cdID, conversationID: conversationID, change: .cancel, words: "Cancelled")
                try await eventually("countdown \(idx) cancels and drains") {
                    let snap = await facts.snapshot()
                    guard let fold = snap.foldsByKey[key] else { return false }
                    let queued = await server.queuedEnvelopes("ana")
                    return fold.state == .cancelled && queued == 0
                }
            }
        }
        let settledAfterFourth = await runner.waitUntilSettled(within: 10)
        #expect(settledAfterFourth == true)

        let liveBeforeFifth = activityKit.liveSnapshot()
        try #require(liveBeforeFifth.count == 1)
        let fourthCard = try #require(liveBeforeFifth.first)
        let fourthCardID = fourthCard.id
        #expect(fourthCard.key == fourthKey)
        let startAttemptsBeforeFifth = activityKit.startAttempts

        // Hold the 5th countdown's bundle post to inspect the provisional (pre-ack) state.
        await server.hold("POST /v1/bundles", of: "ana")
        let fifthID: String
        let fifthKey: String
        do {
            fifthID = await sendCountdown(ana, "Over cap fifth", seconds: 600, in: conversationID)
            let fifthClientID16 = try #require(ID16(uuidString: fifthID))
            fifthKey = CountdownBody.key(conversation: convID16, sender: anaAccountID, clientID: fifthClientID16)

            try await eventually("5th message row is stored locally before ack") {
                let items = await ana.engine.messages(conversationID: conversationID, limit: 200).items
                return items.contains { $0.id == fifthID }
            }
            await runner.runPassAndWait()
            let settledProvisional = await runner.waitUntilSettled(within: 10)
            #expect(settledProvisional == true)

            let provisionalFacts = await facts.snapshot()
            let provisionalItem = await countdown(ana, fifthID, in: conversationID)
            let liveWhileProvisional = activityKit.liveSnapshot()
            let startAttemptsProvisional = activityKit.startAttempts

            #expect(provisionalFacts.foldsByKey[fifthKey] == nil)
            #expect(provisionalItem == nil)
            #expect(startAttemptsProvisional == startAttemptsBeforeFifth)
            try #require(liveWhileProvisional.count == 1)
            let provisionalSurvivor = try #require(liveWhileProvisional.first)
            #expect(provisionalSurvivor.id == fourthCardID)
            #expect(provisionalSurvivor.key == fourthKey)
        } catch {
            await server.release("POST /v1/bundles")
            await runner.stop()
            await ana.engine.setActive(false)
            await ben.engine.setActive(false)
            throw error
        }

        // Release the hold so the 5th message posts, acks, and reaches Ben.
        await server.release("POST /v1/bundles")
        try await eventually("5th message reaches Ben and drains on Ana") {
            let benItems = await ben.engine.messages(conversationID: conversationID, limit: 200).items
            let queued = await server.queuedEnvelopes("ana")
            return benItems.contains { $0.id == fifthID } && queued == 0
        }
        await runner.runPassAndWait()
        let settledAfterAck = await runner.waitUntilSettled(within: 10)
        #expect(settledAfterAck == true)

        let postAckFacts = await facts.snapshot()
        let postAckItem = await countdown(ana, fifthID, in: conversationID)
        let liveAfterAck = activityKit.liveSnapshot()
        let startAttemptsAfterAck = activityKit.startAttempts

        #expect(postAckFacts.foldsByKey[fifthKey] == nil)
        #expect(postAckItem == nil)
        #expect(startAttemptsAfterAck == startAttemptsBeforeFifth)
        try #require(liveAfterAck.count == 1)
        let postAckSurvivor = try #require(liveAfterAck.first)
        #expect(postAckSurvivor.id == fourthCardID)
        #expect(postAckSurvivor.key == fourthKey)

        await runner.stop()
        await ana.engine.setActive(false)
        await ben.engine.setActive(false)
    }

    /// Provisional cap (finding 1a): unacked countdowns follow outbox send order (`m.id ASC`), not
    /// `m.sent_at`, so a backward wall-clock step between the 4th and 5th queued countdowns (with
    /// three already acked) caps the 5th and keeps the 4th — both before and after ack.
    @Test func clockMovedBackwardBetweenFourthAndFifthCapsFifthNotFourth() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "plain-cd-backward-cap-\(UUID().uuidString)", directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let baseNowMs = UInt64(Date().timeIntervalSince1970 * 1_000)
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let anaServerTime = ServerTime(
            continuousNs: {
                let s = clock.sampledServerNowMs() ?? baseNowMs
                return s >= baseNowMs ? (s - baseNowMs) * 1_000_000 : 0
            },
            bootSession: { clock.bootSession }
        )

        let server = FakeServer()
        await server.useNow { clock.trueServerNowMs() }
        let anaDir = tempDir.appending(path: "ana", directoryHint: .isDirectory)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let journalDir = tempDir.appending(path: "ana-journal", directoryHint: .isDirectory)
        let anaPair = try await makePerson(
            "ana", server: server, directory: anaDir,
            now: { clock.wallNowMs() }, serverTime: anaServerTime
        )
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ana = anaPair.device
        let ben = benPair.device

        let benAccountStr = await ben.accountID
        let conversationID = try await ana.engine.openConversation(withAccount: benAccountStr)

        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let effectsStore = CountdownAccountEffectsStore(storeDirectory: anaDir)
        let journal = CountdownIntakeJournal(directory: journalDir)
        await ana.engine.attachCountdownIntakeJournal(journal)
        let facts = EngineCountdownFacts(
            engine: ana.engine,
            effectsStore: effectsStore,
            intakeJournal: journal,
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
        await ana.engine.attachCountdownEffects(runner)
        await runner.startObservingActivityEvents()

        let anaAccountStr = await ana.accountID
        let anaAccountID = try #require(ID16(uuidString: anaAccountStr))
        let convID16 = try #require(ID16(uuidString: conversationID))

        // Send 3 countdowns in the same chat within an hour and cancel each after it acks so the
        // 4th is non-void under the one-running-per-chat rule (owner, 2026-12-14).
        for idx in 1...3 {
            let cdID = await sendCountdown(ana, "Acked \(idx)", seconds: 600, in: conversationID)
            let clientID16 = try #require(ID16(uuidString: cdID))
            let key = CountdownBody.key(conversation: convID16, sender: anaAccountID, clientID: clientID16)
            try await eventually("acked countdown \(idx) drains") {
                let snap = await facts.snapshot()
                guard let fold = snap.foldsByKey[key] else { return false }
                let queued = await server.queuedEnvelopes("ana")
                return !fold.provisional && fold.seq > 0 && queued == 0
            }
            try await ana.engine.changeCountdown(messageID: cdID, conversationID: conversationID, change: .cancel, words: "Cancelled")
            try await eventually("acked countdown \(idx) cancels and drains") {
                let snap = await facts.snapshot()
                guard let fold = snap.foldsByKey[key] else { return false }
                let queued = await server.queuedEnvelopes("ana")
                return fold.state == .cancelled && queued == 0
            }
        }
        let settledAfterThree = await runner.waitUntilSettled(within: 10)
        #expect(settledAfterThree == true)

        // Hold bundle posts so the 4th and 5th countdowns stay queued (unacked) in the outbox.
        await server.hold("POST /v1/bundles", of: "ana")
        let fourthID: String
        let fourthClient: ID16
        let fourthKey: String
        let fifthID: String
        let fifthClient: ID16
        let fifthKey: String
        do {
            fourthID = await sendCountdown(ana, "Fourth queued", seconds: 600, in: conversationID)
            fourthClient = try #require(ID16(uuidString: fourthID))
            fourthKey = CountdownBody.key(conversation: convID16, sender: anaAccountID, clientID: fourthClient)
            try await eventually("4th message row is stored locally") {
                let items = await ana.engine.messages(conversationID: conversationID, limit: 200).items
                return items.contains { $0.id == fourthID }
            }

            // Step wall clock backward so the 5th message gets an earlier `sent_at` than the 4th,
            // while its `m.id` (outbox send order) is strictly greater than the 4th's.
            clock.jumpWall(byMs: -300_000)

            fifthID = await sendCountdown(ana, "Fifth queued after backward clock", seconds: 600, in: conversationID)
            fifthClient = try #require(ID16(uuidString: fifthID))
            fifthKey = CountdownBody.key(conversation: convID16, sender: anaAccountID, clientID: fifthClient)
            try await eventually("5th message row is stored locally") {
                let items = await ana.engine.messages(conversationID: conversationID, limit: 200).items
                return items.contains { $0.id == fifthID }
            }

            let deliveryBeforeCheck = await ana.engine.countdownDeliveryTask
            await deliveryBeforeCheck?.value
            await runner.runPassAndWait()
            let settledProvisional = await runner.waitUntilSettled(within: 10)
            #expect(settledProvisional == true)

            let provisionalFacts = await facts.snapshot()
            let provisionalFourthFold = provisionalFacts.foldsByKey[fourthKey]
            let provisionalFifthFold = provisionalFacts.foldsByKey[fifthKey]
            let provisionalFourthItem = await countdown(ana, fourthID, in: conversationID)
            let provisionalFifthItem = await countdown(ana, fifthID, in: conversationID)
            let liveWhileProvisional = activityKit.liveSnapshot()
            let liveKeysWhileProvisional = Set(liveWhileProvisional.map(\.key))
            let fourthHasLiveCard = liveKeysWhileProvisional.contains(fourthKey)
            let fifthHasLiveCard = liveKeysWhileProvisional.contains(fifthKey)
            let provisionalFifthStarts = activityKit.startedKeys.filter { $0 == fifthKey }

            #expect(provisionalFourthFold != nil)
            #expect(provisionalFourthItem != nil)
            #expect(provisionalFifthFold == nil)
            #expect(provisionalFifthItem == nil)
            #expect(fourthHasLiveCard == true)
            #expect(fifthHasLiveCard == false)
            #expect(provisionalFifthStarts.isEmpty)
        } catch {
            await server.release("POST /v1/bundles")
            await runner.stop()
            await ana.engine.setActive(false)
            await ben.engine.setActive(false)
            throw error
        }

        // Release the hold: wait until the 4th is acked on Ana, the 5th row is either acked or
        // failed (state 2, e.g. after the backward clock step), and Ana's queue drains.
        await server.release("POST /v1/bundles")
        let waitState = LastWaitState()
        do {
            try await eventually("4th acks, 5th resolves, and Ana queue drains") {
                let fourthRow = await storedMessageAck(ana, clientID: fourthClient)
                let fifthRow = await storedMessageAck(ana, clientID: fifthClient)
                let snap = await facts.snapshot()
                let queued = await server.queuedEnvelopes("ana")

                let fourthRowAcked = fourthRow.isAcked
                let fifthRowResolved = fifthRow.isAcked || fifthRow.isFailed
                let fourthFoldAcked = snap.foldsByKey[fourthKey].map { !$0.provisional && $0.seq > 0 } ?? false
                let anaQueueDrained = queued == 0

                if !(fourthRowAcked && fifthRowResolved && fourthFoldAcked && anaQueueDrained) {
                    var failed: [String] = []
                    if !fourthRowAcked { failed.append("fourthRowAcked=false(seq=\(String(describing: fourthRow.seq)),serverAt=\(String(describing: fourthRow.serverAt)),state=\(String(describing: fourthRow.state)))") }
                    if !fifthRowResolved { failed.append("fifthRowResolved=false(seq=\(String(describing: fifthRow.seq)),serverAt=\(String(describing: fifthRow.serverAt)),state=\(String(describing: fifthRow.state)))") }
                    if !fourthFoldAcked { failed.append("fourthFoldAcked=false") }
                    if !anaQueueDrained { failed.append("anaQueueDrained=false(queued=\(queued))") }
                    waitState.record(failed.joined(separator: ", "))
                }
                return fourthRowAcked && fifthRowResolved && fourthFoldAcked && anaQueueDrained
            }
        } catch {
            Issue.record("Timed out waiting for 4th ack, 5th resolve, and Ana queue drain; false conditions: \(waitState.read())")
            throw error
        }
        let deliveryAfterRelease = await ana.engine.countdownDeliveryTask
        await deliveryAfterRelease?.value
        await runner.runPassAndWait()
        let settledAfterRelease = await runner.waitUntilSettled(within: 10)
        #expect(settledAfterRelease == true)

        let postReleaseFacts = await facts.snapshot()
        let postReleaseFourthFold = postReleaseFacts.foldsByKey[fourthKey]
        let postReleaseFifthFold = postReleaseFacts.foldsByKey[fifthKey]
        let postReleaseFourthItem = await countdown(ana, fourthID, in: conversationID)
        let postReleaseFifthItem = await countdown(ana, fifthID, in: conversationID)
        let postReleaseFifthRow = await storedMessageAck(ana, clientID: fifthClient)
        let postReleaseFifthAcked = postReleaseFifthRow.isAcked
        let postReleaseFifthFailed = postReleaseFifthRow.isFailed
        let postReleaseFourthPhase = postReleaseFourthItem?.phase
        let liveAfterRelease = activityKit.liveSnapshot()
        let liveKeysAfterRelease = Set(liveAfterRelease.map(\.key))
        let fifthLiveAfterRelease = liveKeysAfterRelease.contains(fifthKey)
        let postReleaseFifthStarts = activityKit.startedKeys.filter { $0 == fifthKey }

        let resolvedFourthFold = try #require(postReleaseFourthFold)
        let fourthStillProvisional = resolvedFourthFold.provisional
        #expect(fourthStillProvisional == false)
        #expect(postReleaseFourthPhase == .running)
        #expect(postReleaseFifthFold == nil)
        #expect(postReleaseFifthAcked || postReleaseFifthFailed)
        if postReleaseFifthAcked {
            #expect(postReleaseFifthItem == nil)
        }
        try #require(liveAfterRelease.count == 1)
        let survivingCard = try #require(liveAfterRelease.first)
        let survivingCardKey = survivingCard.key
        #expect(survivingCardKey == fourthKey)
        #expect(fifthLiveAfterRelease == false)
        #expect(postReleaseFifthStarts.isEmpty)

        await runner.stop()
        await ana.engine.setActive(false)
        await ben.engine.setActive(false)
    }

    /// Provisional cap (finding 1b): four unacked countdowns queued offline more than an hour ago
    /// will still be accepted at or after now when the outbox drains, so a 5th countdown queued
    /// now is provisionally capped and starts no Live Activity card.
    @Test func fourOfflineCountdownsOverAnHourAgoStillCapFifth() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "plain-cd-offline-cap-\(UUID().uuidString)", directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let baseNowMs = UInt64(Date().timeIntervalSince1970 * 1_000)
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let anaServerTime = ServerTime(
            continuousNs: {
                let s = clock.sampledServerNowMs() ?? baseNowMs
                return s >= baseNowMs ? (s - baseNowMs) * 1_000_000 : 0
            },
            bootSession: { clock.bootSession }
        )

        let server = FakeServer()
        await server.useNow { clock.trueServerNowMs() }
        let anaDir = tempDir.appending(path: "ana", directoryHint: .isDirectory)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let journalDir = tempDir.appending(path: "ana-journal", directoryHint: .isDirectory)
        let anaPair = try await makePerson(
            "ana", server: server, directory: anaDir,
            now: { clock.wallNowMs() }, serverTime: anaServerTime
        )
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ana = anaPair.device
        let ben = benPair.device

        let benAccountStr = await ben.accountID
        let conversationID = try await ana.engine.openConversation(withAccount: benAccountStr)

        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let effectsStore = CountdownAccountEffectsStore(storeDirectory: anaDir)
        let journal = CountdownIntakeJournal(directory: journalDir)
        await ana.engine.attachCountdownIntakeJournal(journal)
        let facts = EngineCountdownFacts(
            engine: ana.engine,
            effectsStore: effectsStore,
            intakeJournal: journal,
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
        await ana.engine.attachCountdownEffects(runner)
        await runner.startObservingActivityEvents()

        let anaAccountStr = await ana.accountID
        let anaAccountID = try #require(ID16(uuidString: anaAccountStr))
        let convID16 = try #require(ID16(uuidString: conversationID))

        // Go offline before queueing the first four countdowns so all four remain unacked.
        await server.hold("POST /v1/bundles", of: "ana")
        var fourthID = ""
        let fourthClient: ID16
        let fifthID: String
        let fifthClient: ID16
        let fifthKey: String
        do {
            for idx in 1...4 {
                let offlineID = await sendCountdown(ana, "Offline \(idx)", seconds: 600, in: conversationID)
                if idx == 4 { fourthID = offlineID }
                try await eventually("offline countdown \(idx) stored locally") {
                    let items = await ana.engine.messages(conversationID: conversationID, limit: 200).items
                    return items.contains { $0.id == offlineID }
                }
            }
            fourthClient = try #require(ID16(uuidString: fourthID))
            let deliveryAfterOfflineFour = await ana.engine.countdownDeliveryTask
            await deliveryAfterOfflineFour?.value

            // More than an hour passes while all four remain unacked in the outbox.
            clock.advanceServer(byMs: 2 * MessagesRules.hourMs)
            await runner.runPassAndWait()
            let settledAfterTwoHours = await runner.waitUntilSettled(within: 10)
            #expect(settledAfterTwoHours == true)
            let liveBeforeFifth = activityKit.liveSnapshot()
            #expect(liveBeforeFifth.isEmpty)

            // Queue a 5th countdown now (still offline): must be provisionally capped and start no card.
            fifthID = await sendCountdown(ana, "Fifth queued now", seconds: 600, in: conversationID)
            fifthClient = try #require(ID16(uuidString: fifthID))
            fifthKey = CountdownBody.key(conversation: convID16, sender: anaAccountID, clientID: fifthClient)
            try await eventually("5th message row is stored locally") {
                let items = await ana.engine.messages(conversationID: conversationID, limit: 200).items
                return items.contains { $0.id == fifthID }
            }

            let deliveryAfterFifth = await ana.engine.countdownDeliveryTask
            await deliveryAfterFifth?.value
            await runner.runPassAndWait()
            let settledProvisional = await runner.waitUntilSettled(within: 10)
            #expect(settledProvisional == true)

            let provisionalFacts = await facts.snapshot()
            let provisionalFifthFold = provisionalFacts.foldsByKey[fifthKey]
            let provisionalFifthItem = await countdown(ana, fifthID, in: conversationID)
            let liveAfterFifth = activityKit.liveSnapshot()
            let liveKeysAfterFifth = Set(liveAfterFifth.map(\.key))
            let fifthLiveAfterFifth = liveKeysAfterFifth.contains(fifthKey)
            let provisionalFifthStarts = activityKit.startedKeys.filter { $0 == fifthKey }

            #expect(provisionalFifthFold == nil)
            #expect(provisionalFifthItem == nil)
            #expect(liveAfterFifth.isEmpty)
            #expect(fifthLiveAfterFifth == false)
            #expect(provisionalFifthStarts.isEmpty)
        } catch {
            await server.release("POST /v1/bundles")
            await runner.stop()
            await ana.engine.setActive(false)
            await ben.engine.setActive(false)
            throw error
        }

        // Release the hold so the held bundle request drains cleanly before teardown.
        await server.release("POST /v1/bundles")
        let waitState = LastWaitState()
        do {
            try await eventually("4th and 5th ack and drain on Ana after reconnect") {
                let fourthRow = await storedMessageAck(ana, clientID: fourthClient)
                let fifthRow = await storedMessageAck(ana, clientID: fifthClient)
                let queued = await server.queuedEnvelopes("ana")

                let fourthRowAcked = fourthRow.isAcked
                let fifthRowAcked = fifthRow.isAcked
                let anaQueueDrained = queued == 0

                if !(fourthRowAcked && fifthRowAcked && anaQueueDrained) {
                    var failed: [String] = []
                    if !fourthRowAcked { failed.append("fourthRowAcked=false(seq=\(String(describing: fourthRow.seq)),serverAt=\(String(describing: fourthRow.serverAt)),state=\(String(describing: fourthRow.state)))") }
                    if !fifthRowAcked { failed.append("fifthRowAcked=false(seq=\(String(describing: fifthRow.seq)),serverAt=\(String(describing: fifthRow.serverAt)),state=\(String(describing: fifthRow.state)))") }
                    if !anaQueueDrained { failed.append("anaQueueDrained=false(queued=\(queued))") }
                    waitState.record(failed.joined(separator: ", "))
                }
                return fourthRowAcked && fifthRowAcked && anaQueueDrained
            }
        } catch {
            Issue.record("Timed out waiting for 4th and 5th ack and drain on Ana after reconnect; false conditions: \(waitState.read())")
            throw error
        }
        await runner.runPassAndWait()
        let settledAfterAck = await runner.waitUntilSettled(within: 10)
        #expect(settledAfterAck == true)

        let postAckFacts = await facts.snapshot()
        let postAckFifthFold = postAckFacts.foldsByKey[fifthKey]
        let postAckFifthItem = await countdown(ana, fifthID, in: conversationID)
        let liveAfterAck = activityKit.liveSnapshot()
        let liveKeysAfterAck = Set(liveAfterAck.map(\.key))
        let fifthLiveAfterAck = liveKeysAfterAck.contains(fifthKey)
        let postAckFifthStarts = activityKit.startedKeys.filter { $0 == fifthKey }

        #expect(postAckFifthFold == nil)
        #expect(postAckFifthItem == nil)
        #expect(fifthLiveAfterAck == false)
        #expect(postAckFifthStarts.isEmpty)

        await runner.stop()
        await ana.engine.setActive(false)
        await ben.engine.setActive(false)
    }
}

/// A stand-in for the on-device model: one fixed answer, and what it was asked, from where.
final class FakeShortener: CountdownLabelShortening, @unchecked Sendable {
    private let lock = NSLock()
    private let answer: String?
    private var asked: [String] = []
    private var onMain = false

    init(answer: String?) { self.answer = answer }

    var calls: [String] { lock.withLock { asked } }
    var calledOnMain: Bool { lock.withLock { onMain } }

    /// Synchronous, so it may read `Thread.isMainThread`, which async code cannot.
    private static func onMainThread() -> Bool { Thread.isMainThread }

    func shorten(_ text: String, maxCharacters: Int) async -> String? {
        let main = Self.onMainThread()
        lock.withLock {
            asked.append(text)
            if main { onMain = true }
        }
        return answer
    }
}
