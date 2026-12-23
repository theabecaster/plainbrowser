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

    // NEW-API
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
    // END-NEW-API

    private actor Turned {
        private(set) var done = false
        func first() -> Bool { defer { done = true }; return !done }
    }
}
