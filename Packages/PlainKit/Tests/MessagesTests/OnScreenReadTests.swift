import Foundation
@testable import Messages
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

    /// A reply typed on a notification reads the message it answers and what came before it, from
    /// the moment it is stored: never what came after, and never a mark set by hand while more waits.
    @MainActor @Test(arguments: [false, true]) func aReplyFromANotificationReadsUpToItsMessage(offline: Bool) async throws {
        let pair = try await Pair.make(), ben = pair.ben.engine, chat = pair.conversation
        for text in ["one", "two", "three"] { _ = await pair.ana.send(text, in: chat) }
        try await eventually("all three") { await unread(pair.ben, chat) == 3 }
        let store = try #require(await ben.store)
        func seq(_ text: String) async throws -> Int64 {
            try #require(try await store.read { db in try db.int("SELECT seq FROM message WHERE body = ?", [text]) })
        }
        let two = try await seq("two"), benID = await pair.ben.accountID
        await ben.setMarkedUnread(true, conversationID: chat)
        let delegate = MessagesNotifications(
            service: MessagesService(backend: ben), secrets: nil, environment: nil, outbox: nil, registerForRemote: {}, keepAlive: { {} },
            open: { _ in }
        )
        func reply(_ text: String, to seq: Int64) async {
            await delegate.respond(to: .init(
                category: NotificationChoices.category,
                userInfo: [
                    NotificationChoices.conversationKey: chat, NotificationChoices.originAccountKey: benID,
                    "p": ["k": "m", "r": "ref", "s": seq, "rs": 0, "n": 1, "w": 0, "f": 9] as [String: Any],
                ],
                action: NotificationChoices.replyAction, text: text
            ))
        }
        if offline {
            // The reply is stored and does not leave: what it answers is read all the same.
            await pair.server.hold("/v1/bundles", of: "ben")
            let sent = Task { await reply("yes", to: two) }
            try await eventually("read before it leaves") { await unread(pair.ben, chat) == 1 }
            #expect(await pair.ana.texts(in: chat) == ["one", "two", "three"], "it left: this proves nothing")
            await pair.server.release("/v1/bundles")
            await sent.value
        } else {
            await reply("yes", to: two)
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
        func positions() async throws -> [Int64] {
            try await store.read { db in
                [try db.int("SELECT read_seq FROM conversation") ?? 0, try db.int("SELECT read_seq_sent FROM conversation") ?? 0]
            }
        }
        // The server hears the same place; after a reply that took its time, on the next connect.
        #expect(try await positions().first == two)
        if !offline { #expect(try await positions() == [two, two]) }

        // The newest answered: nothing waits, and the mark goes.
        _ = await pair.ana.send("four", in: chat)
        try await eventually("four came") { await unread(pair.ben, chat) == 2 }
        let four = try await seq("four")
        await reply("and yes", to: four)
        try await eventually("all read") { await unread(pair.ben, chat) == 0 }
        try await eventually("the mark is gone") { await pair.ben.probe.conversations.first { $0.id == chat }?.isMarkedUnread == false }
        try await eventually("Ana sees it") { await pair.ana.item("four", in: chat)?.delivery == .read }
        // An older notification answered later moves nothing back.
        await reply("again", to: two)
        #expect(await unread(pair.ben, chat) == 0)
        #expect(try await positions().first == four)

        // A false place (a rebuilt notification's comes from its sender) reads nothing, before or
        // after the reply has left: what comes next still counts.
        _ = await pair.ana.send("five", in: chat)
        try await eventually("five came") { await unread(pair.ben, chat) == 1 }
        await reply("sure", to: 1_000_000)
        try await eventually("sent") { await pair.ana.texts(in: chat).last == "sure" }
        #expect(await unread(pair.ben, chat) == 1)
        #expect(try await positions().first == four)

        // Plain never had the message it answers: read once the reply has its place.
        await ben.setActive(false)
        _ = await pair.ana.send("six", in: chat)
        try await eventually("six waits") { await pair.server.queuedEnvelopes("ben") >= 1 }
        let anas = try #require(await pair.ana.engine.store)
        let six = try #require(try await anas.read { db in try db.int("SELECT seq FROM message WHERE body = 'six'") })
        await reply("got it", to: six)
        #expect(try await positions().first == six)
        await ben.setActive(true)
        try await eventually("six came") { await pair.ben.texts(in: chat).contains("six") }
        try await settle()
        #expect(await unread(pair.ben, chat) == 0, "answered, and unread again as it came")
        await pair.stop()
    }

    private actor Turned {
        private(set) var done = false
        func first() -> Bool { defer { done = true }; return !done }
    }
}
