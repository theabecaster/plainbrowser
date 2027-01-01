import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// The list's line about messages that are gone for good (api §6 rule 3, protocol §5 "Returning").
@Suite(.serialized) struct AwayLossTests {
    let server = FakeServer()
    let clock = TestClock()

    private func device(_ secrets: InMemorySecretStore = InMemorySecretStore(), folder: URL? = nil) async -> TestDevice {
        await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: folder, now: { [clock] in clock.now })
    }

    private func online(_ d: TestDevice) async throws {
        await d.engine.setActive(true)
        try await eventually("connected") { await d.probe.connection == .connected }
    }

    private func signUp(_ name: String, folder: URL? = nil, secrets: InMemorySecretStore = InMemorySecretStore()) async throws -> TestDevice {
        let d = await device(secrets, folder: folder)
        try await d.signUp(name: name, handle: name)
        try await online(d)
        return d
    }

    /// Another phone of the account; its key came through iCloud Keychain.
    private func secondPhone(of first: TestDevice, name: String) async throws -> TestDevice {
        let secrets = InMemorySecretStore()
        let account = try #require(ID16(uuidString: await first.accountID))
        try secrets.store(try #require(try first.secrets.accountKey(account)), account: account)
        let d = await device(secrets)
        try await signInAgain(d, name: name)
        return d
    }

    private func signInAgain(_ d: TestDevice, name: String) async throws {
        try await d.engine.signInForDevelopment(name: name)
        try await eventually("ready") { await d.probe.account.isReady }
        try await online(d)
    }

    private func stop(_ devices: TestDevice...) async {
        for d in devices {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    /// Whether the line shows once a connect has settled what it has to say.
    private func settled(_ d: TestDevice) async throws -> Bool {
        try await eventually("nothing is open") { await d.engine.notedLoss == false }
        let isTold = await d.engine.tellsLoss
        try await eventually("the list knows") { await d.probe.hasLoss == isTold }
        return isTold
    }

    /// Ben closes Plain, Ana writes, and the 30 days pass.
    private func lose(_ ben: TestDevice, to ana: TestDevice, in chat: String, _ text: String) async throws {
        let device = try #require(await ben.engine.own?.device)
        try await ben.engine.closeForTest()
        let before = await server.queuedRows(of: device)
        _ = await ana.send(text, in: chat)
        try await eventually("it waits") { await server.queuedRows(of: device) > before }
        await server.expireQueue(of: device)
    }

    private func friends(folder: URL? = nil, secrets: InMemorySecretStore = InMemorySecretStore()) async throws -> (ana: TestDevice, ben: TestDevice, chat: String) {
        await server.useClock(clock)
        let ana = try await signUp("ana"), ben = try await signUp("ben", folder: folder, secrets: secrets)
        let chat = try await ana.engine.openConversation(withAccount: await ben.accountID)
        _ = await ana.send("hi", in: chat)
        try await eventually("Ben has it, all of it told") {
            let told = await ana.item("hi", in: chat)?.delivery == .delivered, waits = await server.queuedEnvelopes("ben")
            return told && waits == 0
        }
        return (ana, ben, chat)
    }

    // MARK: Expired rows

    /// Shown once, read once: not at the next connect, not after a relaunch. A new loss is told.
    @Test(arguments: [true, false]) func rowsThatExpiredUnseenAreToldOnce(byAWake: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-loss-\(UUID().uuidString)"), secrets = InMemorySecretStore()
        defer { try? FileManager.default.removeItem(at: folder) }
        let t = try await friends(folder: folder, secrets: secrets)
        #expect(await t.ben.probe.hasLoss == false)
        try await lose(t.ben, to: t.ana, in: t.chat, "gone")
        if byAWake { await t.ben.engine.backgroundRefresh() }
        try await online(t.ben)
        try await eventually("the line shows") { await t.ben.probe.hasLoss }

        await server.dropStreams()
        try await eventually("connected again") { await server.streamConnects >= 3 }
        #expect(try await settled(t.ben), "it stays until it was read")
        await t.ben.engine.lossSeen()
        try await eventually("it goes") { await t.ben.probe.hasLoss == false }
        await stop(t.ben)

        let back = await device(secrets, folder: folder)
        try await eventually("ready") { await back.probe.account.isReady }
        try await online(back)
        #expect(try await settled(back) == false, "never again for the same loss")
        try await lose(back, to: t.ana, in: t.chat, "gone too")
        try await online(back)
        try await eventually("the new loss shows") { await back.probe.hasLoss }
        #expect(await back.texts(in: t.chat) == ["hi"])
        await stop(t.ana, back)
    }

    /// Everything this phone had read expires too: nothing is gone.
    @Test func rowsThisPhoneHadAreNoLoss() async throws {
        let t = try await friends()
        try await t.ben.engine.closeForTest()
        await server.expireQueue(of: try #require(await t.ben.engine.own?.device))
        try await online(t.ben)
        #expect(try await settled(t.ben) == false)
        await stop(t.ana, t.ben)
    }

    /// The open stream tells of an expiry.
    @Test func anExpiryToldOnTheStreamCounts() async throws {
        let t = try await friends()
        await server.skipNumbers(2, of: try #require(await t.ben.engine.own?.device))
        await server.tellExpired(through: await t.ben.engine.committedQueue() + 2)
        try await eventually("noted") { await t.ben.engine.notedLoss }
        await server.dropStreams()
        try await eventually("the line shows") { await t.ben.probe.hasLoss }
        await stop(t.ana, t.ben)
    }

    /// Another phone of the account was there: what it received comes from the history log.
    @Test func anotherPhoneThatWasThereCoversIt() async throws {
        let t = try await friends()
        let ben2 = try await secondPhone(of: t.ben, name: "ben")
        try await lose(t.ben, to: t.ana, in: t.chat, "not gone")
        try await eventually("the other phone has it") { await ben2.texts(in: t.chat).contains("not gone") }
        try await eventually("and logged it") { await ben2.engine.hasUnsentHistory == false }
        try await online(t.ben)
        try await eventually("from the log") { await t.ben.texts(in: t.chat).contains("not gone") }
        #expect(try await settled(t.ben) == false)
        await stop(t.ana, t.ben, ben2)
    }

    /// The other phone was away as long.
    @Test func anotherPhoneThatSleptCoversNothing() async throws {
        let t = try await friends()
        let ben2 = try await secondPhone(of: t.ben, name: "ben")
        let second = try #require(await ben2.engine.own?.device)
        try await ben2.engine.closeForTest()
        await server.setDormant(second, true)
        try await lose(t.ben, to: t.ana, in: t.chat, "gone")
        try await online(t.ben)
        try await eventually("the line shows") { await t.ben.probe.hasLoss }
        await stop(t.ana, t.ben, ben2)
    }

    /// Nobody answers whether another phone was there: said at the connect that gets the answer.
    @Test func withoutAnAnswerTheNextConnectTells() async throws {
        let t = try await friends()
        try await lose(t.ben, to: t.ana, in: t.chat, "gone")
        let asked = "GET /v1/accounts/\(await t.ben.accountID)/devices"
        await server.fail(asked, times: 1_000, of: "ben")
        try await online(t.ben)
        try await eventually("it asked") { await server.count(asked) >= 1 }
        #expect(await t.ben.probe.hasLoss == false)
        #expect(await t.ben.engine.notedLoss)
        await server.fail(asked, times: 0, of: "ben")
        await server.dropStreams()
        try await eventually("the line shows") { await t.ben.probe.hasLoss }
        await stop(t.ana, t.ben)
    }

    // MARK: A queue that was deleted

    /// The server ended the session of a phone that was away: what waited went with the queue.
    @Test(arguments: [2.0, 100]) func aPhoneThatComesBackAfterItsSessionEnded(days: Double) async throws {
        let t = try await friends()
        try await t.ben.engine.closeForTest()
        _ = await t.ana.send("gone", in: t.chat)
        try await eventually("it waits") { await server.queuedEnvelopes("ben") == 1 }
        clock.advance(days * 86_400)
        await server.restore("ben", keepHistory: await server.historyCount("ben"))
        await t.ben.engine.setActive(true)
        try await eventually("asks to sign in again") { await t.ben.probe.account == .signInAgain }
        #expect(await t.ben.probe.hasLoss == false)
        try await signInAgain(t.ben, name: "ben")
        try await eventually("the line shows") { await t.ben.probe.hasLoss }
        #expect(await t.ben.texts(in: t.chat).first == "hi")
        await t.ben.engine.lossSeen()
        await server.dropStreams()
        #expect(try await settled(t.ben) == false)
        await stop(t.ana, t.ben)
    }

    /// A phone in daily use, signed out by a server restore, lost nothing.
    @Test func aPhoneInUseThatSignsInAgainLostNothing() async throws {
        let t = try await friends()
        await server.restore("ben", keepHistory: await server.historyCount("ben"))
        try await eventually("asks to sign in again") { await t.ben.probe.account == .signInAgain }
        try await signInAgain(t.ben, name: "ben")
        #expect(try await settled(t.ben) == false)
        await stop(t.ana, t.ben)
    }

    /// A new phone, or Plain installed again, on an account whose old phone is long gone.
    @Test func aNewPhoneLostNothing() async throws {
        let t = try await friends()
        try await lose(t.ben, to: t.ana, in: t.chat, "before this phone")
        await server.setDormant(try #require(await t.ben.engine.own?.device), true)
        let new = try await secondPhone(of: t.ben, name: "ben")
        #expect(try await settled(new) == false)
        await stop(t.ana, t.ben, new)
    }
}

extension MessagesEngine {
    /// Noted, and not told or dropped yet.
    var notedLoss: Bool {
        get async { ((try? await store?.read { db in try db.engineValue("away.loss") }) ?? nil) == Data([1]) }
    }
    var tellsLoss: Bool {
        get async { ((try? await store?.read { db in try MessagesEngine.showsLoss(in: db) }) ?? nil) == true }
    }
    var hasUnsentHistory: Bool {
        get async { ((try? await store?.read { db in try db.int("SELECT count(*) FROM history_out") }) ?? 0) != 0 }
    }
}
