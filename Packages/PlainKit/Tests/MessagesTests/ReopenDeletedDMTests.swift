import Foundation
@testable import Messages
import MessagesCore
import Testing

/// A DM deleted here and started again (New Message: a friend's, or Plain Team's) comes back in
/// the list, empty of what was deleted. Before, the engine answered with the deleted DM's id and
/// kept it deleted: it never listed, and the chat never opened (Plain Team live run, 2026-12-16).
@Suite(.serialized) struct ReopenDeletedDMTests {
    @Test func aDeletedDMStartedAgainIsListed() async throws {
        let pair = try await Pair.make()
        _ = await pair.ana.send("hello", in: pair.conversation)
        try await eventually("Ana's chat is listed") { await pair.ana.probe.conversations.contains { $0.id == pair.conversation } }
        try await pair.ana.engine.deleteConversation(conversationID: pair.conversation)
        try await eventually("gone from the list") { await !pair.ana.probe.conversations.contains { $0.id == pair.conversation } }
        let benID = await pair.ben.accountID
        let again = try await pair.ana.engine.openConversation(withAccount: benID)
        #expect(again.lowercased() == pair.conversation.lowercased(), "the same DM")
        try await eventually("listed again") { await pair.ana.probe.conversations.contains { $0.id == pair.conversation } }
        #expect(await pair.ana.said(in: pair.conversation).isEmpty, "empty of what was deleted")
        await pair.stop()
    }
}
