import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// Who reacted with what (reaction-who): read for one message when the reactions' card opens, in
/// the chips' order, the people by when they reacted; nobody this account blocked; nothing on an
/// unsent message.
@Suite struct ReactorsTests {
    @Test func namesEachReactionInOrderAndLeavesOutTheBlocked() async throws {
        let pair = try await Pair.make()
        let id = await pair.ana.send("trail at 9?", in: pair.conversation)
        try await eventually("Ben has it") { await pair.ben.texts(in: pair.conversation) == ["trail at 9?"] }
        try await pair.ben.engine.react(emoji: "😂", messageID: id, conversationID: pair.conversation)
        try await eventually("Ana sees Ben's") { await pair.ana.item("trail at 9?", in: pair.conversation)?.reactions.isEmpty == false }
        try await pair.ana.engine.react(emoji: "❤️", messageID: id, conversationID: pair.conversation)
        try await eventually("Ana's own shows") { await pair.ana.item("trail at 9?", in: pair.conversation)?.reactions.count == 2 }
        let item = try #require(await pair.ana.item("trail at 9?", in: pair.conversation))
        let author = item.sender.accountID

        let found = await pair.ana.engine.reactors(conversationID: pair.conversation, messageID: id, author: author)
        #expect(found.map(\.emoji) == ["😂", "❤️"])
        #expect(found.map(\.count) == [1, 1])
        let ben = try #require(found.first?.people.first)
        #expect(!ben.isMe && ben.accountID.caseInsensitiveCompare(author) != .orderedSame)
        #expect(found.last?.people.first?.isMe == true && found.last?.includesMe == true)
        // The chips agree with the card: same emoji, same order, same counts.
        #expect(item.reactions.map(\.emoji) == found.map(\.emoji))
        #expect(item.reactions.map(\.count) == found.map(\.count))

        // A message the read cannot find (another author's id): nobody.
        #expect(await pair.ana.engine.reactors(conversationID: pair.conversation, messageID: id, author: ben.accountID).isEmpty)

        // Ids have one spelling in the store (`ID16.uuidString`, lowercase, as `contact`): another
        // spelling is refused before anything is written, so the reads compare them as they are.
        await #expect(throws: MessagesError.notFound) { try await pair.ana.engine.setBlocked(true, accountID: ben.accountID.uppercased()) }
        // Blocked: Ben's reaction leaves the card and the chips' count.
        try await pair.ana.engine.setBlocked(true, accountID: ben.accountID)
        let stored = try await #require(pair.ana.engine.store).read { db in try String.fetchAll(db, sql: "SELECT account_id FROM block") }
        #expect(stored == [ben.accountID])
        let afterBlock = await pair.ana.engine.reactors(conversationID: pair.conversation, messageID: id, author: author)
        #expect(afterBlock.map(\.emoji) == ["❤️"])
        // And out of the chips' count: the pill and the card agree.
        try await eventually("the chips leave Ben out") {
            await pair.ana.item("trail at 9?", in: pair.conversation)?.reactions.map(\.emoji) == ["❤️"]
        }
        await pair.stop()
    }

    @Test func unsentHasNobody() async throws {
        let pair = try await Pair.make()
        let id = await pair.ana.send("oops", in: pair.conversation)
        try await eventually("Ben has it") { await pair.ben.texts(in: pair.conversation) == ["oops"] }
        try await pair.ben.engine.react(emoji: "👍", messageID: id, conversationID: pair.conversation)
        try await eventually("reaction") { await pair.ana.item("oops", in: pair.conversation)?.reactions.isEmpty == false }
        let author = try #require(await pair.ana.item("oops", in: pair.conversation)).sender.accountID
        #expect(await pair.ana.engine.reactors(conversationID: pair.conversation, messageID: id, author: author).count == 1)
        try await pair.ana.engine.unsend(messageID: id, conversationID: pair.conversation)
        #expect(await pair.ana.engine.reactors(conversationID: pair.conversation, messageID: id, author: author).isEmpty)
        await pair.stop()
    }

    @Test func groupsByFirstComingEmoji() {
        let a = MessageItem.Sender(accountID: "a", handle: "a", isMe: false)
        let b = MessageItem.Sender(accountID: "b", handle: "b", isMe: true)
        let c = MessageItem.Sender(accountID: "c", handle: "c", isMe: false)
        let grouped = MessagesEngine.groupReactors([(emoji: "👍", sender: a), (emoji: "❤️", sender: b), (emoji: "👍", sender: c)])
        #expect(grouped.map(\.emoji) == ["👍", "❤️"])
        #expect(grouped.first?.people.map(\.accountID) == ["a", "c"])
        #expect(grouped.first?.senders == ["a", "c"] && grouped.first?.count == 2 && grouped.first?.includesMe == false)
        #expect(grouped.last?.includesMe == true)
    }
}

/// Who reacted, read the way the app asks (owner, 2026-12-19: "nothing happens when I tap the
/// reaction emojis"): through `MessagesService`, with each id spelled as the chat screen spells it
/// (`MessagesServiceModel.reactors(of:in:)`: a Foundation `UUID`'s text for the message, lowercase
/// for the author and the conversation). The store keeps ids in lowercase and `ID16` reads only
/// that form, so an uppercase message id found nobody and the card closed before it opened.
// Not on the main actor: in the iOS run the other suites keep it busy, and the waits here would
// starve (both tests ran out there on 2026-12-19, and passed alone). Only the service's calls hop.
@Suite(.serialized, .timeLimit(.minutes(2))) struct ReactorsServiceTests {
    let server = FakeServer()

    private func person(_ name: String) async throws -> TestDevice {
        let d = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", sleep: GroupSeenTests.fastSleep)
        try await d.signUp(name: name, handle: name)
        await d.engine.setActive(true)
        try await eventually("stream") { await d.probe.connection == .connected }
        return d
    }

    /// The ids as the chat screen has them: `UUID`s, turned back into text as the app does.
    private func asked(
        _ service: MessagesService, message: String, author: String, conversation: String
    ) async throws -> [MessageItem.Reaction] {
        let messageID = try #require(UUID(uuidString: message)), authorID = try #require(UUID(uuidString: author))
        let conversationID = try #require(UUID(uuidString: conversation))
        return await service.reactors(
            messageID: messageID.uuidString, author: authorID.uuidString.lowercased(), conversationID: conversationID.uuidString.lowercased()
        )
    }

    @Test func aGroupMessageNamesEveryoneWhoReacted() async throws {
        let ana = try await person("ana"), ben = try await person("ben"), cy = try await person("cy")
        var ids = [String]()
        for d in [ben, cy] {
            let id = await d.accountID
            ids.append(id)
            _ = try await ana.engine.openConversation(withAccount: id)
        }
        let group = try await ana.engine.createGroup(name: "Trip", memberAccountIDs: ids)
        for d in [ben, cy] {
            try await eventually("the group reaches everyone") { await d.probe.conversations.contains { $0.id == group } }
        }
        // Ben's message, then Ana's own: the card opens on both.
        let theirs = await ben.send("trail at 9?", in: group)
        try await eventually("Ana has it") { await ana.item("trail at 9?", in: group) != nil }
        try await eventually("Cy has it") { await cy.item("trail at 9?", in: group) != nil }
        let mine = await ana.send("in", in: group)
        try await eventually("Ben has Ana's") { await ben.item("in", in: group) != nil }
        try await eventually("Cy has Ana's") { await cy.item("in", in: group) != nil }
        // One after another, each seen by Ana before the next: the card's order is the reactions'.
        for (id, text) in [(theirs, "trail at 9?"), (mine, "in")] {
            for (n, (d, emoji)) in [(ben, "👍"), (cy, "😂"), (ana, "👍")].enumerated() {
                try await d.engine.react(emoji: emoji, messageID: id, conversationID: group)
                try await eventually("Ana sees \(n + 1) on \(text)") {
                    await ana.item(text, in: group)?.reactions.map(\.count).reduce(0, +) == n + 1
                }
            }
        }
        let service = await MessagesService(backend: ana.engine)
        for text in ["trail at 9?", "in"] {
            try await eventually("Ana sees all three on \(text)") {
                await ana.item(text, in: group)?.reactions.map(\.count).reduce(0, +) == 3
            }
            let item = try #require(await ana.item(text, in: group))
            let found = try await asked(service, message: item.id, author: item.sender.accountID, conversation: group)
            #expect(found.map(\.emoji) == ["👍", "😂"], "\(text)")
            #expect(found.map(\.count) == [2, 1], "\(text)")
            let names = found.map { $0.people.map(\.shownName) }
            #expect(names == [["ben", "ana"], ["cy"]], "\(text)")
            #expect(found.first?.includesMe == true)
        }
        for d in [ana, ben, cy] {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    @Test func aDirectMessageNamesTheOtherPersonAndMe() async throws {
        let pair = try await Pair.make()
        let id = await pair.ben.send("trail at 9?", in: pair.conversation)
        try await eventually("Ana has it") { await pair.ana.item("trail at 9?", in: pair.conversation) != nil }
        try await pair.ben.engine.react(emoji: "❤️", messageID: id, conversationID: pair.conversation)
        // Ben's reaction reaches Ana before hers, so the order (first reacted, first listed) is fixed.
        try await eventually("Ana sees Ben's") { await pair.ana.item("trail at 9?", in: pair.conversation)?.reactions.count == 1 }
        try await pair.ana.engine.react(emoji: "😂", messageID: id, conversationID: pair.conversation)
        try await eventually("both show") { await pair.ana.item("trail at 9?", in: pair.conversation)?.reactions.count == 2 }
        let item = try #require(await pair.ana.item("trail at 9?", in: pair.conversation))
        let found = try await asked(
            await MessagesService(backend: pair.ana.engine), message: item.id, author: item.sender.accountID, conversation: pair.conversation
        )
        #expect(found.map(\.emoji) == ["❤️", "😂"])
        #expect(found.map { $0.people.map(\.shownName) } == [["ben"], ["ana"]])
        await pair.stop()
    }
}
