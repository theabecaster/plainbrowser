import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Synchronization
import Testing

/// The first open after 180 days with 5,000 rows waiting (protocol §7 rule 1, "Long keeping").
@Suite(.serialized) struct LongQueueTests {
    /// Ana's phone as the server hands on its rows: sealed to Ben's key of that week.
    private struct Writer {
        let t: LongKeepingTests.Phones
        let ana: ID16, device: ID16, key: DeviceKey, ben: ID16
        var version: UInt64
        var hash: Bytes32
        var members: [Member]

        init(_ t: LongKeepingTests.Phones, in chat: ID16) async throws {
            self.t = t
            let own = try #require(await t.ana.engine.own)
            ana = own.account
            device = own.device
            key = try #require(try t.ana.secrets.deviceKey())
            ben = try #require(await t.ben.engine.own).account
            let state = try #require(await t.ben.engine.chain(of: chat)).receiveState
            version = state.version
            hash = state.hash
            members = state.members.map { Member(account: $0.account, role: $0.role) }
        }

        func say(_ body: Data, _ notify: Notify = .normal, in chat: ID16) async throws -> ID16 {
            let now = t.clock.now, client = Identifiers.makeClientID(nowMs: now)
            let week = try #require(await t.held().first { $0.prekey.contains(now) }).prekey
            let header = EnvelopeHeader(
                envelopeClass: .message, notify: notify, conversationID: chat, membershipVersion: version, membershipHash: hash,
                senderAccount: ana, senderDevice: device, recipientAccount: ben, recipientDevice: t.device,
                prekeyID: week.prekeyID, clientID: client, senderTs: now, reply: nil, bodyLen: UInt32(body.count), bodyHash: Crypto.sha256(body)
            )
            let sealed = try Envelope.seal(header: header, body: body, deviceKey: key, recipientPrekey: week.prekeyPub)
            await t.server.injectNext(chat, [
                "kind": "envelope", "at": now, "conversation_id": chat.uuidString, "sender_account": ana.uuidString,
                "sender_device": device.uuidString, "client_id": client.uuidString, "class": "message", "notify": notify.wireName,
                "retract_seq": NSNull(), "prekey_id": Base64URL.encode(week.prekeyID.bytes),
                "enc": Base64URL.encode(sealed.enc.raw), "ct": Base64URL.encode(sealed.ct),
            ], to: "ben")
            return client
        }

        func text(_ text: String, in chat: ID16) async throws { _ = try await say(Data(#"{"t":"text","text":"\#(text)","mentions":[]}"#.utf8), in: chat) }

        /// Ben becomes an admin, or a member again.
        mutating func commit(_ op: CommitOp, in chat: ID16) throws -> SignedCommit {
            members = members.map { Member(account: $0.account, role: $0.account == ben ? (op == .promote ? .admin : .member) : $0.role) }
            let commit = try SignedCommit(
                signing: Commit(
                    conversationID: chat, kind: .group, predVersion: version, predHash: hash, op: op, actorAccount: ana, actorDevice: device,
                    issuedAt: t.clock.now, targets: [ben], members: members
                ), with: key
            )
            version = commit.commit.newVersion
            hash = commit.commitHash
            return commit
        }
    }

    private final class Looks: Sendable {
        private let all = Mutex<(Int, Duration)>((0, .zero))
        func add(_ took: Duration) { all.withLock { $0 = ($0.0 + 1, max($0.1, took)) } }
        var value: (Int, Duration) { all.withLock { $0 } }
    }

    @Test(.timeLimit(.minutes(5))) func fiveThousandRowsOfSixMonths() async throws {
        let t = try await LongKeepingTests.phones()
        try await eventually("26 weeks ahead") { await t.held().count == 27 }
        let dm = try #require(ID16(uuidString: t.chat))
        let trip = try await t.ana.engine.createGroup(name: "Trip", memberAccountIDs: [await t.ben.accountID])
        let group = try #require(ID16(uuidString: trip))
        try await eventually("the group") { await t.ben.engine.chain(of: group) != nil }
        if await t.ben.probe.requests.contains(where: { $0.id == trip }) { try await t.ben.engine.accept(requestID: trip) }
        try await LongKeepingTests.close(t.ana)
        try await LongKeepingTests.close(t.ben)
        let before = await t.ben.probe.conversations
        #expect(before.allSatisfy { $0.unreadCount <= 1 })

        // 5,000 rows, one every 52 minutes: two in three in the chat of two.
        let direct = try await Writer(t, in: dm)
        var inGroup = try await Writer(t, in: group)
        let rows = 5_000
        var said = [String](), saidInGroup = [String](), rebuilt = 0
        let start = await t.server.queuedRows(of: t.device)
        var n = 0
        while await t.server.queuedRows(of: t.device) - start < rows {
            n += 1
            t.clock.advance(180 * 86_400 / Double(rows))
            switch n {
            case 400, 2_900:
                // As the gap below, with none missing: the server lists every commit.
                await t.server.injectGap(group, missing: [], row: try inGroup.commit(n == 400 ? .promote : .demote, in: group), to: "ben")
            case 1_500:
                // One commit's row is gone: the phone asks the server for it.
                let gone = try inGroup.commit(.demote, in: group), next = try inGroup.commit(.promote, in: group)
                await t.server.injectGap(group, missing: [gone], row: next, to: "ben")
                rebuilt += 1
            case _ where n % 500 == 7:
                _ = try await direct.say(Data(#"{"t":"text","text":"on in 10 min \#(n)","mentions":[],"countdown":{"duration_s":600}}"#.utf8), in: dm)
                said.append("on in 10 min \(n)")
            case _ where n % 3 == 0:
                try await inGroup.text("g\(n)", in: group)
                saidInGroup.append("g\(n)")
            default:
                try await direct.text("d\(n)", in: dm)
                said.append("d\(n)")
            }
        }
        #expect(rebuilt == 1)
        t.days(1)

        let bundles = await t.server.postedBundleClientIDs.count, pages = await t.server.requests(forAccount: "ben").filter { $0 == "GET /v1/queue" }.count
        let began = ContinuousClock.now
        await t.ben.engine.setActive(true)
        // While it reads, the list moves and a chat opens.
        try await eventually("the list shows the first ones") { await t.ben.probe.conversations.contains { $0.unreadCount > 50 } }
        let first = ContinuousClock.now - began
        let looked = Looks()
        try await eventually("all rows are here", seconds: 200) {
            let asked = ContinuousClock.now
            let shown = await t.ben.engine.messages(conversationID: t.chat, limit: 50).items
            looked.add(ContinuousClock.now - asked)
            #expect(!shown.isEmpty)
            return await t.server.queuedRows(of: t.device) == 0
        }
        let (looks, slowest) = looked.value
        let all = ContinuousClock.now - began
        try await eventually("connected") { await t.ben.probe.connection == .connected }
        let inChat = said.count + 1
        try await eventually("counted") { await t.ben.probe.conversations.first { $0.id == t.chat }?.unreadCount ?? 0 >= inChat }

        func texts(_ chat: String) async throws -> [String] {
            let store = try #require(await t.ben.engine.store)
            return try await store.read { db in
                try String.fetchAll(
                    db, sql: "SELECT m.body FROM message m JOIN conversation c ON c.id = m.conversation_id WHERE c.server_id = ? AND m.kind = 0 ORDER BY m.seq", arguments: [chat]
                )
            }
        }
        #expect(try await texts(t.chat) == ["hi"] + said)
        let inTrip = try await texts(trip)
        let version = await t.ben.engine.chain(of: group)?.receiveState.version ?? 0
        let failures = try #require(await t.ben.engine.store)
        let results = try await failures.read { db in try String.fetchAll(db, sql: "SELECT result || ' x ' || count(*) FROM receive_failure GROUP BY result") }
        #expect(
            inTrip == saidInGroup,
            "\(inTrip.count) of \(saidInGroup.count), last \(inTrip.last ?? "none"), version \(version) of \(inGroup.version), failures \(results)"
        )
        #expect(await t.ben.engine.chain(of: group)?.receiveState.version == inGroup.version)
        #expect(await t.ben.probe.conversations.first { $0.id == t.chat }?.unreadCount == said.count + 1)
        #expect(await t.ben.probe.conversations.first { $0.id == trip }?.unreadCount == saidInGroup.count)
        // The newest chat first, as its last message came.
        #expect(await t.ben.probe.conversations.map(\.id) == (n % 3 == 0 ? [trip, t.chat] : [t.chat, trip]))
        #expect(try await t.int("SELECT count(*) FROM receive_failure") == 0)
        #expect(try await t.int("SELECT count(*) FROM held_envelope") == 0)

        // Countdowns of months ago came ended.
        let store = try #require(await t.ben.engine.store)
        let ids = try await store.read { db in try String.fetchAll(db, sql: "SELECT body FROM message WHERE id IN (SELECT message_id FROM countdown) ORDER BY seq DESC") }
        #expect(ids.count == said.filter { $0.hasPrefix("on in") }.count)
        let shown = await t.ben.engine.messages(conversationID: t.chat, limit: 500).items.compactMap(\.countdown)
        #expect(!shown.isEmpty && shown.allSatisfy { $0.phase == .ended })

        // Receipts: one for at most 100 messages, sent as the pages come.
        try await eventually("the receipts are out", seconds: 60) { (try? await t.int("SELECT count(*) FROM outbox")) == 0 }
        let sent = await t.server.postedBundleClientIDs.count - bundles
        let asked = await t.server.requests(forAccount: "ben").filter { $0 == "GET /v1/queue" }.count - pages
        #expect(sent <= 2 * (rows / 100 + 2), "\(sent) bundles")
        print("MEASURE long queue: \(rows) rows in \(asked) pages, first shown after \(first), all after \(all), \(sent) bundles sent, a chat opened \(looks) times meanwhile, slowest \(slowest)")
        // The keys of the weeks that are over go at the next start.
        try await LongKeepingTests.reopen(t.ben)
        #expect(try await t.int("SELECT count(*) FROM own_prekey WHERE state IN (0, 1) AND not_after < ?", [Int64(t.clock.now) - 3_600_000]) == 0)
        await t.stop()
    }
}
