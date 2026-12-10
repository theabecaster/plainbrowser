import Foundation
@testable import Messages
import MessagesCore
import Testing

/// Use Another Device on the scripted server (docs/research/key-recovery-design.md §3, §4): a phone
/// on another Apple Account gets the account key from a signed-in device by a scan, keeps it on
/// this device only, and enrolls; and every way that can go wrong.
@Suite(.serialized)
struct NewDeviceJoinTests {
    static let base = URL(string: "https://fake.invalid")!

    /// Ana's first phone (its own iCloud Keychain) signed up, and a second phone on another Apple
    /// Account signed in to the same account: it lacks the key and asks.
    func twoPhones(_ server: FakeServer, name: String = "ana") async throws -> (old: TestDevice, new: TestDevice) {
        let old = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore())
        try await old.signUp(name: name, handle: name)
        await old.engine.reportJoinCapable()
        let new = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore(), keyWait: 0.1)
        try await new.engine.signInForDevelopment(name: name)
        try await eventually("the ask") { await new.probe.setupStep == .keyMissing }
        return (old, new)
    }

    func shownCode(_ device: TestDevice) async throws -> String {
        try await eventually("a code") { if case .code = await device.probe.joinCode { true } else { false } }
        guard case .code(let text, _, _) = await device.probe.joinCode else { throw TimedOut(what: "a code") }
        return text
    }

    @Test func aScanLetsAPhoneOnAnotherAppleAccountIn() async throws {
        let server = FakeServer()
        let (old, new) = try await twoPhones(server)
        // Setup's own check may still be on its way; the answer settles on ready.
        try await eventually("a scan can work") {
            await new.engine.refreshJoinAvailability()
            return await new.probe.joinAvailability == .ready
        }

        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        // The old device's row appears with the code.
        await old.engine.setActive(true)
        await old.engine.refreshLiveJoins()
        try await eventually("the Scan Code row") { await !old.probe.pendingJoins.isEmpty }

        let request = try await old.engine.inspectJoin(text: text)
        #expect(!request.isPad)
        let outcome = try await old.engine.allowJoin(request)
        #expect(outcome == .done)
        try await eventually("the new phone is ready") { await new.probe.account.isReady }

        // Kept on this device only: nothing went to the new phone's iCloud Keychain.
        let account = try #require(ID16(uuidString: await new.accountID))
        #expect(try new.secrets.localAccountKey(account)?.provenance == .joined)
        #expect(try new.secrets.read(.accountKey(account)) == nil)
        // Both phones stay in (no Start Fresh, nobody signed out).
        #expect(await old.probe.account.isReady)
        #expect(await old.probe.sessionEnd == nil)
        // The relay is empty.
        #expect(await server.joins.isEmpty)
    }

    @Test func aForgedAnswerNeverSetsUpAndAFreshCodeShows() async throws {
        let server = FakeServer()
        let (old, new) = try await twoPhones(server)
        // The old phone's stream hears the join end as failed.
        await old.engine.setActive(true)
        try await eventually("the stream") { await old.probe.connection == .connected }
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        await server.forgeJoinBlob()
        let request = try await old.engine.inspectJoin(text: text)
        let outcome = try await old.engine.allowJoin(request)
        #expect(outcome == .notFinished)
        try await eventually("a new code that says it did not work") {
            if case .code(let t, _, true) = await new.probe.joinCode { t != text } else { false }
        }
        let account = try #require(ID16(uuidString: await new.accountID))
        #expect(try new.secrets.localAccountKey(account) == nil)
        #expect(await !new.probe.account.isReady)
    }

    @Test func refusals() async throws {
        let server = FakeServer()
        let cloud = InMemorySecretStore()
        let old = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: cloud)
        try await old.signUp(name: "ana", handle: "ana")
        // Ana's iPad on the same Apple Account: the key arrives, it enrolls.
        let old2 = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: cloud)
        try await old2.engine.signInForDevelopment(name: "ana")
        try await eventually("the iPad ready") { await old2.probe.account.isReady }
        let new = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore(), keyWait: 0.1)
        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask") { await new.probe.setupStep == .keyMissing }
        let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s")
        try await ben.signUp(name: "ben", handle: "ben")

        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        // Another account's device.
        await #expect(throws: JoinRefusal.otherAccount) { try await ben.engine.inspectJoin(text: text) }
        // Not a join code at all.
        await #expect(throws: JoinRefusal.failed) { try await old.engine.inspectJoin(text: "https://plainbrowser.com/@ana") }
        // Two scanners: the first answers; the second finds the code gone.
        let first = try await old.engine.inspectJoin(text: text)
        let second = try await old2.engine.inspectJoin(text: text)
        #expect(try await old.engine.allowJoin(first) == .done)
        // The new phone enrolled, so its code is gone (the server says 409 only between the two answers).
        await #expect(throws: JoinRefusal.expired) { try await old2.engine.allowJoin(second) }
        await #expect(throws: JoinRefusal.expired) { try await old2.engine.inspectJoin(text: text) }
    }

    @Test func anExpiredCodeIsRefused() async throws {
        let server = FakeServer()
        let (old, new) = try await twoPhones(server)
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        await server.expireJoins()
        await #expect(throws: JoinRefusal.expired) { try await old.engine.inspectJoin(text: text) }
    }

    @Test func cancelEndsTheCodeAndTheRowGoes() async throws {
        let server = FakeServer()
        let (old, new) = try await twoPhones(server)
        await old.engine.setActive(true)
        try await eventually("the stream") { await old.probe.connection == .connected }
        await new.engine.startJoinCode(isPad: true)
        _ = try await shownCode(new)
        try await eventually("the row on the old phone") { await old.probe.pendingJoins.first?.isPad == true }
        await new.engine.stopJoinCode()
        #expect(await server.joins.isEmpty)
        try await eventually("the row goes") { await old.probe.pendingJoins.isEmpty }
        #expect(await new.probe.joinCode == .idle)
    }

    @Test func offlineWhileTheCodeIsRegisteredThenItShows() async throws {
        let server = FakeServer()
        let (_, new) = try await twoPhones(server)
        await server.fail("/v1/account/joins", times: 1)
        await new.engine.startJoinCode(isPad: false)
        try await eventually("offline") { await new.probe.joinCodes.contains(.offline) }
        _ = try await shownCode(new)
    }

    @Test func aDeviceThatCannotScanSaysUpdate() async throws {
        let server = FakeServer()
        // An older build: it never says it can scan.
        await server.ignoreJoinCapability()
        let old = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore())
        try await old.signUp(name: "ana", handle: "ana")
        let new = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore(), keyWait: 0.1)
        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask") { await new.probe.setupStep == .keyMissing }
        try await eventually("update") {
            await new.engine.refreshJoinAvailability()
            return await new.probe.joinAvailability == .update
        }
    }

    @Test func signOutOfAJoinedPhoneForgetsTheKey() async throws {
        let server = FakeServer()
        let (old, new) = try await twoPhones(server)
        await new.engine.startJoinCode(isPad: false)
        let text = try await shownCode(new)
        _ = try await old.engine.allowJoin(try await old.engine.inspectJoin(text: text))
        try await eventually("ready") { await new.probe.account.isReady }
        let account = try #require(ID16(uuidString: await new.accountID))
        #expect(await new.engine.holdsJoinedKey())
        await new.engine.signOut()
        try await eventually("the joined key forgotten") { (try? new.secrets.read(.localAccountKey(account))) == nil }
    }

    /// The key a Start Fresh replaced comes back late through iCloud Keychain (J12): the phone that
    /// made the new key writes it back, and stays set up.
    @Test func aLateOldKeyAfterStartFreshIsReplacedAgain() async throws {
        let server = FakeServer()
        let cloud = InMemorySecretStore()
        let old = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: cloud)
        try await old.signUp(name: "ana", handle: "ana")
        let account = try #require(ID16(uuidString: await old.accountID))
        let oldSeed = try #require(try cloud.read(.accountKey(account)))
        // A phone on the same Apple Account whose key has not arrived starts fresh.
        let fresh = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: cloud, keyWait: 0.1)
        try cloud.delete(.accountKey(account))
        try await fresh.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask") { await fresh.probe.setupStep == .keyMissing }
        try await fresh.engine.replaceAccountKey()
        try await eventually("ready") { await fresh.probe.account.isReady }
        let made = try #require(try fresh.secrets.localAccountKey(account))
        if case .made = made.provenance {} else { Issue.record("the new key is not marked made") }
        // The old key lands late in iCloud Keychain.
        try cloud.write(.accountKey(account), oldSeed)
        await fresh.engine.repairSyncedAccountKey()
        #expect(try cloud.read(.accountKey(account)) == made.key.signing.seed)
    }
}
