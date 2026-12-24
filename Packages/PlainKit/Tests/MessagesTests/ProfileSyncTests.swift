import Foundation
@testable import Messages
import MessagesCore
import Testing

/// Protocol §9A: the profile belongs to the account. A reinstall and a new phone get it back
/// before the account shows as ready; a phone without the account key asks for the name once.
@Suite struct ProfileSyncTests {
    let server = FakeServer()
    static let base = URL(string: "https://fake.invalid")!

    private func device(_ secrets: InMemorySecretStore = InMemorySecretStore()) async -> TestDevice {
        await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets)
    }

    /// Signs in to an existing account and waits until it is ready.
    private func signIn(_ d: TestDevice, name: String) async throws {
        try await d.engine.signInForDevelopment(name: name)
        try await eventually("ready") { await d.probe.account.isReady }
    }

    private func stored(_ name: String, key: AccountKey, account: String) async throws -> ProfileSeal.Profile? {
        let blob = try #require(await server.profiles[name]?.blob)
        let id = try #require(ID16(uuidString: account))
        guard case .profile(let p) = ProfileSeal.open(blob, accountKey: key, account: id) else { return nil }
        return p
    }

    /// The account key a device holds for an account.
    private func accountKey(_ secrets: InMemorySecretStore, _ account: String) throws -> AccountKey {
        let id = try #require(ID16(uuidString: account))
        return try #require(try secrets.accountKey(id))
    }

    /// A new account's name, saved at the handle step before its keys exist, reaches the account.
    @Test func aNewAccountsNameIsSavedToTheAccount() async throws {
        let ana = await device()
        try await ana.engine.signInForDevelopment(name: "ana")
        try await eventually("the handle step") { if case .needsHandle = await ana.probe.account { true } else { false } }
        try await ana.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: Data([0xFF, 0xD8, 1, 2])))
        try await ana.engine.setHandle("ana")
        try await eventually("ready") { await ana.probe.account.isReady }
        let account = await ana.accountID
        let key = try accountKey(ana.secrets, account)
        #expect(await server.profiles["ana"]?.revision == 1)
        let saved = try #require(try await stored("ana", key: key, account: account))
        #expect(saved.name == "Ana")
        #expect(saved.photo == Data([0xFF, 0xD8, 1, 2]))
        #expect(await ana.probe.profile.needsName == false)
        // An account that skipped the name is not asked again: its empty name is its answer.
        let ben = await device()
        try await ben.signUp(name: "ben", handle: "ben")
        #expect(await server.profiles["ben"]?.revision == 1)
        #expect(await ben.probe.profile.needsName == false)
    }

    /// Owner, 2026-12-05: a reinstall lost the name. Now the account brings it back, before it
    /// shows as ready.
    @Test func aReinstallRestoresTheName() async throws {
        let keys = InMemorySecretStore()
        let first = await device(keys)
        try await first.engine.signInForDevelopment(name: "ana")
        try await eventually("the handle step") { if case .needsHandle = await first.probe.account { true } else { false } }
        try await first.engine.setProfile(MessagesProfile(name: "Ana G", photoJPEG: Data([0xFF, 0xD8, 9])))
        try await first.engine.setHandle("ana")
        try await eventually("ready") { await first.probe.account.isReady }
        await first.probe.stop()

        // A fresh install: the device's items are gone; the account key came back through
        // iCloud Keychain.
        try keys.deleteDeviceItems()
        let again = await device(keys)
        try await signIn(again, name: "ana")
        #expect(await again.probe.profileWhenReady?.name == "Ana G")
        #expect(await again.probe.profile == MessagesProfile(name: "Ana G", photoJPEG: Data([0xFF, 0xD8, 9])))
        // Restored, not rewritten.
        #expect(await server.profiles["ana"]?.revision == 1)
        #expect(await server.count("PUT /v1/account/profile") == 1)
    }

    /// No account key on the new phone (iCloud Keychain off): after the wait the person chooses
    /// Set Up Again, the key is replaced, the old blob cannot open, and the name is asked once.
    /// The answer is the new blob, under the new key.
    @Test func withoutTheAccountKeyTheNameIsAskedOnce() async throws {
        let first = await device()
        try await first.engine.signInForDevelopment(name: "ana")
        try await eventually("the handle step") { if case .needsHandle = await first.probe.account { true } else { false } }
        try await first.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: nil))
        try await first.engine.setHandle("ana")
        try await eventually("ready") { await first.probe.account.isReady }
        await first.probe.stop()

        let keys = InMemorySecretStore()
        let phone = await device(keys)
        try await phone.engine.signInForDevelopment(name: "ana")
        try await eventually("the choice") { await phone.probe.setupStep == .keyMissing }
        try await phone.engine.replaceAccountKey()
        try await eventually("ready") { await phone.probe.account.isReady }
        #expect(await phone.probe.profileWhenReady == MessagesProfile(needsName: true))
        try await phone.engine.setProfile(MessagesProfile(name: "Ana B", photoJPEG: nil))
        try await eventually("the new name") { await phone.probe.profile == MessagesProfile(name: "Ana B") }
        #expect(await server.profiles["ana"]?.revision == 2)
        let account = await phone.accountID
        let key = try accountKey(keys, account)
        #expect(try await stored("ana", key: key, account: account)?.name == "Ana B")

        // That key's next install restores the new name and asks nothing.
        try keys.deleteDeviceItems()
        let later = await device(keys)
        try await signIn(later, name: "ana")
        #expect(await later.probe.profileWhenReady == MessagesProfile(name: "Ana B"))
    }

    /// Not Now on the name step: not asked again on this device, and nothing written.
    @Test func declinedIsNotAskedAgain() async throws {
        let first = await device()
        try await first.signUp(name: "ana", handle: "ana")
        await first.probe.stop()
        let phone = await device()
        try await phone.engine.signInForDevelopment(name: "ana")
        try await eventually("the choice") { await phone.probe.setupStep == .keyMissing }
        try await phone.engine.replaceAccountKey()
        try await eventually("ready") { await phone.probe.account.isReady }
        #expect(await phone.probe.profile.needsName)
        await phone.engine.declineProfileName()
        try await eventually("declined") { await phone.probe.profile.needsName == false }
        await phone.engine.setActive(true)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await phone.probe.profile.needsName == false)
        #expect(await server.profiles["ana"]?.revision == 1)
        await phone.engine.setActive(false)
    }

    /// A save the server did not take is written at the next start; a revision conflict reads
    /// again and the person's save wins.
    @Test func aSaveWaitsForTheServer_andWinsAConflict() async throws {
        let ana = await device()
        try await ana.signUp(name: "ana", handle: "ana")
        // Closed first: sign-up starts the loops, and their connect syncs the account's data
        // (`syncAccountData`) on a task of its own. Open, that sync could take the failure below
        // or write the save before the check that it waits, whenever a loaded Mac runs it late.
        try await ana.engine.closeForTest()
        await server.fail("/account/profile", times: 1)
        try await ana.engine.setProfile(MessagesProfile(name: "Offline Ana", photoJPEG: nil))
        #expect(await server.profiles["ana"]?.revision == 1)
        await ana.engine.setActive(true)
        try await eventually("written at the next start") { await server.profiles["ana"]?.revision == 2 }
        // Closed, with the start's own sync ended: a sync still under way could take the refusal
        // below, or write the profile beside the save.
        try await ana.engine.closeForTest()

        await server.refuse("PUT /v1/account/profile", times: 1, status: 409, code: "revision_conflict")
        try await ana.engine.setProfile(MessagesProfile(name: "Ana Again", photoJPEG: nil))
        #expect(await server.profiles["ana"]?.revision == 3)
        let account = await ana.accountID
        let key = try accountKey(ana.secrets, account)
        #expect(try await stored("ana", key: key, account: account)?.name == "Ana Again")
    }

    /// A save made while enrollment waits on the network is not lost when enrollment finishes
    /// (Codex round 1: enrollment wrote back a session snapshot from before its requests).
    @Test func aSaveDuringEnrollmentSurvivesIt() async throws {
        let gate = GatedTransport(server, holding: "GET /v1/accounts/")
        let ana = await TestDevice.make(transport: gate, baseURL: Self.base, secret: "x")
        try await ana.engine.signInForDevelopment(name: "ana")
        try await eventually("the handle step") { if case .needsHandle = await ana.probe.account { true } else { false } }
        await gate.hold()
        async let handle: Void = ana.engine.setHandle("ana")
        try await eventually("enrollment waiting") { await gate.waiting }
        try await ana.engine.setProfile(MessagesProfile(name: "Mid Enroll", photoJPEG: nil))
        await gate.release()
        try await handle
        try await eventually("ready") { await ana.probe.account.isReady }
        #expect(await ana.engine.currentProfile.name == "Mid Enroll")
        let account = await ana.accountID
        #expect(try await stored("ana", key: try accountKey(ana.secrets, account), account: account)?.name == "Mid Enroll")
    }

    /// Sign-out keeps nothing of the profile on the device.
    @Test func signOutForgetsTheLocalCopy() async throws {
        let ana = await device()
        try await ana.signUp(name: "ana", handle: "ana")
        try await ana.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: Data([1, 2, 3])))
        try await ana.engine.signOut()
        try await eventually("cleared") { await ana.probe.profile == MessagesProfile() }
        #expect(await ana.engine.currentProfile == MessagesProfile())
    }
}

/// Holds requests whose method and path contain a key until released, to suspend the engine
/// in the middle of an operation.
actor GatedTransport: MessagesTransport {
    let inner: FakeServer
    let key: String
    private var held = false
    private var gate: CheckedContinuation<Void, Never>?
    private(set) var waiting = false

    init(_ inner: FakeServer, holding key: String) {
        self.inner = inner
        self.key = key
    }

    func hold() { held = true }

    func release() {
        held = false
        gate?.resume()
        gate = nil
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if held, "\(request.httpMethod ?? "GET") \(request.url?.path ?? "")".contains(key) {
            waiting = true
            await withCheckedContinuation { gate = $0 }
            waiting = false
        }
        return try await inner.data(for: request)
    }

    func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
        try await inner.stream(for: request)
    }
}
