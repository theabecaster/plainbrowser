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
        for d in [ana!, ben!] {
            try await until("nothing on its way") { try await d.int("SELECT count(*) FROM outbox") == 0 }
        }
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

    /// The next message Ben's phones get does not open.
    func damageNext(to name: String = "ben") async {
        await server.damageNextMessage(to: name, ["ct": Base64URL.encode(Data(repeating: 7, count: 272))])
    }

    func stop(_ others: TestDevice...) async {
        for d in [ana!, ben!] + others {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }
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
