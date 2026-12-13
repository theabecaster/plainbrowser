import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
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

    /// Real engine + `EngineCountdownFacts` + `CountdownEffectsRunner` + port fakes:
    /// 1. Countdown arrives -> In arms reminder with 3-part ID `countdown.<accountTag>.<key>` and
    ///    starts local Live Activity card + writes App Group record.
    /// 2. Can't removes pending reminder at once, ends the live card, and deletes the record.
    /// 3. Real `engine.signOut()` removes every reminder (3-part and legacy 2-part), card, and
    ///    App Group record for that account and closes `signOutOpen`.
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
        let facts = EngineCountdownFacts(
            engine: ben.engine,
            effectsStore: effectsStore,
            clock: clock,
            isForeground: { true }
        )
        let lock = CountdownEffectLock()
        let runner = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: recordStore,
            clock: clock,
            lock: lock,
            facts: facts,
            scheduleBoundaryTimer: false
        )
        ben.engine.attachCountdownEffects(runner)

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
        #expect(cards1.first?.key == key1 && cards1.first?.accountTag == benTag)
        #expect(recordStore.record(for: key1)?.label == "Dinner")
        let afterIn = await countdown(ben, id1, in: group)
        #expect(afterIn?.myAnswer == CountdownAnswer.going)

        // 2. Can't removes the pending reminder at once, ends the live card, and clears the record.
        await runner.handleCant(key: key1, fromRow: false)
        await runner.waitUntilIdle()

        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(recordStore.record(for: key1) == nil)
        let afterCant = await countdown(ben, id1, in: group)
        #expect(afterCant?.myAnswer == CountdownAnswer.out)

        // 3. Countdown #2 arrives -> armed with 3-part ID + live card + legacy 2-part notification;
        //    real `ben.engine.signOut()` clears everything of Ben's account and closes `signOutOpen`.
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

        // Seed a legacy 2-part notification too so sign-out proves pre-L2 cleanup.
        try await notifications.add(CountdownReminderPayload(
            id: "countdown.legacyOld", key: "legacyOld", accountTag: "", fireServerMs: baseNowMs + 300_000,
            intervalSeconds: 300, redacted: false, endServerMs: baseNowMs + 300_000,
            title: "Ana", subtitle: "Now", body: "Legacy", isMine: false,
            conversationID: group, thread: nil, senderAccountID: "s1", seq: 1
        ))
        #expect(notifications.pendingSnapshot().count == 2)

        try await ben.engine.signOut()
        await runner.waitUntilIdle()

        #expect(notifications.pendingSnapshot().isEmpty)
        #expect(notifications.deliveredSnapshot().isEmpty)
        #expect(activityKit.liveSnapshot().isEmpty)
        #expect(recordStore.snapshot().records.isEmpty)

        let openAfterSignOut = await effectsStore.openSignOutAccountTag(preferred: benTag)
        #expect(openAfterSignOut == nil)
        let finalSnap = await facts.snapshot()
        #expect(finalSnap.signedInAccountTag == nil)
        #expect(finalSnap.signOutOpenForAccountTag == nil)

        await runner.stop()
        await ana.engine.setActive(false)
    }

    /// Real engine triggers: Hide immediately redacts reminder & App Group record, and Leave
    /// removes reminder, ends live card, and clears record via engine-fired runner triggers.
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
        let runner = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: recordStore,
            clock: clock,
            lock: CountdownEffectLock(),
            facts: facts,
            scheduleBoundaryTimer: false
        )
        ben.engine.attachCountdownEffects(runner)

        let id = await sendCountdown(ana, "Secret spot", seconds: 600, in: group)
        try await eventually("countdown reaches Ben") {
            let item = await countdown(ben, id, in: group)
            return item?.phase == .running
        }
        let cdRaw = await countdown(ben, id, in: group)
        let cd = try #require(cdRaw)
        await runner.handleAnswer(.going, for: cd.key, fromRow: false)
        await runner.waitUntilIdle()
        #expect(notifications.pendingSnapshot().first?.redacted == false)
        #expect(recordStore.record(for: cd.key)?.words == .full)

        // Engine `setHidden(true)` triggers `runner.handleHide(key:)`.
        let hid = await ben.engine.setHidden(true, messageID: id, conversationID: group)
        #expect(hid == true)
        try await eventually("Hide redacts reminder and record") {
            await runner.waitUntilIdle()
            let req = notifications.pendingSnapshot().first
            let rec = recordStore.record(for: cd.key)
            return req?.redacted == true && rec?.words == .redacted && rec?.label == nil
        }

        // Engine `changeGroup(.leave)` triggers `runner.handleLeave()`.
        try await ben.engine.changeGroup(conversationID: group, change: .leave)
        try await eventually("Leave clears reminder, card, and record") {
            await runner.waitUntilIdle()
            return notifications.pendingSnapshot().isEmpty
                && activityKit.liveSnapshot().isEmpty
                && recordStore.record(for: cd.key) == nil
        }

        await runner.stop()
        await ana.engine.setActive(false)
        await ben.engine.setActive(false)
    }
}
