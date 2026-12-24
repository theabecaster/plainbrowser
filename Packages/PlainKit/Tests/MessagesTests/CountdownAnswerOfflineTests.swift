import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// The user's own countdown answer counts at once, everywhere (fix-answers-followup), read
/// through the engine's real path: Ben answers offline (his bundles held by the server), changes
/// his answer, then takes it back, and his own screen shows each step at once: in the answers,
/// as `myAnswer`, and as his reaction chip (answers-as-reactions).
@Suite(.serialized, .timeLimit(.minutes(1))) struct CountdownAnswerOfflineTests {
    private func makePerson(_ name: String, server: FakeServer) async throws -> TestDevice {
        let device = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: InMemorySecretStore(), sleep: CountdownEngineTests.fastSleep
        )
        try await device.signUp(name: name, handle: name)
        await device.engine.setActive(true)
        try await eventually("stream") { await device.probe.connection == .connected }
        return device
    }

    private func item(_ d: TestDevice, _ id: String, in conversation: String) async -> MessageItem? {
        await d.engine.messages(conversationID: conversation, limit: 200).items.first { $0.id == id }
    }

    @Test func anOfflineAnswerChangedThenTakenBack() async throws {
        let server = FakeServer()
        let ana = try await makePerson("ana", server: server)
        let ben = try await makePerson("ben", server: server)
        let cy = try await makePerson("cy", server: server)
        var ids = [String]()
        for d in [ben, cy] {
            let id = await d.accountID
            ids.append(id)
            _ = try await ana.engine.openConversation(withAccount: id)
        }
        let group = try await ana.engine.createGroup(name: "Game night", memberAccountIDs: ids)
        for d in [ben, cy] {
            try await eventually("group arrives") { await d.probe.conversations.contains { $0.id == group } }
        }
        let now = await ana.engine.nowMs
        let msgID = Identifiers.makeClientID(nowMs: now).uuidString
        await ana.engine.send(
            OutgoingMessage(text: "I'm on", countdown: OutgoingCountdown(durationS: 600, words: "10 min", emptyText: "On in 10 min")),
            id: msgID, sentAt: Date(), conversationID: group
        )
        try await eventually("Ben has it") { await item(ben, msgID, in: group)?.countdown?.phase == .running }

        // Cy's In is confirmed; then Ben goes offline (nothing of his reaches the server).
        try await cy.engine.answerCountdown(.going, messageID: msgID, conversationID: group)
        try await eventually("Ben sees Cy in") { await item(ben, msgID, in: group)?.countdown?.answers.contains { $0.person.handle == "cy" } == true }
        await server.holdBundles(of: "ben", true)

        func check(_ step: String, mine: CountdownAnswer?) async throws {
            let shown = try #require(await item(ben, msgID, in: group), "\(step): the message")
            let c = try #require(shown.countdown, "\(step): the countdown")
            #expect(c.myAnswer == mine, "\(step): myAnswer")
            #expect(c.answers.first { $0.person.isMe }?.answer == mine, "\(step): his own answer in the answers, at once")
            #expect(c.answers.contains { $0.person.handle == "cy" && $0.answer == .going }, "\(step): Cy stays")
            // The answers are the message's reactions (answers-as-reactions): Cy's 👍, and his own
            // emoji at once, offline too, his in the menus.
            var expected = ["👍": 1]
            if let mine { expected[mine.emoji, default: 0] += 1 }
            let chips = Dictionary(shown.reactions.map { ($0.emoji, $0.count) }, uniquingKeysWith: +)
            #expect(chips == expected, "\(step): \(shown.reactions)")
            #expect(shown.reactions.first { $0.includesMe }?.emoji == mine?.emoji, "\(step): his reaction in the menus")
        }
        try await ben.engine.answerCountdown(.going, messageID: msgID, conversationID: group)
        try await check("In, offline", mine: .going)
        try await ben.engine.answerCountdown(.late, messageID: msgID, conversationID: group)
        try await check("changed to Late, offline", mine: .late)
        try await ben.engine.answerCountdown(nil, messageID: msgID, conversationID: group)
        try await check("taken back, offline", mine: nil)

        // Back online: the server's order settles on the same.
        await server.holdBundles(of: "ben", false)
        try await eventually("Ana sees no answer from Ben") {
            let c = await item(ana, msgID, in: group)?.countdown
            return c?.answers.contains { $0.person.handle == "ben" } == false && c?.answers.contains { $0.person.handle == "cy" } == true
        }
    }

    /// A 👍 from the reaction menu is the vote (answers-as-reactions), for the sender and the others
    /// alike; ❤️ is no vote and takes the vote back (one reaction each). An older build's plain 👍
    /// (no `answer` member) counts by its emoji in the fold: `CountdownBodyTests.answerShapes`.
    @Test func aPlainThumbsUpIsAVote() async throws {
        let server = FakeServer()
        let ana = try await makePerson("ana", server: server)
        let ben = try await makePerson("ben", server: server)
        let id = await ben.accountID
        _ = try await ana.engine.openConversation(withAccount: id)
        let group = try await ana.engine.createGroup(name: "Game night", memberAccountIDs: [id])
        try await eventually("group arrives") { await ben.probe.conversations.contains { $0.id == group } }
        let now = await ana.engine.nowMs
        let msgID = Identifiers.makeClientID(nowMs: now).uuidString
        await ana.engine.send(
            OutgoingMessage(text: "I'm on", countdown: OutgoingCountdown(durationS: 600, words: "10 min", emptyText: "On in 10 min")),
            id: msgID, sentAt: Date(), conversationID: group
        )
        try await eventually("Ben has it") { await item(ben, msgID, in: group)?.countdown?.phase == .running }
        try await ben.engine.react(emoji: "👍", messageID: msgID, conversationID: group)
        try await eventually("Ana counts Ben in") {
            await item(ana, msgID, in: group)?.countdown?.answers.contains { $0.person.handle == "ben" && $0.answer == .going } == true
        }
        try await eventually("Ben's own fold too") {
            await item(ben, msgID, in: group)?.countdown?.answers.contains { $0.person.isMe && $0.answer == .going } == true
        }
        let chip = await item(ana, msgID, in: group)?.reactions.first { $0.emoji == "👍" }?.count
        #expect(chip == 1, "the chip is the vote")
        try await ben.engine.react(emoji: "❤️", messageID: msgID, conversationID: group)
        try await eventually("❤️ replaces the vote") {
            await item(ana, msgID, in: group)?.countdown?.answers.contains { $0.person.handle == "ben" } == false
        }
    }

    /// A plain 👍 stored before plain reactions counted (its event row has no `answer`, as this
    /// phone kept it from an older build's reaction) counts after the update by the emoji its
    /// reaction row still holds: once, and the same at every read (answers-as-reactions).
    @Test func aPlainReactionStoredBeforeTheRuleCounts() async throws {
        let server = FakeServer()
        let ana = try await makePerson("ana", server: server)
        let ben = try await makePerson("ben", server: server)
        let id = await ben.accountID
        _ = try await ana.engine.openConversation(withAccount: id)
        let group = try await ana.engine.createGroup(name: "Game night", memberAccountIDs: [id])
        try await eventually("group arrives") { await ben.probe.conversations.contains { $0.id == group } }
        let now = await ana.engine.nowMs
        let msgID = Identifiers.makeClientID(nowMs: now).uuidString
        await ana.engine.send(
            OutgoingMessage(text: "I'm on", countdown: OutgoingCountdown(durationS: 600, words: "10 min", emptyText: "On in 10 min")),
            id: msgID, sentAt: Date(), conversationID: group
        )
        try await eventually("Ben has it") { await item(ben, msgID, in: group)?.countdown?.phase == .running }
        try await ben.engine.answerCountdown(.going, messageID: msgID, conversationID: group)
        try await eventually("Ana counts Ben in") {
            await item(ana, msgID, in: group)?.countdown?.answers.contains { $0.person.handle == "ben" && $0.answer == .going } == true
        }
        // As an older build stored it: the event without its answer, the reaction row with 👍.
        let store = try #require(await ana.engine.store)
        try await store.write { db in try db.execute(sql: "UPDATE countdown_event SET answer = NULL WHERE kind = ?", arguments: [StoredCountdownEvent.reaction.rawValue]) }
        let cleared = try await store.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM countdown_event WHERE answer IS NOT NULL") ?? -1 }
        #expect(cleared == 0)
        for read in 1...2 {
            let c = try #require(await item(ana, msgID, in: group)?.countdown, "read \(read)")
            #expect(c.answers.filter { $0.person.handle == "ben" }.map(\.answer) == [.going], "read \(read): Ben in, once")
            let chip = await item(ana, msgID, in: group)?.reactions.first { $0.emoji == "👍" }?.count
            #expect(chip == 1, "read \(read): one chip")
        }
    }

    /// A plain 👍 kept from before the rule, then the countdown ends, then its person reacts
    /// otherwise: the answer was written on its event before the row moved on, so the finished
    /// countdown's result stays (Codex on b87).
    @Test func aLegacyVoteSurvivesAChangedReactionAfterTheEnd() async throws {
        let server = FakeServer()
        let ana = try await makePerson("ana", server: server)
        let ben = try await makePerson("ben", server: server)
        let id = await ben.accountID
        _ = try await ana.engine.openConversation(withAccount: id)
        let group = try await ana.engine.createGroup(name: "Game night", memberAccountIDs: [id])
        try await eventually("group arrives") { await ben.probe.conversations.contains { $0.id == group } }
        let now = await ana.engine.nowMs
        let msgID = Identifiers.makeClientID(nowMs: now).uuidString
        await ana.engine.send(
            OutgoingMessage(text: "I'm on", countdown: OutgoingCountdown(durationS: 600, words: "10 min", emptyText: "On in 10 min")),
            id: msgID, sentAt: Date(), conversationID: group
        )
        try await eventually("Ben has it") { await item(ben, msgID, in: group)?.countdown?.phase == .running }
        try await ben.engine.answerCountdown(.going, messageID: msgID, conversationID: group)
        try await eventually("Ana counts Ben in") {
            await item(ana, msgID, in: group)?.countdown?.answers.contains { $0.person.handle == "ben" && $0.answer == .going } == true
        }
        // As an older build stored it on Ana's phone: no answer on the event.
        let store = try #require(await ana.engine.store)
        try await store.write { db in try db.execute(sql: "UPDATE countdown_event SET answer = NULL WHERE kind = ?", arguments: [StoredCountdownEvent.reaction.rawValue]) }
        // It ends (cancelled), then Ben reacts ❤️: his 👍 row is replaced.
        try await ana.engine.changeCountdown(messageID: msgID, conversationID: group, change: .cancel, words: "Cancelled the countdown")
        try await eventually("Ben sees it cancelled") { await item(ben, msgID, in: group)?.countdown?.phase == .cancelled }
        try await ben.engine.react(emoji: "❤️", messageID: msgID, conversationID: group)
        try await eventually("Ana has Ben's ❤️") { await item(ana, msgID, in: group)?.reactions.contains { $0.emoji == "❤️" } == true }
        for read in 1...2 {
            let c = try #require(await item(ana, msgID, in: group)?.countdown, "read \(read)")
            #expect(c.answers.filter { $0.person.handle == "ben" }.map(\.answer) == [.going], "read \(read): the result stays")
        }
        let kept = try await store.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM countdown_event WHERE kind = ? AND answer = 'in'", arguments: [StoredCountdownEvent.reaction.rawValue]) ?? 0
        }
        #expect(kept == 1, "the answer written once on its event")
    }
}
