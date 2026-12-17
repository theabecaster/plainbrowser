import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// A friend is account data (owner: user data follows the account across reinstall and new
/// phones): the friends list comes from the server's friendships, so deleting a chat never turns
/// a friend into "Add @x", here or on another phone (docs/feedback.md, lead 2026-12-16). A delete
/// is also account data: a second delete from another phone at the same point still deletes after
/// the chat was started again (Codex, 2026-12-16), and a phone that never held the chat still
/// knows the account deleted it (the help chat's welcome, lead 2026-12-16).
@Suite(.serialized) struct FriendsFromServerTests {
    /// Ana's second phone of the same account, signed in and connected.
    private func secondPhone(of p: Pair) async throws -> TestDevice {
        let secrets = InMemorySecretStore()
        let account = try #require(ID16(uuidString: await p.ana.accountID))
        try secrets.store(try #require(try p.ana.secrets.accountKey(account)), account: account)
        let ana2 = await TestDevice.make(transport: p.server, baseURL: Pair.base, secret: "x", secrets: secrets, sleep: p.sleep, now: { p.clock.now })
        try await ana2.engine.signInForDevelopment(name: "ana")
        try await eventually("Ana's second phone is ready") { await ana2.probe.account.isReady }
        await ana2.engine.setActive(true)
        try await eventually("it is connected") { await ana2.probe.connection == .connected }
        return ana2
    }

    /// Ana and Ben wrote to each other: friends both ways.
    private func friends() async throws -> Pair {
        let p = try await Pair.make()
        _ = await p.ana.send("hi ben", in: p.conversation)
        try await eventually("Ben has it") { await p.ben.said(in: p.conversation).contains("hi ben") }
        _ = await p.ben.send("hi ana", in: p.conversation)
        try await eventually("Ana has it") { await p.ana.said(in: p.conversation).contains("hi ana") }
        return p
    }

    private func listed(_ d: TestDevice, _ chat: String) async -> Bool {
        await d.probe.conversations.contains { $0.id.lowercased() == chat.lowercased() }
    }

    @Test func aFriendWhoseChatWasDeletedStaysAFriend() async throws {
        let p = try await friends()
        let ben = await p.ben.accountID
        try await eventually("Ben is Ana's friend") { await p.ana.probe.friends.contains { $0.id == ben } }
        try await p.ana.engine.deleteConversation(conversationID: p.conversation)
        try await eventually("the chat is gone") { await !listed(p.ana, p.conversation) }
        // Still her friend, with no chat to open: a tap starts it again.
        try await eventually("Ben is still Ana's friend") { await p.ana.probe.friends.contains { $0.id == ben } }
        let shown = await p.ana.probe.friends.first { $0.id == ben }
        #expect(shown?.handle == "ben")
        #expect(shown?.conversationID == nil, "no chat to open")
        let again = try await p.ana.engine.openConversation(withAccount: ben)
        #expect(again.lowercased() == p.conversation.lowercased())
        try await eventually("listed again") { await listed(p.ana, p.conversation) }
        await p.stop()
    }

    @Test func aNewPhoneListsAFriendWhoseChatTheAccountDeleted() async throws {
        let p = try await friends()
        let ben = await p.ben.accountID
        try await p.ana.engine.deleteConversation(conversationID: p.conversation)
        try await eventually("the chat is gone") { await !listed(p.ana, p.conversation) }
        let ana2 = try await secondPhone(of: p)
        try await eventually("Ben is a friend on Ana's new phone") { await ana2.probe.friends.contains { $0.id == ben && $0.handle == "ben" } }
        #expect(await !listed(ana2, p.conversation), "the deleted chat stays deleted")
        await ana2.engine.setActive(false)
        await ana2.probe.stop()
        await p.stop()
    }

    /// Someone asked who has not accepted is no friend (a request, Add's Requested), and a server
    /// from before the friends list leaves the list as the chats make it.
    @Test func onlyAcceptedFriendshipsCount() async throws {
        let p = try await Pair.make(requests: true)
        let ben = await p.ben.accountID
        _ = await p.ana.send("hi ben", in: p.conversation)
        try await eventually("Ben has the request") { await p.ben.probe.requests.contains { $0.id == p.conversation } }
        // Ana's phone reads the server's list again (a reconnect's account data).
        await p.ana.engine.setActive(false)
        await p.ana.engine.setActive(true)
        try await eventually("connected") { await p.ana.probe.connection == .connected }
        #expect(await !p.ana.probe.friends.contains { $0.id == ben }, "an unanswered request is no friend")
        let ana = await p.ana.accountID
        #expect(await !p.ben.probe.friends.contains { $0.id == ana }, "a request waiting for Ben is no friend of his")
        await p.stop()
    }

    /// Codex (2026-12-16): a chat deleted on one phone and started again there, then deleted on
    /// Ana's other phone at the same point before that phone heard of the first delete (it was
    /// offline; no message since). The second delete is a new one: it deletes the chat started
    /// again, though its cutoff is the one the first phone already applied.
    @Test func aSecondDeleteAtTheSamePointDeletesTheChatStartedAgain() async throws {
        let p = try await friends()
        let ben = await p.ben.accountID
        let ana2 = try await secondPhone(of: p)
        try await eventually("the second phone has the chat") { await ana2.said(in: p.conversation).contains("hi ana") }
        // No receipt from Ben moves the chat past the delete point.
        try await p.ben.engine.closeForTest()
        await ana2.engine.setActive(false)
        try await p.ana.engine.deleteConversation(conversationID: p.conversation)
        _ = try await p.ana.engine.openConversation(withAccount: ben)
        try await eventually("started again") { await listed(p.ana, p.conversation) }
        // The account's record, read again, holds the first delete: it does not delete the chat
        // started again.
        _ = await p.ana.engine.syncSettings()
        #expect(await listed(p.ana, p.conversation), "the first delete deleted the chat started again")
        // Offline, the second phone still shows the chat, and deletes it at the same point.
        try await ana2.engine.deleteConversation(conversationID: p.conversation)
        await ana2.engine.setActive(true)
        try await eventually("the second delete reached the first phone") { await !listed(p.ana, p.conversation) }
        // Two deletes, one cutoff: the second deleted though it cleared nothing more.
        let store = try #require(await p.ana.engine.store)
        let cutoffs = try await store.read { db in
            try Int64.fetchAll(db, sql: "SELECT through FROM chat_delete WHERE delete_id != '' ORDER BY through")
        }
        #expect(cutoffs.count == 2 && Set(cutoffs).count == 1, "deletes and cutoffs: \(cutoffs)")
        await ana2.engine.setActive(false)
        await ana2.probe.stop()
        await p.stop()
    }

    /// A phone that never held the chat (a new phone) still knows the account deleted it: started
    /// there again, it says so (the help chat then waits for no welcome).
    @Test func aChatTheAccountDeletedSaysSoOnANewPhone() async throws {
        let p = try await friends()
        let ben = await p.ben.accountID
        try await p.ana.engine.deleteConversation(conversationID: p.conversation)
        try await eventually("the record has the delete") { await p.server.count("PUT /v1/account/settings") > 0 }
        let ana2 = try await secondPhone(of: p)
        try await eventually("Ben is a friend there") { await ana2.probe.friends.contains { $0.id == ben } }
        _ = try await ana2.engine.openConversation(withAccount: ben)
        try await eventually("listed and marked deleted before") {
            await ana2.probe.conversations.first { $0.id.lowercased() == p.conversation.lowercased() }?.wasCleared == true
        }
        // The account's record, read again, keeps the chat just started.
        _ = await ana2.engine.syncSettings()
        #expect(await listed(ana2, p.conversation), "the record deleted the chat just started")
        await ana2.engine.setActive(false)
        await ana2.probe.stop()
        await p.stop()
    }
}
