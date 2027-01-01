import BrowserCore
import Foundation
@testable import Messages
@testable import MessagesCore
import PlainSQLite
import Testing

/// Ana and Ben on one server, on a clock only the test moves. `chat` is their DM, with "hello" in
/// it from both sides.
struct AskScene: Sendable {
    let server = FakeServer()
    let clock = TestClock()
    private(set) var ana: TestDevice!
    private(set) var ben: TestDevice!
    private(set) var chat = ""

    static func make(shared: MessagesSharedFiles? = nil) async throws -> AskScene {
        var scene = AskScene()
        await scene.server.useClock(scene.clock)
        scene.ana = try await scene.person("ana", shared: shared)
        scene.ben = try await scene.person("ben")
        scene.chat = try await scene.ana.engine.openConversation(withAccount: await scene.ben.accountID)
        _ = await scene.ana.send("hello", in: scene.chat)
        let (ana, ben, chat) = (scene.ana!, scene.ben!, scene.chat)
        try await eventually("ben has the first message") { await ben.texts(in: chat) == ["hello"] }
        _ = await ben.send("hi", in: chat)
        try await eventually("ana has the answer") { await ana.texts(in: chat) == ["hello", "hi"] }
        try await scene.quiet()
        return scene
    }

    func device(_ secrets: InMemorySecretStore = InMemorySecretStore(), shared: MessagesSharedFiles? = nil) async -> TestDevice {
        let clock = clock
        return await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, sleep: MentionsEngineTests.fastSleep, now: { clock.now },
            shared: shared
        )
    }

    func person(_ name: String, shared: MessagesSharedFiles? = nil) async throws -> TestDevice {
        let d = await device(shared: shared)
        try await d.signUp(name: name, handle: name)
        try await online(d)
        return d
    }

    /// Another phone of the same account, with its key.
    func otherPhone(of first: TestDevice, name: String) async throws -> TestDevice {
        let secrets = InMemorySecretStore()
        let account = try #require(ID16(uuidString: await first.accountID))
        try secrets.store(try #require(try first.secrets.accountKey(account)), account: account)
        let d = await device(secrets)
        try await d.engine.signInForDevelopment(name: name)
        try await eventually("the other phone is ready", seconds: 30) { await d.probe.account.isReady }
        try await online(d)
        return d
    }

    /// Ana's group with Ben and the others, accepted by all.
    func group(with others: [TestDevice] = []) async throws -> String {
        var ids = [await ben.accountID]
        for d in others { ids.append(await d.accountID) }
        let group = try await ana.engine.createGroup(name: "Trip", memberAccountIDs: ids)
        for d in [ben!] + others {
            try await eventually("the group is there") {
                let here = await d.probe.conversations.contains { $0.id == group }, asked = await d.probe.requests.contains { $0.id == group }
                return here || asked
            }
            if await d.probe.requests.contains(where: { $0.id == group }) { try await d.engine.accept(requestID: group) }
        }
        try await quiet()
        return group
    }

    func online(_ d: TestDevice) async throws {
        await d.engine.setActive(true)
        try await eventually("stream") { await d.probe.connection == .connected }
    }

    /// Connected again, with everything a connect does.
    func reconnect(_ d: TestDevice) async throws {
        await d.engine.setActive(false)
        try await online(d)
        try await eventually("its work is done") { await d.engine.connectWorks == 0 }
    }

    /// Nothing is on its way.
    func quiet() async throws {
        for d in [ana!, ben!] { try await quiet(d) }
    }

    func quiet(_ d: TestDevice) async throws {
        try await until("nothing on its way") { try await d.int("SELECT count(*) FROM outbox") == 0 }
    }

    /// `eventually` with a check that may throw.
    func until(_ what: String, seconds: Double = 30, _ check: @Sendable () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if try await check() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw TimedOut(what: what)
    }

    /// The next message Ben's phones get, or the one named, does not open.
    func damageNext(to name: String = "ben", device: ID16? = nil) async {
        await server.damageNextMessage(to: name, ["ct": Base64URL.encode(Data(repeating: 7, count: 272))], device: device)
    }

    /// Sent by Ana, and a placeholder at Ben's: its client id.
    func lost(_ text: String, in chat: String) async throws -> String {
        let ben = ben!, before = try await ben.int("SELECT count(*) FROM receive_failure") ?? 0
        await damageNext()
        let id = await ana.send(text, in: chat)
        try await until("it did not open") { try await ben.int("SELECT count(*) FROM receive_failure") == before + 1 }
        return id
    }

    /// Ana's phone keeps nothing it sends from here on, so it answers nobody.
    func keepNothing() async throws {
        try await ana.run(
            "CREATE TRIGGER keep_nothing AFTER INSERT ON sent_audience BEGIN DELETE FROM sent_audience WHERE client_id = new.client_id; END"
        )
    }

    /// As a message of Ana's under `client` that did not open at Ben's, which never was sent; or the
    /// other way round.
    func fail(in chat: String, client: ID16, at: UInt64? = nil, atAnas: Bool = false) async throws {
        let (sender, holder) = atAnas ? (ben!, ana!) : (ana!, ben!)
        let store = try #require(await holder.engine.store), now = Int64(at ?? clock.now)
        let conversation = try #require(ID16(uuidString: chat)), account = try #require(ID16(uuidString: await sender.accountID))
        let device = try await sender.deviceID()
        try await store.write { db in
            let row = try #require(try db.conversationRowID(conversation))
            let seq = try (db.int("SELECT max(seq) FROM message") ?? 0) + 1
            try db.execute(
                sql: """
                    INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind, state, counted)
                    VALUES (?, ?, ?, ?, ?, 0, ?, ?, 4, 3, 1)
                    """,
                arguments: [row, try db.contactID(account, nowMs: UInt64(now)), client.bytes, seq, seq, now, now]
            )
            try db.execute(
                sql: """
                    INSERT INTO receive_failure (conversation_server_id, sender_account, sender_device, client_id, result, message_id, at)
                    VALUES (?, ?, ?, ?, 0, ?, ?)
                    """,
                arguments: [chat, account.uuidString, device, client.bytes, db.lastInsertedRowID, now]
            )
        }
    }

    /// Ben's phone asks Ana's for these, whatever it holds itself.
    func request(_ targets: [String], in chat: String, from device: TestDevice) async throws {
        let conversation = try #require(ID16(uuidString: chat)), now = clock.now, ana = await ana.accountID
        let content = OutboxContent(
            body: BodyEncoder.resendRequest(targets: targets.compactMap(ID16.init(uuidString:))), envelopeClass: EnvelopeClass.control.rawValue,
            audience: .account, toAccount: ana
        )
        let store = try #require(await device.engine.store)
        try await store.write { db in
            let row = try #require(try db.conversationRowID(conversation))
            try MessagesEngine.enqueue(
                content, kind: .control, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: row, messageID: nil, nowMs: now, in: db
            )
        }
        await device.engine.wakeOutbox()
    }

    /// Ana's phone sends Ben's this body as an answer, whatever it kept.
    func answer(_ body: @Sendable (SealTarget) throws -> Data) async throws {
        let conversation = try #require(ID16(uuidString: chat)), now = clock.now
        let own = try #require(await ana.engine.own), account = try #require(ID16(uuidString: await ben.accountID))
        let audience = try await ana.engine.planAudience(members: [account], own: own.account, nowMs: now).get()
        let content = OutboxContent(
            body: try body(try #require(audience.targets.first { $0.account == account })), envelopeClass: EnvelopeClass.control.rawValue,
            audience: .account, toAccount: account.uuidString
        )
        let store = try #require(await ana.engine.store)
        try await store.write { db in
            let row = try #require(try db.conversationRowID(conversation))
            try MessagesEngine.enqueue(
                content, kind: .control, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: row, messageID: nil, nowMs: now, in: db
            )
        }
        await ana.engine.wakeOutbox()
    }

    /// A message of Ana's at this place (`seq` and server time), as Ben's phone opens it.
    func sentAgain(_ client: ID16, _ place: [Int64?], text: String) async throws -> (OpenedEnvelope, Wire.EnvelopeFields) {
        let own = try #require(await ana.engine.own), to = try #require(await ben.engine.own), key = try #require(await ana.engine.deviceKey)
        let conversation = try #require(ID16(uuidString: chat)), body = BodyEncoder.text(text)
        let state = try #require(await ana.engine.chain(of: conversation)).sendState
        let header = EnvelopeHeader(
            envelopeClass: .message, notify: .normal, conversationID: conversation, membershipVersion: state.version, membershipHash: state.hash,
            senderAccount: own.account, senderDevice: own.device, recipientAccount: to.account, recipientDevice: to.device, prekeyID: .random(),
            clientID: client, senderTs: try #require(Identifiers.clientIDTimestamp(client)), reply: nil, bodyLen: UInt32(body.count),
            bodyHash: Crypto.sha256(body)
        )
        let plaintext = EnvelopePlaintext(
            header: header, headerBytes: header.encoded(), body: body, sig: try Envelope.sign(header: header.encoded(), with: key), bucket: 512
        )
        let seq = try #require(place[0]), at = try #require(place[1])
        return (
            OpenedEnvelope(plaintext: plaintext, body: try Body.parse(body), notify: .normal),
            Wire.EnvelopeFields(q: 0, seq: UInt64(seq), at: UInt64(at), conversationID: conversation, header: header)
        )
    }

    /// What `device` was sent by `sender`'s phones and can open, in order.
    func bodies(to device: TestDevice, from sender: String) async throws -> [Body] {
        try await plaintexts(to: device, from: sender).map { try Body.parse($0.body) }
    }

    func headers(to device: TestDevice, from sender: String) async throws -> [EnvelopeHeader] {
        try await plaintexts(to: device, from: sender).map(\.header)
    }

    private func plaintexts(to device: TestDevice, from sender: String) async throws -> [EnvelopePlaintext] {
        let own = try #require(await device.engine.own)
        var all = [EnvelopePlaintext]()
        for data in try await server.envelopeRows(to: own.device, from: sender) {
            let row = try JSONDecoder().decode(Wire.EnvelopeRow.self, from: data)
            guard let prekey = await device.engine.cachedPrekey(try row.prekey()),
                  let opened = try? Envelope.open(try row.sealed(), prekey: prekey, recipientAccount: own.account, recipientDevice: own.device)
            else { continue }
            all.append(opened)
        }
        return all
    }

    /// The same phone under a new device id.
    func signInAgain(_ d: TestDevice, name: String) async throws {
        let device = try #require(await d.engine.own?.device)
        await server.endSessions(of: [device], except: nil, reason: "device_removed")
        await d.engine.setActive(true)
        try await eventually("asks to sign in again") { await d.probe.account == .signInAgain }
        await d.engine.setActive(false)
        try await d.engine.signInForDevelopment(name: name)
        try await eventually("back") { await d.probe.account.isReady }
        #expect(await d.engine.own?.device != device)
    }

    func stop(_ others: TestDevice...) async {
        for d in [ana!, ben!] + others {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }
}

extension MessagesEngine {
    /// As a request that came in does.
    func noteAsked() { scope?.answersMayWait = true }
    func dropPins() { scope?.trust = TrustCache() }
}

extension TestDevice {
    func int(_ sql: String, _ arguments: StatementArguments = []) async throws -> Int64? {
        let store = try #require(await engine.store)
        return try await store.read { db in try db.int(sql, arguments) }
    }

    func rows<T: Sendable>(_ sql: String, _ arguments: StatementArguments = [], _ map: @escaping @Sendable (Row) throws -> T) async throws -> [T] {
        let store = try #require(await engine.store)
        return try await store.read { db in try Row.fetchAll(db, sql: sql, arguments: arguments).map(map) }
    }

    func run(_ sql: String, _ arguments: StatementArguments = []) async throws {
        let store = try #require(await engine.store)
        try await store.write { db in try db.execute(sql: sql, arguments: arguments) }
    }

    func deviceID() async throws -> String { try #require(await engine.own).device.uuidString }
}
