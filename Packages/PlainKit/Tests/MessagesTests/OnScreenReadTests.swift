import Foundation
@testable import Messages
import MessagesCore
import Testing

/// What shows on screen is read, and only that (owner, 2026-12-23: a chat opened many times
/// stayed unread until Plain was opened again).
@Suite(.serialized) struct OnScreenReadTests {
    /// For "nothing happens" only: a slow Mac makes it pass, never fail.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(300)) }

    private func unread(_ device: TestDevice, _ chat: String) async -> Int? {
        await device.probe.conversations.first { $0.id == chat }?.unreadCount
    }

    /// Two messages come in one batch, and the chat opens (or leaves) once they are made ready and
    /// before they are stored: what shows as they land decides.
    @Test(arguments: [true, false]) func theChatAsItIsWhenItsMessagesLand(opens: Bool) async throws {
        let pair = try await Pair.make(), ben = pair.ben.engine, chat = pair.conversation
        _ = await pair.ana.send("first", in: chat)
        try await eventually("Ben has it") { await pair.ben.texts(in: chat) == ["first"] }
        if !opens {
            await ben.setVisible(true, conversationID: chat)
            try await eventually("first is read") { await unread(pair.ben, chat) == 0 }
        }
        await ben.setActive(false)
        _ = await pair.ana.send("second", in: chat)
        _ = await pair.ana.send("third", in: chat)
        try await eventually("both wait") { await pair.server.queuedEnvelopes("ben") >= 2 }
        let turned = Turned()
        await ben.setQueueBatchAfterStageForTest { [weak ben] ready in
            guard ready == 2, await turned.first() else { return }
            await ben?.setVisible(opens, conversationID: chat)
        }
        await ben.setActive(true)
        try await eventually("they came") { await pair.ben.texts(in: chat) == ["first", "second", "third"] }
        #expect(await turned.done, "the batch never met the hook")
        if opens {
            try await eventually("read on screen") { await unread(pair.ben, chat) == 0 }
            try await eventually("Ana sees Read") { await pair.ana.item("third", in: chat)?.delivery == .read }
        } else {
            try await eventually("delivered") { await pair.ana.item("third", in: chat)?.delivery ?? .sending >= .delivered }
            // Nothing must happen: a pause.
            try await settle()
            #expect(await unread(pair.ben, chat) == 2)
            #expect(await pair.ana.item("third", in: chat)?.delivery == .delivered, "read with its chat off the screen")
        }
        await ben.setQueueBatchAfterStageForTest(nil)
        await pair.stop()
    }

    /// Another chat came and went over the one on screen (a held notice over the side pane): the
    /// one still there goes on being read.
    @Test func aChatUnderAnotherIsStillRead() async throws {
        let pair = try await Pair.make(), ben = pair.ben.engine, chat = pair.conversation
        let group = try await pair.ana.engine.createGroup(name: "Trip", memberAccountIDs: [await pair.ben.accountID])
        _ = await pair.ana.send("hello", in: group)
        try await eventually("Ben has the group") { await pair.ben.texts(in: group).last == "hello" }
        await ben.setVisible(true, conversationID: chat)
        await ben.setVisible(true, conversationID: group)
        await ben.setVisible(false, conversationID: group)
        _ = await pair.ana.send("still here?", in: chat)
        try await eventually("read as it lands") { await pair.ana.item("still here?", in: chat)?.delivery == .read }
        _ = await pair.ana.send("and there?", in: group)
        try await eventually("the group's came") { await pair.ben.texts(in: group).last == "and there?" }
        try await settle()
        #expect(await unread(pair.ben, group) == 1, "the chat that left was read")
        await pair.stop()
    }

    /// The disk refused the read: it is tried again while the chat shows, and not once it left.
    @Test(arguments: [true, false]) func aRefusedReadIsTriedAgainWhileItShows(stays: Bool) async throws {
        let pair = try await Pair.make(), ben = pair.ben.engine, chat = pair.conversation
        _ = await pair.ana.send("hi", in: chat)
        try await eventually("Ben has it") { await unread(pair.ben, chat) == 1 }
        try await pair.ben.failWrites(.update, on: "conversation")
        await ben.setVisible(true, conversationID: chat)
        #expect(await unread(pair.ben, chat) == 1)
        if !stays { await ben.setVisible(false, conversationID: chat) }
        try await pair.ben.healWrites(.update, on: "conversation")
        if stays {
            try await eventually("read after all") {
                pair.clock.advance(2)
                return await unread(pair.ben, chat) == 0
            }
        } else {
            try await settle()
            #expect(await unread(pair.ben, chat) == 1, "read with its chat off the screen")
        }
        await pair.stop()
    }

    /// Each word comes on a task of its own: an older one that comes late changes nothing.
    @Test func anOlderWordComesTooLate() async throws {
        let pair = try await Pair.make(), ben = pair.ben.engine, chat = pair.conversation
        await ben.setVisible(true, conversationID: chat, order: 3)
        await ben.setVisible(false, conversationID: chat, order: 2)
        _ = await pair.ana.send("one", in: chat)
        try await eventually("read as it lands") { await pair.ana.item("one", in: chat)?.delivery == .read }
        await ben.setVisible(false, conversationID: chat, order: 5)
        await ben.setVisible(true, conversationID: chat, order: 4)
        _ = await pair.ana.send("two", in: chat)
        try await eventually("two came") { await pair.ben.texts(in: chat).last == "two" }
        try await settle()
        #expect(await unread(pair.ben, chat) == 1)
        await pair.stop()
    }

    // The app's notification delegate is iOS only.
    #if os(iOS)
    /// A reply typed on a notification reads the message it answers and what came before it, from
    /// the moment it is stored: never what came after, and never a mark set by hand while more waits.
    @MainActor @Test(arguments: [false, true]) func aReplyFromANotificationReadsUpToItsMessage(offline: Bool) async throws {
        let pair = try await Pair.make(), ben = pair.ben.engine, chat = pair.conversation
        var ids: [String: String] = [:]
        for text in ["one", "two", "three"] { ids[text] = await pair.ana.send(text, in: chat) }
        try await eventually("all three") { await unread(pair.ben, chat) == 3 }
        await ben.setMarkedUnread(true, conversationID: chat)
        let row = try await NoticeRow(pair), two = try #require(ids["two"])
        if offline {
            // The reply is stored and does not leave: what it answers is read all the same.
            await pair.server.hold("/v1/bundles", of: "ben")
            let sent = Task { await row.reply("yes", to: two) }
            try await eventually("read before it leaves") { await unread(pair.ben, chat) == 1 }
            #expect(await pair.ana.texts(in: chat) == ["one", "two", "three"], "it left: this proves nothing")
            await pair.server.release("/v1/bundles")
            await sent.value
        } else {
            await row.reply("yes", to: two)
        }
        try await eventually("the reply") { await pair.ana.texts(in: chat).last == "yes" }
        try await eventually("two is read") {
            let one = await pair.ana.item("one", in: chat)?.delivery, two = await pair.ana.item("two", in: chat)?.delivery
            return one == .read && two == .read
        }
        // Nothing must happen: a pause.
        try await settle()
        #expect(await unread(pair.ben, chat) == 1, "the message after it was read too")
        #expect(await pair.ana.item("three", in: chat)?.delivery == .delivered)
        #expect(await pair.ben.probe.conversations.first { $0.id == chat }?.isMarkedUnread == true)
        // The server hears the same place; after a reply that took its time, on the next connect.
        let place = try await row.seq("two")
        #expect(try await row.positions().read == place)
        if !offline { #expect(try await row.positions().told == place) }

        // The newest answered: nothing waits, and the mark goes.
        let four = await pair.ana.send("four", in: chat)
        try await eventually("four came") { await unread(pair.ben, chat) == 2 }
        await row.reply("and yes", to: four)
        try await eventually("all read") { await unread(pair.ben, chat) == 0 }
        try await eventually("the mark is gone") { await pair.ben.probe.conversations.first { $0.id == chat }?.isMarkedUnread == false }
        try await eventually("Ana sees it") { await pair.ana.item("four", in: chat)?.delivery == .read }
        // An older notification answered later moves nothing back.
        await row.reply("again", to: two)
        #expect(await unread(pair.ben, chat) == 0)
        #expect(try await row.positions().read == (try await row.seq("four")))
        await pair.stop()
    }

    /// Nothing a sender puts in a notification makes unseen messages count as read: the place it
    /// says is never used, and its message must be here, in this chat and from that sender.
    @MainActor @Test func aReplyNeverReadsMoreThanItsMessage() async throws {
        let pair = try await Pair.make(), chat = pair.conversation, benID = await pair.ben.accountID
        let group = try await pair.ana.engine.createGroup(name: "Trip", memberAccountIDs: [benID])
        let first = await pair.ana.send("one", in: chat)
        for text in ["two", "three"] { _ = await pair.ana.send(text, in: chat) }
        for text in ["a", "b", "c", "d"] { _ = await pair.ana.send(text, in: group) }
        let elsewhere = await pair.ana.send("e", in: group)
        try await eventually("all here") {
            let here = await unread(pair.ben, chat), there = await pair.ben.texts(in: group).last
            return here == 3 && there == "e"
        }
        let row = try await NoticeRow(pair), before = try await row.positions().read, one = try await row.seq("one"), three = try await row.seq("three")
        #expect(before < one)
        func nothing(_ why: String) async throws {
            try await settle()
            #expect(await unread(pair.ben, chat) == 3, "\(why): counted as read")
            #expect(try await row.positions().read == before, "\(why): the place moved")
            #expect(await pair.ana.item("three", in: chat)?.delivery == .delivered, "\(why): Ana was told")
        }
        // No message named (a row rebuilt from the sender's own words): inside the chat, at its end and past it.
        for place in [one, three, 1_000_000, 0] {
            await row.reply("r\(place)", to: nil, place: place)
            try await nothing("place \(place)")
        }
        await row.reply("other chat", to: elsewhere, place: three)
        try await nothing("a message of another chat")
        await row.reply("other sender", to: first, sender: benID, place: three)
        try await nothing("another sender's message")
        await row.reply("not here", to: Identifiers.makeClientID(nowMs: 1).uuidString, place: three)
        try await nothing("a message this phone does not have")
        // Its own message, with a false place beside it: up to the message, and what comes next counts.
        for place in [three, 1_000_000] {
            await row.reply("mine \(place)", to: first, place: place)
            try await settle()
            #expect(await unread(pair.ben, chat) == 2)
            #expect(try await row.positions().read == one)
        }
        _ = await pair.ana.send("next", in: chat)
        try await eventually("next counts") { await unread(pair.ben, chat) == 3 }
        await pair.stop()
    }

    /// A newer message has its notification while this phone does not have it yet: a reply to the
    /// one before, in the background, takes no row of the chat away, then or once Plain is back.
    @MainActor @Test func aReplyLeavesANewerMessagesNotification() async throws {
        let pair = try await Pair.make(), ben = pair.ben.engine, chat = pair.conversation
        let row = try await NoticeRow(pair), service = row.service
        var cleared: [String] = []
        row.delegate.clearRows = { cleared += $0 }
        func shown() -> Int? { service.conversations.first { $0.id == chat }?.unreadCount }
        /// As the app does on every change of what it follows.
        func follow(_ what: String, _ done: @escaping @MainActor () -> Bool) async throws {
            try await eventually(what) {
                await MainActor.run {
                    row.delegate.followReads(clears: true)
                    return done()
                }
            }
        }
        let one = await pair.ana.send("one", in: chat)
        try await follow("one is unread") { service.connection == .connected && shown() == 1 }
        await ben.setActive(false)
        try await follow("away") { service.connection != .connected }
        _ = await pair.ana.send("two", in: chat)
        try await eventually("two waits") { await pair.server.queuedEnvelopes("ben") >= 1 }
        await row.reply("yes", to: one)
        try await follow("one is read") { shown() == 0 }
        #expect(await pair.ben.texts(in: chat).contains("two") == false, "it is here: this proves nothing")
        #expect(cleared.isEmpty, "the newer message's notification went")
        await ben.setActive(true)
        try await follow("two is unread") { service.connection == .connected && shown() == 1 }
        #expect(cleared.isEmpty, "it went as Plain came back")
        // Read now, all of it goes.
        await ben.markRead(conversationID: chat)
        try await follow("read") { shown() == 0 }
        #expect(cleared == [chat])
        await pair.stop()
    }

    /// Ben's notification rows of the pair's chat, answered as the system hands them over.
    @MainActor private struct NoticeRow {
        let pair: Pair
        let store: SessionStore
        let anaID: String
        let benID: String
        let service: MessagesService
        let delegate: MessagesNotifications

        init(_ pair: Pair) async throws {
            self.pair = pair
            store = try #require(await pair.ben.engine.store)
            anaID = await pair.ana.accountID
            benID = await pair.ben.accountID
            service = MessagesService(backend: pair.ben.engine)
            delegate = MessagesNotifications(
                service: service, secrets: nil, environment: nil, outbox: nil, registerForRemote: {},
                keepAlive: { {} }, open: { _ in }
            )
        }

        /// - Parameters:
        ///   - message: the client id the extension made the row with; nil for a rebuilt row.
        ///   - sender: whose message the row says it is; Ana's by default.
        ///   - place: what the push says of the message's place.
        func reply(_ text: String, to message: String?, sender: String? = nil, place: Int64 = 1_000_000) async {
            let made = NotificationRows.Made(
                messageID: message.flatMap { ID16(uuidString: $0) }, sender: ID16(uuidString: sender ?? anaID), rebuilt: message == nil
            )
            await delegate.respond(to: .init(
                category: NotificationChoices.category,
                userInfo: [
                    NotificationChoices.conversationKey: pair.conversation, NotificationChoices.originAccountKey: benID,
                    NotificationRows.Made.key: made.userInfo,
                    "p": ["k": "m", "r": "ref", "s": place, "rs": 0, "n": 1, "w": 0, "f": 9] as [String: Any],
                ],
                action: NotificationChoices.replyAction, text: text
            ))
        }

        func seq(_ text: String) async throws -> Int64 {
            try #require(try await store.read { db in try db.int("SELECT seq FROM message WHERE body = ?", [text]) })
        }

        func positions() async throws -> (read: Int64, told: Int64) {
            let chat = pair.conversation
            return try await store.read { db in
                (try db.int("SELECT read_seq FROM conversation WHERE server_id = ?", [chat]) ?? 0,
                 try db.int("SELECT read_seq_sent FROM conversation WHERE server_id = ?", [chat]) ?? 0)
            }
        }
    }
    #endif

    private actor Turned {
        private(set) var done = false
        func first() -> Bool { defer { done = true }; return !done }
    }
}
