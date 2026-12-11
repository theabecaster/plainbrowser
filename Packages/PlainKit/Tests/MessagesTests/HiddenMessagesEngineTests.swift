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

    /// Show All's reach at its tap (`hiddenMessageIDs`): the chat's marks, and under Hide Media
    /// its messages carrying media, loaded or not; a plain text is not among them.
    @Test func theChatsHiddenMessagesAreItsMarksAndItsMediaUnderHideMedia() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        let text = await pair.ana.send("words", in: c)
        let marked = await pair.ana.send("the secret", in: c)
        let id = Identifiers.makeClientID(nowMs: await pair.ana.engine.nowMs).uuidString
        let card = MessageCard(url: URL(string: "https://example.com/post/2")!, title: "A post")
        #expect(await pair.ana.engine.send(OutgoingMessage(text: "look", card: card), id: id, sentAt: Date(), conversationID: c))
        try await eventually("ben has all three") { await pair.ben.engine.messages(conversationID: c, limit: 50).items.count == 3 }
        await pair.ben.engine.setHidden(true, messageID: marked, conversationID: c)
        func found() async -> (marked: Set<UUID>, media: Set<UUID>) {
            let ids = await pair.ben.engine.hiddenMessageIDs(conversationID: c)
            return (Set(ids.marked.compactMap(UUID.init(uuidString:))), Set(ids.media.compactMap(UUID.init(uuidString:))))
        }
        try await eventually("the mark") { await found().marked == [UUID(uuidString: marked)!] }
        #expect(await found().media.isEmpty, "no media while Hide Media is off")
        await pair.ben.engine.setHidesMedia(true, conversationID: c)
        try await eventually("the card under Hide Media") { await found().media == [UUID(uuidString: id)!] }
        #expect(await !found().media.contains(UUID(uuidString: text)!))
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

    /// A sync or an arriving conversation reads the pending changes, then applies the record on
    /// top. Hide Media turned on in between is not written over (it stayed off until the next
    /// sync; lane flaky-load, seen as `hideMediaNamesTheKindInTheList` failing under load).
    @Test func aRecordAppliedAfterHideMediaKeepsIt() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        try await pair.ben.engine.closeForTest()
        // The account's record can't be reached: the change stays pending on the phone.
        await pair.server.fail("/account/settings", times: 1_000)
        #expect(await pair.ben.engine.setHidesMedia(true, conversationID: c))
        // The record as a caller that read the pending list before the change would apply it.
        await pair.ben.engine.applySettings([:])
        let store = try #require(await pair.ben.engine.store)
        let server = try #require(ID16(uuidString: c)).uuidString
        let hides = try await store.read { db in try db.int("SELECT hides_media FROM conversation WHERE server_id = ?", [server]) }
        #expect(hides == 1)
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

    /// A Hide the store did not take stays applied ahead: covered, however long (fail closed),
    /// never ended on time alone. An Unhide the store did not take ends at once: the store's
    /// word, covered, wins (Codex code round 5).
    @MainActor @Test func aHideTheStoreDidNotTakeStaysCovered() async throws {
        let pair = try await Pair.make()
        let service = MessagesService(backend: pair.ben.engine)
        try await eventually("ready") { await MainActor.run { service.account.isReady } }
        // Ids the engine can't take: as a write that failed.
        let chat = "not-a-chat", message = "not-a-message"
        service.setHidesMedia(true, conversationID: chat)
        service.setHidden(true, messageID: message, conversationID: chat)
        try await Task.sleep(for: .seconds(FixedChoices.messagesHiddenAheadSeconds * 6))
        #expect(service.hidesMediaAhead[chat] == true)
        #expect(service.hiddenAhead[message]?.hidden == true)
        #expect(service.hidesAhead(in: chat, published: false))
        service.setHidden(false, messageID: message, conversationID: chat)
        try await eventually("a failed unhide falls back to the store") { await MainActor.run { service.hiddenAhead[message] == nil } }
        await pair.stop()
    }

    /// A Hide set ahead ends only once the published list line and the open thread show it.
    @MainActor @Test func aHideEndsOnlyWhenTheListAndTheThreadShowIt() async throws {
        let pair = try await Pair.make()
        let c = pair.conversation
        let service = MessagesService(backend: pair.ben.engine)
        let secret = await pair.ana.send("the secret", in: c)
        try await eventually("ben has it") { await MainActor.run { service.conversations.first { $0.id == c }?.preview == "the secret" } }
        let thread = service.thread(for: c)
        try await eventually("the thread has it") { await MainActor.run { thread.message(secret) != nil } }
        service.setHidden(true, messageID: secret, conversationID: c)
        // Every look until it ends: covered ahead, or covered in what is published.
        var ended = false
        for _ in 0..<200 where !ended {
            let row = service.conversations.first { $0.id == c }
            if service.hiddenAhead[secret.lowercased()] == nil {
                ended = true
                #expect(row?.preview == HiddenLines.message && row?.previewIsHidden == true)
                #expect(thread.message(secret)?.isHidden == true)
            } else {
                #expect(service.hidesAhead(in: c, published: row?.hidesMedia ?? false))
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(ended)
        await pair.stop()
    }

    /// Codex code round 8 (minor): the preview backend's list carries the marks, so a Hide or
    /// Hide Media made in a fixtures run ends its ahead value instead of checking for ever.
    @MainActor @Test func aHideInThePreviewEnds() async throws {
        let service = MessagesService.preview()
        try await eventually("the list") { await MainActor.run { !service.conversations.isEmpty } }
        let c = try #require(service.conversations.first).id
        let thread = service.thread(for: c)
        try await eventually("the thread") { await MainActor.run { thread.isLoaded && !thread.messages.isEmpty } }
        let target = try #require(thread.messages.last { item in
            if case .text = item.content { return true }
            return false
        })
        service.setHidden(true, messageID: target.id, conversationID: c)
        service.setHidesMedia(true, conversationID: c)
        try await eventually("both end") {
            await MainActor.run { service.hiddenAhead.isEmpty && service.hidesMediaAhead.isEmpty }
        }
        #expect(service.conversations.first { $0.id == c }?.hiddenMessageIDs.contains(target.id) == true)
    }

    /// Merge review (write-errors-core): with no store a Hide or Hide Media is not reported as
    /// kept, so the service keeps a Hide covered and ends an Unhide at once.
    @Test func aChangeWithNoStoreIsNotKept() async throws {
        // A phone that never signed in: no store.
        let d = await TestDevice.make(transport: FakeServer(), baseURL: URL(string: "https://fake.invalid")!, secret: "x")
        let c = ID16.random().uuidString
        #expect(await d.engine.setHidesMedia(true, conversationID: c) == false)
        #expect(await d.engine.setHidden(true, messageID: ID16.random().uuidString, conversationID: c) == false)
        #expect(await d.engine.noteSettings([.pin(c, true)]) == false)
        #expect(await d.engine.noteSettings([]) == true)
    }
}
