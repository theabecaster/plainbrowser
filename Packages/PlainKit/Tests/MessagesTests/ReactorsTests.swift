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
