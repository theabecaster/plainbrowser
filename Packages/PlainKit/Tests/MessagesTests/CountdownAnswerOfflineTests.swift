import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import Testing

/// The user's own countdown answer counts at once, everywhere (fix-answers-followup), read
/// through the engine's real path: Ben answers offline (his bundles held by the server), changes
/// his answer, then takes it back, and his own screen shows each step at once: in the answers,
/// as `myAnswer`, and never as a chip as well.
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
            // His own reaction is no chip (a count of 0 keeps the menus' state); Cy's 👍 is her answer.
            #expect(shown.reactions.allSatisfy { $0.count == 0 }, "\(step): no chip, \(shown.reactions)")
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

    /// Once a countdown has settled (here: cancelled), the answer's emoji is no longer the user's
    /// reaction (answers-polish, approved 2026-12-15): (3) a removal decided while it ran does
    /// nothing, never a silent withdrawal; (1) 👍 again is a new, real reaction that the others
    /// see as a chip while the record keeps Ben in; (2) 👍 once more takes back only that one, and
    /// the old answer does not come back as a chip.
    @Test func theAnswersEmojiAfterTheEnd() async throws {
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
        try await ben.engine.answerCountdown(.going, messageID: msgID, conversationID: group)
        try await eventually("Ana sees Ben in") { await item(ana, msgID, in: group)?.countdown?.answers.contains { $0.person.handle == "ben" } == true }
        try await ana.engine.changeCountdown(messageID: msgID, conversationID: group, change: .cancel, words: "Cancelled the countdown")
        try await eventually("Ben sees it cancelled") { await item(ben, msgID, in: group)?.countdown?.phase == .cancelled }

        @Sendable func benIn(_ d: TestDevice) async -> Bool {
            await item(d, msgID, in: group)?.countdown?.answers.contains { $0.person.handle == "ben" && $0.answer == .going } == true
        }
        @Sendable func thumbs(_ d: TestDevice) async -> Int {
            await item(d, msgID, in: group)?.reactions.first { $0.emoji == "👍" }?.count ?? 0
        }
        // Settled: Ben's answer is not his reaction in the menus.
        let mineShown = await item(ben, msgID, in: group)?.reactions.contains { $0.includesMe }
        #expect(mineShown == false)

        // (3) The menu opened while it ran (👍 shown as his): the tap takes it back. Nothing happens.
        try await ben.engine.react(emoji: nil, messageID: msgID, conversationID: group)
        try await Task.sleep(for: .milliseconds(300))
        let stayed = await benIn(ana), stayedHere = await benIn(ben), chip3 = await thumbs(ana)
        #expect(stayed && stayedHere, "the answer stays")
        #expect(chip3 == 0, "no chip")

        // (1) 👍 from the menu now: a new, real reaction, a chip for everyone; the record keeps him in.
        try await ben.engine.react(emoji: "👍", messageID: msgID, conversationID: group)
        try await eventually("Ana and Cy see Ben's new 👍") {
            let a = await thumbs(ana), c = await thumbs(cy)
            return a == 1 && c == 1
        }
        let own1 = await thumbs(ben)
        #expect(own1 == 1)
        let r1 = await benIn(ana), r2 = await benIn(cy), r3 = await benIn(ben)
        #expect(r1 && r2 && r3, "the record never changes")

        // (2) 👍 again: only that one goes; the old answer does not come back as a chip.
        try await ben.engine.react(emoji: nil, messageID: msgID, conversationID: group)
        try await eventually("Ana's chip goes") {
            let a = await thumbs(ana), c = await thumbs(cy)
            return a == 0 && c == 0
        }
        let own2 = await thumbs(ben)
        #expect(own2 == 0)
        let s1 = await benIn(ana), s2 = await benIn(cy)
        #expect(s1 && s2, "still in")
    }
}
