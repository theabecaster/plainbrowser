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

    /// The deletes this phone knows of, with their cutoffs.
    private func noted(_ d: TestDevice) async throws -> [String: Int64] {
        let store = try #require(await d.engine.store)
        return try await store.read { db in
            try Row.fetchAll(db, sql: "SELECT delete_id, through FROM chat_delete WHERE delete_id != ''")
                .reduce(into: [:]) { $0[$1["delete_id"] as String] = $1["through"] as Int64 }
        }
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

    /// The second phone missed the last text, so its delete reaches less far than the first phone's.
    /// Its `sync` comes with that cutoff, the record with the higher one of the two.
    @Test(arguments: [true, false]) func aSecondDeleteThatReachesLessFarDeletesTheChatStartedAgain(recordLast: Bool) async throws {
        let p = try await friends()
        let ben = await p.ben.accountID
        let ana2 = try await secondPhone(of: p)
        try await eventually("the second phone has the chat") { await ana2.said(in: p.conversation).contains("hi ana") }
        await ana2.engine.setActive(false)
        _ = await p.ben.send("one more", in: p.conversation)
        try await eventually("only the first phone has it") { await p.ana.said(in: p.conversation).contains("one more") }
        try await p.ben.engine.closeForTest()
        try await p.ana.engine.deleteConversation(conversationID: p.conversation)
        _ = try await p.ana.engine.openConversation(withAccount: ben)
        try await eventually("started again") { await listed(p.ana, p.conversation) }
        _ = await p.ana.engine.syncSettings()
        let settings = "PUT /v1/account/settings"
        // Only one of the two leaves the second phone before the first phone has it.
        if recordLast { await p.server.hold(settings, of: "ana") } else { await p.server.holdBundles(of: "ana", true) }
        try await ana2.engine.deleteConversation(conversationID: p.conversation)
        if recordLast {
            await ana2.engine.setActive(true)
            try await eventually("the sync came") { ((try? await noted(p.ana)) ?? [:]).count == 2 }
            #expect(try await noted(p.ana).values.min() == -1, "it reaches less far, and is marked so")
            #expect(await listed(p.ana, p.conversation), "the lower cutoff alone deletes nothing")
            await p.server.release(settings)
        }
        _ = await ana2.engine.syncSettings()
        _ = await p.ana.engine.syncSettings()
        try await eventually("the second delete reached the first phone") { await !listed(p.ana, p.conversation) }
        let cutoffs = try await noted(p.ana)
        #expect(cutoffs.count == 2 && Set(cutoffs.values).count == 1, "deletes and cutoffs: \(cutoffs)")
        await p.server.holdBundles(of: "ana", false)
        await ana2.engine.setActive(false)
        await ana2.probe.stop()
        await p.stop()
    }
}

/// One delete comes by a `sync` row and by the settings record, in either order, and the record's
/// cutoff can be the higher one. It deletes the chat once, and never one started again after it.
@Suite(.serialized) struct DeleteOrderTests {
    private enum Way: CaseIterable { case sync, record }

    /// Ana deleted the chat through `through` and started it again. Ben's phone is closed.
    private struct StartedAgain {
        let pair: Pair
        let chat: ID16
        let through: UInt64
        let other = Identifiers.makeClientID(nowMs: 1_700_000_000_000).uuidString
    }

    private func startedAgain() async throws -> StartedAgain {
        let p = try await Pair.make()
        _ = await p.ana.send("hi ben", in: p.conversation)
        try await eventually("Ben has it") { await p.ben.said(in: p.conversation).contains("hi ben") }
        _ = await p.ben.send("hi ana", in: p.conversation)
        try await eventually("Ana has it") { await p.ana.said(in: p.conversation).contains("hi ana") }
        try await p.ben.engine.closeForTest()
        try await p.ana.engine.deleteConversation(conversationID: p.conversation)
        try await start(p.ana, p)
        try await sent(p.ana)
        try await p.ana.engine.closeForTest()
        let store = try #require(await p.ana.engine.store)
        let through = try await store.read { db in try db.int("SELECT cleared_seq FROM conversation WHERE server_id = ?", [p.conversation]) }
        return StartedAgain(pair: p, chat: try #require(ID16(uuidString: p.conversation)), through: UInt64(try #require(through)))
    }

    /// The account's record has every delete made here: one still to be sent goes on top of the
    /// record that `comes` gives, and would hide its delete.
    private func sent(_ d: TestDevice) async throws {
        try await eventually("the record is sent") {
            _ = await d.engine.syncSettings()
            guard let store = await d.engine.store else { return false }
            let isEmpty = try? await store.read { db -> Bool in
                guard let data = try db.engineValue("settings.pending") else { return true }
                return try JSONDecoder().decode([MessagesEngine.SettingsOp].self, from: data).isEmpty
            }
            return isEmpty == true
        }
    }

    private func start(_ d: TestDevice, _ p: Pair) async throws {
        _ = try await d.engine.openConversation(withAccount: await p.ben.accountID)
        #expect(try await isOpen(d, p.conversation))
    }

    private func isOpen(_ d: TestDevice, _ chat: String) async throws -> Bool {
        let store = try #require(await d.engine.store)
        return try await store.read { db in try db.int("SELECT 1 FROM conversation WHERE server_id = ? AND state != 3", [chat]) } != nil
    }

    /// The delete `id` comes one way, as the engine takes it from there.
    private func comes(_ way: Way, _ id: String, through: UInt64, to d: TestDevice, chat: ID16) async throws {
        switch way {
        case .record:
            let record: [String: Any] = ["cleared": [chat.uuidString: NSNumber(value: through)], "cleared_by": [chat.uuidString: id]]
            #expect(await d.engine.applySettings(record, pendingSeen: []))
        case .sync:
            let store = try #require(await d.engine.store)
            try await store.write { db -> Void in
                if let row = try db.conversationRowID(chat) {
                    _ = try MessagesEngine.applyClear(row, server: chat, through: through, deleteID: id, in: db)
                } else {
                    _ = try MessagesEngine.noteDeleteOfAbsentChat(chat, id, through: through, in: db)
                }
            }
        }
    }

    @Test(arguments: [true, false], [0, 1] as [UInt64])
    func bothWaysAreOneDelete(syncFirst: Bool, below: UInt64) async throws {
        let s = try await startedAgain(), p = s.pair
        func both(_ order: [Way]) async throws {
            for way in order { try await comes(way, s.other, through: way == .sync ? s.through - below : s.through, to: p.ana, chat: s.chat) }
        }
        try await both(syncFirst ? [.sync, .record] : [.record, .sync])
        #expect(try await !isOpen(p.ana, p.conversation), "the other phone's delete deletes the chat")

        try await start(p.ana, p)
        for order in [[Way.sync, .record], [.record, .sync]] {
            try await both(order)
            #expect(try await isOpen(p.ana, p.conversation), "a repeat deleted the chat started again")
        }
        await p.ana.engine.setActive(true)
        await p.ben.engine.setActive(true)
        _ = await p.ben.send("a new one", in: p.conversation)
        try await eventually("a new message came") { await p.ana.said(in: p.conversation).contains("a new one") }
        for order in [[Way.sync, .record], [.record, .sync]] { try await both(order) }
        #expect(try await isOpen(p.ana, p.conversation))
        #expect(await p.ana.said(in: p.conversation).contains("a new one"))
        await p.stop()
    }

    /// New messages came between the two: they are newer than the delete.
    @Test func aMessageBetweenTheTwoStays() async throws {
        let s = try await startedAgain(), p = s.pair
        try await comes(.sync, s.other, through: s.through - 1, to: p.ana, chat: s.chat)
        await p.ana.engine.setActive(true)
        await p.ben.engine.setActive(true)
        _ = await p.ben.send("a new one", in: p.conversation)
        try await eventually("a new message came") { await p.ana.said(in: p.conversation).contains("a new one") }
        try await comes(.record, s.other, through: s.through, to: p.ana, chat: s.chat)
        #expect(try await isOpen(p.ana, p.conversation))
        #expect(await p.ana.said(in: p.conversation).contains("a new one"))
        await p.stop()
    }

    /// The chat went here after the first of the two, by a delete made here or one of another phone:
    /// the second finds a chat started after both.
    @Test(arguments: [true, false]) func aChatThatWentBetweenTheTwoStaysStartedAgain(deletedHere: Bool) async throws {
        let s = try await startedAgain(), p = s.pair
        try await comes(.sync, s.other, through: s.through - 1, to: p.ana, chat: s.chat)
        #expect(try await isOpen(p.ana, p.conversation), "the lower cutoff alone deletes nothing")
        if deletedHere {
            try await p.ana.engine.deleteConversation(conversationID: p.conversation)
            try await sent(p.ana)
        } else {
            let third = Identifiers.makeClientID(nowMs: 1_700_000_001_000).uuidString
            try await comes(.sync, third, through: s.through, to: p.ana, chat: s.chat)
        }
        #expect(try await !isOpen(p.ana, p.conversation))
        try await start(p.ana, p)
        try await comes(.record, s.other, through: s.through, to: p.ana, chat: s.chat)
        #expect(try await isOpen(p.ana, p.conversation))
        await p.stop()
    }

    /// It found the chat gone, so there was nothing left for it to delete.
    @Test func aDeleteThatCameWhileTheChatWasGoneIsDone() async throws {
        let s = try await startedAgain(), p = s.pair
        try await p.ana.engine.deleteConversation(conversationID: p.conversation)
        try await sent(p.ana)
        try await comes(.sync, s.other, through: s.through - 1, to: p.ana, chat: s.chat)
        try await start(p.ana, p)
        try await comes(.record, s.other, through: s.through, to: p.ana, chat: s.chat)
        #expect(try await isOpen(p.ana, p.conversation))
        await p.stop()
    }

    /// A cutoff noted without the mark says nothing of whether the delete was applied: it counts as
    /// applied, whichever of the two came.
    @Test func anIdNotedWithItsCutoffIsDone() async throws {
        let s = try await startedAgain(), p = s.pair
        let store = try #require(await p.ana.engine.store)
        try await store.write { db -> Void in
            try db.execute(
                sql: "INSERT INTO chat_delete (conversation, delete_id, through) VALUES (?, ?, ?)", arguments: [p.conversation, s.other, Int64(s.through - 1)]
            )
        }
        try await comes(.record, s.other, through: s.through, to: p.ana, chat: s.chat)
        try await comes(.sync, s.other, through: s.through - 1, to: p.ana, chat: s.chat)
        #expect(try await isOpen(p.ana, p.conversation))
        await p.stop()
    }

    /// A phone that knew of no delete takes the first it hears of as applied.
    @Test func theFirstDeleteKnownDeletesNothingAtTheSamePoint() async throws {
        let s = try await startedAgain(), p = s.pair
        let store = try #require(await p.ana.engine.store)
        try await store.write { db -> Void in try db.execute(sql: "DELETE FROM chat_delete") }
        try await comes(.sync, s.other, through: s.through - 1, to: p.ana, chat: s.chat)
        try await comes(.record, s.other, through: s.through, to: p.ana, chat: s.chat)
        #expect(try await isOpen(p.ana, p.conversation))
        await p.stop()
    }

    /// The chat is not here when the first of the two comes, and is started before the second.
    @Test(arguments: [true, false]) func aChatStartedAfterADeleteOfOneNotHereStays(syncFirst: Bool) async throws {
        let s = try await startedAgain(), p = s.pair
        let store = try #require(await p.ana.engine.store)
        // As on a phone that never held it, and knows of an earlier delete.
        try await store.write { db -> Void in try db.execute(sql: "DELETE FROM conversation WHERE server_id = ?", arguments: [p.conversation]) }
        let order: [Way] = syncFirst ? [.sync, .record] : [.record, .sync]
        for (n, way) in order.enumerated() {
            try await comes(way, s.other, through: way == .sync ? s.through - 1 : s.through, to: p.ana, chat: s.chat)
            if n == 0 { try await start(p.ana, p) }
        }
        #expect(try await isOpen(p.ana, p.conversation))
        await p.stop()
    }
}
