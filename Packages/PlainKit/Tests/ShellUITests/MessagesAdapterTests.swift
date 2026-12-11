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
}
#endif
