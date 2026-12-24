import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// A conversation's time in the list, and its order there (docs/state-rules.md, "Messages: list
/// order"): the time of its latest message, never the time this phone wrote the row. Until
/// 2026-12-09 every chat restored after a reinstall showed the restore's time (owner).
@Suite struct ListTimeRuleTests {
    private static let pending = Int64(1) << 62

    /// One conversation made at `created`, and a contact to write its messages.
    private func store(created: Int64 = 1_000) async throws -> (MessagesStore, Int64) {
        let store = try MessagesStore.inMemory()
        let contact = try await store.write { db in
            let contact = try db.contactID(ID16.random(), nowMs: 1)
            try db.execute(
                sql: "INSERT INTO conversation (server_id, kind, state, last_activity_at, created_at) VALUES ('c', 0, 0, ?, ?)",
                arguments: [created, created]
            )
            return contact
        }
        return (store, contact)
    }

    /// A stored message: `seq` nil is the user's own on its way (its `sort_key` after every
    /// ordered one, as the engine writes it).
    @discardableResult
    private func message(
        _ store: MessagesStore, _ contact: Int64, seq: Int64?, sent: Int64, server: Int64?, kind: Int64 = 0, state: Int64 = 3, bump: Bool = true
    ) async throws -> Int64 {
        try await store.write { db in
            try db.execute(
                sql: """
                    INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind, state)
                    VALUES (1, ?, ?, ?, 0, 1, ?, ?, ?, ?)
                    """,
                arguments: [contact, ID16.random().bytes, seq, sent, server, kind, state]
            )
            let id = db.lastInsertedRowID
            try db.execute(sql: "UPDATE message SET sort_key = ? WHERE id = ?", arguments: [seq ?? (Self.pending + id), id])
            if bump, let seq { try MessagesEngine.bumpConversation(1, seq: UInt64(seq), unread: false, in: db) }
            return id
        }
    }

    private func time(_ store: MessagesStore) async throws -> Int64? {
        try await store.read { db in try Int64.fetchOne(db, sql: "SELECT last_activity_at FROM conversation WHERE id = 1") }
    }

    /// A received message dates the row by the server's time for it, not the sender's clock and
    /// not the time this phone wrote the row (made later, as on a restore).
    @Test func aReceivedMessageDatesTheRowByTheServersTime() async throws {
        let (store, contact) = try await store(created: 90_000)
        try await message(store, contact, seq: 5, sent: 4_000, server: 5_000)
        #expect(try await time(store) == 5_000)
    }

    /// The user's own message on its way leads at the time it was sent here; once the server
    /// takes it, the server's time for it replaces the phone's clock.
    @Test func aSentMessageLeadsThenTakesTheServersTime() async throws {
        let (store, contact) = try await store()
        try await message(store, contact, seq: 5, sent: 5_000, server: 5_000)
        let own = try await message(store, contact, seq: nil, sent: 9_000, server: nil, state: 0)
        // As Send writes it: the row leads at once, at the phone's time.
        try await store.write { db in try db.execute(sql: "UPDATE conversation SET last_activity_at = max(last_activity_at, 9_000) WHERE id = 1") }
        #expect(try await time(store) == 9_000)
        try await store.write { db in
            try db.execute(sql: "UPDATE message SET seq = 6, sort_key = 6, server_at = 8_500, state = 1 WHERE id = ?", arguments: [own])
            try MessagesEngine.bumpConversation(1, seq: 6, unread: false, in: db)
        }
        #expect(try await time(store) == 8_500)
    }

    /// An `id_reused` answer numbers the user's message without the server's time: the row is
    /// dated by the phone's clock until the message's own copy brings the time, then by it.
    @Test func aServerTimeLearnedLaterDatesTheRow() async throws {
        let (store, contact) = try await store()
        try await message(store, contact, seq: 5, sent: 5_000, server: 5_000)
        let own = try await message(store, contact, seq: 6, sent: 9_000, server: nil, state: 1)
        #expect(try await time(store) == 9_000)
        try await store.write { db in try MessagesEngine.fillServerTime(own, at: 8_500, conversation: 1, in: db) }
        #expect(try await time(store) == 8_500)
        // Known already: a repeat copy changes nothing.
        try await store.write { db in try MessagesEngine.fillServerTime(own, at: 7_000, conversation: 1, in: db) }
        #expect(try await time(store) == 8_500)
    }

    /// A message the user sent that has not left yet is newer than what the server ordered:
    /// a received one that lands meanwhile does not push the row back.
    @Test func anUnsentOwnMessageStillCounts() async throws {
        let (store, contact) = try await store()
        try await message(store, contact, seq: nil, sent: 9_000, server: nil, state: 2)
        try await message(store, contact, seq: 5, sent: 5_000, server: 5_000)
        #expect(try await time(store) == 9_000)
    }

    /// Out of order: an older message arriving late leaves the row's time and place.
    @Test func aLateOlderMessageDoesNotMoveTheRow() async throws {
        let (store, contact) = try await store()
        try await message(store, contact, seq: 10, sent: 10_000, server: 10_000)
        try await message(store, contact, seq: 8, sent: 8_000, server: 8_000)
        #expect(try await time(store) == 10_000)
    }

    /// A line about the group (a rename, a new photo) is not a message: it never dates the row,
    /// even when a later bump reads the rows again.
    @Test func aGroupLineDoesNotCount() async throws {
        let (store, contact) = try await store()
        try await message(store, contact, seq: 10, sent: 10_000, server: 10_000)
        try await message(store, contact, seq: 11, sent: 11_000, server: 11_000, kind: 3, state: 3, bump: false)
        try await message(store, contact, seq: 9, sent: 9_000, server: 9_000)
        #expect(try await time(store) == 10_000)
    }

    /// An unsent message keeps its place, as its "Message unsent" bubble does.
    @Test func anUnsentMessageKeepsItsPlace() async throws {
        let (store, contact) = try await store()
        try await message(store, contact, seq: 9, sent: 9_000, server: 9_000)
        let last = try await message(store, contact, seq: 10, sent: 10_000, server: 10_000)
        try await store.write { db in try MessagesEngine.eraseMessage(last, in: db) }
        try await message(store, contact, seq: 8, sent: 8_000, server: 8_000)
        #expect(try await time(store) == 10_000)
    }

    /// Deleted for me, the newest message leaves the row at the one before it: the same time a
    /// phone restoring the history (where it is gone) shows, whichever came first.
    @Test func deletingTheNewestMessageFallsBackToTheOneBefore() async throws {
        let store = try MessagesStore.inMemory()
        let conversation = ID16.random(), author = ID16.random(), client = ID16.random()
        try await store.write { db in
            let contact = try db.contactID(author, nowMs: 1)
            try db.execute(
                sql: "INSERT INTO conversation (server_id, kind, state, last_activity_at, created_at) VALUES (?, 0, 0, 1000, 1000)",
                arguments: [conversation.uuidString]
            )
            for (seq, at, id) in [(Int64(9), Int64(9_000), ID16.random()), (10, 10_000, client)] {
                try db.execute(
                    sql: """
                        INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind, state)
                        VALUES (1, ?, ?, ?, ?, 1, ?, ?, 0, 3)
                        """,
                    arguments: [contact, id.bytes, seq, seq, at, at]
                )
                try MessagesEngine.bumpConversation(1, seq: UInt64(seq), unread: false, in: db)
            }
        }
        #expect(try await time(store) == 10_000)
        _ = try await store.write { db in
            try MessagesEngine.deleteForMe(.init(conversation: conversation, author: author, client: client, seq: 10, at: 10_000), in: db)
        }
        #expect(try await time(store) == 9_000)
    }

    /// Deleted for me, a chat's only message leaves the row at the time the chat was made here,
    /// not at the deleted message's (Codex, 2026-12-10: it kept 9,000).
    @Test func deletingTheOnlyMessageReturnsToTheChatsOwnTime() async throws {
        let store = try MessagesStore.inMemory()
        let conversation = ID16.random(), author = ID16.random(), client = ID16.random()
        try await store.write { db in
            let contact = try db.contactID(author, nowMs: 1)
            try db.execute(
                sql: "INSERT INTO conversation (server_id, kind, state, last_activity_at, created_at) VALUES (?, 0, 0, 1000, 1000)",
                arguments: [conversation.uuidString]
            )
            try db.execute(
                sql: """
                    INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind, state)
                    VALUES (1, ?, ?, 9, 9, 1, 9000, 9000, 0, 3)
                    """,
                arguments: [contact, client.bytes]
            )
            try MessagesEngine.bumpConversation(1, seq: 9, unread: false, in: db)
        }
        #expect(try await time(store) == 9_000)
        _ = try await store.write { db in
            try MessagesEngine.deleteForMe(.init(conversation: conversation, author: author, client: client, seq: 9, at: 9_000), in: db)
        }
        #expect(try await time(store) == 1_000)
    }

    /// An unsend from the history log whose message was forgotten stands at the message's place,
    /// dated by the message's own time, not the unsend's.
    @Test func aRestoredUnsendIsDatedByItsMessage() async throws {
        let (store, contact) = try await store()
        try await message(store, contact, seq: 9, sent: 9_000, server: 9_000)
        // As the placeholder is written: the client id's time, no server time of its own.
        try await message(store, contact, seq: 10, sent: 10_000, server: nil, state: 4)
        #expect(try await time(store) == 10_000)
    }

    /// The repair (migration `m15.list-time`): rows dated by their restore take their latest
    /// message's time; an empty conversation keeps its own; a second run changes nothing.
    @Test func theRepairDatesEachRowByItsLastMessage() async throws {
        let (store, contact) = try await store()
        try await message(store, contact, seq: 3, sent: 3_000, server: 3_100, bump: false)
        try await message(store, contact, seq: 4, sent: 4_000, server: 4_100, bump: false)
        try await store.write { db in
            try db.execute(sql: "UPDATE conversation SET last_activity_at = 99_000 WHERE id = 1")
            try db.execute(sql: "INSERT INTO conversation (server_id, kind, state, last_activity_at, created_at) VALUES ('empty', 0, 0, 7_000, 7_000)")
        }
        try await store.write { db in try MessagesEngine.repairListTimes(in: db) }
        let times = { try await store.read { db in try Int64.fetchAll(db, sql: "SELECT last_activity_at FROM conversation ORDER BY id") } }
        #expect(try await times() == [4_100, 7_000])
        try await store.write { db in try MessagesEngine.repairListTimes(in: db) }
        #expect(try await times() == [4_100, 7_000])
    }
}

/// A thread's order on a phone is the server's: a message whose place is known sorts there.
@Suite struct ThreadOrderRepairTests {
    @Test func aMessageWithItsPlaceKnownTakesIt() async throws {
        let store = try MessagesStore.inMemory()
        let pending = Int64(1) << 62
        let keys: () async throws -> [Int64] = {
            try await store.read { db in try Int64.fetchAll(db, sql: "SELECT sort_key FROM message ORDER BY id") }
        }
        try await store.write { db in
            let contact = try db.contactID(ID16.random(), nowMs: 1)
            try db.execute(sql: "INSERT INTO conversation (server_id, kind, state, last_activity_at, created_at) VALUES ('c', 0, 0, 1, 1)")
            // Known place, sorted as on its way; known and sorted; truly on its way.
            for (seq, key) in [(Int64(3), pending + 1), (4, 4), (nil, pending + 3)] as [(Int64?, Int64)] {
                try db.execute(
                    sql: """
                        INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, kind, state)
                        VALUES (1, ?, ?, ?, ?, 1, 1, 0, 1)
                        """,
                    arguments: [contact, ID16.random().bytes, seq, key]
                )
            }
        }
        try await store.write { db in try MessagesEngine.repairThreadOrder(in: db) }
        #expect(try await keys() == [3, 4, pending + 3])
        try await store.write { db in try MessagesEngine.repairThreadOrder(in: db) }
        #expect(try await keys() == [3, 4, pending + 3])
    }
}

/// The same rule end to end: a new phone, a reinstall and Start Fresh, against the scripted
/// server, on one clock that moves an hour between the messages and the restore.
@Suite(.serialized) struct ListTimeRestoreTests {
    let server = FakeServer()
    let clock = TestClock()
    static let base = URL(string: "https://fake.invalid")!

    private func device(_ secrets: InMemorySecretStore = InMemorySecretStore()) async -> TestDevice {
        await server.useClock(clock)
        return await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: secrets,
            // The engine's own backoff waits, made short (as in the other engine suites).
            sleep: { _ in try? await Task.sleep(for: .milliseconds(5)) }, now: { [clock] in clock.now }
        )
    }

    private func online(_ d: TestDevice) async throws {
        await d.engine.setActive(true)
        try await eventually("connected") { await d.probe.connection == .connected }
    }

    private func signUp(_ name: String) async throws -> TestDevice {
        let d = await device()
        try await d.signUp(name: name, handle: name)
        try await online(d)
        return d
    }

    private func signIn(_ secrets: InMemorySecretStore, name: String) async throws -> TestDevice {
        let d = await device(secrets)
        try await d.engine.signInForDevelopment(name: name)
        try await eventually("ready") { await d.probe.account.isReady }
        try await online(d)
        return d
    }

    /// Another phone of the account (the account key came through iCloud Keychain).
    private func phone(of first: TestDevice, name: String) async throws -> TestDevice {
        let secrets = InMemorySecretStore()
        let account = try #require(ID16(uuidString: await first.accountID))
        try secrets.store(try #require(try first.secrets.accountKey(account)), account: account)
        return try await signIn(secrets, name: name)
    }

    /// A reinstall: this phone's own items and files are gone; the account key stays.
    private func reinstall(_ d: TestDevice, name: String) async throws -> TestDevice {
        await d.engine.setActive(false)
        await d.probe.stop()
        try d.secrets.deleteDeviceItems()
        return try await signIn(d.secrets, name: name)
    }

    private func dm(_ a: TestDevice, with handle: String) async throws -> String {
        let friend = try await a.engine.lookUp(handle: handle)
        return try await a.engine.openConversation(withAccount: friend.id)
    }

    /// The list's time of each conversation, as the list reads it.
    private func times(_ d: TestDevice) async -> [String: Date] {
        Dictionary(await d.probe.conversations.map { ($0.id, $0.lastActivity) }, uniquingKeysWith: { first, _ in first })
    }

    /// The time of each conversation's latest message as stored (the server's time for it).
    private func lastMessageTimes(_ d: TestDevice) async throws -> [String: Date] {
        let store = try #require(await d.engine.store)
        let rows: [(String, Int64)] = try await store.read { db in
            try Row.fetchAll(db, sql: """
                SELECT c.server_id AS id, (SELECT coalesce(m.server_at, m.sent_at) FROM message m WHERE m.conversation_id = c.id
                  AND m.kind != 3 ORDER BY m.sort_key DESC LIMIT 1) AS at FROM conversation c
                """).compactMap { r in (r["at"] as Int64?).map { ((r["id"] as String).lowercased(), $0) } }
        }
        return Dictionary(rows.map { ($0.0, Date(timeIntervalSince1970: Double($0.1) / 1000)) }, uniquingKeysWith: { first, _ in first })
    }

    private func order(_ d: TestDevice) async -> [String] { await d.probe.conversations.map(\.id) }

    private func stop(_ devices: TestDevice...) async {
        for d in devices {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    /// Ana talks with Ben, then (later) with Cat: the Cat chat is the newer.
    private func twoChats() async throws -> (ana: TestDevice, ben: TestDevice, cat: TestDevice, withBen: String, withCat: String) {
        let ana = try await signUp("ana")
        let ben = try await signUp("ben")
        let cat = try await signUp("cat")
        let withBen = try await dm(ana, with: "ben")
        _ = await ana.send("hi ben", in: withBen)
        try await eventually("ben has it") { await ben.texts(in: withBen) == ["hi ben"] }
        _ = await ben.send("hi ana", in: withBen)
        try await eventually("ana has ben's") { await ana.texts(in: withBen) == ["hi ben", "hi ana"] }
        clock.advance(600)
        let withCat = try await dm(ana, with: "cat")
        _ = await ana.send("hi cat", in: withCat)
        try await eventually("cat has it") { await cat.texts(in: withCat) == ["hi cat"] }
        _ = await cat.send("hi ana", in: withCat)
        try await eventually("ana has cat's") { await ana.texts(in: withCat) == ["hi cat", "hi ana"] }
        try await eventually("ana's history is up") { await server.historyCount("ana") >= 4 }
        // The list comes as events, after the store's write the transcript reads: under load it
        // still showed "hi cat"'s time when a test took it as the first phone's (a full run,
        // 2026-12-09). The first phone's times are taken once its list shows its last messages.
        try await eventually("ana's list follows her messages") {
            let listed = await times(ana), last = (try? await lastMessageTimes(ana)) ?? [:]
            return listed.count == 2 && listed[withBen] == last[withBen] && listed[withCat] == last[withCat]
        }
        return (ana, ben, cat, withBen, withCat)
    }

    /// A new phone of the account reads the history log an hour later: each chat keeps the time
    /// of its last message, the same as on the first phone, and the newer chat leads.
    @Test func aNewPhoneDatesEachChatByItsLastMessage() async throws {
        let (ana, ben, cat, withBen, withCat) = try await twoChats()
        let first = await times(ana)
        clock.advance(3600)
        let restoreStart = Date(timeIntervalSince1970: Double(clock.now) / 1000)
        let second = try await phone(of: ana, name: "ana")
        try await eventually("restored", seconds: 20) {
            let a = await second.texts(in: withBen), b = await second.texts(in: withCat)
            return a.count == 2 && b.count == 2
        }
        // The list's read follows the last write: it may trail the transcript by a moment.
        try await eventually("each chat dated by its last message") {
            let t = await times(second)
            return t.count == 2 && t[withBen] == first[withBen] && t[withCat] == first[withCat]
        }
        let restored = await times(second)
        #expect(restored[withBen] == first[withBen])
        #expect(restored[withCat] == first[withCat])
        #expect(restored.values.allSatisfy { $0 < restoreStart }, "dated by the restore: \(restored)")
        let last = try await lastMessageTimes(second)
        #expect(restored[withBen] == last[withBen])
        #expect(restored[withCat] == last[withCat])
        #expect(await order(second) == [withCat, withBen])
        await stop(ana, second, ben, cat)
    }

    /// A reinstall reads the log back, and what arrives meanwhile comes from the queue: the old
    /// chats keep their times, and the one that just got a message leads with that message's.
    @Test func aReinstallDatesEachChatByItsLastMessage() async throws {
        let (ana, ben, cat, withBen, withCat) = try await twoChats()
        let first = await times(ana)
        clock.advance(3600)
        let restoreStart = Date(timeIntervalSince1970: Double(clock.now) / 1000)
        let again = try await reinstall(ana, name: "ana")
        try await eventually("restored", seconds: 20) {
            let a = await again.texts(in: withBen), b = await again.texts(in: withCat)
            return a.count == 2 && b.count == 2
        }
        // The list's read follows the last write: it may trail the transcript by a moment.
        try await eventually("each chat dated by its last message") {
            let t = await times(again)
            return t.count == 2 && t[withBen] == first[withBen] && t[withCat] == first[withCat]
        }
        let restored = await times(again)
        #expect(restored[withBen] == first[withBen])
        #expect(restored[withCat] == first[withCat])
        #expect(restored.values.allSatisfy { $0 < restoreStart }, "dated by the restore: \(restored)")
        #expect(await order(again) == [withCat, withBen])

        // Ben writes now: his chat moves up, dated by his message.
        clock.advance(60)
        _ = await ben.send("welcome back", in: withBen)
        try await eventually("it arrives") { await again.texts(in: withBen).contains("welcome back") }
        try await eventually("ben leads") { await order(again) == [withBen, withCat] }
        let last = try await lastMessageTimes(again)
        #expect(await times(again)[withBen] == last[withBen])
        #expect(try #require(last[withBen]) > restoreStart)
        await stop(again, ben, cat)
    }

    /// Start Fresh: the earlier messages are not on the new phone, so each chat is listed empty
    /// at the time it came back; the first new message dates it, and that chat leads.
    @Test func startFreshDatesAChatByItsFirstNewMessage() async throws {
        let (ana, ben, cat, withBen, withCat) = try await twoChats()
        clock.advance(3600)
        let phone = try await ListTimeRestoreTests.startFresh(server: server, clock: clock)
        try await eventually("both chats are listed") { Set(await order(phone)) == [withBen, withCat] }
        clock.advance(60)
        _ = await ben.send("new key?", in: withBen)
        try await eventually("it arrives") { await phone.texts(in: withBen).contains("new key?") }
        // Both chats start empty, either may lead; the list's time follows the message's.
        try await eventually("ben's chat dated by his message") {
            let last = (try? await lastMessageTimes(phone)) ?? [:]
            let listed = await times(phone)
            return last[withBen] != nil && listed[withBen] == last[withBen]
        }
        try await eventually("ben leads") { await order(phone).first == withBen }
        await stop(ana, phone, ben, cat)
    }

    /// Reactions, receipts, typing, drafts and a group's rename are not messages: the older chat
    /// stays dated by its last message, below the newer one.
    @Test func whatIsNotAMessageDoesNotMoveAChat() async throws {
        let (ana, ben, cat, withBen, withCat) = try await twoChats()
        let group = try await ana.engine.createGroup(name: "Trip", memberAccountIDs: [await ben.accountID])
        _ = await ana.send("packing", in: group)
        try await eventually("ben has the group") { await ben.said(in: group) == ["packing"] }
        clock.advance(600)
        _ = await cat.send("newest", in: withCat)
        try await eventually("ana has it") { await ana.texts(in: withCat).contains("newest") }
        try await eventually("cat leads") { await order(ana).first == withCat }
        let before = await times(ana)
        clock.advance(600)

        let old = try #require(await ana.item("hi ana", in: withBen))
        try await ben.engine.react(emoji: "👍", messageID: try #require(await ben.item("hi ben", in: withBen)?.id), conversationID: withBen)
        try await ana.engine.react(emoji: "❤️", messageID: old.id, conversationID: withBen)
        try await eventually("ana has ben's reaction") { await ana.item("hi ben", in: withBen)?.reactions.isEmpty == false }
        await ana.engine.markRead(conversationID: withBen)
        await ana.engine.setDraft("later", conversationID: withBen)
        await ben.engine.setTyping(true, conversationID: withBen)
        _ = try await ana.engine.renameGroup(conversationID: group, name: "Trip 2")
        try await eventually("ben has the rename") { await ben.probe.conversations.first { $0.id == group }?.title == "Trip 2" }
        // Nothing should happen: a short pause before checking that nothing moved (a slow Mac
        // makes this pass, never fail).
        try await Task.sleep(for: .milliseconds(300))

        let after = await times(ana)
        #expect(after[withBen] == before[withBen])
        #expect(after[group] == before[group])
        #expect(await order(ana).first == withCat)
        await stop(ana, ben, cat)
    }

    /// A chat's only message, written while offline and taken back before it left: the row goes
    /// back to the time the chat was made, not the time of the message that never went.
    @Test func takingBackTheOnlySendReturnsTheChatToItsOwnTime() async throws {
        let ana = try await signUp("ana")
        let ben = try await signUp("ben")
        let withBen = try await dm(ana, with: "ben")
        let store = try #require(await ana.engine.store)
        let made: @Sendable () async -> Int64? = {
            (try? await store.read { db in try db.int("SELECT created_at FROM conversation WHERE upper(server_id) = upper(?)", [withBen]) }) ?? nil
        }
        // The row comes with the chain the server answers with: wait for it.
        try await eventually("the chat is stored") { await made() != nil }
        let created = try #require(await made())
        try await ana.engine.closeForTest()
        clock.advance(600)
        let id = await ana.send("never mind", in: withBen)
        try await eventually("the send leads") {
            await ana.engine.publishAll()
            return await times(ana)[withBen].map { $0.timeIntervalSince1970 * 1000 > Double(created) } ?? false
        }
        try await ana.engine.unsend(messageID: id, conversationID: withBen)
        #expect(await ana.texts(in: withBen).isEmpty)
        try await eventually("back at the chat's own time") {
            await ana.engine.publishAll()
            return await times(ana)[withBen] == Date(timeIntervalSince1970: Double(created) / 1000)
        }
        await stop(ana, ben)
    }

    /// A message a new phone restored from a snapshot in the log (no device of its own, as the
    /// snapshot does not say which), unsent afterwards: it keeps its server time through the
    /// repair (`m25.empty-chat-list-time`, which only dates every chat again), and its chat stays
    /// dated by it.
    @Test func aSnapshotMessageUnsentLaterKeepsItsTimeThroughTheRepair() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("hello", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["hello"] }
        clock.advance(30)
        let oops = await ben.send("oops", in: chat)
        try await eventually("ana1 has both") { await ana1.texts(in: chat) == ["hello", "oops"] }
        let store1 = try #require(await ana1.engine.store)
        let waiting: @Sendable () async -> Int64? = {
            (try? await store1.read { db in try db.int("SELECT (SELECT count(*) FROM history_seed) + (SELECT count(*) FROM history_out)") }) ?? nil
        }
        try await eventually("ana1 uploaded all") {
            await ana1.engine.flushHistory()
            let left = await waiting()
            let logged = await server.historyCount("ana")
            return left == 0 && logged >= 2
        }
        // The log holds them only as snapshots (history from before the log).
        await server.dropHistory("ana")
        _ = try await store1.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO history_seed (message_id) SELECT id FROM message WHERE seq IS NOT NULL")
        }
        try await eventually("snapshots uploaded") {
            await ana1.engine.flushHistory()
            let left = await waiting()
            let logged = await server.historyCount("ana")
            return left == 0 && logged >= 2
        }
        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 restored") { await ana2.texts(in: chat) == ["hello", "oops"] }
        let store2 = try #require(await ana2.engine.store)
        struct Newest: Sendable { let state: Int64, device: String?, version: Int64, at: Int64? }
        let row: @Sendable () async -> Newest? = {
            (try? await store2.read { db in
                try Row.fetchOne(db, sql: "SELECT state, author_device, membership_version, server_at FROM message ORDER BY sort_key DESC LIMIT 1").map {
                    Newest(state: $0["state"], device: $0["author_device"], version: $0["membership_version"], at: $0["server_at"])
                }
            }) ?? nil
        }
        let restored = try #require(await row())
        // What the snapshot path writes: no device, membership version 0, the server's time.
        #expect(restored.device == nil)
        #expect(restored.version == 0)
        let own = try #require(restored.at)
        // Inside Ben's 2 minutes to take it back.
        clock.advance(60)
        try await ben.engine.unsend(messageID: oops, conversationID: chat)
        try await eventually("ana2 shows it unsent") { await row()?.state == StoredMessageState.unsent.rawValue }
        try await store2.write { db in try MessagesEngine.repairListTimes(in: db) }
        #expect(await row()?.at == own)
        let listed = try await store2.read { db in try db.int("SELECT last_activity_at FROM conversation WHERE upper(server_id) = upper(?)", [chat]) }
        #expect(listed == own)

        // The account seeds its log again from this phone (Codex round 4): the unsent message
        // goes out as an "unsent" record carrying its server time, and a third phone restoring
        // it keeps that time, not the sender's clock in its client id.
        let waiting2: @Sendable () async -> Int64? = {
            (try? await store2.read { db in try db.int("SELECT (SELECT count(*) FROM history_seed) + (SELECT count(*) FROM history_out)") }) ?? nil
        }
        // The unsend's own record and forgets go up from both phones when it comes, on their own
        // task: up before the drop, so the log holds the seeded place alone (a loaded Mac sent
        // the unsend's record after it; the order with it is `aLoggedUnsendBeforeItsPlace...`).
        try await eventually("ana1 shows it unsent") {
            let state = try? await store1.read { db in try db.int("SELECT state FROM message ORDER BY sort_key DESC LIMIT 1") }
            return state == StoredMessageState.unsent.rawValue
        }
        try await eventually("the unsend's records are up") {
            await ana1.engine.flushHistory()
            await ana2.engine.flushHistory()
            let left1 = await Self.outgoing(store1), left2 = await Self.outgoing(store2)
            return left1 == 0 && left2 == 0
        }
        await server.dropHistory("ana")
        _ = try await store2.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO history_seed (message_id) SELECT id FROM message WHERE seq IS NOT NULL")
        }
        try await eventually("ana2 seeded") {
            await ana2.engine.flushHistory()
            let left = await waiting2()
            let logged = await server.historyCount("ana")
            return left == 0 && logged >= 2
        }
        let ana3 = try await phone(of: ana1, name: "ana")
        let store3 = try #require(await ana3.engine.store)
        let third: @Sendable () async -> Newest? = {
            (try? await store3.read { db in
                try Row.fetchOne(db, sql: "SELECT state, author_device, membership_version, server_at FROM message ORDER BY sort_key DESC LIMIT 1").map {
                    Newest(state: $0["state"], device: $0["author_device"], version: $0["membership_version"], at: $0["server_at"])
                }
            }) ?? nil
        }
        try await eventually("ana3 restored the unsent place") { await third()?.state == StoredMessageState.unsent.rawValue }
        try await eventually("ana3 keeps its server time") { await third()?.at == own }
        try await eventually("ana3's chat dated by it") {
            let t = try? await store3.read { db in try db.int("SELECT last_activity_at FROM conversation WHERE upper(server_id) = upper(?)", [chat]) }
            return t == own
        }
        await stop(ana1, ana2, ana3, ben)
    }

    /// The log holds Ben's unsend, sent up when it came, and a phone restored it before the
    /// unsent message's place reached the log (a phone seeding the log again, as after a server
    /// restore): the unsend's target was forgotten, so its place has no server time. The place
    /// record then gives it its server time, and the chat is dated by it, not by the sender's
    /// clock in its client id (flakes-6: a loaded Mac uploaded the unsend after
    /// `aSnapshotMessageUnsentLaterKeepsItsTimeThroughTheRepair`'s drop, and its third phone
    /// kept no time).
    @Test func aLoggedUnsendBeforeItsPlaceKeepsTheServerTime() async throws {
        let ana1 = try await signUp("ana")
        let ben = try await signUp("ben")
        let chat = try await dm(ana1, with: "ben")
        _ = await ana1.send("hello", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["hello"] }
        clock.advance(30)
        let oops = await ben.send("oops", in: chat)
        try await eventually("ana1 has both") { await ana1.texts(in: chat) == ["hello", "oops"] }
        let store1 = try #require(await ana1.engine.store)
        let newest: @Sendable (SessionStore) async -> (state: Int64, at: Int64?)? = { store in
            (try? await store.read { db in
                try Row.fetchOne(db, sql: "SELECT state, server_at FROM message ORDER BY sort_key DESC LIMIT 1").map { ($0["state"], $0["server_at"]) }
            }) ?? nil
        }
        let own = try #require(await newest(store1)?.at)
        // Inside Ben's 2 minutes to take it back. Ana1 forgets the log's copy of "oops" and sends
        // the unsend's own record up.
        clock.advance(60)
        try await ben.engine.unsend(messageID: oops, conversationID: chat)
        try await eventually("ana1 shows it unsent") { await newest(store1)?.state == StoredMessageState.unsent.rawValue }
        try await eventually("the unsend's records are up") {
            await ana1.engine.flushHistory()
            return await Self.outgoing(store1) == 0
        }
        // A new phone restores the log as it is: the unsend, whose target is gone from it.
        let ana2 = try await phone(of: ana1, name: "ana")
        let store2 = try #require(await ana2.engine.store)
        try await eventually("ana2 restored the unsent place") { await newest(store2)?.state == StoredMessageState.unsent.rawValue }
        let before = try #require(await newest(store2))
        try #require(before.at == nil, "the unsend's place has no server time yet")
        // Then the place goes up from ana1, and ana2 reads it as it comes.
        _ = try await store1.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO history_seed (message_id) SELECT id FROM message WHERE seq IS NOT NULL")
        }
        try await eventually("ana1 seeded") {
            await ana1.engine.flushHistory()
            return await Self.outgoing(store1) == 0
        }
        try await eventually("ana2 has its server time") { await newest(store2)?.at == own }
        try await eventually("ana2's chat dated by it") {
            let t = try? await store2.read { db in try db.int("SELECT last_activity_at FROM conversation WHERE upper(server_id) = upper(?)", [chat]) }
            return t == own
        }
        await stop(ana1, ana2, ben)
    }

    /// What a phone still has to send to the history log: seeds, records and forgets.
    static func outgoing(_ store: SessionStore) async -> Int64? {
        (try? await store.read { db in
            try db.int("SELECT (SELECT count(*) FROM history_seed) + (SELECT count(*) FROM history_out) + (SELECT count(*) FROM history_forget)")
        }) ?? nil
    }

    /// Ana's new phone without the account key, Set Up Again, active, on this suite's clock.
    static func startFresh(server: FakeServer, clock: TestClock) async throws -> TestDevice {
        // The engine's own backoff waits, made short.
        let phone = await TestDevice.make(
            transport: server, baseURL: base, secret: "x", sleep: { _ in try? await Task.sleep(for: .milliseconds(5)) }, now: { clock.now }
        )
        try await phone.engine.signInForDevelopment(name: "ana")
        try await eventually("ana's choice") { await phone.probe.setupStep == .keyMissing }
        try await phone.engine.replaceAccountKey()
        try await eventually("ana's new phone is ready") { await phone.probe.account.isReady }
        await phone.engine.setActive(true)
        return phone
    }
}
