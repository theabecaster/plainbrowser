import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// Who has read a group message: each member's face stands under the last message they read, a read
/// goes once per reader per position to every member, and Read Receipts Off sends none and shows
/// none.
@Suite(.serialized, .timeLimit(.minutes(2))) struct GroupSeenTests {
    let server = FakeServer()
    /// The outbox's wake-ups sleep milliseconds, but an item is due by the real clock: a bundle
    /// held back goes again on its real ladder (0.5 s, 1 s, 2 s, ...).
    static let fastSleep: @Sendable (TimeInterval) async -> Void = { _ in try? await Task.sleep(for: .milliseconds(5)) }

    private func person(_ name: String, secrets: InMemorySecretStore = InMemorySecretStore(), directory: URL? = nil) async throws -> TestDevice {
        let d = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: directory, sleep: Self.fastSleep
        )
        try await d.signUp(name: name, handle: name)
        try await online(d)
        return d
    }

    private func online(_ d: TestDevice) async throws {
        await d.engine.setActive(true)
        try await eventually("stream") { await d.probe.connection == .connected }
        try await eventually("the settings record is read") { await d.engine.readReceipts() }
    }

    private func group(of ana: TestDevice, with others: [TestDevice], everyone: [TestDevice]? = nil) async throws -> String {
        var ids = [String]()
        for d in others {
            let id = await d.accountID
            ids.append(id)
            _ = try await ana.engine.openConversation(withAccount: id)
        }
        let group = try await ana.engine.createGroup(name: "Trip", memberAccountIDs: ids)
        for d in everyone ?? others {
            try await eventually("the group reaches everyone") { await d.probe.conversations.contains { $0.id == group } }
        }
        return group
    }

    /// Written as "text: name, name".
    private func faces(_ d: TestDevice, _ group: String) async -> [String] {
        await d.engine.messages(conversationID: group, limit: 200).items.compactMap { item in
            item.seenBy.isEmpty ? nil : "\(item.text ?? "-"): \(item.seenBy.map(\.shownName).joined(separator: ", "))"
        }
    }

    private func waitingReads(_ d: TestDevice) async -> Int {
        await waiting(d) { if case .receipt(.read, _, _)? = try? Body.parse($0) { true } else { false } }
    }

    private func waiting(_ d: TestDevice, _ filter: @escaping @Sendable (Data) -> Bool = { _ in true }) async -> Int {
        let store = await d.engine.store
        return (try? await store?.read { db in
            try Row.fetchAll(db, sql: "SELECT content FROM outbox WHERE kind = 4").filter { row in
                (try? JSONDecoder().decode(OutboxContent.self, from: row["content"] as Data)).map { filter($0.body) } ?? false
            }.count
        }) ?? -1
    }

    private func stop(_ devices: [TestDevice]) async {
        for d in devices {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    // MARK: Positions

    @Test func threePhonesAgreeWhereEveryFaceStands() async throws {
        let ana = try await person("ana"), ben = try await person("ben"), cy = try await person("cy")
        let group = try await group(of: ana, with: [ben, cy])
        _ = await ana.send("one", in: group)
        _ = await ana.send("two", in: group)
        for d in [ben, cy] { try await eventually("both messages") { await d.said(in: group) == ["one", "two"] } }

        await ben.engine.markRead(conversationID: group)
        try await eventually("Ana sees Ben under two") { await faces(ana, group) == ["two: ben"] }
        try await eventually("Cy sees Ben under two") { await faces(cy, group) == ["two: ben"] }
        #expect(await faces(ben, group).isEmpty)

        // A face never stands under a message its own person wrote.
        _ = await cy.send("three", in: group)
        try await eventually("three reaches Ana") { await ana.said(in: group) == ["one", "two", "three"] }
        #expect(await faces(ana, group) == ["two: ben"])

        try await eventually("three reaches Ben") { await ben.said(in: group).count == 3 }
        await ben.engine.markRead(conversationID: group)
        try await eventually("Cy sees Ben under three") { await faces(cy, group) == ["three: ben"] }
        await ana.engine.markRead(conversationID: group)
        try await eventually("Ana's position reaches Ben and Cy") {
            await faces(ben, group) == ["three: ana"]
        }
        try await eventually("Cy sees both under three") { await faces(cy, group) == ["three: ana, ben"] }
        await stop([ana, ben, cy])
    }

    /// Three messages from two people cost Ben one envelope.
    @Test func aReadGoesOncePerPosition() async throws {
        let ana = try await person("ana"), ben = try await person("ben"), cy = try await person("cy")
        let group = try await group(of: ana, with: [ben, cy])
        // One at a time: a send returns once it is queued, so without the waits "two" could reach
        // the server last, and Ben's read would rightly sit under it.
        for (who, text) in [(ana, "one"), (cy, "two"), (ana, "three")] {
            _ = await who.send(text, in: group)
            try await eventually(text) { await ben.said(in: group).contains(text) }
        }

        await server.holdBundles(of: "ben", true)
        await ben.engine.markRead(conversationID: group)
        try await eventually("one read waits") { await waitingReads(ben) == 1 }
        let store = try #require(await ben.engine.store)
        let conversationRow = try await store.read { db in try db.int("SELECT id FROM conversation WHERE server_id = ?", [group]) ?? 0 }
        let top = try await store.read { db in try db.int("SELECT max(seq) FROM message WHERE conversation_id = ?", [conversationRow]) ?? 0 }
        try await store.write { db in
            try MessagesEngine.enqueueGroupRead(conversationRow, read: [(client: Identifiers.makeClientID(nowMs: 1), seq: top)], nowMs: 1, in: db)
        }
        #expect(await waitingReads(ben) == 1)
        await server.holdBundles(of: "ben", false)
        await ben.engine.wakeOutbox()
        try await eventually("Ana sees Ben under three") { await faces(ana, group) == ["three: ben"] }
        try await eventually("Cy sees Ben under three") { await faces(cy, group) == ["three: ben"] }
        await stop([ana, ben, cy])
    }

    /// Cy's "two" is held back until Ana's "three" is in, so Ben stands under "two" on every phone.
    @Test func aReadStandsUnderWhatLandedLast() async throws {
        let ana = try await person("ana"), ben = try await person("ben"), cy = try await person("cy")
        let group = try await group(of: ana, with: [ben, cy])
        _ = await ana.send("one", in: group)
        try await eventually("one reaches Cy") { await cy.said(in: group) == ["one"] }
        await server.hold("POST /v1/bundles", of: "cy")
        do {
            _ = await cy.send("two", in: group)
            try await eventually("two waits at the server") { await server.waitingCount("POST /v1/bundles") >= 1 }
            _ = await ana.send("three", in: group)
            try await eventually("three reaches Ben first") { await ben.said(in: group) == ["one", "three"] }
        } catch {
            await server.release("POST /v1/bundles")
            throw error
        }
        await server.release("POST /v1/bundles")
        try await eventually("two lands last") { await ben.said(in: group) == ["one", "three", "two"] }
        await ben.engine.markRead(conversationID: group)
        try await eventually("Ana sees Ben under two") { await faces(ana, group) == ["two: ben"] }
        try await eventually("Cy sees Ben under two") { await faces(cy, group) == ["two: ben"] }
        await stop([ana, ben, cy])
    }

    /// A read from a build before positions names only Ana's messages, and goes only to Ana.
    @Test func aReadFromAnOlderBuildMovesTheFaceToo() async throws {
        let ana = try await person("ana"), ben = try await person("ben"), cy = try await person("cy")
        let group = try await group(of: ana, with: [ben, cy])
        let one = await ana.send("one", in: group)
        _ = await cy.send("two", in: group)
        try await eventually("both") { await ben.said(in: group).count == 2 }
        let store = try #require(await ben.engine.store)
        let anaID = await ana.accountID
        let now = await ben.engine.nowMs
        try await store.write { db in
            let row = try db.int("SELECT id FROM conversation WHERE server_id = ?", [group]) ?? 0
            let content = OutboxContent(
                body: BodyEncoder.receipt(.read, targets: [try #require(ID16(uuidString: one))]), envelopeClass: EnvelopeClass.control.rawValue,
                audience: .account, toAccount: anaID
            )
            try MessagesEngine.enqueue(content, kind: .receipt, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: row, messageID: nil, nowMs: now, in: db)
        }
        await ben.engine.wakeOutbox()
        try await eventually("Ana sees Ben under one") { await faces(ana, group) == ["one: ben"] }
        await stop([ana, ben, cy])
    }

    // MARK: Read Receipts Off

    @Test func receiptsOffSendsNoneAndShowsNone() async throws {
        let ana = try await person("ana"), ben = try await person("ben"), cy = try await person("cy")
        let group = try await group(of: ana, with: [ben, cy])
        _ = await ana.send("one", in: group)
        for d in [ben, cy] { try await eventually("one") { await d.said(in: group) == ["one"] } }
        try await cy.engine.setReadReceipts(false)

        await ben.engine.markRead(conversationID: group)
        try await eventually("Ana sees Ben") { await faces(ana, group) == ["one: ben"] }
        #expect(await faces(cy, group).isEmpty)
        await cy.engine.markRead(conversationID: group)
        #expect(await waitingReads(cy) == 0)
        _ = await ana.send("two", in: group)
        try await eventually("two reaches Cy") { await cy.said(in: group).count == 2 }
        await cy.engine.markRead(conversationID: group)
        try await Task.sleep(for: .milliseconds(400))
        #expect(await faces(ana, group) == ["one: ben"])
        #expect(await faces(cy, group).isEmpty)
        try await cy.engine.setReadReceipts(true)
        try await eventually("Cy sees Ben once On") { await faces(cy, group) == ["one: ben"] }
        await stop([ana, ben, cy])
    }

    /// In the same transaction.
    @Test func turningOffDropsAWaitingRead() async throws {
        let ana = try await person("ana"), ben = try await person("ben"), cy = try await person("cy")
        let group = try await group(of: ana, with: [ben, cy])
        _ = await ana.send("one", in: group)
        try await eventually("one") { await ben.said(in: group) == ["one"] }
        await server.holdBundles(of: "ben", true)
        await ben.engine.markRead(conversationID: group)
        try await eventually("the read waits") { await waitingReads(ben) == 1 }
        try await ben.engine.setReadReceipts(false)
        #expect(await waitingReads(ben) == 0)
        await server.holdBundles(of: "ben", false)
        await ben.engine.wakeOutbox()
        try await Task.sleep(for: .milliseconds(400))
        #expect(await faces(ana, group).isEmpty)
        await stop([ana, ben, cy])
    }

    // MARK: Members

    @Test func aMemberWhoLeavesGoesAndANewOneStartsWithoutAFace() async throws {
        let ana = try await person("ana"), ben = try await person("ben"), cy = try await person("cy"), dan = try await person("dan")
        let group = try await group(of: ana, with: [ben, cy])
        _ = await ana.send("one", in: group)
        for d in [ben, cy] { try await eventually("one") { await d.said(in: group) == ["one"] } }
        await ben.engine.markRead(conversationID: group)
        await cy.engine.markRead(conversationID: group)
        try await eventually("both faces") { await faces(ana, group) == ["one: ben, cy"] }

        try await ben.engine.changeGroup(conversationID: group, change: .leave)
        try await eventually("Ben's face goes on Ana's phone") { await faces(ana, group) == ["one: cy"] }
        try await eventually("and on Cy's") { await faces(cy, group).isEmpty }

        let danID = await dan.accountID
        _ = try await ana.engine.openConversation(withAccount: danID)
        try await ana.engine.changeGroup(conversationID: group, change: .add([danID]))
        try await eventually("the group reaches Dan") { await dan.probe.conversations.contains { $0.id == group } }
        _ = await ana.send("two", in: group)
        try await eventually("two reaches Dan") { await dan.said(in: group).contains("two") }
        #expect(await faces(ana, group) == ["one: cy"])
        await dan.engine.markRead(conversationID: group)
        try await eventually("Dan's face under two") { await faces(ana, group) == ["one: cy", "two: dan"] }
        await stop([ana, ben, cy, dan])
    }

    // MARK: Devices

    @Test func aSecondPhoneShowsTheSameFaces() async throws {
        let ana = try await person("ana")
        let secrets = InMemorySecretStore()
        let account = try #require(ID16(uuidString: await ana.accountID))
        try secrets.store(try #require(try ana.secrets.accountKey(account)), account: account)
        let ana2 = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, sleep: Self.fastSleep)
        try await ana2.engine.signInForDevelopment(name: "ana")
        try await eventually("ready") { await ana2.probe.account.isReady }
        try await online(ana2)
        let ben = try await person("ben"), cy = try await person("cy")
        let group = try await group(of: ana, with: [ben, cy], everyone: [ana2, ben, cy])
        _ = await ana2.send("one", in: group)
        for d in [ana, ben, cy] { try await eventually("one") { await d.said(in: group) == ["one"] } }
        await ben.engine.markRead(conversationID: group)
        await cy.engine.markRead(conversationID: group)
        for d in [ana, ana2] {
            try await eventually("both faces on each of Ana's phones") { await faces(d, group) == ["one: ben, cy"] }
        }
        await stop([ana, ana2, ben, cy])
    }

    @Test func facesSurviveARelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-group-seen-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let secrets = InMemorySecretStore()
        let ana = try await person("ana", secrets: secrets, directory: directory)
        let ben = try await person("ben"), cy = try await person("cy")
        let group = try await group(of: ana, with: [ben, cy])
        _ = await ana.send("one", in: group)
        for d in [ben, cy] { try await eventually("one") { await d.said(in: group) == ["one"] } }
        await ben.engine.markRead(conversationID: group)
        try await eventually("Ana sees Ben") { await faces(ana, group) == ["one: ben"] }
        try await ana.engine.closeForTest()
        await ana.probe.stop()

        let again = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: directory, sleep: Self.fastSleep)
        try await online(again)
        #expect(await faces(again, group) == ["one: ben"])
        await stop([again, ben, cy])
    }

    // MARK: Older builds

    /// An unknown `t` is dropped (protocol §9). Some older builds show one as "needs a newer
    /// Plain", so the read position rides on `receipt` and no new control kind is sent.
    @Test func anUnknownControlIsDroppedNotShown() async throws {
        let ana = try await person("ana"), ben = try await person("ben"), cy = try await person("cy")
        let group = try await group(of: ana, with: [ben, cy])
        _ = await ana.send("one", in: group)
        try await eventually("one") { await ben.said(in: group) == ["one"] }
        let store = try #require(await ana.engine.store)
        let now = await ana.engine.nowMs
        let later = Identifiers.makeClientID(nowMs: now)
        try await store.write { db in
            let row = try db.int("SELECT id FROM conversation WHERE server_id = ?", [group]) ?? 0
            let content = OutboxContent(
                body: Data(#"{"t":"later","seq":1}"#.utf8), envelopeClass: EnvelopeClass.control.rawValue, audience: .members
            )
            try MessagesEngine.enqueue(content, kind: .receipt, clientID: later, conversationRow: row, messageID: nil, nowMs: now, in: db)
        }
        await ana.engine.wakeOutbox()
        // The replay record shows that Ben opened it, so it was dropped.
        let benStore = try #require(await ben.engine.store)
        try await eventually("Ben has the control") {
            (try? await benStore.read { db in try db.int("SELECT count(*) FROM replay WHERE client_id = ?", [later.bytes]) ?? 0 }) == 1
        }
        _ = await ana.send("two", in: group)
        try await eventually("two") { await ben.said(in: group).contains("two") }
        #expect(await ben.texts(in: group).filter { $0 == "<unsupported>" }.isEmpty)
        await stop([ana, ben, cy])
    }

    // MARK: Membership periods and the log

    /// He learns nobody's position from before he came.
    @Test func aReadFromBeforeAJoinSkipsTheNewMember() async throws {
        let ana = try await person("ana"), ben = try await person("ben"), cy = try await person("cy"), dan = try await person("dan")
        let group = try await group(of: ana, with: [ben, cy])
        _ = await ana.send("one", in: group)
        try await eventually("one") { await ben.said(in: group) == ["one"] }
        // The read waits in Ben's outbox while Dan is added, and is sealed with Dan in the group.
        try await ben.engine.closeForTest()
        await ben.engine.markRead(conversationID: group)
        #expect(await waitingReads(ben) == 1)
        let danID = await dan.accountID
        _ = try await ana.engine.openConversation(withAccount: danID)
        try await ana.engine.changeGroup(conversationID: group, change: .add([danID]))
        try await eventually("the group reaches Dan") { await dan.probe.conversations.contains { $0.id == group } }
        await ben.engine.setActive(true)
        try await eventually("Ben knows Dan is in") { await ben.engine.members(conversationID: group).count == 4 }
        try await eventually("Ana sees Ben") { await faces(ana, group) == ["one: ben"] }
        try await eventually("Cy sees Ben") { await faces(cy, group) == ["one: ben"] }
        try await eventually("the read went") { await waitingReads(ben) == 0 }
        _ = await ben.send("two", in: group)
        try await eventually("two reaches Dan") { await dan.said(in: group).contains("two") }
        let store = try #require(await dan.engine.store)
        let benID = await ben.accountID
        let known = try await store.read { db in
            try db.int(
                "SELECT m.read_seq FROM member m JOIN contact c ON c.id = m.contact_id JOIN conversation v ON v.id = m.conversation_id WHERE c.account_id = ? AND v.server_id = ?",
                [benID, group]
            ) ?? -1
        }
        #expect(known == 0)
        await stop([ana, ben, cy, dan])
    }

    /// A member who wrote and unsent included.
    @Test func aNewPhoneFromTheLogShowsTheSameFaces() async throws {
        let ana = try await person("ana"), ben = try await person("ben"), cy = try await person("cy")
        let group = try await group(of: ana, with: [ben, cy])
        _ = await ana.send("one", in: group)
        for d in [ben, cy] { try await eventually("one") { await d.said(in: group) == ["one"] } }
        await ben.engine.markRead(conversationID: group)
        try await eventually("Ana sees Ben under one") { await faces(ana, group) == ["one: ben"] }
        let two = await cy.send("two", in: group)
        try await eventually("two reaches Ana and Ben") {
            let a = await ana.said(in: group), b = await ben.said(in: group)
            return a == ["one", "two"] && b == ["one", "two"]
        }
        // Ben's and Cy's places are then the unsent message: neither face shows, and neither steps
        // back.
        await ben.engine.markRead(conversationID: group)
        try await eventually("Ana sees Ben under two") { await faces(ana, group) == ["two: ben"] }
        try await cy.engine.unsend(messageID: two, conversationID: group)
        try await eventually("the unsend reaches Ana") { await ana.texts(in: group).contains("<unsent>") }
        #expect(await faces(ana, group).isEmpty)

        let secrets = InMemorySecretStore()
        let account = try #require(ID16(uuidString: await ana.accountID))
        try secrets.store(try #require(try ana.secrets.accountKey(account)), account: account)
        let ana2 = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, sleep: Self.fastSleep)
        try await ana2.engine.signInForDevelopment(name: "ana")
        try await eventually("ready") { await ana2.probe.account.isReady }
        try await online(ana2)
        try await eventually("the new phone has the unsent place", seconds: 60) {
            let texts = await ana2.texts(in: group)
            return texts.contains("one") && texts.contains("<unsent>")
        }
        try await Task.sleep(for: .milliseconds(500))
        // Had Ben's read been lost on the way, his face would stand under "one".
        #expect(await faces(ana2, group).isEmpty)
        @Sendable func position(_ d: TestDevice) async -> Int64 {
            let store = await d.engine.store
            let benID = await ben.accountID
            return (try? await store?.read { db in
                try db.int(
                    "SELECT m.read_seq FROM member m JOIN contact c ON c.id = m.contact_id JOIN conversation v ON v.id = m.conversation_id WHERE c.account_id = ? AND v.server_id = ? AND m.left_version IS NULL",
                    [benID, group]
                ) ?? -1
            }) ?? -2
        }
        let first = await position(ana)
        #expect(first > 0)
        try await eventually("the new phone has Ben's position") { await position(ana2) == first }
        await stop([ana, ana2, ben, cy])
    }
}
