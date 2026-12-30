import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// A phone that signs in without the account key: the short wait, the ask that stays and keeps
/// looking, and Start Fresh.
@Suite(.serialized) struct NewDeviceKeyTests {
    static let base = Pair.base

    private func account(_ d: TestDevice) async throws -> ID16 { try #require(ID16(uuidString: await d.accountID)) }

    private func stop(_ devices: TestDevice...) async {
        for d in devices {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    private func ana(on server: FakeServer, cloud: InMemorySecretStore) async throws -> TestDevice {
        let first = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", cloud: cloud)
        try await first.signUp(name: "ana", handle: "ana")
        await first.engine.setActive(true)
        return first
    }

    private func asked(on server: FakeServer, cloud: InMemorySecretStore, directory: URL? = nil) async throws -> TestDevice {
        let phone = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", directory: directory, cloud: cloud)
        try await phone.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask") { await phone.probe.setupStep == .keyMissing }
        return phone
    }

    // MARK: The ask

    @Test func theAskComesAfterTheShortWait() async throws {
        #expect(FixedChoices.messagesAccountKeyWait <= 10)
        let server = FakeServer()
        let first = try await ana(on: server, cloud: InMemorySecretStore())
        let phone = try await asked(on: server, cloud: InMemorySecretStore())
        #expect(await phone.probe.setupSteps.contains(.waitingForKey))
        #expect(await server.count("/v1/account/identity/replace") == 0)
        await stop(first, phone)
    }

    /// A slow iCloud Keychain: the phone enrolls as an ordinary new device, and nothing is
    /// replaced.
    @Test func aKeyThatComesAfterTheAskFinishesSetupByItself() async throws {
        let server = FakeServer()
        let cloud = InMemorySecretStore()
        let first = try await ana(on: server, cloud: cloud)
        let id = try await account(first)
        let key = try #require(try cloud.accountKey(id))

        let late = InMemorySecretStore()
        let phone = try await asked(on: server, cloud: late)
        try late.store(key, account: id)
        try await eventually("ready by itself") { await phone.probe.account.isReady }
        #expect(await server.count("/v1/account/identity/replace") == 0)
        #expect(await server.exact("POST /v1/devices") == 1)
        #expect(await first.probe.account.isReady)
        let keyAsked = await phone.engine.session?.keyAsked
        #expect(keyAsked == nil)
        await stop(first, phone)
    }

    /// No spinner takes it away, and the wait does not run again.
    @Test func theAskStaysWhenPlainReturns() async throws {
        let server = FakeServer()
        let first = try await ana(on: server, cloud: InMemorySecretStore())
        let phone = try await asked(on: server, cloud: InMemorySecretStore())
        let before = await phone.probe.setupSteps
        await phone.engine.setActive(false)
        await phone.engine.setActive(true)
        await phone.engine.setActive(false)
        await phone.engine.setActive(true)
        #expect(await phone.probe.setupStep == .keyMissing)
        #expect(await phone.probe.setupSteps == before)
        await stop(first, phone)
    }

    @Test func theAskIsThereAgainAfterARelaunch() async throws {
        let server = FakeServer()
        let first = try await ana(on: server, cloud: InMemorySecretStore())
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-ndk-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let secrets = InMemorySecretStore(), cloud = InMemorySecretStore()
        let phone = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: directory, cloud: cloud)
        try await phone.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask") { await phone.probe.setupStep == .keyMissing }
        await stop(phone)

        let again = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: directory, cloud: cloud)
        try await eventually("booted") { await again.probe.account != .loading }
        #expect(await again.probe.setupStep == .keyMissing)
        #expect(await again.probe.setupSteps == [.keyMissing])
        await again.engine.setActive(true)
        #expect(await again.probe.setupSteps == [.keyMissing])

        try await again.engine.replaceAccountKey()
        try await eventually("ready") { await again.probe.account.isReady }
        let keyAsked = await again.engine.session?.keyAsked
        #expect(keyAsked == nil)
        await stop(first, again)
    }

    /// The real key in iCloud is never touched by the failed try.
    @Test func startFreshOfflineKeepsTheChoice() async throws {
        let server = FakeServer()
        let cloud = InMemorySecretStore()
        let first = try await ana(on: server, cloud: cloud)
        let id = try await account(first)
        let original = try #require(try cloud.accountKey(id)).publicKey
        let other = InMemorySecretStore()
        let phone = try await asked(on: server, cloud: other)

        await server.fail("/v1/account/identity/replace", times: 1)
        await #expect(throws: (any Error).self) { try await phone.engine.replaceAccountKey() }
        // The engine puts the choice back before the try throws. The probe hears it in its own
        // task, so on a loaded Mac it can show the try's .publishing for a moment.
        #expect(await phone.engine.setupStep == .keyMissing)
        try await eventually("the choice is back") { await Array(phone.probe.setupSteps.suffix(2)) == [.publishing, .keyMissing] }
        #expect(try other.accountKey(id) == nil)
        #expect(try cloud.accountKey(id)?.publicKey == original)

        try await phone.engine.replaceAccountKey()
        try await eventually("ready") { await phone.probe.account.isReady }
        await stop(first, phone)
    }

    @Test func setupTriesAgainWhenTheServerWasOutOfReach() async throws {
        let server = FakeServer()
        let first = try await ana(on: server, cloud: InMemorySecretStore())
        await first.engine.setActive(false)
        let phone = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", cloud: InMemorySecretStore(), enrollRetry: 0.1)
        await server.fail("/devices", times: 2)
        try await phone.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask, by itself") { await phone.probe.setupStep == .keyMissing }
        await stop(first, phone)
    }

    // MARK: Start Fresh

    @Test func startFreshKeepsFriendsAndGroupsAndDropsEarlierMessages() async throws {
        let pair = try await Pair.make()
        let ben = await pair.ben.accountID
        _ = await pair.ana.send("before", in: pair.conversation)
        try await eventually("Ben has it") { await pair.ben.texts(in: pair.conversation) == ["before"] }
        let group = try await pair.ana.engine.createGroup(name: "Trip", memberAccountIDs: [ben])
        _ = await pair.ana.send("packing", in: group)
        try await eventually("Ben has the group") { await pair.ben.said(in: group) == ["packing"] }

        let phone = try await pair.replaceKey(of: "ana")
        try await eventually("the friend and the group are listed") {
            let ids = Set(await phone.probe.conversations.map(\.id))
            return ids.contains(pair.conversation) && ids.contains(group)
        }
        #expect(await phone.texts(in: pair.conversation).isEmpty)
        #expect(await phone.said(in: group).isEmpty)

        _ = await phone.send("new phone", in: pair.conversation)
        try await eventually("Ben has the new phone's message") { await pair.ben.texts(in: pair.conversation).contains("new phone") }
        _ = await pair.ben.send("welcome", in: group)
        try await eventually("the group reaches the new phone") { await phone.said(in: group).contains("welcome") }
        await phone.engine.setActive(false)
        await pair.stop()
    }

    /// Nothing is replaced until it chooses.
    @Test func theOldPhoneIsToldAndAskedTheSameWay() async throws {
        let pair = try await Pair.make()
        _ = await pair.ana.send("before", in: pair.conversation)
        try await eventually("sent") { await pair.ben.texts(in: pair.conversation) == ["before"] }
        let phone = try await pair.replaceKey(of: "ana")
        try await eventually("the old phone is told") { await pair.ana.probe.sessionEnd == .replaced }
        #expect(await pair.ana.probe.account == .signInAgain)
        #expect(await pair.ana.texts(in: pair.conversation) == ["before"])

        let replaced = await pair.server.count("/v1/account/identity/replace")
        try await pair.ana.engine.signInForDevelopment(name: "ana")
        try await eventually("the old phone is asked") { await pair.ana.probe.setupStep == .keyMissing }
        #expect(await pair.server.count("/v1/account/identity/replace") == replaced)
        #expect(await phone.probe.account.isReady)
        await phone.engine.setActive(false)
        await pair.stop()
    }

    /// The sign-in is the emailed code alone. Nothing of a friend who verified Ana goes to the new
    /// key, and what the new key sends is held, until they accept.
    @Test func someoneWithOnlyTheSignInDoesNotMoveAVerifiedFriend() async throws {
        let pair = try await Pair.make()
        let anaAccount = try await account(pair.ana)
        _ = await pair.ana.send("secret", in: pair.conversation)
        try await eventually("Ben has it") { await pair.ben.texts(in: pair.conversation) == ["secret"] }
        let anaKey = try #require(try pair.ana.secrets.accountKey(anaAccount)).publicKey
        let scan = try await pair.ben.engine.check(handle: "ana", k: SafetyNumber.codeFingerprint(accountKey: anaKey), scanned: true)
        _ = try await pair.ben.engine.add(scan, n: nil)
        try await eventually("verified") { await pair.ben.engine.accountTrust(anaAccount)?.verified == true }

        let intruder = try await pair.replaceKey(of: "ana")
        #expect(await intruder.texts(in: pair.conversation).isEmpty)
        try await eventually("Ana's phone is told") { await pair.ana.probe.sessionEnd == .replaced }

        _ = await intruder.send("it's me", in: pair.conversation)
        try await eventually("Ben holds the change") { await pair.ben.engine.pin(of: anaAccount)?.state == .changed }
        #expect(!(await pair.ben.texts(in: pair.conversation).contains("it's me")))
        _ = await pair.ben.send("for Ana only", in: pair.conversation)
        try await eventually("held back") { await pair.ben.item("for Ana only", in: pair.conversation) != nil }
        try? await Task.sleep(for: .milliseconds(300))
        #expect(!(await intruder.texts(in: pair.conversation).contains("for Ana only")))
        await intruder.engine.setActive(false)
        await pair.stop()
    }
}
