import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// The friends list is account data: it comes from the server's friendships, so deleting a chat
/// never turns a friend into "Add @x", here or on another phone. A deleted chat is account data
/// too.
@Suite(.serialized) struct FriendsFromServerTests {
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
        // Ana's first phone may still be sending the deletion.
        try await eventually("the deleted chat is gone there too") { await !listed(ana2, p.conversation) }
        await ana2.engine.setActive(false)
        await ana2.probe.stop()
        await p.stop()
    }

    /// A server from before the friends list leaves it as the chats make it.
    @Test func onlyAcceptedFriendshipsCount() async throws {
        let p = try await Pair.make(requests: true)
        let ben = await p.ben.accountID
        _ = await p.ana.send("hi ben", in: p.conversation)
        try await eventually("Ben has the request") { await p.ben.probe.requests.contains { $0.id == p.conversation } }
        // A reconnect reads the account's data, the friends list included.
        await p.ana.engine.setActive(false)
        await p.ana.engine.setActive(true)
        try await eventually("connected") { await p.ana.probe.connection == .connected }
        #expect(await !p.ana.probe.friends.contains { $0.id == ben }, "an unanswered request is no friend")
        let ana = await p.ana.accountID
        #expect(await !p.ben.probe.friends.contains { $0.id == ana }, "a request waiting for Ben is no friend of his")
        await p.stop()
    }

    /// The other phone was offline for the first delete. Its own is a new one, though its cutoff is
    /// the one the first phone already applied.
    @Test func aSecondDeleteAtTheSamePointDeletesTheChatStartedAgain() async throws {
        let p = try await friends()
        let ben = await p.ben.accountID
        let ana2 = try await secondPhone(of: p)
        try await eventually("the second phone has the chat") { await ana2.said(in: p.conversation).contains("hi ana") }
        // No receipt from Ben may move the chat past the delete point.
        try await p.ben.engine.closeForTest()
        await ana2.engine.setActive(false)
        try await p.ana.engine.deleteConversation(conversationID: p.conversation)
        _ = try await p.ana.engine.openConversation(withAccount: ben)
        try await eventually("started again") { await listed(p.ana, p.conversation) }
        _ = await p.ana.engine.syncSettings()
        #expect(await listed(p.ana, p.conversation), "the first delete deleted the chat started again")
        try await ana2.engine.deleteConversation(conversationID: p.conversation)
        await ana2.engine.setActive(true)
        try await eventually("the second delete reached the first phone") { await !listed(p.ana, p.conversation) }
        let store = try #require(await p.ana.engine.store)
        let cutoffs = try await store.read { db in
            try Int64.fetchAll(db, sql: "SELECT through FROM chat_delete WHERE delete_id != '' ORDER BY through")
        }
        #expect(cutoffs.count == 2 && Set(cutoffs).count == 1, "deletes and cutoffs: \(cutoffs)")
        await ana2.engine.setActive(false)
        await ana2.probe.stop()
        await p.stop()
    }

    /// The help chat then waits for no welcome.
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
        _ = await ana2.engine.syncSettings()
        #expect(await listed(ana2, p.conversation), "the record deleted the chat just started")
        await ana2.engine.setActive(false)
        await ana2.probe.stop()
        await p.stop()
    }
}
