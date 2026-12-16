import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// The answer's emoji once a countdown has ended, naturally too (answers-after-end, approved
/// 2026-12-15): it is no longer the user's reaction in the menus; the same emoji is a new, real
/// reaction everyone sees while the record keeps the answer; that one alone is taken back by the
/// next tap; and a tap decided while the menu still showed the answer does nothing, never a
/// silent withdrawal. The end is decided on the server's clock, never the phone's (Codex on
/// 1e04f0139, findings 1 to 4).
@Suite(.serialized, .timeLimit(.minutes(2))) struct CountdownAnswerAfterEndTests {
    private func person(_ name: String, server: FakeServer, clock: TestClock? = nil, phoneSkewMs: UInt64 = 0, directory: URL? = nil)
        async throws -> TestDevice {
        var now: (@Sendable () -> UInt64)?
        var serverTime = ServerTime()
        if let clock {
            let skew = phoneSkewMs
            now = { @Sendable in clock.now + skew }
            serverTime = ServerTime(continuousNs: { @Sendable in clock.now * 1_000_000 }, bootSession: { @Sendable in 1 })
        }
        let device = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: InMemorySecretStore(), directory: directory,
            sleep: CountdownEngineTests.fastSleep, now: now, serverTime: serverTime
        )
        try await device.signUp(name: name, handle: name)
        await device.engine.setActive(true)
        try await eventually("stream") { await device.probe.connection == .connected }
        return device
    }

    private func group(_ ana: TestDevice, _ others: [TestDevice]) async throws -> String {
        var ids = [String]()
        for d in others {
            let id = await d.accountID
            ids.append(id)
            _ = try await ana.engine.openConversation(withAccount: id)
        }
        let group = try await ana.engine.createGroup(name: "Game night", memberAccountIDs: ids)
        for d in others {
            try await eventually("group arrives") { await d.probe.conversations.contains { $0.id == group } }
        }
        return group
    }

    private func countdown(_ ana: TestDevice, seconds: Int, in group: String) async -> String {
        let now = await ana.engine.nowMs
        let id = Identifiers.makeClientID(nowMs: now).uuidString
        await ana.engine.send(
            OutgoingMessage(text: "I'm on", countdown: OutgoingCountdown(durationS: seconds, words: "1 min", emptyText: "On in 1 min")),
            id: id, sentAt: Date(), conversationID: group
        )
        return id
    }

    private func item(_ d: TestDevice, _ id: String, _ group: String) async -> MessageItem? {
        await d.engine.messages(conversationID: group, limit: 200).items.first { $0.id == id }
    }

    private func thumbs(_ d: TestDevice, _ id: String, _ group: String) async -> Int {
        await item(d, id, group)?.reactions.first { $0.emoji == "👍" }?.count ?? 0
    }

    private func isIn(_ d: TestDevice, _ who: String, _ id: String, _ group: String) async -> Bool {
        await item(d, id, group)?.countdown?.answers.contains { $0.person.handle == who && $0.answer == .going } == true
    }

    /// Conditions 1 to 3 after a natural end, on the server's clock (finding 1: never the phone's).
    @Test func afterANaturalEnd() async throws {
        let server = FakeServer()
        let clock = TestClock()
        await server.useClock(clock)
        let ana = try await person("ana", server: server, clock: clock)
        let ben = try await person("ben", server: server, clock: clock)
        let cy = try await person("cy", server: server, clock: clock)
        let g = try await group(ana, [ben, cy])
        let id = await countdown(ana, seconds: 60, in: g)
        try await eventually("Ben has it") { await item(ben, id, g)?.countdown?.phase == .running }
        try await ben.engine.answerCountdown(.going, messageID: id, conversationID: g)
        try await eventually("Ana sees Ben in") { await isIn(ana, "ben", id, g) }
        // While it runs, 👍 is his answer, his in the menus.
        let mineRunning = await item(ben, id, g)?.reactions.first { $0.emoji == "👍" }?.includesMe
        #expect(mineRunning == true)

        clock.advance(120)
        // A request samples the server's clock again.
        _ = try? await ben.engine.openConversation(withAccount: await ana.accountID)
        try await eventually("Ben sees it ended") { await item(ben, id, g)?.countdown?.phase == .ended }
        let mineEnded = await item(ben, id, g)?.reactions.contains { $0.includesMe }
        #expect(mineEnded == false, "no longer his reaction in the menus")

        // (3) A removal decided while the menu still showed the answer: nothing.
        try await ben.engine.react(emoji: nil, messageID: id, conversationID: g)
        try await Task.sleep(for: .milliseconds(300))
        let kept = await isIn(ana, "ben", id, g), chip = await thumbs(ana, id, g)
        #expect(kept, "never a silent withdrawal")
        #expect(chip == 0)

        // (1) 👍 now: a new reaction for everyone; the record keeps him in.
        try await ben.engine.react(emoji: "👍", messageID: id, conversationID: g)
        try await eventually("Ana and Cy see Ben's 👍") {
            let a = await thumbs(ana, id, g), c = await thumbs(cy, id, g)
            return a == 1 && c == 1
        }
        let r1 = await isIn(ana, "ben", id, g), r2 = await isIn(cy, "ben", id, g)
        #expect(r1 && r2, "the record never changes")

        // (2) Again: only that one goes; the answer does not come back as a chip.
        try await ben.engine.react(emoji: nil, messageID: id, conversationID: g)
        try await eventually("the chip goes") {
            let a = await thumbs(ana, id, g), c = await thumbs(cy, id, g)
            return a == 0 && c == 0
        }
        let s1 = await isIn(ana, "ben", id, g)
        #expect(s1)
    }

    /// Finding 1: a phone clock ahead (past the end of a one-minute countdown) says nothing; while the server says it runs, the
    /// answer's emoji stays the answer (a removal takes it back, the same emoji does nothing).
    @Test func aPhoneClockAheadIsNotTheEnd() async throws {
        let server = FakeServer()
        let clock = TestClock()
        await server.useClock(clock)
        let ana = try await person("ana", server: server, clock: clock)
        let ben = try await person("ben", server: server, clock: clock, phoneSkewMs: 120_000)
        let g = try await group(ana, [ben])
        let id = await countdown(ana, seconds: 60, in: g)
        // His phone reads the countdown by its own clock until a server sample (here, its
        // display may already say ended); the decisions below are the server's.
        try await eventually("Ben has it") { await item(ben, id, g)?.countdown != nil }
        try await ben.engine.answerCountdown(.going, messageID: id, conversationID: g)
        try await eventually("Ana sees Ben in") { await isIn(ana, "ben", id, g) }
        try await ben.engine.react(emoji: "👍", messageID: id, conversationID: g)
        try await Task.sleep(for: .milliseconds(300))
        let chip = await thumbs(ana, id, g)
        #expect(chip == 0, "no fresh reaction while it runs on the server")
        try await ben.engine.react(emoji: nil, messageID: id, conversationID: g)
        try await eventually("the removal takes the answer back") { !(await isIn(ana, "ben", id, g)) }
    }

    /// Finding 3: an answer that reached the server after the cancel was not counted: it is an
    /// ordinary reaction, shown as a chip, and the user can take it back.
    @Test func anAnswerAfterTheCancelIsAReaction() async throws {
        let server = FakeServer()
        let ana = try await person("ana", server: server)
        let ben = try await person("ben", server: server)
        let g = try await group(ana, [ben])
        let id = await countdown(ana, seconds: 600, in: g)
        try await eventually("Ben has it") { await item(ben, id, g)?.countdown?.phase == .running }
        await server.holdBundles(of: "ben", true)
        try await ben.engine.answerCountdown(.going, messageID: id, conversationID: g)
        try await ana.engine.changeCountdown(messageID: id, conversationID: g, change: .cancel, words: "Cancelled the countdown")
        try await eventually("the cancel is on the server first") {
            let phase = await item(ana, id, g)?.countdown?.phase
            return phase == .cancelled
        }
        await server.holdBundles(of: "ben", false)
        try await eventually("Ana sees Ben's 👍 as a reaction") { await thumbs(ana, id, g) == 1 }
        let counted = await isIn(ana, "ben", id, g)
        #expect(!counted, "not an answer: it came after the cancel")
        try await eventually("Ben sees it cancelled") { await item(ben, id, g)?.countdown?.phase == .cancelled }
        try await ben.engine.react(emoji: nil, messageID: id, conversationID: g)
        try await eventually("Ben can take it back") { await thumbs(ana, id, g) == 0 }
    }

    /// Finding 2, through the countdown runner: a removal after the end on the tap's own server
    /// moment is stored as ignored, never left queued with nothing to send; 👍 after it is a new
    /// reaction everyone sees.
    @Test func theRunnerStoresAKeptAnswerAsIgnored() async throws {
        let server = FakeServer()
        // The server's clock moves with the runner's, so the new 👍 is stamped after the end.
        let serverClock = TestClock()
        await server.useClock(serverClock)
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-after-end-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let ana = try await person("ana", server: server)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let ben = try await person("ben", server: server, directory: benDir)
        let g = try await group(ana, [ben])
        let base = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: base, sampled: true, bootSession: 1)
        let recordStore = FakeRecordStore()
        let runner = CountdownEffectsRunner(
            notifications: FakeNotificationCenter(clock: clock),
            activityKit: FakeActivityKit(clock: clock, recordStore: recordStore),
            recordStore: recordStore,
            clock: clock,
            lock: CountdownEffectLock(),
            facts: EngineCountdownFacts(engine: ben.engine, effectsStore: CountdownAccountEffectsStore(storeDirectory: benDir), clock: clock, isForeground: { true }),
            scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(runner)
        let id = await countdown(ana, seconds: 60, in: g)
        try await eventually("Ben has it") { await item(ben, id, g)?.countdown?.phase == .running }
        let key = try #require(await item(ben, id, g)?.countdown?.key)
        await runner.handleAnswer(.going, for: key, fromRow: false)
        await runner.waitUntilSettled()
        try await eventually("Ana sees Ben in") { await isIn(ana, "ben", id, g) }

        // The taps' own server moment is past the end.
        clock.advanceServer(byMs: 120_000)
        serverClock.advance(120)
        _ = await runner.handlePlainReaction(key: key, payload: CountdownPlainReactionPayload(emoji: nil, remove: true))
        await runner.waitUntilSettled()
        let tag = try #require(await ben.engine.countdownAccountTag())
        let store = try #require(await ben.engine.store)
        let actions = try await store.read { db in try CountdownActionStore.readStoredActions(accountTag: tag, key: key, in: db) }
        let last = try #require(actions.last)
        #expect(last.action.sentState == .ignored, "kept, and nothing left queued: \(last.action.sentState)")
        let stillIn = await isIn(ana, "ben", id, g)
        #expect(stillIn)

        _ = await runner.handlePlainReaction(key: key, payload: CountdownPlainReactionPayload(emoji: "👍", remove: false))
        await runner.waitUntilSettled()
        try await eventually("Ana sees Ben's new 👍") { await thumbs(ana, id, g) == 1 }
        let recordIn = await isIn(ana, "ben", id, g)
        #expect(recordIn)
    }
}
