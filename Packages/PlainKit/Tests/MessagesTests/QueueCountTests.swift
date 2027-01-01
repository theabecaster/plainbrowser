import BrowserCore
import Foundation
@testable import Messages
@testable import MessagesCore
import PlainSQLite
import Testing

extension MessagesEngine {
    /// As after a relaunch: every pin is read from the store again.
    fileprivate func forgetPinsForTest() { scope?.trust = TrustCache() }
}

/// A place in the queue is kept with the queue's own count (messages-storage.md S6.7): this phone's
/// queue can begin again at 1, and places of two queues are compared by the count first.
@Suite(.serialized, .timeLimit(.minutes(3))) struct QueueCountTests {
    enum Beginning: String, CaseIterable, Sendable {
        /// The server's queue is behind this phone's place.
        case behind
        /// The phone signs in again and keeps its store.
        case signedInAgain
    }

    private struct Phone: Sendable {
        let device: ID16
        let key: DeviceKey
    }

    /// A group of Ana and Ben. Both are closed; Ben's queue is empty.
    private struct Group {
        let pair: Pair
        let id: ID16
        let ana: ID16
        let first: Phone
        var text: String { id.uuidString }
        var server: FakeServer { pair.server }
        var ben: TestDevice { pair.ben }
        var engine: MessagesEngine { pair.ben.engine }

        func version() async -> UInt64? { await engine.chain(of: id)?.receiveState.version }

        func int(_ sql: String) async throws -> Int64? {
            let store = try #require(await engine.store)
            return try await store.read { db in try db.int(sql) }
        }

        func execute(_ sql: String) async throws {
            let store = try #require(await engine.store)
            try await store.write { db in try db.execute(sql: sql) }
        }

        func count() async throws -> Int64 {
            let store = try #require(await engine.store)
            return try await store.read { db in try db.queueCount() }
        }
    }

    private func group() async throws -> Group {
        let pair = try await Pair.make()
        let id = try await pair.ana.engine.createGroup(name: "Trip", memberAccountIDs: [await pair.ben.accountID])
        let group = try #require(ID16(uuidString: id))
        try await eventually("the group") { await pair.ben.engine.chain(of: group)?.receiveState.version == 1 }
        if await pair.ben.probe.requests.contains(where: { $0.id == id }) { try await pair.ben.engine.accept(requestID: id) }
        try await pair.ana.engine.closeForTest()
        try await pair.ben.engine.closeForTest()
        #expect(await pair.ben.engine.drainQueue())
        let own = try #require(await pair.ana.engine.own)
        return Group(pair: pair, id: group, ana: own.account, first: Phone(device: own.device, key: try #require(try pair.ana.secrets.deviceKey())))
    }

    private func newPhone() -> Phone { Phone(device: .random(), key: DeviceKey()) }

    /// Ana's next list, after `head` or the one Ben holds.
    private func list(_ g: Group, after head: SignedDeviceList? = nil, adding: [Phone] = [], removing: [Phone] = []) async throws -> SignedDeviceList {
        let last: SignedDeviceList
        if let head { last = head } else { last = try #require(await g.engine.pin(of: g.ana)).head }
        let next = try DeviceListBuilder.next(
            after: last, adding: adding.map { ($0.device, $0.key.publicKey) }, removing: Set(removing.map(\.device)), nowMs: g.pair.clock.now
        )
        return try SignedDeviceList(signing: next, with: try #require(try g.pair.ana.secrets.accountKey(g.ana)))
    }

    /// The server holds the lists; the last one is a row of Ben's queue.
    private func publish(_ lists: [SignedDeviceList], _ g: Group) async throws {
        let last = try #require(lists.last)
        await g.server.publishLists("ana", lists)
        await g.server.inject([
            "kind": "device_list", "at": g.pair.clock.now, "account_id": g.ana.uuidString,
            "list": ["dl": Base64URL.encode(last.dl), "sig": Base64URL.encode(last.sig)],
        ], to: "ben")
    }

    /// Rows with nothing to read, so what follows has a high number.
    private func pad(_ g: Group) async {
        for _ in 0..<30 { await g.server.inject(["kind": "later"], to: "ben") }
    }

    /// A message of Ana's `phone` to Ben as he is now, sent after `last` when given.
    private func say(_ text: String, from phone: Phone, after last: SignedCommit? = nil, _ g: Group) async throws {
        let state = try #require(await g.engine.chain(of: g.id)).receiveState
        let ben = try #require(await g.engine.own), ids = try g.ben.secrets.prekeyIDs()
        let prekey = try #require(try ids.last.flatMap { try g.ben.secrets.prekey($0) })
        let now = g.pair.clock.now, client = Identifiers.makeClientID(nowMs: now)
        let body = Data(#"{"t":"text","text":"\#(text)","mentions":[]}"#.utf8)
        let header = EnvelopeHeader(
            envelopeClass: .message, notify: .normal, conversationID: g.id, membershipVersion: last?.commit.newVersion ?? state.version,
            membershipHash: last?.commitHash ?? state.hash,
            senderAccount: g.ana, senderDevice: phone.device, recipientAccount: ben.account, recipientDevice: ben.device,
            prekeyID: prekey.prekeyID, clientID: client, senderTs: now, reply: nil, bodyLen: UInt32(body.count), bodyHash: Crypto.sha256(body)
        )
        let sealed = try Envelope.seal(header: header, body: body, deviceKey: phone.key, recipientPrekey: prekey.publicKey)
        await g.server.injectNext(g.id, [
            "kind": "envelope", "at": now, "conversation_id": g.text, "sender_account": g.ana.uuidString,
            "sender_device": phone.device.uuidString, "client_id": client.uuidString, "class": "message", "notify": "normal",
            "retract_seq": NSNull(), "prekey_id": Base64URL.encode(prekey.prekeyID.bytes),
            "enc": Base64URL.encode(sealed.enc.raw), "ct": Base64URL.encode(sealed.ct),
        ], to: "ben")
    }

    /// Makes Ben an admin, or a member again.
    private func commit(_ op: CommitOp, by phone: Phone, after last: SignedCommit? = nil, _ g: Group) async throws -> SignedCommit {
        let state = try #require(await g.engine.chain(of: g.id)).receiveState
        let ben = try #require(await g.engine.own).account
        return try SignedCommit(
            signing: Commit(
                conversationID: g.id, kind: .group, predVersion: last?.commit.newVersion ?? state.version, predHash: last?.commitHash ?? state.hash,
                op: op, actorAccount: g.ana, actorDevice: phone.device, issuedAt: g.pair.clock.now, targets: [ben],
                members: state.members.map { Member(account: $0.account, role: $0.account == ben ? (op == .promote ? .admin : .member) : $0.role) }
            ), with: phone.key
        )
    }

    /// Ben's queue begins again at 1.
    private func begin(_ how: Beginning, _ g: Group) async throws {
        switch how {
        case .behind:
            await g.server.takeBackQueue(of: try #require(await g.engine.own?.device), by: .max)
            #expect(await g.engine.drainQueue() == false)
            #expect(await g.engine.committedQueue() == 0)
        case .signedInAgain:
            let before = await g.engine.own?.device
            await g.server.restore("ben", keepHistory: .max)
            await g.engine.setActive(true)
            try await eventually("ben is asked to sign in") { await g.ben.probe.account == .signInAgain }
            try await g.engine.signInForDevelopment(name: "ben")
            try await eventually("ben is back") { await g.ben.probe.account.isReady }
            try await g.engine.closeForTest()
            #expect(await g.engine.drainQueue())
            #expect(await g.engine.own?.device != before)
        }
    }

    // MARK: New rows

    @Test(arguments: Beginning.allCases) func aMessageIsJudgedByTheListsKnownBeforeTheQueueBegan(_ how: Beginning) async throws {
        let g = try await group(), second = newPhone()
        await pad(g)
        try await publish([try await list(g, adding: [second], removing: [g.first])], g)
        #expect(await g.engine.drainQueue())
        let place = await g.engine.committedQueue()
        try await begin(how, g)
        try await say("from the first", from: g.first, g)
        try await say("from the second", from: second, g)
        #expect(await g.engine.drainQueue())
        #expect(await g.engine.committedQueue() < place)
        #expect(await g.ben.said(in: g.text) == ["from the second"])
        await g.pair.stop()
    }

    @Test(arguments: Beginning.allCases) func aCommitIsJudgedByTheListsKnownBeforeTheQueueBegan(_ how: Beginning) async throws {
        let g = try await group(), second = newPhone()
        await pad(g)
        try await publish([try await list(g, adding: [second], removing: [g.first])], g)
        #expect(await g.engine.drainQueue())
        let place = await g.engine.committedQueue()
        try await begin(how, g)
        await g.server.injectCommit(g.id, commit: try await commit(.promote, by: g.first, g), to: "ben")
        #expect(await g.engine.drainQueue())
        #expect(await g.engine.committedQueue() < place)
        #expect(await g.version() != 2)
        #expect(try await g.int("SELECT state FROM conversation WHERE server_id = '\(g.text)'") == StoredConversationState.unverifiable.rawValue)
        await g.pair.stop()
    }

    @Test(arguments: Beginning.allCases) func aCommitOfAPhoneStillListedApplies(_ how: Beginning) async throws {
        let g = try await group(), second = newPhone()
        await pad(g)
        try await publish([try await list(g, adding: [second], removing: [g.first])], g)
        #expect(await g.engine.drainQueue())
        try await begin(how, g)
        await g.server.injectCommit(g.id, commit: try await commit(.promote, by: second, g), to: "ben")
        #expect(await g.engine.drainQueue())
        #expect(await g.version() == 2)
        await g.pair.stop()
    }

    /// Two beginnings, and a phone that left in the queue between them.
    @Test func eachQueueKeepsItsOwnPlaces() async throws {
        let g = try await group(), second = newPhone(), third = newPhone()
        let count = try await g.count()
        await pad(g)
        try await publish([try await list(g, adding: [second], removing: [g.first])], g)
        #expect(await g.engine.drainQueue())
        try await begin(.behind, g)
        for _ in 0..<5 { await g.server.inject(["kind": "later"], to: "ben") }
        try await say("while listed", from: second, g)
        try await publish([try await list(g, adding: [third], removing: [second])], g)
        try await say("after it left", from: second, g)
        #expect(await g.engine.drainQueue())
        #expect(await g.ben.said(in: g.text) == ["while listed"])
        try await begin(.behind, g)
        try await say("the first again", from: g.first, g)
        try await say("the second again", from: second, g)
        try await say("the third", from: third, g)
        #expect(await g.engine.drainQueue())
        #expect(await g.ben.said(in: g.text) == ["while listed", "the third"])
        #expect(try await g.count() == count + 2)
        await g.pair.stop()
    }

    // MARK: Rows that waited

    /// A message and a commit wait for their phone's list. It comes in the next queue, with the one
    /// that drops the phone again: both were sent before that.
    @Test func whatWaitedKeepsItsPlaceInTheQueueItCameIn() async throws {
        let g = try await group(), second = newPhone()
        await pad(g)
        try await say("before", from: second, g)
        await g.server.injectCommit(g.id, commit: try await commit(.promote, by: second, g), to: "ben")
        #expect(await g.engine.drainQueue())
        #expect(try await g.int("SELECT (SELECT count(*) FROM held_envelope) * 10 + (SELECT count(*) FROM held_commit)") == 11)
        try await begin(.behind, g)
        let with = try await list(g, adding: [second])
        try await publish([with, try await list(g, after: with, removing: [second])], g)
        #expect(await g.engine.drainQueue())
        #expect(await g.engine.pin(of: g.ana)?.removed.count == 1)
        #expect(await g.version() == 2)
        #expect(await g.ben.said(in: g.text) == ["before"])
        await g.pair.stop()
    }

    /// Two commits of a phone no list shows yet, one from each queue, apply as they came.
    @Test func commitsOfTwoQueuesApplyInTheOrderTheyCame() async throws {
        let g = try await group(), second = newPhone()
        await pad(g)
        let first = try await commit(.promote, by: second, g)
        await g.server.injectCommit(g.id, commit: first, to: "ben")
        #expect(await g.engine.drainQueue())
        try await begin(.behind, g)
        await g.server.injectCommit(g.id, commit: try await commit(.demote, by: second, after: first, g), to: "ben")
        #expect(await g.engine.drainQueue())
        #expect(try await g.int("SELECT count(*) FROM held_commit") == 2)
        try await publish([try await list(g, adding: [second])], g)
        #expect(await g.engine.drainQueue())
        #expect(await g.version() == 3)
        await g.pair.stop()
    }

    /// A message of the new queue waits behind a commit, and is judged by its own queue after it.
    @Test func whatWaitsInTheNewQueueIsJudgedByIt() async throws {
        let g = try await group(), second = newPhone(), third = newPhone()
        await pad(g)
        try await publish([try await list(g, adding: [second], removing: [g.first])], g)
        #expect(await g.engine.drainQueue())
        try await begin(.behind, g)
        let promote = try await commit(.promote, by: third, g)
        await g.server.injectCommit(g.id, commit: promote, to: "ben")
        try await say("from the first", from: g.first, after: promote, g)
        try await say("from the second", from: second, after: promote, g)
        #expect(await g.engine.drainQueue())
        #expect(try await g.int("SELECT count(*) FROM held_envelope WHERE reason = 2") == 2)
        try await publish([try await list(g, adding: [third])], g)
        #expect(await g.engine.drainQueue())
        #expect(await g.version() == 2)
        #expect(await g.ben.said(in: g.text) == ["from the second"])
        await g.pair.stop()
    }

    // MARK: The write

    /// The place and the count move together or not at all, and the next drain does it again.
    @Test(arguments: ["UPDATE OF queue_committed ON account WHEN new.queue_committed = 0", "UPDATE ON engine_value WHEN new.key = 'queue.count'"])
    func thePlaceAndTheCountMoveTogether(_ refused: String) async throws {
        let g = try await group()
        let place = await g.engine.committedQueue(), count = try await g.count()
        try await g.execute("CREATE TRIGGER refuse_count BEFORE \(refused) BEGIN SELECT RAISE(ABORT, 'refused'); END")
        await g.server.takeBackQueue(of: try #require(await g.engine.own?.device), by: .max)
        for _ in 0..<2 {
            #expect(await g.engine.drainQueue() == false)
            #expect(await g.engine.committedQueue() == place)
            #expect(try await g.count() == count)
        }
        try await g.execute("DROP TRIGGER refuse_count")
        _ = await g.engine.drainQueue()
        #expect(await g.engine.drainQueue())
        #expect(await g.engine.committedQueue() == 0)
        #expect(try await g.count() == count + 1)
        await g.pair.stop()
    }

    /// Ben's server keeps rows for 182 days, and he was told so.
    private func keepLong(_ g: Group) async throws {
        await g.server.setKeepsLong(true)
        try await g.engine.askForLongKeepingNow()
        #expect(await g.engine.keepsLong)
    }

    /// A removal heard of outside the queue, and then a phone that did not read its queue for longer
    /// than the 30 days that make one final: what the removed phone did before still counts, and
    /// what came after its removal's row does not.
    @Test func rowsFromBeforeAnUnreadRemovalCount() async throws {
        let g = try await group(), second = newPhone()
        await g.server.useClock(g.pair.clock)
        try await keepLong(g)
        try await publish([try await list(g, adding: [second])], g)
        #expect(await g.engine.drainQueue())
        let version = try #require(await g.version())
        // All of this waits unread.
        let change = try await commit(.promote, by: second, g)
        await g.server.injectCommit(g.id, commit: change, to: "ben")
        try await say("before", from: second, after: change, g)
        try await publish([try await list(g, removing: [second])], g)
        try await say("after", from: second, after: change, g)
        try await say("mine", from: g.first, after: change, g)
        _ = try await g.engine.refreshDevices(g.ana)
        #expect(await g.engine.pin(of: g.ana)?.removed.count == 1)

        g.pair.clock.advance(40 * 86_400)
        _ = await g.engine.drainQueue()
        #expect(await g.version() == version + 1)
        #expect(try await g.int("SELECT state FROM conversation WHERE server_id = '\(g.text)'") == StoredConversationState.active.rawValue)
        #expect(await g.ben.said(in: g.text) == ["before", "mine"])
        await g.pair.stop()
    }

    /// A list's row and what it says of a phone are stored together: a stored place is never past
    /// the queue's own.
    @Test func aListAndItsRowAreStoredTogether() async throws {
        let g = try await group(), second = newPhone()
        let place = await g.engine.committedQueue()
        try await say("before", from: g.first, g)
        try await publish([try await list(g, adding: [second], removing: [g.first])], g)
        try await g.execute(
            "CREATE TRIGGER refuse_place BEFORE UPDATE OF queue_committed ON account WHEN new.queue_committed > \(place + 1) BEGIN SELECT RAISE(ABORT, 'refused'); END"
        )
        #expect(await g.engine.drainQueue() == false)
        await g.engine.forgetPinsForTest()
        #expect(await g.engine.pin(of: g.ana)?.removed.isEmpty == true)
        #expect(await g.engine.committedQueue() == place + 1)
        try await g.execute("DROP TRIGGER refuse_place")
        #expect(await g.engine.drainQueue())
        #expect(await g.engine.pin(of: g.ana)?.removed.count == 1)
        #expect(await g.ben.said(in: g.text) == ["before"])
        await g.pair.stop()
    }

    /// A retired key's last place belongs to the queue that named it; the server names it again.
    @Test func aRetiredKeysPlaceEndsWithItsQueue() async throws {
        let g = try await group()
        try await g.execute("UPDATE own_prekey SET state = 1, watermark = 1000")
        try await begin(.behind, g)
        #expect(try await g.int("SELECT count(*) FROM own_prekey WHERE watermark IS NOT NULL") == 0)
        #expect(try await g.int("SELECT count(*) FROM own_prekey WHERE state = 1") ?? 0 > 0)
        await g.pair.stop()
    }

    // MARK: A store without counts

    /// Rows held before there were counts have 0. After that the store counts by itself, also under a
    /// build that does not know of it: these writes are that build's.
    @Test func heldRowsOfAStoreWithoutCounts() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "queue-count-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: "messages.sqlite")
        try FileManager.default.copyItem(at: ListTimeUpgradeTests.fixture, to: path)
        let hold = """
            INSERT INTO held_commit (queue_number, seq, conversation_server_id, actor_account, change, received_at)
            VALUES (?, 1, 'c', 'a', x'00', 0)
            """
        do {
            let old = try DatabasePool(path: path.path, label: "Test.QueueCount") { _ in }
            try await old.write { db in try db.execute(sql: hold, arguments: [50]) }
            try old.close()
        }
        let store = try MessagesStore.open(directory: folder)
        defer { store.close() }
        try await store.write { db in try db.execute(sql: hold, arguments: [70]) }
        func counts() async throws -> [Int64] {
            try await store.read { db in
                try Row.fetchAll(db, sql: "SELECT queue_count FROM held_commit ORDER BY queue_number").map { $0["queue_count"] as Int64 }
            }
        }
        #expect(try await counts() == [0, 1])
        try await store.write { db in
            try db.execute(sql: "UPDATE account SET queue_committed = max(queue_committed, 80) WHERE id = 1")
            try db.execute(sql: "UPDATE account SET queue_committed = 0, queue_acked = 0 WHERE id = 1")
            try db.execute(sql: hold, arguments: [90])
        }
        #expect(try await counts() == [0, 1, 2])
        #expect(try await store.read { db in try db.queueCount() } == 2)
    }

    /// The store as a build without counts leaves it.
    private func dropCounts(_ g: Group) async throws {
        let store = try #require(await g.engine.store), account = g.ana.uuidString
        try await store.write { db in
            try db.setEngineValue("queue.count", Data("1".utf8))
            let data = try #require(try Data.fetchOne(db, sql: "SELECT trust_record FROM contact WHERE account_id = ?", arguments: [account]))
            var record = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            record["removed"] = (record["removed"] as? [String: [String: Any]])?.mapValues { $0.filter { $0.key == "q" || $0.key == "at" } }
            try db.execute(
                sql: "UPDATE contact SET trust_record = ? WHERE account_id = ?",
                arguments: [try JSONSerialization.data(withJSONObject: record, options: .sortedKeys), account]
            )
        }
        await g.engine.forgetPinsForTest()
    }

    /// Whether or not its queue began again before, what it knew counts for every new row.
    @Test(arguments: [false, true]) func aStoreWithoutCountsKnowsWhoLeft(beganBefore: Bool) async throws {
        let g = try await group(), second = newPhone()
        await pad(g)
        try await publish([try await list(g, adding: [second], removing: [g.first])], g)
        #expect(await g.engine.drainQueue())
        try await dropCounts(g)
        if beganBefore {
            await g.server.takeBackQueue(of: try #require(await g.engine.own?.device), by: .max)
            try await g.execute("UPDATE account SET queue_committed = 0, queue_acked = 0")
        }
        try await say("from the first", from: g.first, g)
        try await say("from the second", from: second, g)
        #expect(await g.engine.drainQueue())
        #expect(await g.ben.said(in: g.text) == ["from the second"])
        #expect(try await g.count() == (beganBefore ? 2 : 1))
        await g.pair.stop()
    }
}
