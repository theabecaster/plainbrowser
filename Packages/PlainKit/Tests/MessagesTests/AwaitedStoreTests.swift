import Foundation
@testable import Messages
@testable import MessagesCore
import PlainSQLite
import Testing

/// What `m34.awaited-photo` adds, and who can take such a photo (storage S12.1).
@Suite(.serialized) struct AwaitedStoreTests {
    /// Takes a store back to before the migration.
    static let undo = [
        "DROP TABLE device_can", "DROP INDEX attachment_on_awaited", "ALTER TABLE attachment DROP COLUMN asks", "ALTER TABLE attachment DROP COLUMN asked_at",
        "ALTER TABLE attachment DROP COLUMN object_n", "ALTER TABLE attachment DROP COLUMN later",
    ]

    /// A store with a photo of before is as a new one after it, and the photo as it was.
    @Test func anUpgradedStoreIsAsANewOne() throws {
        func schema(_ db: Database) throws -> [String] {
            try Row.fetchAll(db, sql: "SELECT type, name, sql FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name").map {
                "\($0["type"] as String) \($0["name"] as String) " + (($0["sql"] as String?) ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
            }
        }
        let fresh = try InMemoryDatabase(label: "Plain.Messages") { _ in }, old = try InMemoryDatabase(label: "Plain.Messages") { _ in }
        try MessagesStore.migrator.migrate(fresh)
        try MessagesStore.migrator.migrate(old)
        let new = try fresh.bootstrapRead { try schema($0) }
        let photo: @Sendable (Database) throws -> [String] = { db in
            try Row.fetchAll(db, sql: "SELECT state, auto, server_id, expires_at FROM attachment").map {
                "\($0["state"] as Int64) \($0["auto"] as Int64) \($0["server_id"] as String) \($0["expires_at"] as Int64)"
            }
        }
        try old.bootstrapWrite { db in
            for sql in Self.undo { try db.execute(sql: sql) }
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'm34.awaited-photo'")
            try db.execute(sql: "INSERT INTO attachment (server_id, position, kind, direction, byte_size, state, expires_at, auto, updated_at) VALUES ('x', 0, 0, 0, 9, 0, 7, 1, 1)")
        }
        let before = try old.bootstrapRead { try photo($0) }
        #expect(try old.bootstrapRead { try schema($0) } != new)
        try MessagesStore.migrator.migrate(old)
        #expect(try old.bootstrapRead { try schema($0) } == new)
        #expect(try old.bootstrapRead { try photo($0) } == before && before.count == 1)
        #expect(try old.bootstrapRead { db in try db.int("SELECT count(*) FROM attachment WHERE later = 0 AND object_n = 0 AND asked_at = 0 AND asks = 0") } == 1)
    }

    /// An opened chat looks only at the photos that wait, never at every message's.
    @Test func questionsReadAnIndex() throws {
        let db = try InMemoryDatabase(label: "Plain.Messages") { _ in }
        try MessagesStore.migrator.migrate(db)
        let plan = try db.bootstrapRead { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + MessagesEngine.dueQuestionsSQL, arguments: ["x", 0, 0, 10]).map { $0["detail"] as String }
        }
        #expect(plan.contains { $0.contains("attachment_on_awaited") }, "\(plan)")
    }

    // MARK: Who can take one

    private let day = Double(86_400)

    private func takes(_ s: AwaitedScene, _ device: ID16? = nil, on d: TestDevice? = nil) async throws -> Bool {
        let store = try #require(await (d ?? s.ben).engine.store), now = s.clock.now, device = device ?? s.anas.device
        return try await store.read { db in try MessagesEngine.takesLater(device, nowMs: now, in: db) }
    }

    private static func receipt(_ can: [String]? = ["later"]) -> Data {
        var o: [String: Any] = ["t": "receipt", "state": "delivered", "targets": [ID16.random().uuidString]]
        if let can { o["can"] = can }
        return BodyEncoder.json(o)
    }

    /// Only the queue says what a device can take now. A target that is not here hides nothing of it.
    @Test(.timeLimit(.minutes(2))) func onlyTheQueueTeachesIt() async throws {
        let s = try await AwaitedScene.make()
        try await s.say(Self.receipt(nil), .queue)
        for way in [AwaitedScene.Way.log, .released] {
            try await s.say(Self.receipt(), way)
            #expect(try await !takes(s))
        }
        // As a parked receipt comes back.
        let parked = try await s.say(Self.receipt())
        try await s.ben.engine.applyBody(parked.opened, fields: parked.fields, heldID: -1)
        #expect(try await !takes(s))
        s.clock.advance(1)
        try await s.say(Self.receipt(["other"]), .queue)
        #expect(try await !takes(s))
        s.clock.advance(1)
        try await s.say(Self.receipt(["other", "later"]), .queue)
        #expect(try await takes(s))
        // What is old does not end it either.
        for way in [AwaitedScene.Way.log, .released] { try await s.take(try await s.say(Self.receipt(nil), at: s.clock.now - 60_000), way) }
        #expect(try await takes(s))
        await s.stop()
    }

    /// The log may bring the word that ends it first, and the queue's copy is then a duplicate.
    @Test(.timeLimit(.minutes(2)), arguments: [AwaitedScene.Way.log, .released], [false, true]) func aNewerWordWithoutItEndsItFromAnywhere(
        way: AwaitedScene.Way, isFirst: Bool
    ) async throws {
        let s = try await AwaitedScene.make(), now = s.clock.now
        let with = try await s.say(Self.receipt(), at: now - 5_000), without = try await s.say(Self.receipt(nil), at: now - 4_000)
        if !isFirst {
            try await s.take(with)
            #expect(try await takes(s))
        }
        try await s.take(without, way)
        if isFirst { try await s.take(with) }
        #expect(try await !takes(s))
        try await s.take(without)
        #expect(try await !takes(s))
        try await s.say(Self.receipt(), .queue)
        #expect(try await takes(s))
        await s.stop()
    }

    @Test(.timeLimit(.minutes(2))) func itEndsAfterTwoWeeks() async throws {
        let s = try await AwaitedScene.make()
        s.clock.freeze()
        // Ahead of this phone's clock: never taken as later than now.
        try await s.take(try await s.say(Self.receipt(), at: s.clock.now + 500_000))
        #expect(try await takes(s))
        s.clock.advance(14 * day - 1)
        #expect(try await takes(s))
        s.clock.advance(1)
        #expect(try await !takes(s))
        // An older word that comes late lengthens nothing.
        try await s.take(try await s.say(Self.receipt(), at: s.clock.now - 15 * 86_400_000))
        #expect(try await !takes(s))
        try await s.say(Self.receipt(), .queue)
        #expect(try await takes(s))
        await s.stop()
    }

    /// A phone that went back to an older build, its clock set back or not.
    @Test(.timeLimit(.minutes(2)), arguments: [-3_600_000, 0, 3_000] as [Int64]) func aWordWithoutItEndsItAtOnce(shift: Int64) async throws {
        let s = try await AwaitedScene.make()
        s.clock.freeze()
        let said = s.clock.now, ended = UInt64(Int64(said) + shift)
        try await s.take(try await s.say(Self.receipt(), at: said))
        #expect(try await takes(s))
        try await s.take(try await s.say(Self.receipt(nil), at: ended))
        #expect(try await !takes(s))
        // One from before that word, late: no. One after it: yes.
        try await s.take(try await s.say(Self.receipt(), at: ended))
        #expect(try await !takes(s))
        try await s.take(try await s.say(Self.receipt(), at: ended + 1))
        #expect(try await takes(s))
        await s.stop()
    }

    /// It ends with the device's place in its account's list, and with that alone.
    @Test(.timeLimit(.minutes(2))) func itEndsWithTheDevice() async throws {
        let s = try await AwaitedScene.make(), gone = ID16.random(), ana = s.anas!
        // One that is not in the list, as a removed one whose words were still on their way, tells nothing.
        for device in [ana.device, gone] {
            try await s.take(try await s.say(Self.receipt(), from: OwnIdentity(account: ana.account, device: device, handle: "ana")))
        }
        #expect(try await takes(s))
        #expect(try await !takes(s, gone))
        let store = try #require(await s.ben.engine.store), now = Int64(s.clock.now)
        try await store.write { db in
            try db.execute(
                sql: "INSERT INTO device_can (device_id, account_id, later, told_at, denied_at) VALUES (?, ?, 1, ?, 0)",
                arguments: [gone.uuidString, ana.account.uuidString, now]
            )
        }
        #expect(try await takes(s, gone))
        // Ana's next phone: her list changes, and the one that is not in it goes.
        let next = try await otherPhone(of: s.ana, name: "ana", s)
        let other = try #require(await next.engine.own?.device)
        _ = await next.send("from my other phone", in: s.chat.uuidString)
        let ben = s.ben!, chat = s.chat.uuidString
        try await eventually("Ben has it") { await ben.texts(in: chat).contains("from my other phone") }
        #expect(other != ana.device)
        try await eventually("it ended") { (try? await takes(s, gone)) == false }
        #expect(try await takes(s))
        await next.engine.setActive(false)
        await next.probe.stop()
        await s.stop()
    }

    private func otherPhone(of first: TestDevice, name: String, _ s: AwaitedScene) async throws -> TestDevice {
        let secrets = InMemorySecretStore(), account = try #require(ID16(uuidString: await first.accountID))
        try secrets.store(try #require(try first.secrets.accountKey(account)), account: account)
        let d = await s.device(secrets: secrets)
        try await d.engine.signInForDevelopment(name: name)
        try await eventually("the other phone is ready") { await d.probe.account.isReady }
        try await s.online(d)
        return d
    }

    /// Two people who write each other know it, and so do a person's own phones, which are told once a
    /// week and when one comes new.
    @Test(.timeLimit(.minutes(3))) func phonesTellEachOther() async throws {
        let s = try await AwaitedScene.make(), chat = s.chat.uuidString, ben = s.ben!, ana = s.ana!
        try await s.online(ana)
        let bens = try #require(await ben.engine.own?.device)
        try await eventually("Ana's phone knows Ben's") { (try? await takes(s, bens, on: ana)) == true }
        _ = await ben.send("hi", in: chat)
        try await eventually("Ben's phone knows Ana's") { (try? await takes(s)) == true }
        // Alone, it tells nobody.
        #expect(try await s.count("SELECT count(*) FROM engine_value WHERE key = 'can.told'") == 0)

        let second = try await otherPhone(of: ben, name: "ben", s), seconds = try #require(await second.engine.own?.device)
        try await eventually("the second has the chat") { await second.probe.conversations.contains { $0.id == chat } }
        await second.engine.tellOwnDevices()
        try await eventually("each knows the other", seconds: 60) {
            let one = try? await takes(s, seconds), two = try? await takes(s, bens, on: second)
            return one == true && two == true
        }
        // Nothing of it shows, or goes into the history log.
        #expect(await ben.texts(in: chat).filter { $0.hasPrefix("<") }.isEmpty)
        #expect(!MessagesEngine.isRecorded(.sync(.can), met: false))

        func told() async throws -> Int64 { try await s.count("SELECT json_extract(value, '$.takenAt') FROM engine_value WHERE key = 'can.told'") }
        let first = try await told()
        s.clock.advance(6 * day)
        await ben.engine.tellOwnDevices()
        #expect(try await told() == first)
        s.clock.advance(1.1 * day)
        // At once, or after what the outbox does now; a try that met a change goes again an hour later.
        try await eventually("told again") {
            await ben.engine.tellOwnDevices()
            if let now = try? await s.count("SELECT json_extract(value, '$.takenAt') FROM engine_value WHERE key = 'can.told'"), now > first { return true }
            s.clock.advance(3_600)
            return false
        }
        await second.engine.setActive(false)
        await second.probe.stop()
        await s.stop()
    }

    /// Everything this phone says about itself to others has it: a word without it would end it there.
    @Test func everyReceiptAndSyncSaysIt() {
        for body in [
            BodyEncoder.receipt(.delivered, targets: [.random()]), BodyEncoder.receipt(.read, targets: [.random()], seq: 4), BodyEncoder.syncCan(),
            BodyEncoder.syncPrefs(readReceipts: true), BodyEncoder.syncDeleteConversation(.random(), throughSeq: 3, deleteID: .random()),
        ] {
            #expect(Body.abilities(in: body) == [MessagesRules.canLater])
            #expect(throws: Never.self) { _ = try Body.parse(body) }
        }
    }
}
