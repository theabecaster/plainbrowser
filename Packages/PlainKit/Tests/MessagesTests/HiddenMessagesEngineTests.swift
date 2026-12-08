import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import Testing

/// Hidden messages in the engine (docs/state-rules.md, "Messages: hidden messages"): a mark and
/// Hide Media are this account's own, shown in the list, the items and the quotes; the other
/// person is never told.
@Suite(.serialized) struct HiddenMessagesEngineTests {
    @Test func aMarkCoversTheListLineAndTheQuotesAndTheSenderIsNeverTold() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        let secret = await pair.ana.send("the secret", in: c)
        try await eventually("ben has it") { await pair.ben.texts(in: c) == ["the secret"] }
        let reply = await pair.ben.send("got it", in: c, replyTo: secret)
        try await eventually("ana has the reply") { await pair.ana.texts(in: c) == ["the secret", "got it"] }

        await pair.ben.engine.setHidden(true, messageID: secret, conversationID: c)
        try await eventually("marked") { await pair.ben.engine.messages(conversationID: c, limit: 50).items.first { $0.id == secret }?.isHidden == true }
        let items = await pair.ben.engine.messages(conversationID: c, limit: 50).items
        #expect(items.first { $0.id == reply }?.reply?.isHidden == true, "a quote of it says so")
        #expect(items.first { $0.id == reply }?.isHidden == false)

        // The newest message hidden: the list says only "Hidden message".
        let second = await pair.ana.send("another secret", in: c)
        try await eventually("ben has the second") { await pair.ben.texts(in: c).last == "another secret" }
        await pair.ben.engine.setHidden(true, messageID: second, conversationID: c)
        try await eventually("the list line") { await pair.ben.probe.conversations.first { $0.id == c }?.preview == HiddenLines.message }

        // Ana's side changes in nothing.
        try await Task.sleep(for: .milliseconds(200))
        #expect(await pair.ana.engine.messages(conversationID: c, limit: 50).items.allSatisfy { !$0.isHidden })
        #expect(await pair.ana.probe.conversations.first { $0.id == c }?.preview == "another secret")

        // Unhide: the line and the quote come back.
        await pair.ben.engine.setHidden(false, messageID: second, conversationID: c)
        await pair.ben.engine.setHidden(false, messageID: secret, conversationID: c)
        try await eventually("unhidden") { await pair.ben.probe.conversations.first { $0.id == c }?.preview == "another secret" }
        #expect(await pair.ben.engine.messages(conversationID: c, limit: 50).items.first { $0.id == reply }?.reply?.isHidden == false)
        await pair.stop()
    }

    @Test func hideMediaNamesTheKindInTheList() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        await pair.ben.engine.setHidesMedia(true, conversationID: c)
        let id = Identifiers.makeClientID(nowMs: await pair.ana.engine.nowMs).uuidString
        let card = MessageCard(url: URL(string: "https://example.com/post/1")!, title: "A post")
        #expect(await pair.ana.engine.send(OutgoingMessage(text: "look at this", card: card), id: id, sentAt: Date(), conversationID: c))
        try await eventually("ben has the card") {
            let row = await pair.ben.probe.conversations.first { $0.id == c }
            return row?.hidesMedia == true && row?.preview == HiddenLines.link
        }
        // A card in a Hide Media chat is hidden by the chat, not marked.
        #expect(await pair.ben.engine.messages(conversationID: c, limit: 50).items.first { $0.id == id }?.isHidden == false)
        await pair.ben.engine.setHidesMedia(false, conversationID: c)
        try await eventually("the line comes back") {
            let row = await pair.ben.probe.conversations.first { $0.id == c }
            return row?.hidesMedia == false && row?.preview != HiddenLines.link
        }
        #expect(await pair.ana.probe.conversations.first { $0.id == c }?.hidesMedia == false)
        await pair.stop()
    }

    @Test func aHideAgainOnAFullRecordKeepsTheMark() {
        let chat = ID16.random().uuidString
        let ids = (0..<FixedChoices.messagesHiddenSyncedMarks).map { _ in ID16.random().uuidString }
        var record: [String: Any] = ["hidden": [chat: ids]]
        MessagesEngine.apply(.hideMessage(chat, ids[0], true), to: &record)
        let after = ((record["hidden"] as? [String: Any])?[chat] as? [String]) ?? []
        #expect(after.count == ids.count && after.contains(ids[0]))
        // One more does not fit; the record is unchanged (the phone keeps it, `keepOverflow`).
        MessagesEngine.apply(.hideMessage(chat, ID16.random().uuidString, true), to: &record)
        #expect(((record["hidden"] as? [String: Any])?[chat] as? [String])?.count == ids.count)
    }

    @Test func aHideTheRecordCouldNotTakeStaysOnThisPhone() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        let first = await pair.ana.send("one", in: c)
        try await eventually("ben has it") { await pair.ben.texts(in: c) == ["one"] }
        // Another phone filled the record first: the hide that was written is not in it.
        await pair.ben.engine.keepOverflow([.hideMessage(c, first, true)], missingFrom: ["hidden": [String: Any]()])
        let store = try #require(await pair.ben.engine.store)
        #expect(try await store.read { db in try db.int("SELECT local_only FROM hidden_mark WHERE message = ?", [first]) } == 1)
        await pair.ben.engine.applySettings(["hidden": [String: Any]()])
        #expect(await pair.ben.engine.messages(conversationID: c, limit: 50).items.first { $0.id == first }?.isHidden == true)
        // Another phone marks it too, with room: the mark is the account's now.
        await pair.ben.engine.applySettings(["hidden": [c: [first]]])
        #expect(try await store.read { db in try db.int("SELECT local_only FROM hidden_mark WHERE message = ?", [first]) } == 0)
        await pair.stop()
    }

    @Test func pastTheRecordsLimitAMarkStaysOnThisPhone() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        let first = await pair.ana.send("one", in: c)
        try await eventually("ben has it") { await pair.ben.texts(in: c) == ["one"] }
        // The record is full: a made-up chat holds the limit's marks.
        let full = ID16.random().uuidString
        await pair.ben.engine.noteSettings((0..<FixedChoices.messagesHiddenSyncedMarks).map { _ in .hideMessage(full, ID16.random().uuidString, true) })
        await pair.ben.engine.setHidden(true, messageID: first, conversationID: c)
        try await eventually("hidden here") { await pair.ben.engine.messages(conversationID: c, limit: 50).items.first { $0.id == first }?.isHidden == true }
        let store = try #require(await pair.ben.engine.store)
        let localOnly = try await store.read { db in try db.int("SELECT local_only FROM hidden_mark WHERE message = ?", [first]) }
        #expect(localOnly == 1)
        // A record from the account keeps it.
        await pair.ben.engine.applySettings(["hidden": [String: Any]()])
        #expect(await pair.ben.engine.messages(conversationID: c, limit: 50).items.first { $0.id == first }?.isHidden == true)
        await pair.stop()
    }
}
