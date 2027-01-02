import BrowserCore
import Foundation
@testable import Messages
@testable import MessagesCore
import PlainSQLite
import Testing

extension MessagesEngine {
    func questionsEndForTest() async { await scope?.awaitedQuestions?.value }
    var questionsForTest: Task<Void, Never>? { scope?.awaitedQuestions }
    var loadsEndedForTest: Bool { scope?.loadTasks.isEmpty == true && scope?.loadQueue.isEmpty == true }
}

/// Ben's phone in a DM with Ana, on a clock only the test moves. What Ana's phone sends is made here and
/// taken in where an opened envelope is, so it can say what no build says.
struct AwaitedScene: Sendable {
    private(set) var server = FakeServer(), clock = TestClock()
    let picks = MediaTests.Picks()
    private(set) var ana: TestDevice!
    private(set) var ben: TestDevice!
    private(set) var chat: ID16!
    private(set) var anas: OwnIdentity!
    private(set) var jpeg = Data()
    private(set) var sealed = Data()
    let key = Crypto.random32()

    enum Way: CaseIterable, Sendable { case queue, released, log }

    static func make(folder: URL? = nil) async throws -> AwaitedScene {
        var s = AwaitedScene()
        await s.server.useClock(s.clock)
        s.ana = try await s.person("ana")
        s.ben = try await s.person("ben", folder: folder)
        let chat = try await s.ana.engine.openConversation(withAccount: await s.ben.accountID)
        s.chat = try #require(ID16(uuidString: chat))
        _ = await s.ana.send("hello", in: chat)
        let ben = s.ben!
        try await eventually("Ben has the first message") { await ben.texts(in: chat) == ["hello"] }
        s.anas = try #require(await s.ana.engine.own)
        // Ana's phone says nothing by itself from here on.
        await s.ana.engine.setActive(false)
        s.jpeg = try Data(contentsOf: s.picks.photo(600, 400))
        s.sealed = try AttachmentCipher.seal(s.jpeg, key: s.key)
        return s
    }

    /// The same over two phones that both speak for themselves.
    static func over(_ ask: AskScene) async throws -> AwaitedScene {
        var s = AwaitedScene()
        (s.server, s.clock, s.ana, s.ben) = (ask.server, ask.clock, ask.ana, ask.ben)
        s.chat = try #require(ID16(uuidString: ask.chat))
        s.anas = try #require(await ask.ana.engine.own)
        s.jpeg = try Data(contentsOf: s.picks.photo(600, 400))
        s.sealed = try AttachmentCipher.seal(s.jpeg, key: s.key)
        return s
    }

    func person(_ name: String, folder: URL? = nil) async throws -> TestDevice {
        let d = await device(folder: folder)
        try await d.signUp(name: name, handle: name)
        try await online(d)
        return d
    }

    func device(secrets: InMemorySecretStore = InMemorySecretStore(), folder: URL? = nil) async -> TestDevice {
        let clock = clock
        return await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: folder, sleep: MentionsEngineTests.fastSleep, now: { clock.now }
        )
    }

    func online(_ d: TestDevice) async throws {
        await d.engine.setActive(true)
        try await eventually("stream") { await d.probe.connection == .connected }
    }

    func stop() async {
        for d in [ana!, ben!] {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    // MARK: What the server holds

    func isUp(_ id: ID16, _ bytes: Data? = nil) async {
        await server.putObject(id, bytes ?? sealed, size: sealed.count, in: chat, expiresAt: clock.now + 30 * MessagesRules.dayMs)
    }

    func isOnItsWay(_ id: ID16) async { await server.putObject(id, nil, size: sealed.count, in: chat, expiresAt: 0) }

    func asked(_ id: ID16) async -> Int { await server.count("GET /v1/attachments/\(id.uuidString)") }
    func fetched(_ id: ID16) async -> Int { await server.count("GET /bucket/\(id.uuidString)") }

    // MARK: What Ana's phone says

    func photo(_ object: ID16, later: Bool = true, expiresIn: Double = 86_400, caption: String? = nil, more: Int = 0) -> Data {
        var item: [String: Any] = [
            "id": object.uuidString, "key": Base64URL.encode(key), "sha256": Base64URL.encode(Crypto.sha256(sealed).raw), "size": sealed.count,
            "type": "image/jpeg", "w": 600, "h": 400, "expires_at": clock.now + UInt64(expiresIn * 1000),
        ]
        if later { item["later"] = true }
        var o: [String: Any] = ["t": "media", "items": Array(repeating: item, count: 1 + more)]
        if let caption { o["text"] = caption }
        return BodyEncoder.json(o)
    }

    func edit(_ target: ID16, _ object: ID16, n: Int = 1, index: Int = 0, hash: Data? = nil, expiresIn: Double = 30 * 86_400) -> Data {
        BodyEncoder.json([
            "t": "edit", "mode": "object", "target": target.uuidString, "index": index, "sha256": Base64URL.encode(hash ?? Crypto.sha256(sealed).raw),
            "id": object.uuidString, "expires_at": clock.now + UInt64(expiresIn * 1000), "n": n,
        ])
    }

    /// The next place in the chat, far above what the server gave.
    private static let places = Places()
    final class Places: @unchecked Sendable {
        private let lock = NSLock()
        private var last: UInt64 = 1_000_000
        func next() -> UInt64 {
            lock.withLock {
                last += 1
                return last
            }
        }
    }

    struct Said: Sendable {
        let client: ID16, opened: OpenedEnvelope, fields: Wire.EnvelopeFields
        /// Its record in the history log.
        func record(on d: TestDevice) async throws -> Data {
            let keys = try #require(await d.engine.accountDataKeys())
            return try #require(MessagesEngine.historyRecord(opened, fields: fields, keys: keys)).id
        }
    }

    func say(
        _ body: Data, _ envelopeClass: EnvelopeClass = .control, from sender: OwnIdentity? = nil, at: UInt64? = nil, client: ID16? = nil
    ) async throws -> Said {
        let to = try #require(await ben.engine.own), from = sender ?? anas!, sent = at ?? clock.now
        let client = client ?? Identifiers.makeClientID(nowMs: sent)
        let header = EnvelopeHeader(
            envelopeClass: envelopeClass, notify: envelopeClass == .message ? .normal : .none, conversationID: chat, membershipVersion: 1,
            membershipHash: Crypto.sha256(Data("chat".utf8)), senderAccount: from.account, senderDevice: from.device, recipientAccount: to.account,
            recipientDevice: to.device, prekeyID: .random(), clientID: client, senderTs: sent, reply: nil, bodyLen: UInt32(body.count),
            bodyHash: Crypto.sha256(body)
        )
        let plaintext = EnvelopePlaintext(header: header, headerBytes: header.encoded(), body: body, sig: Data(count: 64), bucket: 2048)
        return Said(
            client: client, opened: OpenedEnvelope(plaintext: plaintext, body: try Body.parse(body), notify: header.notify),
            fields: Wire.EnvelopeFields(q: 0, seq: Self.places.next(), at: clock.now, conversationID: chat, header: header)
        )
    }

    /// Ben's phone takes it in, as it does after every check of who sent it.
    @discardableResult
    func take(_ said: Said, _ way: Way = .queue, finish: Bool = true) async throws -> MessagesEngine.ApplyResult {
        let history = way == .log ? MessagesEngine.HistoryApply(recordID: try await said.record(on: ben)) : nil
        let prepared = try #require(await ben.engine.prepareApplyBody(said.opened, fields: said.fields, heldID: way == .released ? 9_999 : nil, history: history))
        let store = try #require(await ben.engine.store)
        let result = try await store.write { db in try prepared.write(db) }
        if finish { await ben.engine.finishApplyBody(prepared, result: result, emitCommitted: true) }
        return result
    }

    @discardableResult
    func say(_ body: Data, _ envelopeClass: EnvelopeClass, _ way: Way) async throws -> Said {
        let said = try await say(body, envelopeClass)
        try await take(said, way)
        return said
    }

    @discardableResult
    func say(_ body: Data, _ way: Way) async throws -> Said { try await say(body, .control, way) }

    /// The message of a photo that is not up, on Ben's phone.
    func awaited(_ object: ID16, expiresIn: Double = 86_400, caption: String? = nil, _ way: Way = .queue) async throws -> Said {
        let said = try await say(photo(object, expiresIn: expiresIn, caption: caption), .message, way)
        #expect(await shown(said) == .awaited)
        return said
    }

    // MARK: What Ben's phone has

    func item(_ said: Said) async -> MessageItem? {
        await ben.engine.messages(conversationID: chat.uuidString, limit: 200).items.first { $0.id == said.client.uuidString }
    }

    func shown(_ said: Said, _ index: Int = 0) async -> MessageAttachment.State? {
        let media = MediaTests.media(await item(said))
        return media.indices.contains(index) ? media[index].state : nil
    }

    func read<T: Sendable>(_ sql: String, _ arguments: StatementArguments = [], on d: TestDevice? = nil, _ map: @escaping @Sendable (Row) throws -> T) async throws -> [T] {
        let store = try #require(await (d ?? ben).engine.store)
        return try await store.read { db in try Row.fetchAll(db, sql: sql, arguments: arguments).map(map) }
    }

    func count(_ sql: String, _ arguments: StatementArguments = [], on d: TestDevice? = nil) async throws -> Int64 {
        try await read(sql, arguments, on: d) { $0[0] as Int64 }.first ?? 0
    }

    /// Everything its attachment row says.
    func row(_ said: Said) async throws -> String? {
        try await read(
            """
            SELECT a.server_id, a.expires_at, a.object_n, a.state, a.auto, a.attempts, a.asks, a.key IS NULL AS gone, a.file_name FROM attachment a
              JOIN message m ON m.id = a.message_id WHERE m.client_id = ? ORDER BY a.position
            """, [said.client.bytes]
        ) { r in
            ["expires_at", "object_n", "state", "auto", "attempts", "asks", "gone"].map { "\((r[$0] as Int64?) ?? -1)" }.joined(separator: " ")
                + " \((r["server_id"] as String?) ?? "-") \((r["file_name"] as String?) ?? "-")"
        }.first
    }

    func arrives(_ said: Said) async throws {
        try await eventually("the photo is here") { await shown(said) == .ready }
        let file = try #require(MediaTests.media(await item(said)).first?.file)
        #expect(try Data(contentsOf: file) == jpeg)
        try await eventually("nothing is left of the download") { await leftovers().isEmpty }
    }

    func leftovers() async -> [String] {
        guard let folder = await ben.engine.incomingFolder() else { return [] }
        return (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    }

    /// Long enough for a wrong load or question to have been asked.
    func settles() async throws {
        try await eventually("nothing loads") { await ben.engine.loadsEndedForTest }
    }

    func open(_ visible: Bool = true) async { await ben.engine.setVisible(visible, conversationID: chat.uuidString) }

    /// Opened again: what it asks for was asked when this returns.
    func openAgain() async throws {
        await open(false)
        await open()
        await ben.engine.questionsEndForTest()
    }
}
