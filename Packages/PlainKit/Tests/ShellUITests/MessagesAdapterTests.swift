#if canImport(UIKit)
import BrowserCore
import FeatureUI
import Foundation
import Messages
@testable import ShellUI
import Testing

/// The Messages adapter (`MessagesServiceModel`) on the engine's in-memory preview
/// (docs/research/messages-review-2026-12-06.md §4).
@MainActor
struct MessagesAdapterTests {
    private func until(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<300 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    /// Send in Plain to 5 or more chats: each message is seen leaving, not "Waiting to send"
    /// because its thread was let go and read again before it loaded.
    @Test func sendsToFiveChatsAreAllSeenLeaving() async throws {
        let model = MessagesServiceModel(service: .preview(), defaults: UserDefaults(suiteName: "plain.test.adapter.\(UUID())")!)
        await until { !model.conversations.isEmpty && model.friends.count >= 2 }
        // More chats than the adapter keeps threads for (4): groups make up the count.
        let pair = Array(model.friends.prefix(2).map(\.id))
        for name in ["One", "Two"] where model.conversations.count < 5 {
            _ = await model.startConversation(with: pair, name: name)
            await until { model.conversations.contains { $0.title == name } }
        }
        let chats = Array(model.conversations.prefix(5).map(\.id))
        try #require(chats.count == 5)
        let sent = chats.map { ($0, model.send(text: "Look", card: nil, replyingTo: nil, in: $0)) }
        model.holdThreads(chats)
        defer { model.releaseThreads(chats) }
        // The way Send in Plain's confirmation reads them: every chat, again and again.
        func states() -> [ChatDelivery?] { sent.map { chat, id in model.messages(in: chat).first { $0.id == id }?.delivery } }
        await until { states().allSatisfy { $0 != nil && $0 != .sending } }
        #expect(states().allSatisfy { $0 == .sent })
    }

    /// A Hide still on its way in one chat leaves every other chat's read as it is: found in a
    /// step, not walked and copied (Codex review on c18035c3d: any pending mark, in any chat,
    /// sent each message coming in through a copy of the whole history).
    @Test func aHideWaitingInOneChatLeavesAnotherAlone() async throws {
        let model = MessagesServiceModel(service: .preview(), defaults: UserDefaults(suiteName: "plain.test.adapter.\(UUID())")!)
        await until { model.conversations.count >= 2 }
        let chats = Array(model.conversations.prefix(2).map(\.id))
        try #require(chats.count == 2)
        let (hiding, reading) = (chats[0], chats[1])
        await until { !model.messages(in: hiding).isEmpty && !model.messages(in: reading).isEmpty }
        let message = try #require(model.messages(in: hiding).last)
        _ = model.messages(in: reading)
        #expect(model.holdsHidden(in: reading) != nil, "the read did not know what it holds before the Hide")
        model.setHidden(true, message: message.id, in: hiding)
        _ = model.messages(in: reading)
        #expect(model.holdsHidden(in: reading) != nil, "a Hide in another chat made this one's read walk its history")
        #expect(model.messages(in: hiding).first { $0.id == message.id }?.isHidden == true, "the Hide did not show at once where it was made")
    }

    /// Two screens show one chat (two windows): one at the newest message never lets go of the
    /// pages the other may be reading; with one left, it does (Codex review on c18035c3d).
    @Test func twoScreensOnOneChatAreCounted() async throws {
        let model = MessagesServiceModel(service: .preview(), defaults: UserDefaults(suiteName: "plain.test.adapter.\(UUID())")!)
        await until { !model.conversations.isEmpty }
        let chat = try #require(model.conversations.first?.id)
        model.setVisible(true, conversation: chat)
        model.setVisible(true, conversation: chat)
        #expect(model.screensShowing[chat] == 2)
        model.setVisible(false, conversation: chat)
        #expect(model.screensShowing[chat] == 1, "one window leaving counted both gone")
        model.setVisible(false, conversation: chat)
        #expect(model.screensShowing[chat] == nil)
    }
}
#endif
