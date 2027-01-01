import BrowserCore
import CryptoKit
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Synchronization
import Testing
#if os(iOS)
import UserNotifications
#endif

/// The account and device lifecycle: a phone without the account key, session-end reasons, offline
/// sign-out, pending prekeys, list clean-up and "Sign in again".
@Suite(.serialized) struct AccountLifecycleTests {
    let server = FakeServer()
    static let base = URL(string: "https://fake.invalid")!

    private func device(cloud: InMemorySecretStore, secrets: InMemorySecretStore = InMemorySecretStore(), keyWait: TimeInterval = 0.4) async -> TestDevice {
        await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets, cloud: cloud, keyWait: keyWait)
    }

    /// Sign Out, and the server side that follows the erase in the background.
    private func signOut(_ device: TestDevice) async {
        do { try await device.engine.signOut() } catch { Issue.record(error) }
        await device.engine.leavingTask?.value
    }

    private func accountKey(_ cloud: InMemorySecretStore, _ device: TestDevice) async throws -> Bytes32? {
        let id = try #require(ID16(uuidString: await device.accountID))
        return try cloud.accountKey(id)?.publicKey
    }

    // MARK: B3

    /// A refused replacement (no fresh sign-in) leaves the real key in iCloud untouched; the
    /// accepted one writes it, and the first phone is told why it was signed out.
    @Test func aPhoneWithoutTheKeyWaitsAsksAndReplacesOnlyWhenTaken() async throws {
        let annaCloud = InMemorySecretStore()
        let first = await device(cloud: annaCloud)
        try await first.signUp(name: "ana", handle: "ana")
        await first.engine.setActive(true)
        let original = try await accountKey(annaCloud, first)

        // Its own, empty, cloud: iCloud Keychain has not synced yet.
        let newCloud = InMemorySecretStore()
        let phone = await device(cloud: newCloud)
        try await phone.engine.signInForDevelopment(name: "ana")
        try await eventually("the choice") { await phone.probe.setupStep == .keyMissing }
        #expect(await phone.probe.setupSteps.contains(.waitingForKey))
        let state = await phone.probe.account
        if case .settingUp = state {} else { Issue.record("not setting up: \(state)") }
        #expect(await server.count("/v1/account/identity/replace") == 0)

        await server.refuse("POST /v1/account/identity/replace", times: 1, status: 403, code: "reauth_required")
        await #expect(throws: MessagesError.reauthRequired) { try await phone.engine.replaceAccountKey() }
        let account = try #require(ID16(uuidString: await phone.accountID))
        #expect(try newCloud.accountKey(account) == nil)
        try await eventually("the choice again") { await phone.probe.setupStep == .keyMissing }

        try await phone.engine.replaceAccountKey()
        try await eventually("ready") { await phone.probe.account.isReady }
        let replaced = try #require(try newCloud.accountKey(account)?.publicKey)
        #expect(replaced != original)
        #expect(try phone.secrets.read(.pendingAccountKey(account)) == nil)

        await first.engine.setActive(false)
        await first.engine.setActive(true)
        try await eventually("the first phone knows") { await first.probe.sessionEnd == .replaced }
        #expect(await first.probe.account == .signInAgain)
        await phone.engine.setActive(false)
    }

    @Test func theKeyArrivingDuringTheWaitEnrollsNormally() async throws {
        let cloud = InMemorySecretStore()
        let first = await device(cloud: cloud)
        try await first.signUp(name: "ana", handle: "ana")
        let account = try #require(ID16(uuidString: await first.accountID))
        let key = try #require(try cloud.accountKey(account))

        let late = InMemorySecretStore()
        let phone = await device(cloud: late, keyWait: 30)
        let signIn = Task { try await phone.engine.signInForDevelopment(name: "ana") }
        try await eventually("waiting") { await phone.probe.setupStep == .waitingForKey }
        try late.store(key, account: account)
        try await signIn.value
        try await eventually("ready") { await phone.probe.account.isReady }
        #expect(await server.count("/v1/account/identity/replace") == 0)
        #expect(await server.exact("POST /v1/devices") == 1)
        #expect(!(await phone.probe.setupSteps.contains(.keyMissing)))
    }

    @Test func signOutDuringSetupStaysSignedOut() async throws {
        let cloud = InMemorySecretStore()
        let first = await device(cloud: cloud)
        try await first.signUp(name: "ana", handle: "ana")

        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-lifecycle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let phone = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", directory: directory, cloud: InMemorySecretStore(), keyWait: 30
        )
        let signIn = Task { try? await phone.engine.signInForDevelopment(name: "ana") }
        try await eventually("waiting") { await phone.probe.setupStep == .waitingForKey }
        try await phone.engine.signOut()
        await signIn.value
        try await Task.sleep(for: .milliseconds(200))
        #expect(await phone.probe.account == .signedOut)
        #expect(await phone.engine.session == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "session.json").path))
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "messages.sqlite").path))
    }

    @Test func oneEnrollmentAtATime() async throws {
        let phone = await device(cloud: InMemorySecretStore())
        try await phone.engine.signInForDevelopment(name: "ana")
        try await eventually("the handle step") { if case .needsHandle = await phone.probe.account { true } else { false } }
        await phone.engine.setActive(true)
        try await phone.engine.setHandle("ana")
        async let a: Void = phone.engine.resume()
        async let b: Void = phone.engine.resume()
        _ = await (a, b)
        try await eventually("ready") { await phone.probe.account.isReady }
        #expect(await server.exact("POST /v1/account/identity") == 1)
        await phone.engine.setActive(false)
    }

    @Test func replaceKeyHelperReachesTheFriend() async throws {
        let pair = try await Pair.make()
        let ana = await pair.ana.accountID
        let phone = try await pair.replaceKey(of: "ana")
        #expect(await phone.accountID == ana)
        try await eventually("Ana's old phone is told") { await pair.ana.probe.sessionEnd == .replaced }
        await phone.engine.setActive(false)
        await pair.stop()
    }

    // MARK: M14

    @Test func deleteReachesTheOtherPhone() async throws {
        let cloud = InMemorySecretStore()
        let first = await device(cloud: cloud)
        try await first.signUp(name: "ana", handle: "ana")
        let second = await device(cloud: cloud)
        try await second.engine.signInForDevelopment(name: "ana")
        try await eventually("second ready") { await second.probe.account.isReady }
        await first.engine.setActive(true)

        try await second.engine.deleteAccount()
        await first.engine.setActive(false)
        await first.engine.setActive(true)
        try await eventually("erased") { await first.probe.account == .signedOut }
        #expect(await first.probe.sessionEnd == .accountDeleted)
        #expect(await first.engine.store == nil)
        #expect(try first.secrets.read(.deviceKey) == nil)
        await first.engine.setActive(false)
    }

    // MARK: M15

    /// The data goes at once, the token waits alone, and the next start removes the push token and
    /// ends the session on the server.
    @Test func offlineSignOutRetriesUntilConfirmed() async throws {
        let phone = await device(cloud: InMemorySecretStore())
        try await phone.signUp(name: "ana", handle: "ana")
        // Three times: the next account's enrollment and its Sign Out each try this one again.
        await server.fail("/v1/devices/me/push", times: 3)
        await signOut(phone)
        try await eventually("signed out") { await phone.probe.account == .signedOut }
        let ids = try await phone.engine.readPendingSignOutIDs()
        #expect(ids.count == 1)
        let id = try #require(ids.first)
        #expect(try phone.secrets.read(.signOutToken(id)) != nil)
        #expect(await server.count("/v1/auth/sign-out") == 0)

        try await phone.signUp(name: "zoe", handle: "zoe")
        await signOut(phone)
        #expect(try phone.secrets.read(.signOutToken(id)) != nil)

        await phone.engine.setActive(true)
        try await eventually("confirmed") {
            let pending = try? await phone.engine.readPendingSignOutIDs()
            return pending?.isEmpty == true
        }
        #expect(try phone.secrets.read(.signOutToken(id)) == nil)
        #expect(await server.count("DELETE /v1/devices/me/push") == 5)
        #expect(await server.count("POST /v1/auth/sign-out") == 2)
        await phone.engine.setActive(false)
    }

    // MARK: M12

    /// A device that holds the key and is not the last removes itself at Sign Out; the next
    /// enrollment drops entries that signed out without it.
    @Test func deadEntriesDoNotPileUp() async throws {
        let cloud = InMemorySecretStore()
        let first = await device(cloud: cloud)
        try await first.signUp(name: "ana", handle: "ana")
        let second = await device(cloud: cloud)
        try await second.engine.signInForDevelopment(name: "ana")
        try await eventually("second ready") { await second.probe.account.isReady }
        #expect(await server.devicesOf("ana").count == 2)

        let secondDevice = try #require(await second.engine.own?.device)
        await signOut(second)
        #expect(!(await server.devicesOf("ana").contains(secondDevice)))

        // A list is never empty, so the last device's entry stays...
        let firstDevice = try #require(await first.engine.own?.device)
        await signOut(first)
        #expect(await server.devicesOf("ana").contains(firstDevice))
        // ...until the next enrollment, which drops it.
        let third = await device(cloud: cloud)
        try await third.engine.signInForDevelopment(name: "ana")
        try await eventually("third ready") { await third.probe.account.isReady }
        let devices = await server.devicesOf("ana")
        #expect(!devices.contains(firstDevice))
        #expect(devices.count == 1)
    }

    // MARK: M13

    /// The server would refuse new keys as overlapping. Orphaned private prekeys are deleted.
    @Test func lostPrekeyAnswerRetriesTheSameKeys() async throws {
        let pair = try await Pair.make(activate: false)
        let ana = pair.ana
        // Each loop's start-up upkeep must be done before the clock jumps, or a late one counts as
        // an upload here.
        try await eventually("both phones started") {
            let a = await ana.probe.connection, b = await pair.ben.probe.connection
            return a == .connected && b == .connected
        }
        // So are the first questions for long keeping.
        try await eventually("the connects' work is done") {
            let a = await ana.engine.connectWorks, b = await pair.ben.engine.connectWorks
            return a == 0 && b == 0
        }
        let before = await pair.server.count("/v1/devices/me/prekeys")
        let orphan = PrekeyPrivate()
        try ana.secrets.store(orphan)
        // Eight days on: one window is due.
        pair.clock.advance(8 * 86_400)
        await pair.server.loseAnswer("/v1/devices/me/prekeys", times: 1)
        await ana.engine.maintainPrekeys()
        let pending = try await pendingPrekeys(ana)
        #expect(pending >= 1)
        await ana.engine.maintainPrekeys()
        #expect(try await pendingPrekeys(ana) == 0)
        #expect(await pair.server.count("/v1/devices/me/prekeys") == before + 2)
        #expect(try ana.secrets.read(.prekey(orphan.prekeyID)) == nil)
        await ana.engine.maintainPrekeys()
        #expect(await pair.server.count("/v1/devices/me/prekeys") == before + 2)
        await pair.stop()
    }

    private func pendingPrekeys(_ d: TestDevice) async throws -> Int {
        let store = try #require(await d.engine.store)
        let n: Int? = try await store.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM own_prekey WHERE state = 3") }
        return n ?? 0
    }

    // MARK: M10

    @Test func signInAgainAsAnotherAccountAsksFirst() async throws {
        let pair = try await Pair.make(activate: false)
        let ana = pair.ana
        _ = await ana.send("kept", in: pair.conversation)
        try await eventually("sent") { await ana.item("kept", in: pair.conversation)?.delivery ?? .sending >= .sent }
        await ana.engine.handleSessionError(APIError.http(status: 401, code: "session_invalid", body: Data(), retryAfter: nil))
        try await eventually("sign in again") { await ana.probe.account == .signInAgain }

        await #expect(throws: MessagesError.differentAccount) { try await ana.engine.signInForDevelopment(name: "zoe") }
        #expect(await ana.texts(in: pair.conversation) == ["kept"])
        await ana.engine.cancelAccountSwitch()
        #expect(await ana.texts(in: pair.conversation) == ["kept"])

        await #expect(throws: MessagesError.differentAccount) { try await ana.engine.signInForDevelopment(name: "zoe") }
        try await ana.engine.confirmAccountSwitch()
        try await eventually("the other account") { if case .needsHandle = await ana.probe.account { true } else { false } }
        #expect(await ana.engine.store == nil)
        await pair.stop()
    }

    // MARK: Account minors

    @Test func updateRequiredSticks() async throws {
        let pair = try await Pair.make(activate: false)
        let ana = pair.ana
        await ana.engine.handleSessionError(APIError.http(status: 426, code: "upgrade_required", body: Data(), retryAfter: nil))
        await ana.engine.emitAccount()
        await ana.engine.setActive(true)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await ana.probe.account == .updateRequired)
        await pair.stop()
    }

    /// It shows as a ban, not "Sign in again"; an unban is noticed at the next activation.
    @Test func banOnTheStreamAndUnban() async throws {
        let pair = try await Pair.make()
        await pair.server.ban("ana", rule: 3)
        await pair.server.endStreams(with: "revoked")
        try await eventually("banned") { await pair.ana.probe.account == .banned }
        await pair.server.unban("ana")
        await pair.ana.engine.setActive(false)
        await pair.ana.engine.setActive(true)
        try await eventually("back") { await pair.ana.probe.account.isReady }
        await pair.stop()
    }

    /// The person signs out before the ban status answers: the answer is no longer about this
    /// device's session.
    @Test func aBanStatusAnsweredAfterSignOutChangesNothing() async throws {
        let pair = try await Pair.make()
        await pair.server.ban("ana", rule: 3)
        await pair.server.endStreams(with: "revoked")
        try await eventually("banned") { await pair.ana.probe.account == .banned }
        await pair.server.unban("ana")
        await pair.server.hold("/v1/account/status")
        let asking = Task { try await pair.ana.engine.banRule() }
        try await eventually("asked") { await pair.server.waitingCount("/v1/account/status") >= 1 }
        // The server hears the sign-out only after the status answers, so that answer is a good one
        // ("active") for a session this device no longer holds.
        await pair.server.hold("/v1/auth/sign-out")
        let leaving = Task { try await pair.ana.engine.signOut() }
        try await eventually("signed out") { await pair.ana.probe.account == .signedOut }
        await pair.server.release("/v1/account/status")
        await #expect(throws: MessagesError.notSignedIn) { try await asking.value }
        #expect(await pair.ana.probe.account == .signedOut)
        await pair.server.release("/v1/auth/sign-out")
        try await leaving.value
        await pair.stop()
    }

    /// Of two asks at once, the older one's answer ("banned") arrives after the newer one's
    /// ("active") and says nothing.
    @Test func anOvertakenBanStatusNeverBansAgain() async throws {
        // Ana's ban shows only in the status answer, and she is closed, so nothing but this test
        // asks for the status and the one answer held is `older`'s.
        let pair = try await Pair.make(activate: false)
        try await pair.ana.engine.closeForTest()
        try await pair.ben.engine.closeForTest()
        await pair.server.banShowsOnlyInStatus("ana")
        let path = "/v1/account/status"
        let asked = await pair.server.count(path)
        await pair.server.ban("ana", rule: 3)
        #expect(try await pair.ana.engine.banRule() == 3)
        await pair.server.holdAnswers(path, of: "ana", true)
        let older = Task { try await pair.ana.engine.banRule() }
        do {
            try await eventually("older answered, held") { await pair.server.answersWaiting(path) == 1 }
            await pair.server.holdAnswers(path, of: "ana", false)
            await pair.server.unban("ana")
            #expect(try await pair.ana.engine.banRule() == nil)
            #expect(await pair.ana.engine.accountState.isReady)
            await pair.server.releaseAnswers(path)
            _ = try await older.value
            #expect(await pair.ana.engine.accountState.isReady, "the older answer banned the account again")
            let bannedAfter = await pair.ana.engine.session?.banned
            #expect(bannedAfter != true)
            #expect(await pair.server.count(path) - asked == 3, "a status ask that is not this test's")
        } catch {
            await Self.letGo(path, older, pair)
            throw error
        }
        await pair.stop()
    }

    /// The server refuses the status call itself as banned: the rule is asked once more, never
    /// without end.
    @Test func aStatusCallRefusedAsBannedIsNotAskedWithoutEnd() async throws {
        let pair = try await Pair.make(activate: false)
        try await pair.ana.engine.closeForTest() // every status ask is this test's
        try await pair.ben.engine.closeForTest()
        let path = "/v1/account/status"
        await pair.server.ban("ana", rule: 3)
        await pair.server.statusRefusesTheBan("ana")
        let asked = await pair.server.count(path)
        await #expect(throws: (any Error).self) { try await pair.ana.engine.banRule() }
        let bannedAfter = await pair.ana.engine.session?.banned
        #expect(bannedAfter == true)
        try await Self.waitForQuiet()
        #expect(await pair.server.count(path) - asked == 1)
        await pair.stop()
    }

    @Test func aRevokedStreamRefusedAsBannedAsksNoRule() async throws {
        let pair = try await Pair.make(activate: false)
        try await pair.ana.engine.closeForTest() // every status ask is this test's
        try await pair.ben.engine.closeForTest()
        let path = "/v1/account/status"
        await pair.server.ban("ana", rule: 3)
        await pair.server.statusRefusesTheBan("ana")
        let asked = await pair.server.count(path)
        await pair.ana.engine.resolveRevocation(trigger: .revokedStream)
        let bannedAfter = await pair.ana.engine.session?.banned
        #expect(bannedAfter == true)
        try await Self.waitForQuiet()
        #expect(await pair.server.count(path) - asked == 1)
        await pair.stop()
    }

    /// The newer ask fails (offline): the older one's answer still applies.
    @Test func anOlderStatusAnswerAppliesWhenTheNewerAskFails() async throws {
        let pair = try await Pair.make(activate: false)
        try await pair.ana.engine.closeForTest() // as above: every status ask is this test's
        try await pair.ben.engine.closeForTest()
        await pair.server.banShowsOnlyInStatus("ana")
        let path = "/v1/account/status"
        let asked = await pair.server.count(path)
        await pair.server.ban("ana", rule: 3)
        #expect(try await pair.ana.engine.banRule() == 3)
        await pair.server.unban("ana")
        await pair.server.holdAnswers(path, of: "ana", true)
        let older = Task { try await pair.ana.engine.banRule() }
        do {
            try await eventually("older answered, held") { await pair.server.answersWaiting(path) == 1 }
            await pair.server.holdAnswers(path, of: "ana", false)
            await pair.server.fail(path, times: 1, of: "ana")
            await #expect(throws: (any Error).self, "the newer ask fails") { try await pair.ana.engine.banRule() }
            let bannedBefore = await pair.ana.engine.session?.banned
            #expect(bannedBefore == true, "nothing applied yet")
            await pair.server.releaseAnswers(path)
            _ = try await older.value
            #expect(await pair.ana.engine.accountState.isReady)
            let bannedAfter = await pair.ana.engine.session?.banned
            #expect(bannedAfter == false)
            #expect(await pair.server.count(path) - asked == 3, "a status ask that is not this test's")
        } catch {
            await Self.letGo(path, older, pair)
            throw error
        }
        await pair.stop()
    }

    /// So a failed test does not leave held answers behind.
    private static func letGo(_ path: String, _ task: Task<Int?, any Error>, _ pair: Pair) async {
        await pair.server.holdAnswers(path, of: "ana", false)
        await pair.server.releaseAnswers(path)
        _ = try? await task.value
        await pair.stop()
    }

    /// Long enough to prove that no further status call goes out.
    private static func waitForQuiet() async throws {
        for _ in 0..<200 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(300)) // proves nothing more arrives
    }

    @Test func aLateErrorForAnOldTokenIsIgnored() async throws {
        let pair = try await Pair.make(activate: false)
        let ana = pair.ana
        await ana.engine.handleSessionError(
            APIError.http(status: 401, code: "session_invalid", body: Data(), retryAfter: nil), token: "an-old-token"
        )
        #expect(await ana.engine.token != nil)
        #expect(await ana.engine.accountState.isReady)
        await pair.stop()
    }

    // MARK: Round 2, package 7

    /// It learns of the deletion at its next start and erases everything it held, the readable
    /// history too.
    @Test func deletionReachesAPhoneThatShowsSignInAgain() async throws {
        let cloud = InMemorySecretStore()
        let first = await device(cloud: cloud)
        try await first.signUp(name: "ana", handle: "ana")
        let phone = try await Pair.replaceKey(of: "ana", on: server)
        await first.engine.setActive(true)
        try await eventually("the first phone knows why") { await first.probe.sessionEnd == .replaced }
        #expect(await first.probe.account == .signInAgain)
        #expect(await first.engine.store != nil)
        #expect(try first.secrets.read(.endedSession) != nil)

        try await phone.engine.deleteAccount()
        await first.engine.setActive(false)
        await first.engine.setActive(true)
        try await eventually("erased") { await first.probe.account == .signedOut }
        #expect(await first.probe.sessionEnd == .accountDeleted)
        #expect(await first.engine.store == nil)
        #expect(try first.secrets.read(.deviceKey) == nil)
        #expect(try first.secrets.read(.endedSession) == nil)
        await first.engine.setActive(false)
        await phone.engine.setActive(false)
    }

    @Test func signingInAgainDropsTheCheckCredential() async throws {
        let first = await device(cloud: InMemorySecretStore())
        try await first.signUp(name: "ana", handle: "ana")
        let phone = try await Pair.replaceKey(of: "ana", on: server)
        await first.engine.setActive(true)
        try await eventually("Sign in again") { await first.probe.account == .signInAgain }
        try await first.engine.signInForDevelopment(name: "ana")
        #expect(try first.secrets.read(.endedSession) == nil)
        await first.engine.setActive(false)
        await phone.engine.setActive(false)
    }

    /// With the server not answering, the phone is already signed out, and the sign-out finishes in
    /// the background.
    @Test func signOutErasesFirst() async throws {
        let phone = await device(cloud: InMemorySecretStore())
        try await phone.signUp(name: "ana", handle: "ana")
        await server.hold("/v1/devices/me/push")
        let leaving = Task { do { try await phone.engine.signOut() } catch { Issue.record(error) } }
        let erasedFirst = (try? await eventually("erased while the server waits", seconds: 3) { await phone.probe.account == .signedOut }) != nil
        #expect(erasedFirst)
        #expect(await phone.engine.store == nil)
        let pendingBeforeRelease = try await phone.engine.readPendingSignOutIDs()
        #expect(pendingBeforeRelease.count == 1)
        await server.release("/v1/devices/me/push")
        await leaving.value
        await phone.engine.leavingTask?.value
        let pendingAfterRelease = try await phone.engine.readPendingSignOutIDs()
        #expect(pendingAfterRelease.isEmpty)
        #expect(await server.exact("POST /v1/auth/sign-out") == 1)
    }

    /// A crash after Sign Out kept its token but before the erase.
    @Test func aSignOutCutShortFinishesAtTheNextStart() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-lifecycle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let before = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: directory, cloud: cloud)
        try await before.signUp(name: "ana", handle: "ana")
        let raw = try #require(try secrets.read(.session))
        let id = try #require(PendingSignOuts.id(of: raw))
        // The crash ends its work too: none of it reaches the folder after this.
        try await before.engine.closeForTest()
        try secrets.write(.signOutToken(id), raw)
        try PendingSignOuts.write([id], in: directory)

        let after = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: directory, cloud: cloud)
        await after.engine.setActive(true)
        try await eventually("signed out") { await after.probe.account == .signedOut }
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "messages.sqlite").path))
        try await eventually("the server heard") {
            let pending = try? await after.engine.readPendingSignOutIDs()
            return pending?.isEmpty == true
        }
        #expect(await server.exact("POST /v1/auth/sign-out") == 1)
        await after.engine.setActive(false)
    }

    /// A crash after `.keepPending`, then a vault failure that stops boot's recovery. Once the
    /// fault clears, the local erase runs before the pending item is dropped.
    @Test func aSignOutCutShortSurvivesFailedBootRecoveryAndErasesBeforeDroppingPending() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-lifecycle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let before = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: directory, cloud: cloud)
        try await before.signUp(name: "ana", handle: "ana")
        let sessionFile = directory.appending(path: "session.json")
        let storeFile = directory.appending(path: "messages.sqlite")
        #expect(FileManager.default.fileExists(atPath: sessionFile.path))
        #expect(FileManager.default.fileExists(atPath: storeFile.path))

        let raw = try #require(try secrets.read(.session))
        let id = try #require(PendingSignOuts.id(of: raw))
        try secrets.write(.signOutToken(id), raw)
        try PendingSignOuts.write([id], in: directory)
        try await before.engine.closeForTest()

        let refuseVaultListing: @Sendable () -> Bool = { true }
        secrets.refusesListing = refuseVaultListing
        let recovered = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: directory, cloud: cloud)
        await recovered.engine.boot()
        #expect(FileManager.default.fileExists(atPath: sessionFile.path))
        #expect(FileManager.default.fileExists(atPath: storeFile.path))

        secrets.refusesListing = nil
        await recovered.engine.retryPendingSignOut()
        let recoveredPending = try await recovered.engine.readPendingSignOutIDs()
        #expect(recoveredPending.isEmpty)
        #expect(await server.exact("POST /v1/auth/sign-out") == 1)
        try await recovered.engine.closeForTest()

        let after = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: directory, cloud: cloud)
        await after.engine.boot()
        await after.engine.checkEndedAccount()
        await after.engine.retryPendingSignOut()
        #expect(await after.engine.session == nil, "session remained after interrupted Sign Out")
        #expect(await after.engine.store == nil, "store remained after interrupted Sign Out")
        #expect(!FileManager.default.fileExists(atPath: sessionFile.path), "session.json remained after interrupted Sign Out")
        #expect(!FileManager.default.fileExists(atPath: storeFile.path), "messages.sqlite remained after interrupted Sign Out")
        #expect(try secrets.read(.session) == nil, "session token remained after interrupted Sign Out")
        let afterPending = try await after.engine.readPendingSignOutIDs()
        #expect(afterPending.isEmpty)
        #expect(await server.exact("POST /v1/auth/sign-out") == 1)
        try await after.engine.closeForTest()
    }

    private final class SessionWriteSnapshot: @unchecked Sendable {
        private let lock = NSLock()
        private var observedValue = false
        private var sessionFileExistedValue = true
        private var storeFileExistedValue = true

        func record(sessionFileExists: Bool, storeFileExists: Bool) {
            lock.withLock {
                observedValue = true
                sessionFileExistedValue = sessionFileExists
                storeFileExistedValue = storeFileExists
            }
        }

        var snapshot: (observed: Bool, sessionFileExisted: Bool, storeFileExisted: Bool) {
            lock.withLock { (observedValue, sessionFileExistedValue, storeFileExistedValue) }
        }
    }

    /// A crash after `.keepPending`, a failed boot recovery, then a same-account sign-in: adoption
    /// finishes the interrupted erase before it writes the new session, and the old token is still
    /// signed out later.
    @Test func sameAccountSignInAfterFailedBootRecoveryErasesInterruptedSignOutStore() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-lifecycle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let before = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: directory, cloud: cloud)
        try await before.signUp(name: "ana", handle: "ana")
        let oldStore = try #require(await before.engine.store)
        try await oldStore.write { db in
            try db.setEngineValue("test.interruptedSignOutMarker", Data("old-history".utf8))
        }
        let sessionFile = directory.appending(path: "session.json")
        let storeFile = directory.appending(path: "messages.sqlite")
        #expect(FileManager.default.fileExists(atPath: sessionFile.path))
        #expect(FileManager.default.fileExists(atPath: storeFile.path))

        let raw = try #require(try secrets.read(.session))
        let id = try #require(PendingSignOuts.id(of: raw))
        try secrets.write(.signOutToken(id), raw)
        try PendingSignOuts.write([id], in: directory)
        try await before.engine.closeForTest()

        let refuseVaultListing: @Sendable () -> Bool = { true }
        secrets.refusesListing = refuseVaultListing
        let recovered = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: directory, cloud: cloud)
        await recovered.engine.boot()
        #expect(FileManager.default.fileExists(atPath: sessionFile.path))
        #expect(FileManager.default.fileExists(atPath: storeFile.path))

        secrets.refusesListing = nil
        await server.fail("/v1/devices/me/push", times: 1000)

        let writeSnapshot = SessionWriteSnapshot()
        let sessionPath = sessionFile.path
        let storePath = storeFile.path
        let observeSessionWrite: @Sendable (SecretItem) -> Bool = { item in
            if case .session = item {
                writeSnapshot.record(
                    sessionFileExists: FileManager.default.fileExists(atPath: sessionPath),
                    storeFileExists: FileManager.default.fileExists(atPath: storePath)
                )
            }
            return false
        }
        secrets.refusesWrite = observeSessionWrite
        try await recovered.engine.signInForDevelopment(name: "ana")
        secrets.refusesWrite = nil

        let observed = writeSnapshot.snapshot
        #expect(observed.observed, "expected sign-in to write the new session item")
        #expect(!observed.sessionFileExisted, "session.json was not erased before adopting the new session")
        #expect(!observed.storeFileExisted, "messages.sqlite was not erased before adopting the new session")

        try await eventually("ready") { await recovered.probe.account.isReady }
        let newStore = try #require(await recovered.engine.store)
        let marker = try await newStore.read { db in try db.engineValue("test.interruptedSignOutMarker") }
        #expect(marker == nil, "old Messages store data survived same-account sign-in after interrupted Sign Out")
        let pendingBeforeRetry = try await recovered.engine.readPendingSignOutIDs()
        #expect(pendingBeforeRetry == [id])
        #expect(await server.exact("POST /v1/auth/sign-out") == 0)

        await server.fail("/v1/devices/me/push", times: 0)
        await recovered.engine.retryPendingSignOut()
        let pendingAfterRetry = try await recovered.engine.readPendingSignOutIDs()
        #expect(pendingAfterRetry.isEmpty)
        #expect(await server.exact("POST /v1/auth/sign-out") == 1)
        #expect(await recovered.probe.account.isReady)
        await recovered.engine.retryPendingSignOut()
        #expect(await server.exact("POST /v1/auth/sign-out") == 1)
        try await recovered.engine.closeForTest()
    }

    /// Adoption's erase cannot delete `.localAccountKey`: it notes the joined key, and
    /// `.checkJoinedKeyNotes` aborts before `.writeSession`.
    @Test func sameAccountSignInAfterFailedBootRecoveryAbortsWhenJoinedKeyDeletionIsRefused() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-lifecycle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let before = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: directory, cloud: cloud)
        try await before.signUp(name: "ana", handle: "ana")
        let account = try #require(ID16(uuidString: await before.accountID))
        let key = try #require(try cloud.accountKey(account))
        try secrets.storeJoined(key, account: account)
        #expect(try secrets.localAccountKey(account)?.provenance == .joined)
        let sessionFile = directory.appending(path: "session.json")
        #expect(FileManager.default.fileExists(atPath: sessionFile.path))

        let raw = try #require(try secrets.read(.session))
        let id = try #require(PendingSignOuts.id(of: raw))
        try secrets.write(.signOutToken(id), raw)
        try PendingSignOuts.write([id], in: directory)
        try await before.engine.closeForTest()

        let refuseVaultListing: @Sendable () -> Bool = { true }
        secrets.refusesListing = refuseVaultListing
        let recovered = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: directory, cloud: cloud)
        await recovered.engine.boot()
        #expect(FileManager.default.fileExists(atPath: sessionFile.path))

        secrets.refusesListing = nil
        let refuseJoinedKeyDelete: @Sendable (SecretItem) -> Bool = { item in
            if case .localAccountKey(let target) = item {
                return target == account
            }
            return false
        }
        secrets.refusesDelete = refuseJoinedKeyDelete
        await #expect(throws: MessagesError.server(code: "keychain")) {
            try await recovered.engine.signInForDevelopment(name: "ana")
        }
        #expect(await recovered.engine.session == nil, "failed adoption must not write a session")
        #expect(!FileManager.default.fileExists(atPath: sessionFile.path), "failed adoption must not leave session.json")
        #expect(try secrets.read(.session) == nil, "failed adoption must not write Keychain .session")
        #expect(try secrets.localAccountKey(account)?.provenance == .joined)

        secrets.refusesDelete = nil
        try await recovered.engine.signInForDevelopment(name: "ana")
        try await eventually("ready") { await recovered.probe.account.isReady }
        #expect(await recovered.engine.session != nil)
        #expect(FileManager.default.fileExists(atPath: sessionFile.path))
        #expect(try secrets.read(.session) != nil)
        #expect(try secrets.localAccountKey(account)?.provenance != .joined)
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "forget-joined-key").path))
        try await recovered.engine.closeForTest()
    }

    /// `checkEndedAccount()` finishes the erase offline as a Sign Out, not an account deletion.
    @Test func offlineInterruptedSignOutRecoveryNeverShowsAccountDeletedNotice() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-lifecycle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let before = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: directory, cloud: cloud)
        try await before.signUp(name: "ana", handle: "ana")
        let sessionFile = directory.appending(path: "session.json")
        let storeFile = directory.appending(path: "messages.sqlite")
        #expect(FileManager.default.fileExists(atPath: sessionFile.path))
        #expect(FileManager.default.fileExists(atPath: storeFile.path))

        let raw = try #require(try secrets.read(.session))
        let id = try #require(PendingSignOuts.id(of: raw))
        try secrets.write(.signOutToken(id), raw)
        try PendingSignOuts.write([id], in: directory)
        try await before.engine.closeForTest()

        let refuseVaultListing: @Sendable () -> Bool = { true }
        secrets.refusesListing = refuseVaultListing
        let recovered = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: directory, cloud: cloud)
        await recovered.engine.boot()
        #expect(FileManager.default.fileExists(atPath: sessionFile.path))
        #expect(FileManager.default.fileExists(atPath: storeFile.path))

        // The network stays offline, so the pending retry gets no confirmation and
        // `checkEndedAccount()` finishes the erase.
        secrets.refusesListing = nil
        await server.fail("/v1/", times: 1000)
        await recovered.engine.retryPendingSignOut()
        await recovered.engine.checkEndedAccount()

        try await eventually("signed out") { await recovered.probe.account == .signedOut }
        #expect(await recovered.engine.accountState == .signedOut)
        #expect(await recovered.engine.endNotice == nil, "interrupted Sign Out recovery falsely set a session-end notice")
        #expect(await recovered.probe.sessionEnd == nil, "interrupted Sign Out recovery falsely emitted a session-end notice")
        #expect(!FileManager.default.fileExists(atPath: sessionFile.path))
        #expect(!FileManager.default.fileExists(atPath: storeFile.path))
        let offlinePending = try await recovered.engine.readPendingSignOutIDs()
        #expect(offlinePending == [id])
        try await recovered.engine.closeForTest()
    }

    /// A 426 is no confirmation: the token stays pending until a build the server takes signs it
    /// out.
    @Test func anUpdateRequiredAnswerKeepsThePendingSignOut() async throws {
        let phone = await device(cloud: InMemorySecretStore())
        try await phone.signUp(name: "ana", handle: "ana")
        await server.refuse("POST /v1/auth/sign-out", times: 1, status: 426, code: "upgrade_required")
        await signOut(phone)
        let pendingAfter426 = try await phone.engine.readPendingSignOutIDs()
        #expect(pendingAfter426.count == 1)
        await phone.engine.retryPendingSignOut()
        let pendingAfterRetry = try await phone.engine.readPendingSignOutIDs()
        #expect(pendingAfterRetry.isEmpty)
        #expect(await server.exact("POST /v1/auth/sign-out") == 2)
    }

    /// The Keychain item is written but `signouts.json` is not: `backgroundRefresh()` signs out
    /// once on the server from the Keychain item alone.
    @Test func signOutWithRefusedPendingListWriteSignsOutOnBackgroundRefreshWithoutDuplicate() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-lifecycle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let phone = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: directory, cloud: cloud
        )
        try await phone.signUp(name: "ana", handle: "ana")
        let raw = try #require(try secrets.read(.session))
        let id = try #require(PendingSignOuts.id(of: raw))
        let sessionFile = directory.appending(path: "session.json")
        let storeFile = directory.appending(path: "messages.sqlite")
        let signOutsURL = directory.appending(path: PendingSignOuts.fileName)

        // The sign-out is held offline too, so that `backgroundRefresh()` makes the server call.
        await phone.engine.setPendingSignOutsWriteFails(true)
        await server.fail("/v1/devices/me/push", times: 1000)

        try await phone.engine.signOut()
        await phone.engine.leavingTask?.value
        await phone.engine.setActive(false)
        #expect(await phone.engine.accountState == .signedOut)
        #expect(await phone.engine.session == nil)
        #expect(!FileManager.default.fileExists(atPath: sessionFile.path))
        #expect(!FileManager.default.fileExists(atPath: storeFile.path))
        #expect(!FileManager.default.fileExists(atPath: signOutsURL.path))
        #expect(try await phone.engine.readPendingSignOutIDs().isEmpty)
        #expect(try secrets.read(.signOutToken(id)) != nil)
        #expect(await server.exact("POST /v1/auth/sign-out") == 0)

        await server.fail("/v1/devices/me/push", times: 0)
        await phone.engine.backgroundRefresh()
        #expect(await server.exact("DELETE /v1/devices/me/push") == 2)
        #expect(await server.exact("POST /v1/auth/sign-out") == 1)
        #expect(try secrets.read(.signOutToken(id)) == nil)
        #expect(!FileManager.default.fileExists(atPath: signOutsURL.path))
        #expect(try await phone.engine.readPendingSignOutIDs().isEmpty)
        let vault = ResetProofVault(secrets)
        #expect(try vault.holds(raw))

        await phone.engine.setPendingSignOutsWriteFails(false)
        await phone.engine.backgroundRefresh()
        let server = self.server
        await phone.engine.setActive(true)
        try await eventually("foreground activation finished status check") {
            let asked = await server.count("/v1/account/status") >= 1
            let cleared = (try? vault.holds(raw)) == false
            return asked && cleared
        }
        #expect(await server.exact("DELETE /v1/devices/me/push") == 2)
        #expect(await server.exact("POST /v1/auth/sign-out") == 1)
        #expect(try secrets.read(.signOutToken(id)) == nil)
        let finalPending = try await phone.engine.readPendingSignOutIDs()
        #expect(finalPending.isEmpty)
        await phone.engine.setActive(false)
        try await phone.engine.closeForTest()
        await phone.probe.stop()
    }

    /// The list is rebuilt from the durable `.signOutToken` item.
    @Test func malformedPendingListSignsOutOnceAndAllowsSubsequentSignIn() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-lifecycle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let phone = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: directory, cloud: cloud
        )
        try await phone.signUp(name: "ana", handle: "ana")
        let raw = try #require(try secrets.read(.session))
        let id = try #require(PendingSignOuts.id(of: raw))
        let sessionFile = directory.appending(path: "session.json")
        let storeFile = directory.appending(path: "messages.sqlite")
        let signOutsURL = directory.appending(path: PendingSignOuts.fileName)

        try Data("{not valid json".utf8).write(to: signOutsURL)
        await server.fail("/v1/devices/me/push", times: 1000)

        try await phone.engine.signOut()
        await phone.engine.leavingTask?.value
        await phone.engine.setActive(false)
        #expect(await phone.engine.accountState == .signedOut)
        #expect(await phone.engine.session == nil)
        #expect(!FileManager.default.fileExists(atPath: sessionFile.path))
        #expect(!FileManager.default.fileExists(atPath: storeFile.path))
        #expect(try secrets.read(.signOutToken(id)) != nil)
        #expect(await server.exact("POST /v1/auth/sign-out") == 0)
        let rewritten = try JSONDecoder().decode([String].self, from: Data(contentsOf: signOutsURL))
        #expect(rewritten == [id.hex])

        try Data("corrupt".utf8).write(to: signOutsURL)
        await server.fail("/v1/devices/me/push", times: 0)
        await phone.engine.backgroundRefresh()
        #expect(await server.exact("POST /v1/auth/sign-out") == 1)
        #expect(try secrets.read(.signOutToken(id)) == nil)
        let pendingAfterRefresh = try await phone.engine.readPendingSignOutIDs()
        #expect(pendingAfterRefresh.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: signOutsURL.path))
        #expect(try PendingSignOuts.readChecked(in: directory).isEmpty)

        await phone.engine.retryPendingSignOut()
        await phone.engine.backgroundRefresh()
        #expect(await server.exact("POST /v1/auth/sign-out") == 1)

        try await phone.engine.signInForDevelopment(name: "ana")
        try await eventually("ready") { await phone.probe.account.isReady }
        #expect(await phone.engine.session != nil)
        #expect(FileManager.default.fileExists(atPath: sessionFile.path))
        #expect(try PendingSignOuts.readChecked(in: directory).isEmpty)
        await phone.engine.setActive(false)
        try await phone.engine.closeForTest()
        await phone.probe.stop()
    }

    /// The deleted install's session signs out before the new enrollment, which then removes the
    /// old entry instead of leaving a ghost device for 35 days.
    @Test func aReinstallSignsOutTheOldEntry() async throws {
        let keychain = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let old = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: keychain, cloud: cloud)
        try await old.signUp(name: "ana", handle: "ana")
        let other = await device(cloud: cloud)
        try await other.engine.signInForDevelopment(name: "ana")
        try await eventually("the other phone is ready") { await other.probe.account.isReady }
        let oldDevice = try #require(await old.engine.own?.device)
        await old.engine.setActive(false)

        // A reinstall: the app's folder and defaults are new, the Keychain is not.
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-reinstall-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "AccountLifecycleTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var config = MessagesEngineConfiguration(
            server: .dev, directory: directory, clientHeader: "ios/1/1",
            secrets: FreshInstallSecrets(SyncedSecretStore(local: keychain, cloud: cloud), defaults: defaults, directory: directory),
            transport: server, devAuthSecret: "x"
        )
        config.accountKeyWait = 0.4
        config.accountKeyPoll = 0.05
        config.enrollRetryDelay = nil
        config.baseURL = Self.base
        let engine = MessagesEngine(config)
        let probe = Probe()
        await probe.attach(engine)
        try await engine.signInForDevelopment(name: "ana")
        try await eventually("the reinstall is ready") { await probe.account.isReady }
        let devices = await server.devicesOf("ana")
        #expect(!devices.contains(oldDevice))
        #expect(devices.count == 2)
        let reinstallPending = try await engine.readPendingSignOutIDs()
        #expect(reinstallPending.isEmpty)
        await engine.setActive(false)
        await other.engine.setActive(false)
        await probe.stop()
    }

    /// Each install replaces the last, whose app never signed out.
    @Test func reinstallsNeverPileUpInTheList() async throws {
        let keychain = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let first = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: keychain, cloud: cloud)
        try await first.signUp(name: "ana", handle: "ana")
        let other = await device(cloud: cloud)
        try await other.engine.signInForDevelopment(name: "ana")
        try await eventually("the other phone is ready") { await other.probe.account.isReady }
        var previous = try #require(await first.engine.own?.device)
        await first.engine.setActive(false)
        // Each install's folder and defaults stay until the end: an engine still finishing work
        // must not find its own install's mark gone and take itself for a new install.
        var folders: [URL] = []
        var suites: [String] = []
        defer {
            for folder in folders { try? FileManager.default.removeItem(at: folder) }
            for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        }

        for round in 1...3 {
            let directory = FileManager.default.temporaryDirectory.appending(path: "plain-reinstall-\(UUID().uuidString)")
            folders.append(directory)
            let suite = "AccountLifecycleTests.\(UUID().uuidString)"
            suites.append(suite)
            let defaults = try #require(UserDefaults(suiteName: suite))
            var config = MessagesEngineConfiguration(
                server: .dev, directory: directory, clientHeader: "ios/1/1",
                secrets: FreshInstallSecrets(SyncedSecretStore(local: keychain, cloud: cloud), defaults: defaults, directory: directory),
                transport: server, devAuthSecret: "x"
            )
            config.accountKeyWait = 0.4
            config.accountKeyPoll = 0.05
            config.enrollRetryDelay = nil
            config.baseURL = Self.base
            let engine = MessagesEngine(config)
            let probe = Probe()
            await probe.attach(engine)
            try await engine.signInForDevelopment(name: "ana")
            try await eventually("reinstall \(round) is ready") { await probe.account.isReady }
            let devices = await server.devicesOf("ana")
            #expect(!devices.contains(previous), "round \(round)")
            #expect(devices.count == 2, "round \(round)")
            previous = try #require(await engine.own?.device)
            await engine.setActive(false)
            await probe.stop()
        }
        await other.engine.setActive(false)
    }

    /// The lifecycle steps run under a nil `batchEpoch`, so the running batch does not stop them.
    @Test func sessionEndingDuringAQueueBatchRunsLifecycleFully() async throws {
        let ben = await device(cloud: InMemorySecretStore())
        try await ben.signUp(name: "ben", handle: "ben")
        try await ben.engine.closeForTest()

        let replacedDir = FileManager.default.temporaryDirectory.appending(path: "plain-batch-replaced-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: replacedDir) }
        let replacedSecrets = InMemorySecretStore()
        let ana = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: replacedSecrets, directory: replacedDir, cloud: InMemorySecretStore()
        )
        try await ana.signUp(name: "ana", handle: "ana")
        let anaAccountID = await ana.accountID
        let anaDevice = try #require(await ana.engine.own?.device)
        let anaTokenRaw = try #require(try replacedSecrets.read(.session))
        try await ana.engine.closeForTest()

        _ = try await ben.engine.openConversation(withAccount: anaAccountID)

        await server.setProofOnReplace(true)
        let server = self.server
        let sawReplacedBinding = Flag()
        let endReplacedHook: @Sendable () async -> Void = {
            if MessagesEngine.bound != nil { sawReplacedBinding.set() }
            await server.endSessions(of: [anaDevice], except: nil, reason: "device_replaced")
        }
        await ana.engine.setQueueRowBeforeHandle(endReplacedHook)
        let replacedDrained = await ana.engine.drainQueue()
        await ana.engine.setQueueRowBeforeHandle(nil)

        #expect(!replacedDrained)
        #expect(sawReplacedBinding.isSet, "expected hook to run inside a queue batch")
        #expect(await ana.engine.accountState == .signInAgain)
        #expect(await ana.engine.endNotice == .replaced)
        #expect(await ana.engine.token == nil)
        #expect(try replacedSecrets.read(.session) == nil)
        #expect(try ResetProofVault(replacedSecrets).holdsProof(anaTokenRaw))
        #expect(try ResetProofVault(replacedSecrets).holds(anaTokenRaw))
        try await ana.engine.closeForTest()
        await ana.probe.stop()

        let deletedDir = FileManager.default.temporaryDirectory.appending(path: "plain-batch-deleted-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: deletedDir) }
        let deletedSecrets = InMemorySecretStore()
        let zoe = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: deletedSecrets, directory: deletedDir, cloud: InMemorySecretStore()
        )
        try await zoe.signUp(name: "zoe", handle: "zoe")
        let zoeAccountID = await zoe.accountID
        let zoeDevice = try #require(await zoe.engine.own?.device)
        let zoeStoreFile = deletedDir.appending(path: "messages.sqlite")
        let zoeSessionFile = deletedDir.appending(path: "session.json")
        #expect(await zoe.engine.store != nil)
        #expect(FileManager.default.fileExists(atPath: zoeStoreFile.path))
        #expect(FileManager.default.fileExists(atPath: zoeSessionFile.path))
        try await zoe.engine.closeForTest()

        _ = try await ben.engine.openConversation(withAccount: zoeAccountID)

        let sawDeletedBinding = Flag()
        let endDeletedHook: @Sendable () async -> Void = {
            if MessagesEngine.bound != nil { sawDeletedBinding.set() }
            await server.endSessions(of: [zoeDevice], except: nil, reason: "account_deleted")
        }
        await zoe.engine.setQueueRowBeforeHandle(endDeletedHook)
        let deletedDrained = await zoe.engine.drainQueue()
        await zoe.engine.setQueueRowBeforeHandle(nil)

        #expect(!deletedDrained)
        #expect(sawDeletedBinding.isSet, "expected hook to run inside a queue batch")
        #expect(await zoe.engine.accountState == .signedOut)
        #expect(await zoe.engine.endNotice == .accountDeleted)
        #expect(await zoe.engine.store == nil)
        #expect(await zoe.engine.session == nil)
        #expect(!FileManager.default.fileExists(atPath: zoeStoreFile.path))
        #expect(!FileManager.default.fileExists(atPath: zoeSessionFile.path))
        #expect(try deletedSecrets.read(.session) == nil)
        #expect(try deletedSecrets.read(.deviceKey) == nil)
        try await zoe.engine.closeForTest()
        await zoe.probe.stop()
        await ben.probe.stop()
    }

    // MARK: Bare 401 on stream connect

    /// Throws `TimedOut` instead of hanging if the stream loop keeps reconnecting.
    private func awaitTask(_ what: String, seconds: Double = 30, _ task: Task<Void, Never>?) async throws {
        guard let task else { return }
        let done = Flag()
        Task {
            await task.value
            done.set()
        }
        try await eventually(what, seconds: seconds) { done.isSet }
    }

    /// Signs `owner` up, stops its stream so only the phone under test asks the server, and lets a
    /// second phone join by scan.
    private func joinedPhoneByScan(
        directory: URL? = nil,
        sleep: (@Sendable (TimeInterval) async -> Void)? = nil,
        on targetServer: FakeServer? = nil
    ) async throws -> (owner: TestDevice, joined: TestDevice, account: ID16) {
        let target = targetServer ?? server
        let owner = await TestDevice.make(transport: target, baseURL: Self.base, secret: "x", cloud: InMemorySecretStore())
        try await owner.signUp(name: "ana", handle: "ana")
        try await eventually("owner settled") {
            let connected = await owner.probe.connection == .connected
            let syncs = await owner.engine.accountDataSyncs == 0
            let unreadDone = await owner.engine.photoCheckAt != nil
            return connected && syncs && unreadDone
        }
        await owner.engine.reportJoinCapable()
        let ownerStream = await owner.engine.streamTask
        await owner.engine.setActive(false)
        await target.dropStreams()
        try await awaitTask("owner stream to end", ownerStream)

        let joined = await TestDevice.make(
            transport: target, baseURL: Self.base, secret: "x", directory: directory, sleep: sleep, cloud: InMemorySecretStore(), keyWait: 0.1
        )
        try await joined.engine.signInForDevelopment(name: "ana")
        try await eventually("joined asks for key") { await joined.probe.setupStep == .keyMissing }
        await joined.engine.startJoinCode(isPad: false)
        try await eventually("join code shown") {
            if case .code = await joined.probe.joinCode { true } else { false }
        }
        guard case .code(let text, _, _) = await joined.probe.joinCode else {
            throw TimedOut(what: "join code shown")
        }
        let request = try await owner.engine.inspectJoin(text: text)
        #expect(try await owner.engine.allowJoin(request) == .done)
        try await eventually("joined ready") { await joined.probe.account.isReady }
        let account = try #require(ID16(uuidString: await joined.accountID))
        return (owner, joined, account)
    }

    /// Waits until `phone` settles on its open stream, then triggers a reconnect whose `GET
    /// /v1/events` waits on `targetServer`, so the caller can end the session first.
    /// `/v1/history/records` fails afterwards, so a history read cannot race the 401.
    private func holdNextStreamConnect(_ phone: TestDevice, on targetServer: FakeServer) async throws -> Task<Void, Never> {
        try await eventually("stream connected and quiet") {
            let connected = await phone.probe.connection == .connected
            let syncs = await phone.engine.accountDataSyncs == 0
            let history = await phone.engine.historyReading == false
            let settings = await phone.engine.settingsSyncing == false
            let profile = await phone.engine.profileSyncing == false
            let unreadDone = await phone.engine.photoCheckAt != nil
            return connected && syncs && history && settings && profile && unreadDone
        }
        let connectsBefore = await targetServer.count("STREAM /v1/events")
        await targetServer.hold("GET /v1/events")
        await targetServer.endStreams(with: "rollover")
        try await eventually("stream connect held") {
            let waiting = await targetServer.waitingCount("GET /v1/events") > 0
            let sent = await targetServer.count("STREAM /v1/events") > connectsBefore
            return waiting && sent
        }
        await targetServer.fail("/v1/history/records", times: 1000)
        try await eventually("history read settled") { await phone.engine.historyReading == false }
        return try #require(await phone.engine.streamTask)
    }

    /// A bare 401 names no reason, so `runStream` asks `/v1/account/status` first.
    @Test func streamConnectBare401AfterStartFreshCleansUpAndSetsReplacedNotice() async throws {
        let (owner, joined, account) = try await joinedPhoneByScan()
        #expect(try joined.secrets.localAccountKey(account)?.provenance == .joined)
        let initialSession = await joined.engine.session
        #expect(initialSession?.joinCheckpointVersion != nil)
        #expect(initialSession?.joinCheckpointHash != nil)
        #expect(initialSession?.joinCheckpointKey != nil)

        let fresh = await device(cloud: InMemorySecretStore(), keyWait: 0.1)
        try await fresh.engine.signInForDevelopment(name: "ana")
        try await eventually("fresh asks for key") { await fresh.probe.setupStep == .keyMissing }
        await fresh.engine.setActive(false)

        let stream = try await holdNextStreamConnect(joined, on: server)
        try await fresh.engine.replaceAccountKey()
        #expect(await joined.engine.token != nil)
        #expect(await joined.engine.accountState.isReady)
        let statusBefore = await server.exact("GET /v1/account/status")

        await server.release("GET /v1/events")
        try await awaitTask("stream to end after Start Fresh", stream)
        #expect(await joined.engine.accountState == .signInAgain)
        try await eventually("joined heard session end") { await joined.probe.account.isReady == false }

        #expect(await joined.probe.account == .signInAgain)
        #expect(await joined.engine.endNotice == .replaced)
        #expect(await joined.probe.sessionEnd == .replaced)
        #expect(await joined.engine.token == nil)
        #expect(await joined.engine.streamTask == nil)
        #expect(await joined.probe.connection == .offline)
        #expect(try joined.secrets.read(.localAccountKey(account)) == nil)
        let finalSession = await joined.engine.session
        #expect(finalSession?.joinCheckpointVersion == nil)
        #expect(finalSession?.joinCheckpointHash == nil)
        #expect(finalSession?.joinCheckpointKey == nil)
        #expect(await server.exact("GET /v1/account/status") - statusBefore == 1)

        await fresh.probe.stop()
        await joined.probe.stop()
        await owner.probe.stop()
    }

    @Test func streamConnectBare401AfterDeviceRemovalCleansUpAndSetsRemovedNotice() async throws {
        let (owner, joined, account) = try await joinedPhoneByScan()
        let joinedDevice = try #require(await joined.engine.own?.device)
        #expect(try joined.secrets.localAccountKey(account)?.provenance == .joined)
        let initialSession = await joined.engine.session
        #expect(initialSession?.joinCheckpointVersion != nil)
        #expect(initialSession?.joinCheckpointHash != nil)
        #expect(initialSession?.joinCheckpointKey != nil)

        let stream = try await holdNextStreamConnect(joined, on: server)
        await server.endSessions(of: [joinedDevice], except: nil, reason: "device_removed")
        #expect(await joined.engine.token != nil)
        #expect(await joined.engine.accountState.isReady)
        let statusBefore = await server.exact("GET /v1/account/status")

        await server.release("GET /v1/events")
        try await awaitTask("stream to end after device removal", stream)
        #expect(await joined.engine.accountState == .signInAgain)
        try await eventually("joined heard session end") { await joined.probe.account.isReady == false }

        #expect(await joined.probe.account == .signInAgain)
        #expect(await joined.engine.endNotice == .removed)
        #expect(await joined.probe.sessionEnd == .removed)
        #expect(await joined.engine.token == nil)
        #expect(await joined.engine.streamTask == nil)
        #expect(await joined.probe.connection == .offline)
        #expect(try joined.secrets.read(.localAccountKey(account)) == nil)
        let finalSession = await joined.engine.session
        #expect(finalSession?.joinCheckpointVersion == nil)
        #expect(finalSession?.joinCheckpointHash == nil)
        #expect(finalSession?.joinCheckpointKey == nil)
        #expect(await server.exact("GET /v1/account/status") - statusBefore == 1)

        await joined.probe.stop()
        try await owner.engine.closeForTest()
        await owner.probe.stop()
    }

    @Test func streamConnectBare401AfterAccountDeletionRunsDeleteLifecycle() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-stream-deleted-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = InMemorySecretStore()
        let owner = await device(cloud: cloud)
        try await owner.signUp(name: "ana", handle: "ana")
        try await eventually("owner settled") {
            let connected = await owner.probe.connection == .connected
            let syncs = await owner.engine.accountDataSyncs == 0
            let unreadDone = await owner.engine.photoCheckAt != nil
            return connected && syncs && unreadDone
        }
        let ownerStream = await owner.engine.streamTask
        await owner.engine.setActive(false)
        await server.dropStreams()
        try await awaitTask("owner stream to end", ownerStream)

        let secrets = InMemorySecretStore()
        let other = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await other.engine.signInForDevelopment(name: "ana")
        try await eventually("other ready") { await other.probe.account.isReady }

        let storeFile = directory.appending(path: "messages.sqlite")
        let sessionFile = directory.appending(path: "session.json")
        #expect(FileManager.default.fileExists(atPath: storeFile.path))
        #expect(FileManager.default.fileExists(atPath: sessionFile.path))
        #expect(try secrets.read(.session) != nil)
        #expect(try secrets.read(.deviceKey) != nil)

        let stream = try await holdNextStreamConnect(other, on: server)
        try await owner.engine.deleteAccount()
        #expect(await other.engine.token != nil)
        #expect(await other.engine.accountState.isReady)
        let statusBefore = await server.exact("GET /v1/account/status")

        await server.release("GET /v1/events")
        try await awaitTask("stream to end after account deletion", stream)
        #expect(await other.engine.accountState == .signedOut)
        try await eventually("other heard delete") { await other.probe.account.isReady == false }

        #expect(await other.probe.account == .signedOut)
        #expect(await other.engine.endNotice == .accountDeleted)
        #expect(await other.probe.sessionEnd == .accountDeleted)
        #expect(await other.engine.store == nil)
        #expect(await other.engine.session == nil)
        #expect(await other.engine.token == nil)
        #expect(await other.engine.streamTask == nil)
        #expect(await other.probe.connection == .offline)
        #expect(!FileManager.default.fileExists(atPath: storeFile.path))
        #expect(!FileManager.default.fileExists(atPath: sessionFile.path))
        #expect(try secrets.read(.session) == nil)
        #expect(try secrets.read(.deviceKey) == nil)
        #expect(await server.exact("GET /v1/account/status") - statusBefore == 1)

        await other.probe.stop()
        await owner.probe.stop()
    }

    /// Never a second status call from the `.revoked` teardown; a 200 active answer still ends the
    /// session from the bare 401.
    @Test func streamConnectBare401AsksStatusOnceAndFallsBack() async throws {
        do {
            let phaseServer = FakeServer()
            let phone = await TestDevice.make(transport: phaseServer, baseURL: Self.base, secret: "x", cloud: InMemorySecretStore())
            try await phone.signUp(name: "ana", handle: "ana")
            let deviceID = try #require(await phone.engine.own?.device)

            let stream = try await holdNextStreamConnect(phone, on: phaseServer)
            await phaseServer.endSessions(of: [deviceID], except: nil, reason: "device_replaced")
            let statusBefore = await phaseServer.exact("GET /v1/account/status")

            await phaseServer.release("GET /v1/events")
            try await awaitTask("phase 1 stream to end", stream)
            #expect(await phone.engine.accountState == .signInAgain)
            try await eventually("phase 1 ended") { await phone.probe.account.isReady == false }

            #expect(await phaseServer.exact("GET /v1/account/status") - statusBefore == 1)
            #expect(await phone.engine.endNotice == .replaced)
            #expect(await phone.probe.sessionEnd == .replaced)
            #expect(await phone.engine.token == nil)
            #expect(await phone.engine.streamTask == nil)
            #expect(await phone.probe.connection == .offline)
            await phone.probe.stop()
        }

        do {
            let phaseServer = FakeServer()
            let phone = await TestDevice.make(transport: phaseServer, baseURL: Self.base, secret: "x", cloud: InMemorySecretStore())
            try await phone.signUp(name: "ana", handle: "ana")

            let stream = try await holdNextStreamConnect(phone, on: phaseServer)
            await phaseServer.refuse("GET /v1/events", times: 1, status: 401, code: "session_invalid")
            let statusBefore = await phaseServer.exact("GET /v1/account/status")

            await phaseServer.release("GET /v1/events")
            try await awaitTask("phase 2 stream to end", stream)
            #expect(await phone.engine.accountState == .signInAgain)
            try await eventually("phase 2 ended") { await phone.probe.account.isReady == false }

            #expect(await phaseServer.exact("GET /v1/account/status") - statusBefore == 1)
            #expect(await phone.engine.endNotice == nil)
            #expect(await phone.engine.token == nil)
            #expect(await phone.engine.streamTask == nil)
            #expect(await phone.probe.connection == .offline)
            await phone.probe.stop()
        }
    }

    /// The joined key and checkpoint are revoked at once; the session stays and retries with
    /// backoff until the status answers.
    @Test func streamConnectBare401WhenStatusUnreachableRetriesUntilReasonArrives() async throws {
        let server = self.server
        let sleeps = Sleeps()
        let fastSleep: @Sendable (TimeInterval) async -> Void = { seconds in
            sleeps.record(seconds)
            await Task.yield()
        }
        let (owner, joined, account) = try await joinedPhoneByScan(sleep: fastSleep)
        let joinedDevice = try #require(await joined.engine.own?.device)
        let joinedPublicKey = try #require(try joined.secrets.localAccountKey(account)?.key.publicKey)
        #expect(try joined.secrets.localAccountKey(account)?.provenance == .joined)
        let initialSession = await joined.engine.session
        #expect(initialSession?.joinCheckpointVersion != nil)
        #expect(initialSession?.joinCheckpointHash != nil)
        #expect(initialSession?.joinCheckpointKey != nil)

        let stream = try await holdNextStreamConnect(joined, on: server)
        await server.refuse("GET /v1/events", times: 1, status: 401, code: "session_invalid")
        await server.hold("GET /v1/account/status")
        await server.fail("/v1/account/status", times: 1)
        await server.hold("GET /v1/queue")
        let statusBefore = await server.exact("GET /v1/account/status")
        let sleepsBefore = sleeps.all.count

        await server.release("GET /v1/events")
        try await eventually("first status ask held") {
            await server.waitingCount("GET /v1/account/status") == 1
        }
        await server.releaseNext("GET /v1/account/status")
        try await eventually("stream and revocation retry after unreachable status") {
            let queued = await server.waitingCount("GET /v1/queue") > 0
            let asking = await server.waitingCount("GET /v1/account/status") == 1
            let retried = queued && asking
            let stopped = await joined.engine.streamTask == nil
            return retried || stopped
        }

        #expect(await server.exact("GET /v1/account/status") - statusBefore == 2)
        let recorded = Array(sleeps.all.dropFirst(sleepsBefore))
        try #require(recorded.count == 2)
        let lo = MessagesEngine.reconnectDelay(failures: 1, random: 0)
        let hi = MessagesEngine.reconnectDelay(failures: 1, random: 1)
        for value in recorded {
            #expect(value >= lo && value <= hi)
        }
        #expect(await joined.engine.accountState.isReady)
        let midSession = await joined.engine.session
        #expect(midSession?.invalid == false)
        #expect(await joined.engine.token != nil)
        #expect(await joined.engine.streamTask != nil)
        #expect(await joined.engine.endNotice == nil)
        // Before the status answers.
        #expect(try joined.secrets.read(.localAccountKey(account)) == nil)
        #expect(midSession?.joinCheckpointVersion == nil)
        #expect(midSession?.joinRevoked == joinedPublicKey.hex)
        try #require(await server.waitingCount("GET /v1/queue") > 0)

        let connectsBefore = await server.count("STREAM /v1/events")
        await server.hold("GET /v1/events")
        await server.release("GET /v1/queue")
        try await eventually("retried stream connect held") {
            let waiting = await server.waitingCount("GET /v1/events") > 0
            let sent = await server.count("STREAM /v1/events") > connectsBefore
            return waiting && sent
        }
        try await eventually("retry history read settled") { await joined.engine.historyReading == false }

        await server.endSessions(of: [joinedDevice], except: nil, reason: "device_removed")
        await server.release("GET /v1/events")
        await server.release("GET /v1/account/status")
        try await awaitTask("stream to end after status answers removed", stream)
        #expect(await joined.engine.accountState == .signInAgain)
        try await eventually("joined heard removal") { await joined.probe.account.isReady == false }

        #expect(await server.exact("GET /v1/account/status") - statusBefore == 2)
        #expect(await joined.probe.account == .signInAgain)
        #expect(await joined.engine.endNotice == .removed)
        #expect(await joined.probe.sessionEnd == .removed)
        #expect(await joined.engine.token == nil)
        #expect(await joined.engine.streamTask == nil)
        #expect(await joined.probe.connection == .offline)
        #expect(try joined.secrets.read(.localAccountKey(account)) == nil)
        let finalSession = await joined.engine.session
        #expect(finalSession?.joinCheckpointVersion == nil)
        #expect(finalSession?.joinCheckpointHash == nil)
        #expect(finalSession?.joinCheckpointKey == nil)

        await joined.probe.stop()
        await owner.probe.stop()
    }

    /// The stale run must exit without touching the new session, which stays connected on its own
    /// stream.
    @Test func streamConnectBare401SameAccountSignInDuringStatusLeavesNewSessionConnected() async throws {
        let server = self.server
        let cloud = InMemorySecretStore()
        let phone = await device(cloud: cloud)
        try await phone.signUp(name: "ana", handle: "ana")
        let oldToken = try #require(await phone.engine.token)
        let oldDevice = try #require(await phone.engine.own?.device)

        let oldStream = try await holdNextStreamConnect(phone, on: server)
        await server.endSessions(of: [oldDevice], except: nil, reason: "device_removed")
        await server.hold("GET /v1/account/status")
        let statusBefore = await server.exact("GET /v1/account/status")

        await server.release("GET /v1/events")
        try await eventually("old run held on status") {
            await server.waitingCount("GET /v1/account/status") > 0
        }
        #expect(await server.exact("GET /v1/account/status") - statusBefore == 1)

        let streamsBefore = await server.count("STREAM /v1/events")
        try await phone.engine.signInForDevelopment(name: "ana")
        let newToken = try #require(await phone.engine.token)
        let newDevice = try #require(await phone.engine.own?.device)
        #expect(newToken != oldToken)
        #expect(newDevice != oldDevice)
        #expect(await phone.engine.accountState.isReady)
        try await eventually("new session stream starts") {
            await phone.engine.connection != .offline
        }
        #expect(await phone.engine.connection != .offline)

        await server.release("GET /v1/account/status")
        try await awaitTask("old stream run to exit after same-account sign-in", oldStream)
        #expect(await phone.engine.accountState.isReady)
        #expect(await phone.engine.token == newToken)
        let afterOldSession = await phone.engine.session
        #expect(afterOldSession?.invalid == false)
        #expect(await phone.engine.endNotice == nil)
        #expect(await phone.engine.connection != .offline)
        try #require(await phone.engine.streamTask != nil)

        try await eventually("new session stream connects") {
            let engineConnected = await phone.engine.connection == .connected
            let probeConnected = await phone.probe.connection == .connected
            let opened = await server.count("STREAM /v1/events") > streamsBefore
            return engineConnected && probeConnected && opened
        }
        #expect(await phone.engine.accountState.isReady)
        #expect(await phone.probe.account.isReady)
        #expect(await phone.engine.token == newToken)
        let connectedSession = await phone.engine.session
        #expect(connectedSession?.invalid == false)
        #expect(await phone.engine.endNotice == nil)
        #expect(await phone.probe.sessionEnd == nil)
        #expect(await phone.engine.streamTask != nil)
        #expect(await phone.probe.connection == .connected)

        try await phone.engine.closeForTest()
        await phone.probe.stop()
    }

    /// The joined key is revoked at once, `runStream` backs off, and the retry's `drainQueue` gets
    /// the 401 with its reason, with no second stream connect.
    @Test func streamConnectBare401AlreadyRemovedWhenStatusUnreachableEndsOnQueue401() async throws {
        let server = self.server
        let sleeps = Sleeps()
        let recordSleep: @Sendable (TimeInterval) async -> Void = { seconds in
            sleeps.record(seconds)
            await Task.yield()
        }
        let (owner, joined, account) = try await joinedPhoneByScan(sleep: recordSleep)
        let joinedDevice = try #require(await joined.engine.own?.device)
        let joinedPublicKey = try #require(try joined.secrets.localAccountKey(account)?.key.publicKey)
        #expect(try joined.secrets.localAccountKey(account)?.provenance == .joined)
        let initialSession = await joined.engine.session
        #expect(initialSession?.joinCheckpointVersion != nil)
        #expect(initialSession?.joinCheckpointHash != nil)
        #expect(initialSession?.joinCheckpointKey != nil)

        let stream = try await holdNextStreamConnect(joined, on: server)
        await server.endSessions(of: [joinedDevice], except: nil, reason: "device_removed")
        await server.hold("GET /v1/account/status")
        await server.fail("/v1/account/status", times: 1)
        await server.hold("GET /v1/queue")
        let statusBefore = await server.exact("GET /v1/account/status")
        let queueBefore = await server.exact("GET /v1/queue")
        let connectsBefore = await server.count("STREAM /v1/events")
        let sleepsBefore = sleeps.all.count

        await server.release("GET /v1/events")
        try await eventually("first status ask held") {
            await server.waitingCount("GET /v1/account/status") == 1
        }
        await server.releaseNext("GET /v1/account/status")
        try await eventually("retry reaches queue after unreachable status") {
            let queued = await server.waitingCount("GET /v1/queue") > 0
            let asking = await server.waitingCount("GET /v1/account/status") == 1
            let retried = queued && asking
            let stopped = await joined.engine.streamTask == nil
            return retried || stopped
        }

        #expect(await server.exact("GET /v1/account/status") - statusBefore == 2)
        let recorded = Array(sleeps.all.dropFirst(sleepsBefore))
        try #require(recorded.count == 2)
        let lo = MessagesEngine.reconnectDelay(failures: 1, random: 0)
        let hi = MessagesEngine.reconnectDelay(failures: 1, random: 1)
        for value in recorded {
            #expect(value >= lo && value <= hi)
        }
        #expect(await joined.engine.accountState.isReady)
        let midSession = await joined.engine.session
        #expect(midSession?.invalid == false)
        #expect(await joined.engine.token != nil)
        #expect(await joined.engine.streamTask != nil)
        #expect(await joined.engine.endNotice == nil)
        #expect(try joined.secrets.read(.localAccountKey(account)) == nil)
        #expect(midSession?.joinCheckpointVersion == nil)
        #expect(midSession?.joinRevoked == joinedPublicKey.hex)
        try #require(await server.waitingCount("GET /v1/queue") > 0)

        await server.release("GET /v1/queue")
        try await awaitTask("stream to end after queue reason-bearing 401", stream)
        await server.release("GET /v1/account/status")
        #expect(await joined.engine.accountState == .signInAgain)
        try await eventually("joined heard removal from queue") { await joined.probe.account.isReady == false }

        #expect(await server.exact("GET /v1/account/status") - statusBefore == 2)
        #expect(await server.exact("GET /v1/queue") - queueBefore == 1)
        #expect(await server.count("STREAM /v1/events") == connectsBefore)
        #expect(await joined.probe.account == .signInAgain)
        #expect(await joined.engine.endNotice == .removed)
        #expect(await joined.probe.sessionEnd == .removed)
        #expect(await joined.engine.token == nil)
        #expect(await joined.engine.streamTask == nil)
        #expect(await joined.probe.connection == .offline)
        #expect(try joined.secrets.read(.localAccountKey(account)) == nil)
        let finalSession = await joined.engine.session
        #expect(finalSession?.joinCheckpointVersion == nil)
        #expect(finalSession?.joinCheckpointHash == nil)
        #expect(finalSession?.joinCheckpointKey == nil)

        await joined.probe.stop()
        await owner.probe.stop()
    }

    /// A 200 with no explicit `"active"` state (empty, null or unknown) is inconclusive: the
    /// session stays and retries. A stream that then connects settles any status ask in flight as
    /// `.supersededActive`.
    @Test(.timeLimit(.minutes(2)))
    func streamConnectBare401WhenStatusHasNoStateRetries() async throws {
        let phaseServer = FakeServer()
        let streamSleeps = Sleeps()
        let revocationSleeps = Sleeps()
        let recordStreamSleep: @Sendable (TimeInterval) async -> Void = { seconds in
            streamSleeps.record(seconds)
            await Task.yield()
        }
        let recordRevocationSleep: @Sendable (TimeInterval) async -> Void = { seconds in
            revocationSleeps.record(seconds)
            await Task.yield()
        }
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x",
            sleep: recordStreamSleep, revocationSleep: recordRevocationSleep, cloud: InMemorySecretStore()
        )
        try await phone.signUp(name: "ana", handle: "ana")

        _ = try await holdNextStreamConnect(phone, on: phaseServer)
        let bodies = ["{}", "{\"state\":null}", "{\"state\":\"unknown\"}"]
        let statusBefore = await phaseServer.exact("GET /v1/account/status")
        await phaseServer.hold("GET /v1/account/status")

        do {
            for (index, body) in bodies.enumerated() {
                let attempt = index + 1
                let streamSleepsBefore = streamSleeps.all.count
                let revocationSleepsBefore = revocationSleeps.all.count
                let revSeqBefore = await phone.engine.revocationSeq
                await phaseServer.refuse("GET /v1/events", times: 1, status: 401, code: "session_invalid")
                await phaseServer.hold("GET /v1/queue")

                await phaseServer.release("GET /v1/events")
                try await eventually("retry \(attempt) bare 401 registered and parked on status") {
                    let seqAdvanced = await phone.engine.revocationSeq > revSeqBefore
                    let waitingStatus = await phaseServer.waitingCount("GET /v1/account/status") == 1
                    return seqAdvanced && waitingStatus
                }
                await phaseServer.answerStatus(body)
                await phaseServer.releaseNext("GET /v1/account/status")
                try await eventually("retry \(attempt) reached queue and parked single revocation retry") {
                    let queued = await phaseServer.waitingCount("GET /v1/queue") == 1
                    let waitingStatus = await phaseServer.waitingCount("GET /v1/account/status") == 1
                    let streamSlept = streamSleeps.all.count - streamSleepsBefore == 1
                    let revSlept = revocationSleeps.all.count - revocationSleepsBefore == 1
                    return queued && waitingStatus && streamSlept && revSlept
                }

                #expect(await phaseServer.exact("GET /v1/account/status") - statusBefore == attempt + 1)
                #expect(await phaseServer.waitingCount("GET /v1/account/status") == 1)
                #expect(await phone.engine.accountState.isReady)
                let attemptSession = await phone.engine.session
                #expect(attemptSession?.invalid == false)
                #expect(await phone.engine.token != nil)
                #expect(await phone.engine.streamTask != nil)
                #expect(await phone.engine.endNotice == nil)
                try #require(await phaseServer.waitingCount("GET /v1/queue") == 1)

                let lo = MessagesEngine.reconnectDelay(failures: attempt, random: 0)
                let hi = MessagesEngine.reconnectDelay(failures: attempt, random: 1)
                let streamRecorded = Array(streamSleeps.all.dropFirst(streamSleepsBefore))
                try #require(streamRecorded.count == 1)
                #expect(streamRecorded[0] >= lo && streamRecorded[0] <= hi)
                let revocationRecorded = Array(revocationSleeps.all.dropFirst(revocationSleepsBefore))
                try #require(revocationRecorded.count == 1)
                #expect(revocationRecorded[0] >= lo && revocationRecorded[0] <= hi)

                if index + 1 < bodies.count {
                    await phaseServer.hold("GET /v1/events")
                    await phaseServer.release("GET /v1/queue")
                    try await eventually("retry \(attempt + 1) stream connect held") {
                        await phaseServer.waitingCount("GET /v1/events") > 0
                    }
                }
            }
        } catch {
            await phaseServer.release("GET /v1/events")
            await phaseServer.release("GET /v1/queue")
            await phaseServer.release("GET /v1/account/status")
            await phone.probe.stop()
            throw error
        }

        let connectsBefore = await phaseServer.streamConnects
        let appliedBefore = await phone.engine.statusApplied
        await phaseServer.release("GET /v1/queue")
        try await eventually("stream reconnects after non-active 200 statuses") {
            let connected = await phone.probe.connection == .connected
            let opened = await phaseServer.streamConnects > connectsBefore
            return connected && opened
        }
        await phaseServer.release("GET /v1/account/status")
        try await eventually("parked status ask settled after live reconnect") {
            await phone.engine.statusApplied > appliedBefore
        }
        #expect(await phone.engine.accountState.isReady)
        let settledSession = await phone.engine.session
        #expect(settledSession?.invalid == false)
        #expect(await phone.engine.endNotice == nil)
        #expect(streamSleeps.all.count == bodies.count)
        #expect(revocationSleeps.all.count == bodies.count)

        try await phone.engine.closeForTest()
        await phone.probe.stop()
    }

    /// A status ask that takes `FixedChoices.messagesStreamStableAfter` or longer must not reset
    /// `failures`: no stream opened, so the backoff still grows.
    @Test(.timeLimit(.minutes(2)))
    func streamConnectBare401SlowUnreachableStatusGrowsBackoff() async throws {
        let phaseServer = FakeServer()
        let clock = TestClock()
        let streamSleeps = Sleeps()
        let revocationSleeps = Sleeps()
        let recordStreamSleep: @Sendable (TimeInterval) async -> Void = { seconds in
            streamSleeps.record(seconds)
            await Task.yield()
        }
        let recordRevocationSleep: @Sendable (TimeInterval) async -> Void = { seconds in
            revocationSleeps.record(seconds)
            await Task.yield()
        }
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x",
            sleep: recordStreamSleep, revocationSleep: recordRevocationSleep,
            now: { clock.now }, cloud: InMemorySecretStore()
        )
        try await phone.signUp(name: "ana", handle: "ana")

        let stream = try await holdNextStreamConnect(phone, on: phaseServer)
        let statusBefore = await phaseServer.exact("GET /v1/account/status")
        await phaseServer.hold("GET /v1/account/status")
        await phaseServer.refuse("GET /v1/account/status", times: 10, status: 503, code: "unavailable")

        do {
            for attempt in 1...2 {
                let streamSleepsBefore = streamSleeps.all.count
                let revocationSleepsBefore = revocationSleeps.all.count
                let revSeqBefore = await phone.engine.revocationSeq
                await phaseServer.refuse("GET /v1/events", times: 1, status: 401, code: "session_invalid")
                await phaseServer.hold("GET /v1/queue")

                await phaseServer.release("GET /v1/events")
                try await eventually("attempt \(attempt) bare 401 registered and parked on status") {
                    let seqAdvanced = await phone.engine.revocationSeq > revSeqBefore
                    let waitingStatus = await phaseServer.waitingCount("GET /v1/account/status") == 1
                    return seqAdvanced && waitingStatus
                }
                clock.advance(FixedChoices.messagesStreamStableAfter + 1)
                await phaseServer.releaseNext("GET /v1/account/status")
                try await eventually("attempt \(attempt) backed off to queue and parked single revocation retry") {
                    let queued = await phaseServer.waitingCount("GET /v1/queue") == 1
                    let waitingStatus = await phaseServer.waitingCount("GET /v1/account/status") == 1
                    let streamSlept = streamSleeps.all.count - streamSleepsBefore == 1
                    let revSlept = revocationSleeps.all.count - revocationSleepsBefore == 1
                    return queued && waitingStatus && streamSlept && revSlept
                }
                try #require(await phaseServer.waitingCount("GET /v1/queue") == 1)
                #expect(await phaseServer.exact("GET /v1/account/status") - statusBefore == attempt + 1)
                #expect(await phaseServer.waitingCount("GET /v1/account/status") == 1)

                let lo = MessagesEngine.reconnectDelay(failures: attempt, random: 0)
                let hi = MessagesEngine.reconnectDelay(failures: attempt, random: 1)
                let streamRecorded = Array(streamSleeps.all.dropFirst(streamSleepsBefore))
                try #require(streamRecorded.count == 1)
                #expect(streamRecorded[0] >= lo && streamRecorded[0] <= hi)
                let revocationRecorded = Array(revocationSleeps.all.dropFirst(revocationSleepsBefore))
                try #require(revocationRecorded.count == 1)
                #expect(revocationRecorded[0] >= lo && revocationRecorded[0] <= hi)

                if attempt < 2 {
                    await phaseServer.hold("GET /v1/events")
                    await phaseServer.release("GET /v1/queue")
                    try await eventually("attempt \(attempt + 1) stream connect held") {
                        await phaseServer.waitingCount("GET /v1/events") > 0
                    }
                }
            }
        } catch {
            await phone.engine.setActive(false)
            await phaseServer.release("GET /v1/events")
            await phaseServer.release("GET /v1/queue")
            await phaseServer.release("GET /v1/account/status")
            await phone.probe.stop()
            throw error
        }

        await phone.engine.setActive(false)
        await phaseServer.refuse("GET /v1/account/status", times: 0, status: 503, code: "unavailable")
        await phaseServer.release("GET /v1/queue")
        await phaseServer.release("GET /v1/account/status")
        try await awaitTask("stream to end", stream)
        try await phone.engine.closeForTest()
        await phone.probe.stop()
    }

    @Test func drainQueueBare401AfterDeviceRemovalCleansUpAndSetsRemovedNotice() async throws {
        let server = self.server
        let (owner, joined, account) = try await joinedPhoneByScan()
        let joinedDevice = try #require(await joined.engine.own?.device)
        #expect(try joined.secrets.localAccountKey(account)?.provenance == .joined)
        let initialSession = await joined.engine.session
        #expect(initialSession?.joinCheckpointVersion != nil)
        #expect(initialSession?.joinCheckpointHash != nil)
        #expect(initialSession?.joinCheckpointKey != nil)

        try await eventually("stream connected and quiet") {
            let connected = await joined.probe.connection == .connected
            let syncs = await joined.engine.accountDataSyncs == 0
            let history = await joined.engine.historyReading == false
            let settings = await joined.engine.settingsSyncing == false
            let profile = await joined.engine.profileSyncing == false
            let unreadDone = await joined.engine.photoCheckAt != nil
            return connected && syncs && history && settings && profile && unreadDone
        }
        let queueBefore = await server.exact("GET /v1/queue")
        await server.hold("GET /v1/queue")
        await server.endStreams(with: "rollover")
        try await eventually("queue drain held") {
            let waiting = await server.waitingCount("GET /v1/queue") > 0
            let sent = await server.exact("GET /v1/queue") > queueBefore
            return waiting && sent
        }
        let stream = try #require(await joined.engine.streamTask)

        await server.endSessions(of: [joinedDevice], except: nil, reason: "device_removed")
        await server.refuse("GET /v1/queue", times: 1, status: 401, code: "session_invalid")
        #expect(await joined.engine.token != nil)
        #expect(await joined.engine.accountState.isReady)
        let statusBefore = await server.exact("GET /v1/account/status")
        let connectsBefore = await server.count("STREAM /v1/events")

        await server.release("GET /v1/queue")
        try await awaitTask("stream to end after queue bare 401", stream)
        #expect(await joined.engine.accountState == .signInAgain)
        try await eventually("joined heard session end") { await joined.probe.account.isReady == false }

        #expect(await joined.probe.account == .signInAgain)
        #expect(await joined.engine.endNotice == .removed)
        #expect(await joined.probe.sessionEnd == .removed)
        #expect(await joined.engine.token == nil)
        #expect(await joined.engine.streamTask == nil)
        #expect(await joined.probe.connection == .offline)
        #expect(try joined.secrets.read(.localAccountKey(account)) == nil)
        let finalSession = await joined.engine.session
        #expect(finalSession?.joinCheckpointVersion == nil)
        #expect(finalSession?.joinCheckpointHash == nil)
        #expect(finalSession?.joinCheckpointKey == nil)
        #expect(await server.exact("GET /v1/account/status") - statusBefore == 1)
        #expect(await server.exact("GET /v1/queue") - queueBefore == 1)
        #expect(await server.count("STREAM /v1/events") == connectsBefore)

        await joined.probe.stop()
        try await owner.engine.closeForTest()
        await owner.probe.stop()
    }

    // MARK: Revocation (holes 1, 3, 4)

    /// The joined key is revoked before the status ask, so the new sign-in never enrolls with it
    /// and asks for the key instead.
    @Test(.timeLimit(.minutes(2)))
    func aJoinedPhoneSignedInAgainWhileItsRemovalIsAskedNeverUsesTheJoinedKey() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-revoked-signin-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let (owner, joined, account) = try await joinedPhoneByScan(directory: directory)
        let joinedDevice = try #require(await joined.engine.own?.device)
        let joinedPublicKey = try #require(try joined.secrets.localAccountKey(account)?.key.publicKey)
        #expect(try joined.secrets.localAccountKey(account)?.provenance == .joined)
        let initialCheckpointKey = await joined.engine.session?.joinCheckpointKey
        #expect(initialCheckpointKey == joinedPublicKey.hex)

        let oldStream = try await holdNextStreamConnect(joined, on: server)
        await server.endSessions(of: [joinedDevice], except: nil, reason: "device_removed")
        await server.hold("GET /v1/account/status")
        let enrollsBefore = await server.exact("POST /v1/devices")

        do {
            await server.release("GET /v1/events")
            try await eventually("status ask held after bare 401") {
                await server.waitingCount("GET /v1/account/status") > 0
            }

            try await within("same-account sign-in while status held") {
                try await joined.engine.signInForDevelopment(name: "ana")
            }
            try await eventually("new sign-in asks for key") {
                await joined.probe.setupStep == .keyMissing
            }
        } catch {
            await server.release("GET /v1/account/status")
            throw error
        }

        await server.release("GET /v1/account/status")
        try await awaitTask("old stream to finish after same-account sign-in", oldStream)

        #expect(try joined.secrets.localAccountKey(account)?.provenance != .joined)
        #expect(try joined.secrets.read(.localAccountKey(account)) == nil)
        let afterSession = await joined.engine.session
        #expect(afterSession?.joinCheckpointVersion == nil)
        #expect(afterSession?.joinCheckpointHash == nil)
        #expect(afterSession?.joinCheckpointKey == nil)
        #expect(afterSession?.joinRevoked == joinedPublicKey.hex)
        #expect(await joined.probe.setupStep == .keyMissing)
        #expect(await !joined.engine.accountState.isReady)
        #expect(await !joined.probe.account.isReady)
        #expect(await joined.engine.holdsJoinedKey() == false)
        #expect(await joined.engine.ownAccountKey(account) == nil)
        #expect(await server.exact("POST /v1/devices") == enrollsBefore, "enrollment must not sign with the revoked joined key")
        #expect(afterSession?.invalid == false)
        #expect(await joined.engine.token != nil)

        try await joined.engine.closeForTest()
        await joined.probe.stop()
        try await owner.engine.closeForTest()
        await owner.probe.stop()
    }

    @Test(.timeLimit(.minutes(2)))
    func aJoinedPhoneRestartedWhileItsRemovalIsAskedNeverUsesTheJoinedKey() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-revoked-restart-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let (owner, joined, account) = try await joinedPhoneByScan(directory: directory)
        let joinedDevice = try #require(await joined.engine.own?.device)
        let joinedPublicKey = try #require(try joined.secrets.localAccountKey(account)?.key.publicKey)
        let sharedSecrets = joined.secrets

        let oldStream = try await holdNextStreamConnect(joined, on: server)
        await server.endSessions(of: [joinedDevice], except: nil, reason: "device_removed")
        await server.hold("GET /v1/account/status")

        await server.release("GET /v1/events")
        do {
            try await eventually("status ask held after bare 401") {
                await server.waitingCount("GET /v1/account/status") > 0
            }
        } catch {
            await server.release("GET /v1/account/status")
            throw error
        }

        // A restart before the held status answer: a fresh engine on the same folder and secrets.
        await joined.engine.setActive(false)
        await joined.probe.stop()

        let restarted = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: sharedSecrets,
            directory: directory, cloud: InMemorySecretStore(), keyWait: 0.1
        )
        let enrollsBefore = await server.exact("POST /v1/devices")
        do {
            try await within("boot and sign in on restarted engine") {
                await restarted.engine.boot()
                try await restarted.engine.signInForDevelopment(name: "ana")
            }
            try await eventually("restarted engine asks for key") {
                await restarted.probe.setupStep == .keyMissing
            }
        } catch {
            await server.release("GET /v1/account/status")
            await restarted.probe.stop()
            throw error
        }

        #expect(try sharedSecrets.localAccountKey(account)?.provenance != .joined)
        #expect(try sharedSecrets.read(.localAccountKey(account)) == nil)
        let restartedSession = await restarted.engine.session
        #expect(restartedSession?.joinCheckpointVersion == nil)
        #expect(restartedSession?.joinCheckpointHash == nil)
        #expect(restartedSession?.joinCheckpointKey == nil)
        #expect(restartedSession?.joinRevoked == joinedPublicKey.hex)
        #expect(await restarted.probe.setupStep == .keyMissing)
        #expect(await !restarted.engine.accountState.isReady)
        #expect(await !restarted.probe.account.isReady)
        #expect(await restarted.engine.holdsJoinedKey() == false)
        #expect(await restarted.engine.ownAccountKey(account) == nil)
        #expect(await server.exact("POST /v1/devices") == enrollsBefore, "enrollment after restart must not sign with the revoked joined key")

        try await restarted.engine.closeForTest()
        await restarted.probe.stop()
        await server.release("GET /v1/account/status")
        try await awaitTask("old stream to finish cleanly", oldStream)
        try await owner.engine.closeForTest()
        await owner.probe.stop()
    }

    /// The checkpoint is dropped in memory and the joined key is deleted from the Keychain, or
    /// noted when deletion is refused.
    @Test(.timeLimit(.minutes(2)))
    func aRevocationMarkWriteThatFailsStillKeepsTheJoinedKeyUnused() async throws {
        do {
            let directory = FileManager.default.temporaryDirectory.appending(path: "plain-revoked-writefail-del-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let phaseServer = FakeServer()
            let (owner, joined, account) = try await joinedPhoneByScan(directory: directory, on: phaseServer)
            let joinedDevice = try #require(await joined.engine.own?.device)
            let joinedPublicKey = try #require(try joined.secrets.localAccountKey(account)?.key.publicKey)

            let stream = try await holdNextStreamConnect(joined, on: phaseServer)
            await phaseServer.endSessions(of: [joinedDevice], except: nil, reason: "device_removed")
            await phaseServer.hold("GET /v1/account/status")
            await joined.engine.setSessionFileWriteFails(true)

            do {
                await phaseServer.release("GET /v1/events")
                try await eventually("status ask held after bare 401") {
                    await phaseServer.waitingCount("GET /v1/account/status") > 0
                }
                let heldSession = await joined.engine.session
                #expect(heldSession?.joinCheckpointVersion == nil)
                #expect(heldSession?.joinCheckpointKey == nil)
                #expect(try joined.secrets.read(.localAccountKey(account)) == nil, "failed session write must still delete joined key")
                #expect(await joined.engine.holdsJoinedKey() == false)
                #expect(await joined.engine.ownAccountKey(account) == nil)
                #expect(try await joined.engine.accountKeyMatching(joinedPublicKey, account: account) == nil)
            } catch {
                await phaseServer.release("GET /v1/account/status")
                throw error
            }

            await phaseServer.release("GET /v1/account/status")
            try await awaitTask("stream to end", stream)
            await joined.probe.stop()
            try await owner.engine.closeForTest()
            await owner.probe.stop()
        }

        // Both writes fail: a forget note carries the public key, and every joined-key lookup
        // treats the key still there as absent.
        do {
            let directory = FileManager.default.temporaryDirectory.appending(path: "plain-revoked-writefail-note-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let phaseServer = FakeServer()
            let (owner, joined, account) = try await joinedPhoneByScan(directory: directory, on: phaseServer)
            let joinedDevice = try #require(await joined.engine.own?.device)
            let joinedPublicKey = try #require(try joined.secrets.localAccountKey(account)?.key.publicKey)

            let stream = try await holdNextStreamConnect(joined, on: phaseServer)
            await phaseServer.endSessions(of: [joinedDevice], except: nil, reason: "device_removed")
            await phaseServer.hold("GET /v1/account/status")
            await joined.engine.setSessionFileWriteFails(true)
            joined.secrets.refusesDelete = { $0 == .localAccountKey(account) }

            do {
                await phaseServer.release("GET /v1/events")
                try await eventually("status ask held after bare 401 (note fallback)") {
                    await phaseServer.waitingCount("GET /v1/account/status") > 0
                }
                let notesURL = directory.appending(path: "forget-joined-key")
                #expect(FileManager.default.fileExists(atPath: notesURL.path), "forget note must be written when both saveSession and delete fail")
                let noteText = try String(contentsOf: notesURL, encoding: .utf8)
                #expect(noteText.contains("\(account.hex):\(joinedPublicKey.hex)"))
                #expect(try joined.secrets.localAccountKey(account)?.provenance == .joined)
                let heldSession = await joined.engine.session
                #expect(heldSession?.joinCheckpointVersion == nil)
                #expect(await joined.engine.holdsJoinedKey() == false)
                #expect(await joined.engine.ownAccountKey(account) == nil)
                #expect(try await joined.engine.accountKeyMatching(joinedPublicKey, account: account) == nil)
            } catch {
                await phaseServer.release("GET /v1/account/status")
                throw error
            }

            joined.secrets.refusesDelete = nil
            await phaseServer.release("GET /v1/account/status")
            try await awaitTask("stream to end (note fallback)", stream)
            let remainingNoted = await joined.engine.forgetNotedJoinedKeys()
            #expect(remainingNoted?.isEmpty == true)
            #expect(try joined.secrets.read(.localAccountKey(account)) == nil)
            await joined.probe.stop()
            try await owner.engine.closeForTest()
            await owner.probe.stop()
        }
    }

    /// A new scan of the same account brings the same key, so it must clear `joinRevoked` for it.
    @Test(.timeLimit(.minutes(2)))
    func aNewScanAfterARevocationIsUsable() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-revoked-rescan-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let (owner, joined, account) = try await joinedPhoneByScan(directory: directory)
        let joinedDevice = try #require(await joined.engine.own?.device)
        let joinedPublicKey = try #require(try joined.secrets.localAccountKey(account)?.key.publicKey)

        let oldStream = try await holdNextStreamConnect(joined, on: server)
        await server.endSessions(of: [joinedDevice], except: nil, reason: "device_removed")
        await server.hold("GET /v1/account/status")

        do {
            await server.release("GET /v1/events")
            try await eventually("status ask held after bare 401") {
                await server.waitingCount("GET /v1/account/status") > 0
            }
            try await within("same-account sign-in after revocation") {
                try await joined.engine.signInForDevelopment(name: "ana")
            }
            try await eventually("asks for key after revocation") {
                await joined.probe.setupStep == .keyMissing
            }
        } catch {
            await server.release("GET /v1/account/status")
            throw error
        }

        await server.release("GET /v1/account/status")
        try await awaitTask("old stream to finish", oldStream)
        await server.fail("/v1/history/records", times: 0)

        let revokedSession = await joined.engine.session
        #expect(revokedSession?.joinRevoked == joinedPublicKey.hex)
        #expect(revokedSession?.joinCheckpointVersion == nil)
        #expect(try joined.secrets.read(.localAccountKey(account)) == nil)

        try await eventually("join code idle before new scan") {
            await joined.probe.joinCode == .idle
        }
        await joined.engine.startJoinCode(isPad: false)
        try await eventually("new join code shown") {
            if case .code = await joined.probe.joinCode { true } else { false }
        }
        guard case .code(let text, _, _) = await joined.probe.joinCode else {
            throw TimedOut(what: "new join code shown")
        }
        let request = try await within("inspect new join") {
            try await owner.engine.inspectJoin(text: text)
        }
        let outcome = try await within("allow new join") {
            try await owner.engine.allowJoin(request)
        }
        #expect(outcome == .done)
        try await eventually("ready after new scan") {
            await joined.probe.account.isReady
        }

        let rescannedSession = await joined.engine.session
        #expect(rescannedSession?.joinRevoked == nil, "new scan must clear joinRevoked for its key")
        #expect(rescannedSession?.joinCheckpointKey == joinedPublicKey.hex)
        #expect(rescannedSession?.joinCheckpointVersion != nil)
        #expect(try joined.secrets.localAccountKey(account)?.provenance == .joined)
        #expect(try joined.secrets.localAccountKey(account)?.key.publicKey == joinedPublicKey)
        #expect(await joined.engine.holdsJoinedKey() == true)
        let ownKey = await joined.engine.ownAccountKey(account)
        let matchedKey = try await joined.engine.accountKeyMatching(joinedPublicKey, account: account)
        #expect(ownKey?.publicKey == joinedPublicKey)
        #expect(matchedKey?.publicKey == joinedPublicKey)

        try await joined.engine.closeForTest()
        await joined.probe.stop()
        try await owner.engine.closeForTest()
        await owner.probe.stop()
    }

    /// With no stream and no `setActive`, the session retries `/v1/account/status` by itself.
    @Test(.timeLimit(.minutes(2)))
    func aBare401FromADrainWithNoStreamIsAskedAgainByItself() async throws {
        let phaseServer = FakeServer()
        let sleeps = Sleeps()
        let fastSleep: @Sendable (TimeInterval) async -> Void = { seconds in
            sleeps.record(seconds)
            await Task.yield()
        }
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", sleep: fastSleep, cloud: InMemorySecretStore()
        )
        try await phone.signUp(name: "ana", handle: "ana")
        let deviceID = try #require(await phone.engine.own?.device)
        try await phone.engine.closeForTest()
        #expect(await phone.engine.active == false)
        #expect(await phone.engine.streamTask == nil)

        await phaseServer.endSessions(of: [deviceID], except: nil, reason: "device_removed")
        await phaseServer.refuse("GET /v1/queue", times: 1, status: 401, code: "session_invalid")
        await phaseServer.fail("/v1/account/status", times: 1)
        let statusBefore = await phaseServer.exact("GET /v1/account/status")
        let queueBefore = await phaseServer.exact("GET /v1/queue")
        let connectsBefore = await phaseServer.count("STREAM /v1/events")
        let sleepsBefore = sleeps.all.count

        // Sending to an unknown conversation triggers `drainQueue()`.
        let unknownConversation = ID16.random().uuidString
        _ = try await within("send triggering drainQueue") {
            await phone.send("hello", in: unknownConversation)
        }

        try await eventually("session ends from self-retried status ask") {
            let engineEnded = await phone.engine.accountState == .signInAgain
            let probeEnded = await phone.probe.account == .signInAgain
            return engineEnded && probeEnded
        }

        #expect(await phaseServer.exact("GET /v1/queue") - queueBefore == 1)
        #expect(await phaseServer.exact("GET /v1/account/status") - statusBefore == 2)
        #expect(await phaseServer.count("STREAM /v1/events") == connectsBefore)
        #expect(await phone.engine.active == false)
        #expect(await phone.engine.streamTask == nil)
        #expect(await phone.engine.endNotice == .removed)
        #expect(await phone.probe.sessionEnd == .removed)
        #expect(await phone.engine.token == nil)
        let recorded = Array(sleeps.all.dropFirst(sleepsBefore))
        try #require(recorded.count == 1)
        let lo = MessagesEngine.reconnectDelay(failures: 1, random: 0)
        let hi = MessagesEngine.reconnectDelay(failures: 1, random: 1)
        #expect(recorded[0] >= lo && recorded[0] <= hi)

        await phone.probe.stop()
    }

    /// The newer ask applies active first, then the older one delivers `"banned"`.
    @Test(.timeLimit(.minutes(2)))
    func anOlderBannedAnswerNeverLeavesTheStreamStopped() async throws {
        let phaseServer = FakeServer()
        let fastSleep: @Sendable (TimeInterval) async -> Void = { _ in await Task.yield() }
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", sleep: fastSleep, cloud: InMemorySecretStore()
        )
        try await phone.signUp(name: "ana", handle: "ana")
        try await eventually("stream connected and quiet") {
            let connected = await phone.probe.connection == .connected
            let syncs = await phone.engine.accountDataSyncs == 0
            let history = await phone.engine.historyReading == false
            let settings = await phone.engine.settingsSyncing == false
            let profile = await phone.engine.profileSyncing == false
            let unreadDone = await phone.engine.photoCheckAt != nil
            return connected && syncs && history && settings && profile && unreadDone
        }
        await phaseServer.banShowsOnlyInStatus("ana")
        let connectsBefore = await phaseServer.streamConnects

        await phaseServer.ban("ana", rule: 3)
        await phaseServer.holdAnswers("/v1/account/status")
        await phaseServer.endStreams(with: "revoked")

        do {
            try await eventually("older banned status answer held") {
                await phaseServer.answersWaiting("/v1/account/status") == 1
            }
            await phaseServer.stopHoldingAnswers("/v1/account/status")
            await phaseServer.unban("ana")
            let rule = try await within("newer active status ask") {
                try await phone.engine.banRule()
            }
            #expect(rule == nil)
            let midSession = await phone.engine.session
            #expect(midSession?.banned != true)
        } catch {
            await phaseServer.releaseAnswers("/v1/account/status")
            throw error
        }

        await phaseServer.releaseAnswers("/v1/account/status")
        try await eventually("stream reconnects after superseded banned answer") {
            let probeConnected = await phone.probe.connection == .connected
            let engineConnected = await phone.engine.connection == .connected
            let reopened = await phaseServer.streamConnects > connectsBefore
            return probeConnected && engineConnected && reopened
        }

        let finalSession = await phone.engine.session
        #expect(finalSession?.banned != true)
        #expect(await phone.engine.accountState.isReady)
        #expect(await phone.probe.account.isReady)
        #expect(await phone.engine.streamTask != nil)

        try await phone.engine.closeForTest()
        await phone.probe.stop()
    }

    /// It reports `.ended`, never `.unreachable`.
    @Test(.timeLimit(.minutes(2)))
    func aCancelAfterTheStatusAnswerReportsWhatItLearned() async throws {
        let phaseServer = FakeServer()
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", cloud: InMemorySecretStore()
        )
        try await phone.signUp(name: "ana", handle: "ana")
        try await phone.engine.closeForTest()
        let token = try #require(await phone.engine.token)
        let deviceID = try #require(await phone.engine.own?.device)

        await phaseServer.endSessions(of: [deviceID], except: nil, reason: "device_removed")
        await phaseServer.holdAnswers("/v1/account/status")
        let bare401 = APIError.http(
            status: 401, code: "session_invalid",
            body: Data(#"{"error":"session_invalid","message":""}"#.utf8), retryAfter: nil
        )
        let asking = Task {
            await phone.engine.resolveBareSessionInvalid(bare401, token: token)
        }

        do {
            try await eventually("status answer ready and held") {
                await phaseServer.answersWaiting("/v1/account/status") == 1
            }
        } catch {
            asking.cancel()
            await phaseServer.releaseAnswers("/v1/account/status")
            throw error
        }

        asking.cancel()
        await phaseServer.releaseAnswers("/v1/account/status")
        let outcome = try await within("cancelled ask reports computed outcome") {
            await asking.value
        }

        #expect(outcome == .ended)
        #expect(await phone.engine.accountState == .signInAgain)
        #expect(await phone.engine.endNotice == .removed)

        await phone.probe.stop()
    }

    // MARK: Account lifecycle holes (hole 2, F1, F2, F4, F5)

    @Test(.timeLimit(.minutes(2)))
    func aJoinedPhoneRemovedWhileOfflineForgetsItsKeyWhenTheCheckLaterAnswers() async throws {
        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-hole2-offline-removed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let (owner, joined, account) = try await joinedPhoneByScan(directory: directory, on: phaseServer)
        let joinedDevice = try #require(await joined.engine.own?.device)
        let joinedPublicKey = try #require(try joined.secrets.localAccountKey(account)?.key.publicKey)
        let tokenRaw = try #require(try joined.secrets.read(.session))
        let secrets = joined.secrets
        #expect(try secrets.localAccountKey(account)?.provenance == .joined)
        let initialSession = await joined.engine.session
        #expect(initialSession?.joinCheckpointKey == joinedPublicKey.hex)
        #expect(initialSession?.joinCheckpointVersion != nil)
        #expect(initialSession?.joinCheckpointHash != nil)

        try await joined.engine.closeForTest()
        await joined.probe.stop()

        // As an older build left it: the ended session with no known reason and a check credential,
        // the joined key and checkpoint still there.
        await phaseServer.endSessions(of: [joinedDevice], except: nil, reason: "device_removed")
        let sessionFile = directory.appending(path: "session.json")
        var stored = try JSONDecoder().decode(StoredSession.self, from: Data(contentsOf: sessionFile))
        stored.invalid = true
        stored.ended = nil
        stored.joinRevoked = nil
        try JSONEncoder().encode(stored).write(to: sessionFile, options: [.atomic])
        try ResetProofVault(secrets).keepCheck(tokenRaw)
        try secrets.delete(.session)
        #expect(try ResetProofVault(secrets).check() == tokenRaw)
        #expect(try secrets.localAccountKey(account)?.provenance == .joined)

        let restarted = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: InMemorySecretStore(), keyWait: 0.1
        )
        await phaseServer.fail("/v1/account/status", times: 1)
        await restarted.engine.boot()
        await restarted.engine.checkEndedAccount()
        #expect(try secrets.localAccountKey(account)?.provenance == .joined)
        let failedCheckSession = await restarted.engine.session
        #expect(failedCheckSession?.joinCheckpointKey == joinedPublicKey.hex)

        let statusBefore = await phaseServer.exact("GET /v1/account/status")
        await restarted.engine.setActive(true)
        try await eventually("ended-token check revokes joined key and drops checkpoint") {
            let keyGone = (try? secrets.read(.localAccountKey(account))) == nil
            let session = await restarted.engine.session
            let checkpointGone = session?.joinCheckpointVersion == nil
                && session?.joinCheckpointHash == nil
                && session?.joinCheckpointKey == nil
            return keyGone && checkpointGone && session?.joinRevoked == joinedPublicKey.hex
        }

        #expect(await phaseServer.exact("GET /v1/account/status") > statusBefore)
        #expect(try secrets.read(.localAccountKey(account)) == nil)
        #expect(await restarted.engine.holdsJoinedKey() == false)
        #expect(await restarted.engine.ownAccountKey(account) == nil)
        #expect(try await restarted.engine.accountKeyMatching(joinedPublicKey, account: account) == nil)
        let revokedSession = await restarted.engine.session
        #expect(revokedSession?.joinRevoked == joinedPublicKey.hex)

        try await restarted.engine.closeForTest()
        await restarted.probe.stop()
        try await owner.engine.closeForTest()
        await owner.probe.stop()
    }

    /// A's Delete Account answer is held while A signs out and B signs in. Its debt is
    /// `(.accountOnly, localErased: true)`, and a later start finishes it without touching B.
    @Test(.timeLimit(.minutes(2)))
    func aDeleteAccountAnswerAfterAnotherSignInLeavesTheNewAccountIntact() async throws {
        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-f1-delete-after-switch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await phone.signUp(name: "ana", handle: "ana")
        let accountA = try #require(ID16(uuidString: await phone.accountID))
        #expect(try cloud.accountKey(accountA) != nil)
        try await phone.engine.closeForTest()

        await phaseServer.holdAnswers("/v1/account/delete")
        let deleteA = Task { try await phone.engine.deleteAccount() }

        let accountB: ID16
        let tokenB: String
        let tokenBRaw: Data
        let deviceKeyB: Bytes32
        let accountKeyB: Bytes32
        let proofA = Crypto.random32()
        let proofB = Crypto.random32()

        do {
            try await eventually("A's deleteAccount answer held") {
                await phaseServer.answersWaiting("/v1/account/delete") == 1
            }
            #expect(await phone.engine.deletingAccount == true)

            try await within("sign out A while delete answer is held") {
                try await phone.engine.signOut()
                await phone.engine.leavingTask?.value
            }
            try await within("sign up B while A's delete answer is held") {
                try await phone.signUp(name: "ben", handle: "ben")
            }
            accountB = try #require(ID16(uuidString: await phone.accountID))
            #expect(accountB != accountA)
            tokenB = try #require(await phone.engine.token)
            tokenBRaw = try #require(try secrets.read(.session))
            deviceKeyB = try #require(try secrets.deviceKey()?.publicKey)
            accountKeyB = try #require(try cloud.accountKey(accountB)?.publicKey)
            #expect(await phone.engine.deletingAccount == false)

            // B's proof is registered with the server, so the next start's status check confirms
            // it. Deleting A's synced account key fails once, so A's debt stays visible until the
            // next start.
            try ResetProofVault(secrets).record(proofA, .proof(accountA), nowMs: 100_000)
            try ResetProofVault(secrets).record(proofB, .proof(accountB), nowMs: 200_000)
            await phaseServer.endAsProof(Base64URL.encode(proofB), of: "ben")
            let refuseDeleteA: @Sendable (SecretItem) -> Bool = { item in
                switch item {
                case .accountKey(let id) where id == accountA,
                     .syncedAccountKey(let id, _) where id == accountA:
                    return true
                default:
                    return false
                }
            }
            cloud.refusesDelete = refuseDeleteA
        } catch {
            cloud.refusesDelete = nil
            await phaseServer.releaseAnswers("/v1/account/delete")
            deleteA.cancel()
            await phone.probe.stop()
            throw error
        }

        await phaseServer.releaseAnswers("/v1/account/delete")
        try await within("A's deleteAccount finishes after B signed in") {
            try await deleteA.value
        }

        let sessionFile = directory.appending(path: "session.json")
        let storeFile = directory.appending(path: "messages.sqlite")
        #expect(await phone.engine.accountState.isReady)
        let afterDeleteSession = await phone.engine.session
        #expect(afterDeleteSession?.accountID == accountB.uuidString)
        #expect(await phone.engine.token == tokenB)
        #expect(await phone.engine.store != nil)
        #expect(await phone.engine.endNotice == nil)
        #expect(FileManager.default.fileExists(atPath: sessionFile.path))
        #expect(FileManager.default.fileExists(atPath: storeFile.path))
        #expect(try secrets.read(.session) == tokenBRaw)
        #expect(try secrets.deviceKey()?.publicKey == deviceKeyB)
        #expect(try cloud.accountKey(accountB)?.publicKey == accountKeyB)
        #expect(try ResetProofVault(secrets).holds(proofB))
        #expect(try !ResetProofVault(secrets).holds(proofA))
        let debt = try await phone.engine.readPendingDeletes()
        #expect(debt[accountA] == AccountLifecycle.PendingDelete(scope: .accountOnly, localErased: true, secretsDeleted: false))

        cloud.refusesDelete = nil
        await phone.engine.checkEndedAccount()
        #expect(try await phone.engine.readPendingDeletes().isEmpty)
        #expect(try cloud.accountKey(accountA) == nil)
        #expect(try secrets.read(.localAccountKey(accountA)) == nil)
        #expect(await phone.engine.accountState.isReady)
        let afterRecoverySession = await phone.engine.session
        #expect(afterRecoverySession?.accountID == accountB.uuidString)
        #expect(await phone.engine.token == tokenB)
        #expect(await phone.engine.store != nil)
        #expect(try secrets.read(.session) == tokenBRaw)
        #expect(try secrets.deviceKey()?.publicKey == deviceKeyB)
        #expect(try cloud.accountKey(accountB)?.publicKey == accountKeyB)
        #expect(try ResetProofVault(secrets).holds(proofB))

        try await phone.engine.closeForTest()
        await phone.probe.stop()
    }

    /// A `.session` read that throws at boot leaves the standing unknown (`.settingUp`, never
    /// `.signInAgain`). An explicit Sign Out meanwhile is remembered durably, waits in `.loading`,
    /// also across a relaunch, and completes once the read recovers.
    @Test(.timeLimit(.minutes(2)))
    func anUnreadableSessionAtLaunchIsNotEnded() async throws {
        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-f2-unreadable-boot-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await phone.signUp(name: "ana", handle: "ana")
        let accountIDString = await phone.accountID
        let account = try #require(ID16(uuidString: accountIDString))
        let tokenRaw = try #require(try secrets.read(.session))
        let tokenID = try #require(AccountLifecycle.tokenID(of: tokenRaw))
        try await phone.engine.closeForTest()
        await phone.probe.stop()

        let sessionURL = directory.appending(path: "session.json")
        let storeURL = directory.appending(path: "messages.sqlite")
        let intentURL = directory.appending(path: "pending-signout-intent")
        let signOutsBefore = await phaseServer.exact("POST /v1/auth/sign-out")

        let refuseSessionRead: @Sendable (SecretItem) -> Bool = { item in
            if case .session = item { return true }
            return false
        }
        secrets.refusesRead = refuseSessionRead

        let relaunched = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        let sawSignInAgain = Flag()
        let watcher = Task {
            for await event in relaunched.engine.events() {
                if case .account(.signInAgain) = event { sawSignInAgain.set() }
            }
        }
        defer { watcher.cancel() }

        await relaunched.engine.boot()
        let unreadableAtBoot = await relaunched.engine.sessionItemUnreadable
        #expect(unreadableAtBoot == true)
        let bootSession = await relaunched.engine.session
        #expect(bootSession?.invalid == false)
        let bootToken = await relaunched.engine.token
        #expect(bootToken == nil)
        let bootState = await relaunched.engine.accountState
        if case .settingUp(let shown) = bootState {
            #expect(shown.id == account.uuidString)
        } else {
            Issue.record("expected .settingUp while .session unreadable, got \(bootState)")
        }
        try await eventually("probe shows settingUp while .session unreadable") {
            let state = await relaunched.probe.account
            if case .settingUp = state { return true }
            return false
        }
        let expectedIntent = MessagesEngine.PendingSignOutIntent(accountID: account.uuidString, tokenID: tokenID.hex)
        try await within("explicit signOut defers in progress while .session is unreadable") {
            try await relaunched.engine.signOut()
        }
        let stateAfterSignOut = await relaunched.engine.accountState
        #expect(stateAfterSignOut == .loading)
        try await eventually("probe shows loading while Sign Out waits for .session") {
            let state = await relaunched.probe.account
            return state == .loading
        }
        let signOutsAfterSignOut = await phaseServer.exact("POST /v1/auth/sign-out")
        #expect(signOutsAfterSignOut == signOutsBefore)
        let sessionAfterSignOut = await relaunched.engine.session
        #expect(sessionAfterSignOut?.invalid == false)
        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(FileManager.default.fileExists(atPath: storeURL.path))
        #expect(FileManager.default.fileExists(atPath: intentURL.path))
        #expect(try secrets.signOutTokenIDs().isEmpty)
        let intentAfterSignOut = await relaunched.engine.cachedPendingSignOutIntent
        #expect(intentAfterSignOut == expectedIntent)
        #expect(!sawSignInAgain.isSet)

        let deletesBefore = await phaseServer.exact("POST /v1/account/delete")
        await #expect(throws: MessagesError.notSignedIn) {
            try await relaunched.engine.deleteAccount()
        }
        await #expect(throws: MessagesError.notSignedIn) {
            _ = try await relaunched.engine.checkHandle("ana")
        }
        _ = try await within("send while .session unreadable does not end session") {
            await relaunched.send("hello", in: ID16.random().uuidString)
        }
        let deletesAfter = await phaseServer.exact("POST /v1/account/delete")
        #expect(deletesAfter == deletesBefore)
        let unreadableAfterAuthed = await relaunched.engine.sessionItemUnreadable
        #expect(unreadableAfterAuthed == true)
        let afterAuthedSession = await relaunched.engine.session
        #expect(afterAuthedSession?.invalid == false)
        let endNoticeAfterAuthed = await relaunched.engine.endNotice
        #expect(endNoticeAfterAuthed == nil)
        let stateAfterAuthed = await relaunched.engine.accountState
        #expect(stateAfterAuthed == .loading)
        #expect(!sawSignInAgain.isSet)

        await relaunched.engine.setActive(true)
        await relaunched.engine.checkEndedAccount()
        let afterActiveSession = await relaunched.engine.session
        #expect(afterActiveSession?.invalid == false)
        let stateAfterActive = await relaunched.engine.accountState
        #expect(stateAfterActive == .loading)
        #expect(stateAfterActive != .signInAgain)
        #expect(!sawSignInAgain.isSet)

        watcher.cancel()
        try await relaunched.engine.closeForTest()
        await relaunched.probe.stop()

        let relaunchedAgain = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        let secondWatcher = Task {
            for await event in relaunchedAgain.engine.events() {
                if case .account(.signInAgain) = event { sawSignInAgain.set() }
            }
        }
        defer { secondWatcher.cancel() }

        await relaunchedAgain.engine.boot()
        await relaunchedAgain.engine.setActive(true)
        let intentAfterRelaunch = await relaunchedAgain.engine.cachedPendingSignOutIntent
        #expect(intentAfterRelaunch == expectedIntent)
        #expect(FileManager.default.fileExists(atPath: intentURL.path))
        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(FileManager.default.fileExists(atPath: storeURL.path))
        let unreadableAfterRelaunch = await relaunchedAgain.engine.sessionItemUnreadable
        #expect(unreadableAfterRelaunch == true)
        let signOutsAfterRelaunch = await phaseServer.exact("POST /v1/auth/sign-out")
        #expect(signOutsAfterRelaunch == signOutsBefore)
        #expect(try secrets.signOutTokenIDs().isEmpty)
        let stateAfterRelaunch = await relaunchedAgain.engine.accountState
        #expect(stateAfterRelaunch == .loading)
        try await eventually("probe still shows loading after relaunch while .session unreadable") {
            let state = await relaunchedAgain.probe.account
            return state == .loading
        }
        let sessionAfterRelaunch = await relaunchedAgain.engine.session
        #expect(sessionAfterRelaunch?.invalid == false)
        #expect(!sawSignInAgain.isSet)

        await phaseServer.hold("POST /v1/auth/sign-out")
        secrets.refusesRead = nil
        do {
            try await within("setActive completes deferred Sign Out locally") {
                await relaunchedAgain.engine.setActive(true)
            }
            try await eventually("server sign-out held") {
                let waiting = await phaseServer.waitingCount("POST /v1/auth/sign-out")
                return waiting == 1
            }
            #expect(try secrets.read(.signOutToken(tokenID)) == tokenRaw, "Sign Out must keep a pending sign-out token")
        } catch {
            await phaseServer.release("POST /v1/auth/sign-out")
            await relaunchedAgain.probe.stop()
            throw error
        }

        await phaseServer.release("POST /v1/auth/sign-out")
        try await within("leavingTask finishes server sign-out") {
            let task = await relaunchedAgain.engine.leavingTask
            await task?.value
        }
        try await eventually("remembered Sign Out finishes on engine and probe") {
            let signOuts = await phaseServer.exact("POST /v1/auth/sign-out")
            let engineState = await relaunchedAgain.engine.accountState
            let probeState = await relaunchedAgain.probe.account
            let intentStillRemembered = await relaunchedAgain.engine.cachedPendingSignOutIntent
            let pendingToken = try? secrets.read(.signOutToken(tokenID))
            return signOuts - signOutsBefore == 1
                && pendingToken == nil
                && engineState == .signedOut
                && probeState == .signedOut
                && intentStillRemembered == nil
        }
        let finalSignOuts = await phaseServer.exact("POST /v1/auth/sign-out")
        #expect(finalSignOuts - signOutsBefore == 1)
        #expect(try secrets.read(.signOutToken(tokenID)) == nil)
        let finalEngineState = await relaunchedAgain.engine.accountState
        #expect(finalEngineState == .signedOut)
        let finalProbeState = await relaunchedAgain.probe.account
        #expect(finalProbeState == .signedOut)
        let finalIntent = await relaunchedAgain.engine.cachedPendingSignOutIntent
        #expect(finalIntent == nil)
        #expect(!FileManager.default.fileExists(atPath: intentURL.path))
        #expect(!FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))
        #expect(!sawSignInAgain.isSet, "Sign In Again must never be shown for an unreadable .session")

        secondWatcher.cancel()
        try await relaunchedAgain.engine.closeForTest()
        await relaunchedAgain.probe.stop()

        // A scan-joined phone with `.session` unreadable must not lose its joined key either.
        do {
            let joinServer = FakeServer()
            let joinDir = FileManager.default.temporaryDirectory.appending(path: "plain-f2-unreadable-joined-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: joinDir) }

            let (owner, joined, joinAccount) = try await joinedPhoneByScan(directory: joinDir, on: joinServer)
            let joinedPublicKey = try #require(try joined.secrets.localAccountKey(joinAccount)?.key.publicKey)
            let joinSecrets = joined.secrets
            #expect(try joinSecrets.localAccountKey(joinAccount)?.provenance == .joined)
            let initialJoinedSession = await joined.engine.session
            #expect(initialJoinedSession?.joinCheckpointKey == joinedPublicKey.hex)
            try await joined.engine.closeForTest()
            await joined.probe.stop()

            joinSecrets.refusesRead = refuseSessionRead
            let relaunchedJoined = await TestDevice.make(
                transport: joinServer, baseURL: Self.base, secret: "x", secrets: joinSecrets,
                directory: joinDir, cloud: InMemorySecretStore(), keyWait: 0.1
            )
            let sawJoinedSignInAgain = Flag()
            let joinedWatcher = Task {
                for await event in relaunchedJoined.engine.events() {
                    if case .account(.signInAgain) = event { sawJoinedSignInAgain.set() }
                }
            }
            defer { joinedWatcher.cancel() }

            await relaunchedJoined.engine.boot()
            #expect(await relaunchedJoined.engine.sessionItemUnreadable == true)
            #expect(await relaunchedJoined.engine.token == nil)

            await #expect(throws: MessagesError.notSignedIn) {
                try await relaunchedJoined.engine.deleteAccount()
            }
            await #expect(throws: MessagesError.notSignedIn) {
                _ = try await relaunchedJoined.engine.checkHandle("ana")
            }
            _ = try await within("joined send while .session unreadable") {
                await relaunchedJoined.send("hello", in: ID16.random().uuidString)
            }

            let unreadableJoinedSession = await relaunchedJoined.engine.session
            #expect(unreadableJoinedSession?.invalid == false)
            #expect(await relaunchedJoined.engine.endNotice == nil)
            #expect(!sawJoinedSignInAgain.isSet)
            if case .settingUp(let shown) = await relaunchedJoined.engine.accountState {
                #expect(shown.id == joinAccount.uuidString)
            } else {
                Issue.record("expected .settingUp on joined phone with unreadable .session")
            }
            #expect(try joinSecrets.localAccountKey(joinAccount)?.provenance == .joined)
            #expect(try joinSecrets.localAccountKey(joinAccount)?.key.publicKey == joinedPublicKey)
            #expect(unreadableJoinedSession?.joinRevoked == nil)
            #expect(unreadableJoinedSession?.joinCheckpointKey == joinedPublicKey.hex)

            joinSecrets.refusesRead = nil
            await relaunchedJoined.engine.setActive(true)
            try await eventually("joined phone ready after .session read succeeds") {
                await relaunchedJoined.probe.account.isReady
            }
            #expect(await relaunchedJoined.engine.holdsJoinedKey() == true)
            let unlockedJoinedSession = await relaunchedJoined.engine.session
            #expect(unlockedJoinedSession?.invalid == false)
            #expect(!sawJoinedSignInAgain.isSet)

            try await relaunchedJoined.engine.closeForTest()
            await relaunchedJoined.probe.stop()
            try await owner.engine.closeForTest()
            await owner.probe.stop()
        }
    }

    /// `.keepCheck` cannot be written, so `.session` stays; the next start rebuilds the check
    /// credential before it deletes `.session`.
    @Test(.timeLimit(.minutes(2)))
    func aCheckThatCannotBeKeptKeepsTheSessionToken() async throws {
        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-f4-keep-check-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await phone.signUp(name: "ana", handle: "ana")
        let account = try #require(ID16(uuidString: await phone.accountID))
        let accountKey = try #require(try cloud.accountKey(account))
        let newToken = try #require(try secrets.read(.session))
        let deviceID = try #require(await phone.engine.own?.device)
        try await phone.engine.closeForTest()

        let olderCheck = Crypto.random32()
        try secrets.write(.endedSession, olderCheck)
        let refuseCheckWrite: @Sendable (SecretItem) -> Bool = { item in
            if case .endedSession = item { return true }
            return false
        }
        secrets.refusesWrite = refuseCheckWrite

        await phaseServer.endSessions(of: [deviceID], except: nil, reason: "device_removed")
        _ = try? await phone.engine.banRule()

        let endedSession = await phone.engine.session
        #expect(endedSession?.invalid == true)
        #expect(try secrets.read(.session) == newToken, ".session must stay when .keepCheck write fails")
        #expect(try ResetProofVault(secrets).check() == olderCheck)
        #expect(try ResetProofVault(secrets).holds(olderCheck))

        try await phone.engine.closeForTest()
        await phone.probe.stop()
        secrets.refusesWrite = nil

        let restarted = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        await restarted.engine.boot()
        await restarted.engine.checkEndedAccount()
        #expect(try ResetProofVault(secrets).check() == newToken, "next start must rebuild matching check from .session")
        #expect(try secrets.read(.session) == nil, ".session must be deleted once matching check is verified")
        let restartedSession = await restarted.engine.session
        #expect(restartedSession?.accountID == account.uuidString)
        #expect(restartedSession?.invalid == true)

        // The other device has its own cloud copy, so only `restarted` deletes `cloud`'s account
        // key.
        let otherCloud = InMemorySecretStore()
        try otherCloud.store(accountKey, account: account)
        let other = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", cloud: otherCloud, keyWait: 0.1
        )
        try await other.engine.signInForDevelopment(name: "ana")
        try await eventually("other device ready to delete account") { await other.probe.account.isReady }
        try await other.engine.deleteAccount()
        try await other.engine.closeForTest()
        await other.probe.stop()

        #expect(try cloud.accountKey(account) != nil)
        await restarted.engine.checkEndedAccount()
        #expect(await restarted.engine.accountState == .signedOut)
        #expect(await restarted.engine.session == nil)
        #expect(await restarted.engine.store == nil)
        #expect(await restarted.engine.endNotice == .accountDeleted)
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "session.json").path))
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "messages.sqlite").path))
        #expect(try cloud.accountKey(account) == nil)
        #expect(try ResetProofVault(secrets).check() == nil)

        try await restarted.engine.closeForTest()
        await restarted.probe.stop()
    }

    /// The pending-delete debt stays, the deleted account never shows Sign In Again, and nobody
    /// opens or adopts the folder while the erase is owed.
    @Test(.timeLimit(.minutes(2)))
    func aDeletedAccountWhoseFilesCouldNotBeRemovedFinishesLater() async throws {
        // 1. The session file cannot be removed, at Delete Account and in two launches in a row.
        do {
            let server1 = FakeServer()
            let dir1 = FileManager.default.temporaryDirectory.appending(path: "plain-f5-session-remove-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: dir1) }
            let secrets1 = InMemorySecretStore()
            let cloud1 = InMemorySecretStore()
            let phone1 = await TestDevice.make(
                transport: server1, baseURL: Self.base, secret: "x", secrets: secrets1,
                directory: dir1, cloud: cloud1, keyWait: 0.1
            )
            try await phone1.signUp(name: "ana", handle: "ana")
            let account1 = try #require(ID16(uuidString: await phone1.accountID))
            let sessionFile1 = dir1.appending(path: "session.json")
            let pendingDeletesFile1 = dir1.appending(path: "pending-deletes.json")
            try await phone1.engine.closeForTest()

            await phone1.engine.setSessionFileRemoveFails(true)
            try await phone1.engine.deleteAccount()

            #expect(FileManager.default.fileExists(atPath: sessionFile1.path))
            #expect(FileManager.default.fileExists(atPath: pendingDeletesFile1.path))
            #expect(
                try await phone1.engine.readPendingDeletes()[account1]
                    == AccountLifecycle.PendingDelete(scope: .wholeVault, localErased: false, secretsDeleted: true)
            )
            #expect(await phone1.engine.accountState == .signedOut)
            try await phone1.engine.closeForTest()
            await phone1.probe.stop()

            for launch in 1...2 {
                let failed = await TestDevice.make(
                    transport: server1, baseURL: Self.base, secret: "x", secrets: secrets1,
                    directory: dir1, cloud: cloud1, keyWait: 0.1
                )
                await failed.engine.setSessionFileRemoveFails(true)
                await failed.engine.boot()
                #expect(await failed.engine.accountState == .signedOut, "launch \(launch): deleted account must never show Sign In Again")
                await failed.engine.checkEndedAccount()
                try await eventually("launch \(launch): probe signedOut") { await failed.probe.account == .signedOut }
                #expect(await failed.engine.accountState == .signedOut, "launch \(launch): still signedOut after failed retry")
                #expect(await failed.probe.account != .signInAgain)
                #expect(FileManager.default.fileExists(atPath: sessionFile1.path))
                #expect(
                    try await failed.engine.readPendingDeletes()[account1]
                        == AccountLifecycle.PendingDelete(scope: .wholeVault, localErased: false, secretsDeleted: true)
                )
                await #expect(throws: MessagesError.server(code: "keychain")) {
                    _ = try await failed.engine.openStore()
                }
                try await failed.engine.closeForTest()
                await failed.probe.stop()
            }

            let recovered1 = await TestDevice.make(
                transport: server1, baseURL: Self.base, secret: "x", secrets: secrets1,
                directory: dir1, cloud: cloud1, keyWait: 0.1
            )
            await recovered1.engine.boot()
            #expect(await recovered1.engine.accountState == .signedOut)
            await recovered1.engine.checkEndedAccount()
            #expect(!FileManager.default.fileExists(atPath: sessionFile1.path))
            #expect(!FileManager.default.fileExists(atPath: pendingDeletesFile1.path))
            #expect(try await recovered1.engine.readPendingDeletes().isEmpty)
            #expect(await recovered1.engine.accountState == .signedOut)
            #expect(await recovered1.probe.account != .signInAgain)
            try await recovered1.engine.closeForTest()
            await recovered1.probe.stop()
        }

        // 2. The database cannot be removed.
        do {
            let server2 = FakeServer()
            let dir2 = FileManager.default.temporaryDirectory.appending(path: "plain-f5-store-remove-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: dir2) }
            let secrets2 = InMemorySecretStore()
            let cloud2 = InMemorySecretStore()
            let phone2 = await TestDevice.make(
                transport: server2, baseURL: Self.base, secret: "x", secrets: secrets2,
                directory: dir2, cloud: cloud2, keyWait: 0.1
            )
            try await phone2.signUp(name: "ana", handle: "ana")
            let account2 = try #require(ID16(uuidString: await phone2.accountID))
            let sessionFile2 = dir2.appending(path: "session.json")
            let storeFile2 = dir2.appending(path: "messages.sqlite")
            let pendingDeletesFile2 = dir2.appending(path: "pending-deletes.json")
            try await phone2.engine.closeForTest()

            await phone2.engine.setStoreFileRemoveFails(true)
            try await phone2.engine.deleteAccount()

            #expect(!FileManager.default.fileExists(atPath: sessionFile2.path))
            #expect(FileManager.default.fileExists(atPath: storeFile2.path))
            #expect(FileManager.default.fileExists(atPath: pendingDeletesFile2.path))
            #expect(
                try await phone2.engine.readPendingDeletes()[account2]
                    == AccountLifecycle.PendingDelete(scope: .wholeVault, localErased: false, secretsDeleted: true)
            )
            #expect(await phone2.engine.accountState == .signedOut)
            try await phone2.engine.closeForTest()
            await phone2.probe.stop()

            let blocked2 = await TestDevice.make(
                transport: server2, baseURL: Self.base, secret: "x", secrets: secrets2,
                directory: dir2, cloud: cloud2, keyWait: 0.1
            )
            await blocked2.engine.setStoreFileRemoveFails(true)
            await blocked2.engine.boot()
            #expect(await blocked2.engine.accountState == .signedOut)
            await #expect(throws: MessagesError.server(code: "keychain")) {
                _ = try await blocked2.engine.openStore()
            }
            await #expect(throws: MessagesError.server(code: "keychain")) {
                try await blocked2.engine.signInForDevelopment(name: "ben")
            }
            #expect(await blocked2.engine.session == nil, "adoption must wait for pending folder erase")
            #expect(FileManager.default.fileExists(atPath: storeFile2.path))
            try await blocked2.engine.closeForTest()
            await blocked2.probe.stop()

            let recovered2 = await TestDevice.make(
                transport: server2, baseURL: Self.base, secret: "x", secrets: secrets2,
                directory: dir2, cloud: cloud2, keyWait: 0.1
            )
            await recovered2.engine.boot()
            await recovered2.engine.checkEndedAccount()
            #expect(!FileManager.default.fileExists(atPath: storeFile2.path))
            #expect(!FileManager.default.fileExists(atPath: pendingDeletesFile2.path))
            #expect(try await recovered2.engine.readPendingDeletes().isEmpty)
            #expect(await recovered2.engine.accountState == .signedOut)
            #expect(await recovered2.probe.account != .signInAgain)
            try await recovered2.engine.closeForTest()
            await recovered2.probe.stop()
        }
    }

    // MARK: Lifecycle and revocation fixes

    /// The success is released after a stream-driven `account_deleted` failed to unlink
    /// `messages.sqlite`: `localErased` must stay false until the next start erases the folder.
    @Test(.timeLimit(.minutes(2)))
    func aLateDeleteAccountSuccessNeverClearsAnIncompleteDatabaseErase() async throws {
        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-c1-late-delete-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await phone.signUp(name: "ana", handle: "ana")
        try await eventually("stream connected and quiet") {
            let connected = await phone.probe.connection == .connected
            let syncs = await phone.engine.accountDataSyncs == 0
            let history = await phone.engine.historyReading == false
            let settings = await phone.engine.settingsSyncing == false
            let profile = await phone.engine.profileSyncing == false
            let unreadDone = await phone.engine.photoCheckAt != nil
            return connected && syncs && history && settings && profile && unreadDone
        }
        let accountA = try #require(ID16(uuidString: await phone.accountID))
        let storeFile = directory.appending(path: "messages.sqlite")
        let pendingDeletesFile = directory.appending(path: "pending-deletes.json")
        #expect(FileManager.default.fileExists(atPath: storeFile.path))

        await phaseServer.holdAnswers("/v1/account/delete")
        let deleteA = Task { try await phone.engine.deleteAccount() }

        do {
            try await eventually("A's deleteAccount answer held") {
                await phaseServer.answersWaiting("/v1/account/delete") == 1
            }
            await phone.engine.setStoreFileRemoveFails(true)
            await phaseServer.endStreams(with: "revoked")
            try await eventually("stream-driven deletion leaves localErased false") {
                let signedOut = await phone.engine.accountState == .signedOut
                let sessionCleared = await phone.engine.session == nil
                let debt = (try? await phone.engine.readPendingDeletes())?[accountA]
                return signedOut && sessionCleared
                    && debt == AccountLifecycle.PendingDelete(scope: .wholeVault, localErased: false, secretsDeleted: true)
            }
            #expect(FileManager.default.fileExists(atPath: storeFile.path))
            #expect(FileManager.default.fileExists(atPath: pendingDeletesFile.path))
        } catch {
            await phaseServer.releaseAnswers("/v1/account/delete")
            deleteA.cancel()
            await phone.probe.stop()
            throw error
        }

        await phaseServer.releaseAnswers("/v1/account/delete")
        try await within("late deleteAccount finishes without clearing localErased") {
            try await deleteA.value
        }

        #expect(
            try await phone.engine.readPendingDeletes()[accountA]
                == AccountLifecycle.PendingDelete(scope: .wholeVault, localErased: false, secretsDeleted: true)
        )
        #expect(FileManager.default.fileExists(atPath: storeFile.path))
        #expect(FileManager.default.fileExists(atPath: pendingDeletesFile.path))
        #expect(await phone.engine.accountState == .signedOut)

        await #expect(throws: MessagesError.server(code: "keychain")) {
            _ = try await phone.engine.openStore()
        }
        await #expect(throws: MessagesError.server(code: "keychain")) {
            try await phone.engine.signInForDevelopment(name: "ben")
        }
        #expect(await phone.engine.session == nil)
        #expect(await phone.engine.store == nil)
        #expect(FileManager.default.fileExists(atPath: storeFile.path))
        try await phone.engine.closeForTest()
        await phone.probe.stop()

        let restarted = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        await restarted.engine.boot()
        await restarted.engine.checkEndedAccount()
        #expect(!FileManager.default.fileExists(atPath: storeFile.path))
        #expect(!FileManager.default.fileExists(atPath: pendingDeletesFile.path))
        #expect(try await restarted.engine.readPendingDeletes().isEmpty)
        #expect(await restarted.engine.accountState == .signedOut)

        try await within("ben signs up after erase finishes") {
            try await restarted.signUp(name: "ben", handle: "ben")
        }
        #expect(await restarted.engine.accountState.isReady)
        let benSession = await restarted.engine.session
        #expect(benSession?.accountID != accountA.uuidString)

        try await restarted.engine.closeForTest()
        await restarted.probe.stop()
    }

    /// A 503, a 429 with `retry_after_s`, or a malformed or unknown 200 keeps the revocation
    /// obligation until a conclusive answer.
    @Test(.timeLimit(.minutes(2)))
    func aBare401FromADrainWithNoStreamRetriesOn503429AndMalformedStatus() async throws {
        do {
            let phaseServer = FakeServer()
            let sleeps = Sleeps()
            let fastSleep: @Sendable (TimeInterval) async -> Void = { seconds in
                sleeps.record(seconds)
                await Task.yield()
            }
            let phone = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", sleep: fastSleep, cloud: InMemorySecretStore()
            )
            try await phone.signUp(name: "ana", handle: "ana")
            let deviceID = try #require(await phone.engine.own?.device)
            try await phone.engine.closeForTest()
            #expect(await phone.engine.active == false)
            #expect(await phone.engine.streamTask == nil)

            await phaseServer.endSessions(of: [deviceID], except: nil, reason: "device_removed")
            await phaseServer.refuse("GET /v1/queue", times: 1, status: 401, code: "session_invalid")
            await phaseServer.refuse("GET /v1/account/status", times: 1, status: 503, code: "unavailable")
            let statusBefore = await phaseServer.exact("GET /v1/account/status")
            let queueBefore = await phaseServer.exact("GET /v1/queue")
            let connectsBefore = await phaseServer.count("STREAM /v1/events")
            let sleepsBefore = sleeps.all.count

            _ = try await within("503: send triggering drainQueue") {
                await phone.send("hello", in: ID16.random().uuidString)
            }
            try await eventually("503: session ends from self-retried status ask") {
                let engineEnded = await phone.engine.accountState == .signInAgain
                let probeEnded = await phone.probe.account == .signInAgain
                return engineEnded && probeEnded
            }

            #expect(await phaseServer.exact("GET /v1/queue") - queueBefore == 1)
            #expect(await phaseServer.exact("GET /v1/account/status") - statusBefore == 2)
            #expect(await phaseServer.count("STREAM /v1/events") == connectsBefore)
            #expect(await phone.engine.active == false)
            #expect(await phone.engine.streamTask == nil)
            #expect(await phone.engine.endNotice == .removed)
            #expect(await phone.probe.sessionEnd == .removed)
            #expect(await phone.engine.token == nil)
            let recorded = Array(sleeps.all.dropFirst(sleepsBefore))
            try #require(recorded.count == 1)
            let lo = MessagesEngine.reconnectDelay(failures: 1, random: 0)
            let hi = MessagesEngine.reconnectDelay(failures: 1, random: 1)
            #expect(recorded[0] >= lo && recorded[0] <= hi)

            await phone.probe.stop()
        }

        do {
            let phaseServer = FakeServer()
            let sleeps = Sleeps()
            let fastSleep: @Sendable (TimeInterval) async -> Void = { seconds in
                sleeps.record(seconds)
                await Task.yield()
            }
            let phone = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", sleep: fastSleep, cloud: InMemorySecretStore()
            )
            try await phone.signUp(name: "ana", handle: "ana")
            let deviceID = try #require(await phone.engine.own?.device)
            try await phone.engine.closeForTest()

            await phaseServer.endSessions(of: [deviceID], except: nil, reason: "device_removed")
            await phaseServer.refuse("GET /v1/queue", times: 1, status: 401, code: "session_invalid")
            await phaseServer.refuse("GET /v1/account/status", times: 1, status: 429, code: "rate_limited", retryAfter: 17)
            let statusBefore = await phaseServer.exact("GET /v1/account/status")
            let queueBefore = await phaseServer.exact("GET /v1/queue")
            let connectsBefore = await phaseServer.count("STREAM /v1/events")
            let sleepsBefore = sleeps.all.count

            _ = try await within("429: send triggering drainQueue") {
                await phone.send("hello", in: ID16.random().uuidString)
            }
            try await eventually("429: session ends from self-retried status ask") {
                let engineEnded = await phone.engine.accountState == .signInAgain
                let probeEnded = await phone.probe.account == .signInAgain
                return engineEnded && probeEnded
            }

            #expect(await phaseServer.exact("GET /v1/queue") - queueBefore == 1)
            #expect(await phaseServer.exact("GET /v1/account/status") - statusBefore == 2)
            #expect(await phaseServer.count("STREAM /v1/events") == connectsBefore)
            #expect(await phone.engine.endNotice == .removed)
            #expect(await phone.probe.sessionEnd == .removed)
            let recorded = Array(sleeps.all.dropFirst(sleepsBefore))
            try #require(recorded.count == 1)
            #expect(recorded[0] >= 17, "429 retry must respect retry_after_s")

            await phone.probe.stop()
        }

        do {
            let phaseServer = FakeServer()
            let sleeps = Sleeps()
            let fastSleep: @Sendable (TimeInterval) async -> Void = { seconds in
                sleeps.record(seconds)
                await Task.yield()
            }
            let phone = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", sleep: fastSleep, cloud: InMemorySecretStore()
            )
            try await phone.signUp(name: "ana", handle: "ana")
            let deviceID = try #require(await phone.engine.own?.device)
            try await phone.engine.closeForTest()

            await phaseServer.hold("GET /v1/account/status")
            await phaseServer.refuse("GET /v1/queue", times: 1, status: 401, code: "session_invalid")
            await phaseServer.garble("GET /v1/account/status", times: 1)
            let statusBefore = await phaseServer.exact("GET /v1/account/status")
            let queueBefore = await phaseServer.exact("GET /v1/queue")
            let connectsBefore = await phaseServer.count("STREAM /v1/events")
            let sleepsBefore = sleeps.all.count

            let sendTask = Task { await phone.send("hello", in: ID16.random().uuidString) }
            do {
                try await eventually("malformed status ask 1 held") {
                    await phaseServer.waitingCount("GET /v1/account/status") == 1
                }
                await phaseServer.releaseNext("GET /v1/account/status")
                try await eventually("self-retry 1 parked after malformed body") {
                    let waiting = await phaseServer.waitingCount("GET /v1/account/status") == 1
                    let slept = sleeps.all.count - sleepsBefore == 1
                    return waiting && slept
                }
                #expect(await phone.engine.accountState.isReady)
                let afterMalformedSession = await phone.engine.session
                #expect(afterMalformedSession?.invalid == false)
                #expect(await phone.engine.endNotice == nil)
                let sleep1 = sleeps.all[sleepsBefore]
                #expect(
                    sleep1 >= MessagesEngine.reconnectDelay(failures: 1, random: 0)
                        && sleep1 <= MessagesEngine.reconnectDelay(failures: 1, random: 1)
                )

                await phaseServer.answerStatus("{}")
                await phaseServer.releaseNext("GET /v1/account/status")
                try await eventually("self-retry 2 parked after missing state") {
                    let waiting = await phaseServer.waitingCount("GET /v1/account/status") == 1
                    let slept = sleeps.all.count - sleepsBefore == 2
                    return waiting && slept
                }
                #expect(await phone.engine.accountState.isReady)
                #expect(await phone.engine.endNotice == nil)
                let sleep2 = sleeps.all[sleepsBefore + 1]
                #expect(
                    sleep2 >= MessagesEngine.reconnectDelay(failures: 2, random: 0)
                        && sleep2 <= MessagesEngine.reconnectDelay(failures: 2, random: 1)
                )

                await phaseServer.answerStatus("{\"state\":\"unknown\"}")
                await phaseServer.releaseNext("GET /v1/account/status")
                try await eventually("self-retry 3 parked after unknown state") {
                    let waiting = await phaseServer.waitingCount("GET /v1/account/status") == 1
                    let slept = sleeps.all.count - sleepsBefore == 3
                    return waiting && slept
                }
                #expect(await phone.engine.accountState.isReady)
                #expect(await phone.engine.endNotice == nil)
                let sleep3 = sleeps.all[sleepsBefore + 2]
                #expect(
                    sleep3 >= MessagesEngine.reconnectDelay(failures: 3, random: 0)
                        && sleep3 <= MessagesEngine.reconnectDelay(failures: 3, random: 1)
                )

                await phaseServer.endSessions(of: [deviceID], except: nil, reason: "device_removed")
                await phaseServer.release("GET /v1/account/status")
                try await eventually("session ends after conclusive status on attempt 4") {
                    let engineEnded = await phone.engine.accountState == .signInAgain
                    let probeEnded = await phone.probe.account == .signInAgain
                    return engineEnded && probeEnded
                }
            } catch {
                await phaseServer.release("GET /v1/account/status")
                sendTask.cancel()
                await phone.probe.stop()
                throw error
            }

            _ = try await within("send task settles") { await sendTask.value }
            #expect(await phaseServer.exact("GET /v1/queue") - queueBefore == 1)
            #expect(await phaseServer.exact("GET /v1/account/status") - statusBefore == 4)
            #expect(await phaseServer.count("STREAM /v1/events") == connectsBefore)
            #expect(await phone.engine.active == false)
            #expect(await phone.engine.streamTask == nil)
            #expect(await phone.engine.endNotice == .removed)
            #expect(await phone.probe.sessionEnd == .removed)
            #expect(await phone.engine.token == nil)

            await phone.probe.stop()
        }
    }

    /// The best-effort ack is the only request that hears `device_removed`.
    @Test(.timeLimit(.minutes(2)))
    func aJoinedPhoneReceivingDeviceRemovedOnQueueAckRevokesItsKey() async throws {
        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-c4-ack-revoked-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let (owner, joined, account) = try await joinedPhoneByScan(directory: directory, on: phaseServer)
        let joinedDevice = try #require(await joined.engine.own?.device)
        let joinedPublicKey = try #require(try joined.secrets.localAccountKey(account)?.key.publicKey)
        #expect(try joined.secrets.localAccountKey(account)?.provenance == .joined)
        let initialSession = await joined.engine.session
        #expect(initialSession?.joinCheckpointKey == joinedPublicKey.hex)
        #expect(initialSession?.joinCheckpointVersion != nil)
        try await joined.engine.closeForTest()

        let ben = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", cloud: InMemorySecretStore()
        )
        try await ben.signUp(name: "ben", handle: "ben")
        try await ben.engine.closeForTest()
        _ = try await ben.engine.openConversation(withAccount: account.uuidString)

        await phaseServer.hold("POST /v1/queue/ack")
        let queueBefore = await phaseServer.exact("GET /v1/queue")
        let ackBefore = await phaseServer.exact("POST /v1/queue/ack")
        let drainTask = Task { await joined.engine.drainQueue() }
        let statusAtRemoval: Int

        do {
            try await eventually("queue ack held after committing row") {
                await phaseServer.waitingCount("POST /v1/queue/ack") == 1
            }
            statusAtRemoval = await phaseServer.exact("GET /v1/account/status")
            await phaseServer.endSessions(of: [joinedDevice], except: nil, reason: "device_removed")
        } catch {
            await phaseServer.release("POST /v1/queue/ack")
            drainTask.cancel()
            await ben.probe.stop()
            await joined.probe.stop()
            try await owner.engine.closeForTest()
            await owner.probe.stop()
            throw error
        }

        await phaseServer.release("POST /v1/queue/ack")
        let drained = try await within("drainQueue finishes after ack device_removed") {
            await drainTask.value
        }

        #expect(!drained)
        #expect(await phaseServer.exact("GET /v1/queue") - queueBefore == 1)
        #expect(await phaseServer.exact("POST /v1/queue/ack") - ackBefore == 1)
        #expect(await phaseServer.exact("GET /v1/account/status") == statusAtRemoval)
        #expect(await joined.engine.accountState == .signInAgain)
        #expect(await joined.engine.endNotice == .removed)
        #expect(await joined.engine.token == nil)
        #expect(try joined.secrets.read(.localAccountKey(account)) == nil)
        let revokedSession = await joined.engine.session
        #expect(revokedSession?.joinCheckpointVersion == nil)
        #expect(revokedSession?.joinCheckpointHash == nil)
        #expect(revokedSession?.joinCheckpointKey == nil)
        #expect(revokedSession?.joinRevoked == joinedPublicKey.hex)
        #expect(await joined.engine.holdsJoinedKey() == false)
        #expect(await joined.engine.ownAccountKey(account) == nil)

        let enrollsBefore = await phaseServer.exact("POST /v1/devices")
        try await within("same-account sign-in after ack revocation") {
            try await joined.engine.signInForDevelopment(name: "ana")
        }
        try await eventually("same-account sign-in asks for key") {
            await joined.probe.setupStep == .keyMissing
        }
        #expect(await phaseServer.exact("POST /v1/devices") == enrollsBefore)
        #expect(await !joined.engine.accountState.isReady)
        #expect(await joined.engine.holdsJoinedKey() == false)
        let reSignInSession = await joined.engine.session
        #expect(reSignInSession?.joinRevoked == joinedPublicKey.hex)

        try await joined.engine.closeForTest()
        await joined.probe.stop()
        await ben.probe.stop()
        try await owner.engine.closeForTest()
        await owner.probe.stop()
    }

    /// The switch aborts and the folder-erase obligation survives a restart; B adopts a clean
    /// folder once removal works.
    @Test(.timeLimit(.minutes(2)))
    func anAccountSwitchWithFailedStoreRemovalNeverAdoptsIntoOldDatabase() async throws {
        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-c6-switch-remove-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await phone.signUp(name: "ana", handle: "ana")
        let accountA = try #require(ID16(uuidString: await phone.accountID))

        let cora = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", cloud: InMemorySecretStore()
        )
        try await cora.signUp(name: "cora", handle: "cora")
        try await cora.engine.closeForTest()
        _ = try await phone.engine.openConversation(withAccount: await cora.accountID)

        let storeFile = directory.appending(path: "messages.sqlite")
        let pendingEraseFile = directory.appending(path: "pending-folder-erase")
        #expect(FileManager.default.fileExists(atPath: storeFile.path))
        try await phone.engine.closeForTest()

        await #expect(throws: MessagesError.differentAccount) {
            try await phone.engine.signInForDevelopment(name: "ben")
        }
        #expect(await phone.engine.pendingSwitch != nil)
        let pendingSession = await phone.engine.session
        #expect(pendingSession?.accountID == accountA.uuidString)

        await phone.engine.setStoreFileRemoveFails(true)
        await #expect(throws: MessagesError.server(code: "keychain")) {
            try await phone.engine.confirmAccountSwitch()
        }
        #expect(await phone.engine.session == nil)
        #expect(await phone.engine.store == nil)
        #expect(await phone.engine.accountState == .signedOut)
        #expect(await phone.engine.hasPendingFolderErase() == true)
        #expect(FileManager.default.fileExists(atPath: storeFile.path))
        #expect(FileManager.default.fileExists(atPath: pendingEraseFile.path))

        await #expect(throws: MessagesError.server(code: "keychain")) {
            _ = try await phone.engine.openStore()
        }
        await #expect(throws: MessagesError.server(code: "keychain")) {
            try await phone.engine.signInForDevelopment(name: "ben")
        }
        #expect(await phone.engine.session == nil)
        #expect(await phone.engine.store == nil)
        try await phone.engine.closeForTest()
        await phone.probe.stop()

        let blocked = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        await blocked.engine.setStoreFileRemoveFails(true)
        await blocked.engine.boot()
        await blocked.engine.checkEndedAccount()
        #expect(await blocked.engine.accountState == .signedOut)
        #expect(await blocked.engine.hasPendingFolderErase() == true)
        #expect(FileManager.default.fileExists(atPath: storeFile.path))
        #expect(FileManager.default.fileExists(atPath: pendingEraseFile.path))
        await #expect(throws: MessagesError.server(code: "keychain")) {
            _ = try await blocked.engine.openStore()
        }
        await #expect(throws: MessagesError.server(code: "keychain")) {
            try await blocked.engine.signInForDevelopment(name: "ben")
        }
        #expect(await blocked.engine.session == nil)
        try await blocked.engine.closeForTest()
        await blocked.probe.stop()

        let recovered = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        await recovered.engine.boot()
        try await within("ben adopts into cleared folder") {
            try await recovered.signUp(name: "ben", handle: "ben")
        }
        let accountB = try #require(ID16(uuidString: await recovered.accountID))
        #expect(accountB != accountA)
        #expect(await recovered.engine.accountState.isReady)
        #expect(await recovered.engine.hasPendingFolderErase() == false)
        #expect(!FileManager.default.fileExists(atPath: pendingEraseFile.path))

        let storeB = try #require(await recovered.engine.store)
        let dbAccountID = try await storeB.read { db in
            try String.fetchOne(db, sql: "SELECT account_id FROM account WHERE id = 1")
        }
        let dbConversations = try await storeB.read { db in
            try db.int("SELECT COUNT(*) FROM conversation") ?? -1
        }
        #expect(dbAccountID == accountB.uuidString)
        #expect(dbConversations == 0, "B's clean database must not contain A's conversations")

        try await recovered.engine.closeForTest()
        await recovered.probe.stop()
        await cora.probe.stop()
    }

    /// Even without a pending-folder-erase marker, `openStore` and `enroll` each reject a
    /// `messages.sqlite` whose `account` row is another account's.
    @Test(.timeLimit(.minutes(2)))
    func openStoreAndEnrollmentRejectDatabaseBelongingToAnotherAccount() async throws {
        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-c6-mismatch-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let phoneA = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x",
            directory: directory, cloud: InMemorySecretStore(), keyWait: 0.1
        )
        try await phoneA.signUp(name: "ana", handle: "ana")
        let accountA = try #require(ID16(uuidString: await phoneA.accountID))

        let cora = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", cloud: InMemorySecretStore()
        )
        try await cora.signUp(name: "cora", handle: "cora")
        try await cora.engine.closeForTest()
        _ = try await phoneA.engine.openConversation(withAccount: await cora.accountID)
        try await phoneA.engine.closeForTest()
        await phoneA.engine.closeStore()
        await phoneA.probe.stop()

        // A's store files are set aside while B signs in (adoption would erase them), then put back
        // beside B's session with no marker.
        let savedStoreDir = FileManager.default.temporaryDirectory.appending(path: "plain-c6-saved-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: savedStoreDir) }
        try FileManager.default.createDirectory(at: savedStoreDir, withIntermediateDirectories: true)
        for name in MessagesEngine.storeFileNames {
            let src = directory.appending(path: name)
            if FileManager.default.fileExists(atPath: src.path) {
                try FileManager.default.moveItem(at: src, to: savedStoreDir.appending(path: name))
            }
        }
        try FileManager.default.removeItem(at: directory.appending(path: "session.json"))

        let phoneB = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x",
            directory: directory, cloud: InMemorySecretStore(), keyWait: 0.1
        )
        await phoneB.engine.boot()
        try await within("ben signs in before handle") {
            try await phoneB.engine.signInForDevelopment(name: "ben")
        }
        let accountB = try #require(ID16(uuidString: await phoneB.accountID))
        #expect(accountB != accountA)

        for name in MessagesEngine.storeFileNames {
            let src = savedStoreDir.appending(path: name)
            if FileManager.default.fileExists(atPath: src.path) {
                try FileManager.default.moveItem(at: src, to: directory.appending(path: name))
            }
        }
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: "messages.sqlite").path))
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "pending-folder-erase").path))

        await #expect(throws: MessagesError.server(code: "store_account_mismatch")) {
            _ = try await phoneB.engine.openStore(expectedAccount: accountB)
        }
        await #expect(throws: MessagesError.server(code: "store_account_mismatch")) {
            _ = try await phoneB.engine.openStore()
        }

        // Setting the handle triggers enrollment.
        try await within("ben sets handle against foreign store") {
            try await phoneB.engine.setHandle("ben")
        }
        await phoneB.engine.setActive(false)
        #expect(await phoneB.engine.store == nil)
        let afterHandleSession = await phoneB.engine.session
        #expect(afterHandleSession?.enrolled == false)
        #expect(await !phoneB.engine.accountState.isReady)

        await #expect(throws: MessagesError.server(code: "store_account_mismatch")) {
            try await phoneB.engine.enroll(replaceKey: false)
        }
        #expect(await phoneB.engine.store == nil)
        let afterEnrollSession = await phoneB.engine.session
        #expect(afterEnrollSession?.enrolled == false)

        try await phoneB.engine.closeForTest()
        await phoneB.probe.stop()
        await cora.probe.stop()

        let inspect = try MessagesStore.open(directory: directory)
        defer { inspect.close() }
        #expect(try inspect.storedAccountID() == accountA.uuidString)
        let conversations = try await inspect.read { db in try db.int("SELECT COUNT(*) FROM conversation") ?? 0 }
        #expect(conversations == 1)
    }

    /// The orphaned server token is signed out, or kept as a pending sign-out when the server is
    /// unreachable.
    @Test(.timeLimit(.minutes(2)))
    func aHeldSignInAnswerReleasedAfterSignOutIsNotAdopted() async throws {
        do {
            let phaseServer = FakeServer()
            let directory = FileManager.default.temporaryDirectory.appending(path: "plain-a7-stale-signin-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }

            let secrets = InMemorySecretStore()
            let cloud = InMemorySecretStore()
            let phone = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                directory: directory, cloud: cloud, keyWait: 0.1
            )
            try await phone.signUp(name: "ana", handle: "ana")
            try await phone.engine.closeForTest()

            await phaseServer.holdAnswers("/v1/auth/dev")
            let signInA = Task { try await phone.engine.signInForDevelopment(name: "ana") }

            do {
                try await eventually("sign-in answer for A held") {
                    await phaseServer.answersWaiting("/v1/auth/dev") == 1
                }
                try await within("sign out A while sign-in answer is held") {
                    try await phone.engine.signOut()
                    await phone.engine.leavingTask?.value
                }
                #expect(await phone.engine.accountState == .signedOut)
                #expect(await phone.engine.session == nil)
            } catch {
                await phaseServer.releaseAnswers("/v1/auth/dev")
                signInA.cancel()
                await phone.probe.stop()
                throw error
            }

            let signOutsBefore = await phaseServer.exact("POST /v1/auth/sign-out")
            await phaseServer.releaseAnswers("/v1/auth/dev")
            try await within("stale sign-in returns without adopting A") {
                try await signInA.value
            }

            #expect(await phone.engine.accountState == .signedOut)
            #expect(await phone.engine.session == nil)
            #expect(await phone.engine.token == nil)
            #expect(await phone.engine.store == nil)
            #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "session.json").path))
            #expect(try secrets.read(.session) == nil)
            #expect(await phaseServer.exact("POST /v1/auth/sign-out") - signOutsBefore == 1)

            try await phone.engine.closeForTest()
            await phone.probe.stop()
        }

        do {
            let phaseServer = FakeServer()
            let secrets = InMemorySecretStore()
            let phone = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                cloud: InMemorySecretStore(), keyWait: 0.1
            )
            try await phone.signUp(name: "ana", handle: "ana")
            try await phone.engine.closeForTest()

            await phaseServer.holdAnswers("/v1/auth/dev")
            let signInA = Task { try await phone.engine.signInForDevelopment(name: "ana") }

            do {
                try await eventually("offline orphan: sign-in answer held") {
                    await phaseServer.answersWaiting("/v1/auth/dev") == 1
                }
                try await within("offline orphan: sign out A") {
                    try await phone.engine.signOut()
                    await phone.engine.leavingTask?.value
                }
            } catch {
                await phaseServer.releaseAnswers("/v1/auth/dev")
                signInA.cancel()
                await phone.probe.stop()
                throw error
            }

            await phaseServer.fail("/v1/auth/sign-out", times: 1)
            await phaseServer.releaseAnswers("/v1/auth/dev")
            try await within("offline orphan: stale sign-in keeps pending sign-out") {
                try await signInA.value
            }
            #expect(await phone.engine.accountState == .signedOut)
            #expect(await phone.engine.session == nil)
            #expect(try secrets.read(.session) == nil)
            #expect(try !secrets.signOutTokenIDs().isEmpty)

            let signOutsBefore = await phaseServer.exact("POST /v1/auth/sign-out")
            try await within("retryPendingSignOut finishes orphaned token") {
                await phone.engine.retryPendingSignOut()
            }
            #expect(await phaseServer.exact("POST /v1/auth/sign-out") - signOutsBefore == 1)
            #expect(try secrets.signOutTokenIDs().isEmpty)

            try await phone.engine.closeForTest()
            await phone.probe.stop()
        }
    }

    /// It validates its originating session key inside the gate, and signs out B's orphaned token.
    @Test(.timeLimit(.minutes(2)))
    func aSwitchConfirmationWaitingForTheGateNeverErasesAnInterveningAccount() async throws {
        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-a7-switch-gate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await phone.signUp(name: "ana", handle: "ana")
        let accountA = try #require(ID16(uuidString: await phone.accountID))
        try await phone.engine.closeForTest()

        await #expect(throws: MessagesError.differentAccount) {
            try await phone.engine.signInForDevelopment(name: "ben")
        }
        #expect(await phone.engine.pendingSwitch != nil)

        // B's confirmation then queues at the gate.
        let acquired = await phone.engine.enterLifecycleGate()
        try #require(acquired)
        var gateHeld = true
        let gateID = await phone.engine.lifecycleGateID
        let confirmB = Task { try await phone.engine.confirmAccountSwitch() }

        let accountC: ID16
        let tokenC: String
        let tokenCRaw: Data
        let deviceKeyC: Bytes32
        let accountKeyC: Bytes32
        let signOutsBefore: Int

        do {
            try await eventually("B's switch confirmation waiting at lifecycle gate") {
                await phone.engine.lifecycleGateWaiters.count == 1
            }

            try await LifecycleGateContext.$heldEngines.withValue([gateID]) {
                await #expect(throws: MessagesError.differentAccount) {
                    try await phone.engine.signInForDevelopment(name: "cora")
                }
                try await within("adopt intervening account C") {
                    try await phone.engine.confirmAccountSwitch()
                    try await phone.engine.setHandle("cora")
                }
            }
            try await eventually("intervening account C ready") {
                await phone.probe.account.isReady
            }
            accountC = try #require(ID16(uuidString: await phone.accountID))
            #expect(accountC != accountA)
            tokenC = try #require(await phone.engine.token)
            tokenCRaw = try #require(try secrets.read(.session))
            deviceKeyC = try #require(try secrets.deviceKey()?.publicKey)
            accountKeyC = try #require(try cloud.accountKey(accountC)?.publicKey)
            signOutsBefore = await phaseServer.exact("POST /v1/auth/sign-out")
        } catch {
            if gateHeld {
                gateHeld = false
                await phone.engine.leaveLifecycleGate()
            }
            confirmB.cancel()
            await phone.probe.stop()
            throw error
        }

        gateHeld = false
        await phone.engine.leaveLifecycleGate()
        try await within("stale switch confirmation returns without effect") {
            try await confirmB.value
        }

        #expect(await phone.engine.accountState.isReady)
        let afterStaleConfirmSession = await phone.engine.session
        #expect(afterStaleConfirmSession?.accountID == accountC.uuidString)
        #expect(await phone.engine.token == tokenC)
        #expect(await phone.engine.store != nil)
        #expect(await phone.engine.endNotice == nil)
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: "session.json").path))
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: "messages.sqlite").path))
        #expect(try secrets.read(.session) == tokenCRaw)
        #expect(try secrets.deviceKey()?.publicKey == deviceKeyC)
        #expect(try cloud.accountKey(accountC)?.publicKey == accountKeyC)
        #expect(await phaseServer.exact("POST /v1/auth/sign-out") - signOutsBefore == 1)

        try await phone.engine.closeForTest()
        await phone.probe.stop()
    }

    // MARK: Lifecycle and revocation fixes

    /// Controls when a revocation retry's sleep wakes up.
    private actor SleepGate {
        private var waiting = false
        private var released = false
        private var cancelled = false
        private var continuations: [CheckedContinuation<Void, Never>] = []

        var isWaiting: Bool { waiting }
        var wasCancelled: Bool { cancelled }

        func wait() async {
            if Task.isCancelled {
                cancelled = true
                return
            }
            if released { return }
            waiting = true
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled {
                        cancelled = true
                        continuation.resume()
                    } else if released {
                        continuation.resume()
                    } else {
                        continuations.append(continuation)
                    }
                }
            } onCancel: {
                Task { await self.markCancelled() }
            }
        }

        private func markCancelled() {
            cancelled = true
            let all = continuations
            continuations = []
            for c in all { c.resume() }
        }

        func release() {
            released = true
            let all = continuations
            continuations = []
            for c in all { c.resume() }
        }
    }

    private final class AttemptCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        var value: Int { lock.withLock { count } }

        @discardableResult
        func increment() -> Int {
            lock.withLock {
                count += 1
                return count
            }
        }
    }

    /// Two confirmations and a racing cancel claim the pending switch exactly once: B is adopted
    /// once and its token is never signed out. A cancel that wins never lets confirm adopt the
    /// cancelled switch.
    @Test(.timeLimit(.minutes(2)))
    func duplicateSwitchConfirmationsBehindHeldGateAdoptOnceAndKeepB() async throws {
        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-c4-dup-confirm-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await phone.signUp(name: "ana", handle: "ana")
        let accountA = try #require(ID16(uuidString: await phone.accountID))
        try await phone.engine.closeForTest()

        await #expect(throws: MessagesError.differentAccount) {
            try await phone.engine.signInForDevelopment(name: "ben")
        }
        let pendingB = try #require(await phone.engine.pendingSwitch)
        let tokenB = pendingB.signedIn.session_token
        let tokenBRaw = try #require(Base64URL.decode(tokenB))
        let tokenBID = try #require(AccountLifecycle.tokenID(of: tokenBRaw))

        // The first confirmation claims `pendingSwitch` and parks at the gate; a duplicate and a
        // cancel follow.
        let acquired = await phone.engine.enterLifecycleGate()
        try #require(acquired)
        var gateHeld = true
        let signOutsBefore = await phaseServer.exact("POST /v1/auth/sign-out")

        let confirm1 = Task { try await phone.engine.confirmAccountSwitch() }
        var confirm2: Task<Void, any Error>?
        var cancelRace: Task<Void, Never>?

        do {
            try await eventually("first confirmation claimed pendingSwitch and parked at gate") {
                let waiting = await phone.engine.lifecycleGateWaiters.count == 1
                let claimed = await phone.engine.pendingSwitch == nil
                let claiming = await phone.engine.claimingSwitches[pendingB.id] != nil
                return waiting && claimed && claiming
            }
            let second = Task { try await phone.engine.confirmAccountSwitch() }
            let cancel = Task { await phone.engine.cancelAccountSwitch() }
            confirm2 = second
            cancelRace = cancel
            try await within("second confirmation returns without error") { try await second.value }
            try await within("racing cancel returns cleanly") { await cancel.value }
            let waiterCount = await phone.engine.lifecycleGateWaiters.count
            let claimingEntry = await phone.engine.claimingSwitches[pendingB.id]
            let cancelled = claimingEntry?.cancelled
            #expect(waiterCount == 1)
            #expect(cancelled == true)
        } catch {
            if gateHeld {
                gateHeld = false
                await phone.engine.leaveLifecycleGate()
            }
            confirm1.cancel()
            confirm2?.cancel()
            cancelRace?.cancel()
            await phone.probe.stop()
            throw error
        }

        gateHeld = false
        await phone.engine.leaveLifecycleGate()

        try await within("first confirmation finishes") { try await confirm1.value }

        try await within("ben sets handle after single adoption") {
            try await phone.engine.setHandle("ben")
        }
        try await eventually("ben ready") { await phone.probe.account.isReady }
        let accountB = try #require(ID16(uuidString: await phone.accountID))
        #expect(accountB != accountA)
        #expect(await phone.engine.token == tokenB)
        #expect(try secrets.read(.session) == tokenBRaw)
        #expect(await phaseServer.exact("POST /v1/auth/sign-out") == signOutsBefore)
        #expect(try secrets.signOutTokenIDs().isEmpty)
        let pendingAfterConfirm = try await phone.engine.readPendingSignOutIDs()
        #expect(pendingAfterConfirm.isEmpty)

        // `disposeOrphanedSignInToken` refuses the live session's token, online and offline.
        try await within("online orphan disposal refuses current session token") {
            await phone.engine.disposeOrphanedSignInToken(raw: tokenBRaw, id: tokenBID, encoded: tokenB)
        }
        await phaseServer.fail("/v1/auth/sign-out", times: 1)
        try await within("offline orphan disposal refuses current session token") {
            await phone.engine.disposeOrphanedSignInToken(raw: tokenBRaw, id: tokenBID, encoded: tokenB)
        }
        await phaseServer.fail("/v1/auth/sign-out", times: 0)
        #expect(await phaseServer.exact("POST /v1/auth/sign-out") == signOutsBefore)
        #expect(try secrets.signOutTokenIDs().isEmpty)
        let pendingAfterDispose = try await phone.engine.readPendingSignOutIDs()
        #expect(pendingAfterDispose.isEmpty)
        #expect(await phone.engine.accountState.isReady)

        try await phone.engine.closeForTest()
        await phone.probe.stop()

        let restarted = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        await restarted.engine.boot()
        await restarted.engine.checkEndedAccount()
        await restarted.engine.setActive(true)
        try await eventually("restarted engine keeps B ready and connected") {
            let ready = await restarted.probe.account.isReady
            let connected = await restarted.probe.connection == .connected
            return ready && connected
        }
        let restartedSession = await restarted.engine.session
        #expect(restartedSession?.accountID == accountB.uuidString)
        #expect(await restarted.engine.token == tokenB)
        #expect(try secrets.read(.session) == tokenBRaw)
        #expect(await restarted.engine.store != nil)
        #expect(await phaseServer.exact("POST /v1/auth/sign-out") == signOutsBefore)
        #expect(try secrets.signOutTokenIDs().isEmpty)
        let restartedPending = try await restarted.engine.readPendingSignOutIDs()
        #expect(restartedPending.isEmpty)

        // A cancel that wins the race keeps B and disposes C's token once.
        try await restarted.engine.closeForTest()
        await #expect(throws: MessagesError.differentAccount) {
            try await restarted.engine.signInForDevelopment(name: "cora")
        }
        #expect(await restarted.engine.pendingSwitch != nil)
        let signOutsBeforeCancel = await phaseServer.exact("POST /v1/auth/sign-out")
        await phaseServer.hold("POST /v1/auth/sign-out")
        let cancelC = Task { await restarted.engine.cancelAccountSwitch() }
        do {
            try await eventually("cancel claimed C and held on sign-out") {
                let claimed = await restarted.engine.pendingSwitch == nil
                let waiting = await phaseServer.waitingCount("POST /v1/auth/sign-out") == 1
                return claimed && waiting
            }
            try await within("confirm after cancel returns without adopting C") {
                try await restarted.engine.confirmAccountSwitch()
            }
        } catch {
            await phaseServer.release("POST /v1/auth/sign-out")
            cancelC.cancel()
            await restarted.probe.stop()
            throw error
        }
        await phaseServer.release("POST /v1/auth/sign-out")
        try await within("cancel finishes signing out C") { await cancelC.value }
        let afterCancelSession = await restarted.engine.session
        #expect(afterCancelSession?.accountID == accountB.uuidString)
        #expect(await restarted.engine.token == tokenB)
        #expect(await restarted.engine.accountState.isReady)
        #expect(await phaseServer.exact("POST /v1/auth/sign-out") - signOutsBeforeCancel == 1)

        try await restarted.engine.closeForTest()
        await restarted.probe.stop()
    }

    /// A 200 from a stream connect that started before a newer drain's bare 401 must not clear that
    /// obligation or cancel its retry.
    @Test(.timeLimit(.minutes(2)))
    func aHeldOldStreamConnect200NeverCancelsANewerDrainRevocationRetry() async throws {
        let phaseServer = FakeServer()
        let retryGate = SleepGate()
        let revocationSleeps = Sleeps()
        let recordRevocationSleep: @Sendable (TimeInterval) async -> Void = { seconds in
            revocationSleeps.record(seconds)
            await retryGate.wait()
        }
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x",
            sleep: { _ in await Task.yield() },
            revocationSleep: recordRevocationSleep,
            cloud: InMemorySecretStore()
        )
        try await phone.signUp(name: "ana", handle: "ana")
        let deviceID = try #require(await phone.engine.own?.device)

        // Held from before any bare 401 (`revocationSeq == 0`).
        _ = try await holdNextStreamConnect(phone, on: phaseServer)
        #expect(await phone.engine.revocationSeq == 0)

        let statusBefore = await phaseServer.exact("GET /v1/account/status")
        do {
            await phaseServer.refuse("GET /v1/queue", times: 1, status: 401, code: "session_invalid")
            await phaseServer.refuse("GET /v1/account/status", times: 1, status: 503, code: "unavailable")
            let drained = try await within("newer drain meets bare 401 and 503 status") {
                await phone.engine.drainQueue()
            }
            #expect(!drained)
            try await eventually("revocation retry sleeping for seq 1") {
                await retryGate.isWaiting
            }
            #expect(await phaseServer.exact("GET /v1/account/status") - statusBefore == 1)
            #expect(await phone.engine.revocationSeq == 1)
            #expect(await phone.engine.revocationState == .owed(seq: 1, failures: 1, .bare401))

            let connectsBefore = await phaseServer.streamConnects
            await phaseServer.release("GET /v1/events")
            try await eventually("old stream connect delivered 200") {
                let connected = await phone.probe.connection == .connected
                let opened = await phaseServer.streamConnects > connectsBefore
                return connected && opened
            }
            #expect(await phone.engine.revocationState == .owed(seq: 1, failures: 1, .bare401))
            #expect(await retryGate.wasCancelled == false)

            // With no stream, only the surviving retry can resolve the session.
            try await phone.engine.closeForTest()
            #expect(await phone.engine.active == false)
            #expect(await phone.engine.streamTask == nil)
            #expect(await phone.engine.revocationState == .owed(seq: 1, failures: 1, .bare401))

            await phaseServer.endSessions(of: [deviceID], except: nil, reason: "device_removed")
            await retryGate.release()
        } catch {
            await phaseServer.release("GET /v1/events")
            await retryGate.release()
            await phone.probe.stop()
            throw error
        }
        try await eventually("surviving revocation retry ends session") {
            let engineEnded = await phone.engine.accountState == .signInAgain
            let probeEnded = await phone.probe.account == .signInAgain
            return engineEnded && probeEnded
        }

        #expect(await phaseServer.exact("GET /v1/account/status") - statusBefore == 2)
        #expect(await phone.engine.endNotice == .removed)
        #expect(await phone.probe.sessionEnd == .removed)
        #expect(await phone.engine.token == nil)
        #expect(revocationSleeps.all.count == 1)

        await phone.probe.stop()
    }

    /// A stream 200 clears seq 1 while its retry is in flight, then a new drain creates seq 2. The
    /// old retry's 503 must not swallow seq 2 as `.supersededActive`.
    @Test(.timeLimit(.minutes(2)))
    func anOverlappingRevocationRetrySupersededByStream200NeverSwallowsANewerDrainBare401() async throws {
        let phaseServer = FakeServer()
        let revocationSleeps = Sleeps()
        let recordRevocationSleep: @Sendable (TimeInterval) async -> Void = { seconds in
            revocationSleeps.record(seconds)
            await Task.yield()
        }
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x",
            sleep: { _ in await Task.yield() },
            revocationSleep: recordRevocationSleep,
            cloud: InMemorySecretStore()
        )
        try await phone.signUp(name: "ana", handle: "ana")
        let deviceID = try #require(await phone.engine.own?.device)
        try await phone.engine.closeForTest()

        await phaseServer.hold("GET /v1/account/status")
        await phaseServer.refuse("GET /v1/account/status", times: 1, status: 503, code: "unavailable")
        await phaseServer.refuse("GET /v1/queue", times: 1, status: 401, code: "session_invalid")
        let statusBefore = await phaseServer.exact("GET /v1/account/status")
        let firstDrain = Task { await phone.engine.drainQueue() }
        do {
            try await eventually("initial status ask held") {
                await phaseServer.waitingCount("GET /v1/account/status") == 1
            }
            await phaseServer.releaseNext("GET /v1/account/status")
            _ = try await within("first drain finishes after 503") { await firstDrain.value }
            try await eventually("seq 1 retry is in flight and held on status") {
                let waiting = await phaseServer.waitingCount("GET /v1/account/status") == 1
                let count = await phaseServer.exact("GET /v1/account/status") - statusBefore == 2
                let state = await phone.engine.revocationState == .asking(seq: 1, failures: 1, .bare401)
                return waiting && count && state
            }

            let connectsBefore = await phaseServer.streamConnects
            await phone.engine.setActive(true)
            try await eventually("stream 200 cleared seq 1") {
                let connected = await phone.probe.connection == .connected
                let opened = await phaseServer.streamConnects > connectsBefore
                let cleared = await phone.engine.revocationState == .none
                return connected && opened && cleared
            }
            #expect(await phaseServer.waitingCount("GET /v1/account/status") == 1)

            try await phone.engine.closeForTest()
            #expect(await phone.engine.active == false)
            #expect(await phone.engine.streamTask == nil)

            await phaseServer.refuse("GET /v1/queue", times: 1, status: 401, code: "session_invalid")
            let secondDrain = Task { await phone.engine.drainQueue() }
            try await eventually("new drain bare 401 registered seq 2") {
                let seq = await phone.engine.revocationSeq == 2
                let state = await phone.engine.revocationState == .owed(seq: 2, failures: 0, .bare401)
                return seq && state
            }

            await phaseServer.refuse("GET /v1/account/status", times: 1, status: 503, code: "unavailable")
            await phaseServer.endSessions(of: [deviceID], except: nil, reason: "device_removed")
            await phaseServer.release("GET /v1/account/status")
            _ = try await within("second drain settles after old task 503") { await secondDrain.value }
        } catch {
            await phaseServer.release("GET /v1/account/status")
            firstDrain.cancel()
            await phone.probe.stop()
            throw error
        }

        try await eventually("session asks again by itself for seq 2 and ends with removed") {
            let engineEnded = await phone.engine.accountState == .signInAgain
            let probeEnded = await phone.probe.account == .signInAgain
            return engineEnded && probeEnded
        }

        #expect(await phone.engine.active == false)
        #expect(await phone.engine.streamTask == nil)
        #expect(await phaseServer.exact("GET /v1/account/status") - statusBefore == 3)
        #expect(await phone.engine.endNotice == .removed)
        #expect(await phone.probe.sessionEnd == .removed)
        #expect(await phone.engine.token == nil)
        #expect(revocationSleeps.all.count == 2)

        await phone.probe.stop()
    }

    /// The upkeep that a sign-in starts deletes the first session's private prekeys and tops up.
    /// Read after one full upkeep, the set is the successor's own; an earlier read can see a set
    /// that still changes.
    static func settledPrekeys(_ phone: TestDevice, _ secrets: InMemorySecretStore) async throws -> Set<ID16> {
        try await eventually("the successor's prekey upkeep is idle") { await phone.engine.prekeyUpkeep == false }
        await phone.engine.maintainPrekeys()
        try await eventually("the successor's prekey upkeep is idle again") { await phone.engine.prekeyUpkeep == false }
        return try Set(secrets.prekeyIDs())
    }

    /// The answer records account-only debt with `localErased = true`: account-scoped cleanup runs
    /// once, and the newer session keeps its store, files and device keys.
    @Test(.timeLimit(.minutes(2)))
    func aStaleDeleteAccountAnswerAfterSameAccountSignInPreservesTheSuccessor() async throws {
        // 1. The Keychain is writable.
        do {
            let phaseServer = FakeServer()
            let directory = FileManager.default.temporaryDirectory.appending(path: "plain-c5-same-acct-once-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }

            let secrets = InMemorySecretStore()
            let cloud = InMemorySecretStore()
            let phone = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                directory: directory, cloud: cloud, keyWait: 0.1
            )
            try await phone.signUp(name: "ana", handle: "ana")
            let accountA = try #require(ID16(uuidString: await phone.accountID))
            let token1 = try #require(await phone.engine.token)
            let store1 = try #require(await phone.engine.store)
            try await store1.write { db in
                try db.setEngineValue("test.sameAccountSuccessorMarker", Data("kept".utf8))
            }
            try await phone.engine.closeForTest()

            await phaseServer.answerRaw("/v1/account/delete", Data("{}".utf8))
            await phaseServer.holdAnswers("/v1/account/delete")
            let deleteA = Task { try await phone.engine.deleteAccount() }

            let token2: String
            let token2Raw: Data
            let deviceKey2: Bytes32
            let prekeys2: Set<ID16>
            let proofA = Crypto.random32()
            let deleteAttempts = AttemptCounter()

            do {
                try await eventually("old generation deleteAccount answer held") {
                    await phaseServer.answersWaiting("/v1/account/delete") == 1
                }
                #expect(await phone.engine.deletingAccount == true)

                try await within("same-account re-sign-in while delete answer held") {
                    try await phone.engine.signInForDevelopment(name: "ana")
                }
                try await eventually("same-account successor ready") {
                    await phone.probe.account.isReady
                }
                #expect(await phone.accountID == accountA.uuidString)
                token2 = try #require(await phone.engine.token)
                #expect(token2 != token1)
                token2Raw = try #require(try secrets.read(.session))
                deviceKey2 = try #require(try secrets.deviceKey()?.publicKey)
                // The stale delete must leave exactly this set.
                prekeys2 = try await Self.settledPrekeys(phone, secrets)
                #expect(!prekeys2.isEmpty)
                #expect(await phone.engine.deletingAccount == false)

                try ResetProofVault(secrets).record(proofA, .proof(accountA), nowMs: 100_000)
                let countAccountKeyDelete: @Sendable (SecretItem) -> Bool = { item in
                    if case .accountKey(let id) = item, id == accountA {
                        deleteAttempts.increment()
                    }
                    return false
                }
                cloud.refusesDelete = countAccountKeyDelete
            } catch {
                cloud.refusesDelete = nil
                await phaseServer.releaseAnswers("/v1/account/delete")
                deleteA.cancel()
                await phone.probe.stop()
                throw error
            }

            await phaseServer.releaseAnswers("/v1/account/delete")
            try await within("stale deleteAccount finishes without erasing same-account successor") {
                try await deleteA.value
            }

            let sessionFile = directory.appending(path: "session.json")
            let storeFile = directory.appending(path: "messages.sqlite")
            #expect(deleteAttempts.value == 1)
            #expect(try await phone.engine.readPendingDeletes().isEmpty)
            #expect(await phone.engine.hasPendingFolderErase() == false)
            #expect(try !ResetProofVault(secrets).holds(proofA))
            #expect(try cloud.accountKey(accountA) == nil)
            #expect(try secrets.read(.localAccountKey(accountA)) == nil)
            #expect(await phone.engine.accountState.isReady)
            #expect(await phone.probe.account.isReady)
            #expect(await phone.engine.endNotice == nil)
            #expect(await phone.probe.sessionEnd == nil)
            #expect(await phone.engine.token == token2)
            #expect(await phone.engine.store != nil)
            #expect(FileManager.default.fileExists(atPath: sessionFile.path))
            #expect(FileManager.default.fileExists(atPath: storeFile.path))
            #expect(try secrets.read(.session) == token2Raw)
            #expect(try secrets.deviceKey()?.publicKey == deviceKey2)
            #expect(try Set(secrets.prekeyIDs()) == prekeys2)

            await phone.engine.setActive(false)
            await phone.engine.setActive(true)
            try await eventually("activation keeps same-account successor connected") {
                let ready = await phone.probe.account.isReady
                let connected = await phone.probe.connection == .connected
                return ready && connected
            }
            #expect(deleteAttempts.value == 1)
            #expect(await phone.engine.accountState.isReady)
            #expect(await phone.engine.endNotice == nil)
            #expect(await phone.probe.sessionEnd == nil)

            try await phone.engine.closeForTest()
            await phone.probe.stop()

            let restarted = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                directory: directory, cloud: cloud, keyWait: 0.1
            )
            await restarted.engine.boot()
            await restarted.engine.checkEndedAccount()
            await restarted.engine.setActive(true)
            try await eventually("restarted same-account successor ready and connected") {
                let ready = await restarted.probe.account.isReady
                let connected = await restarted.probe.connection == .connected
                return ready && connected
            }
            #expect(await restarted.engine.accountState.isReady)
            #expect(await restarted.engine.endNotice == nil)
            #expect(await restarted.probe.sessionEnd == nil)
            let restartedSession = await restarted.engine.session
            #expect(restartedSession?.accountID == accountA.uuidString)
            #expect(await restarted.engine.token == token2)
            #expect(FileManager.default.fileExists(atPath: sessionFile.path))
            #expect(FileManager.default.fileExists(atPath: storeFile.path))
            #expect(try secrets.read(.session) == token2Raw)
            #expect(try secrets.deviceKey()?.publicKey == deviceKey2)
            #expect(try Set(secrets.prekeyIDs()) == prekeys2)
            let restartedStore = try #require(await restarted.engine.store)
            let marker = try await restartedStore.read { db in try db.engineValue("test.sameAccountSuccessorMarker") }
            #expect(marker == Data("kept".utf8))
            #expect(try await restarted.engine.readPendingDeletes().isEmpty)
            #expect(deleteAttempts.value == 1, "account-scoped cleanup must run once")

            cloud.refusesDelete = nil
            try await restarted.engine.closeForTest()
            await restarted.probe.stop()
        }

        // 2. The Keychain refuses the account-key deletion at first: the debt survives a restart
        // and finishes once on activation.
        do {
            let phaseServer = FakeServer()
            let directory = FileManager.default.temporaryDirectory.appending(path: "plain-c5-same-acct-debt-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }

            let secrets = InMemorySecretStore()
            let cloud = InMemorySecretStore()
            let phone = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                directory: directory, cloud: cloud, keyWait: 0.1
            )
            try await phone.signUp(name: "ana", handle: "ana")
            let accountA = try #require(ID16(uuidString: await phone.accountID))
            let store1 = try #require(await phone.engine.store)
            try await store1.write { db in
                try db.setEngineValue("test.sameAccountDebtMarker", Data("kept-debt".utf8))
            }
            try await phone.engine.closeForTest()

            await phaseServer.answerRaw("/v1/account/delete", Data("{}".utf8))
            await phaseServer.holdAnswers("/v1/account/delete")
            let deleteA = Task { try await phone.engine.deleteAccount() }

            let token2: String
            let token2Raw: Data
            let deviceKey2: Bytes32
            let prekeys2: Set<ID16>
            let allowKeyDelete = Flag()
            let completedDeletes = AttemptCounter()

            do {
                try await eventually("debt phase: deleteAccount answer held") {
                    await phaseServer.answersWaiting("/v1/account/delete") == 1
                }
                try await within("debt phase: same-account re-sign-in") {
                    try await phone.engine.signInForDevelopment(name: "ana")
                }
                try await eventually("debt phase: successor ready") {
                    await phone.probe.account.isReady
                }
                token2 = try #require(await phone.engine.token)
                token2Raw = try #require(try secrets.read(.session))
                deviceKey2 = try #require(try secrets.deviceKey()?.publicKey)
                prekeys2 = try await Self.settledPrekeys(phone, secrets)

                let gateAccountKeyDelete: @Sendable (SecretItem) -> Bool = { item in
                    switch item {
                    case .accountKey(let id) where id == accountA:
                        if allowKeyDelete.isSet {
                            completedDeletes.increment()
                            return false
                        }
                        return true
                    case .syncedAccountKey(let id, _) where id == accountA:
                        return !allowKeyDelete.isSet
                    default:
                        return false
                    }
                }
                cloud.refusesDelete = gateAccountKeyDelete
            } catch {
                cloud.refusesDelete = nil
                await phaseServer.releaseAnswers("/v1/account/delete")
                deleteA.cancel()
                await phone.probe.stop()
                throw error
            }

            await phaseServer.releaseAnswers("/v1/account/delete")
            try await within("debt phase: stale deleteAccount records account-only localErased debt") {
                try await deleteA.value
            }

            let sessionFile = directory.appending(path: "session.json")
            let storeFile = directory.appending(path: "messages.sqlite")
            #expect(
                try await phone.engine.readPendingDeletes()[accountA]
                    == AccountLifecycle.PendingDelete(scope: .accountOnly, localErased: true, secretsDeleted: false)
            )
            #expect(await phone.engine.hasPendingFolderErase() == false)
            #expect(await phone.engine.accountState.isReady)
            #expect(await phone.probe.account.isReady)
            #expect(await phone.engine.endNotice == nil)
            try await phone.engine.closeForTest()
            await phone.probe.stop()

            let restarted = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                directory: directory, cloud: cloud, keyWait: 0.1
            )
            await restarted.engine.boot()
            await restarted.engine.checkEndedAccount()
            #expect(await restarted.engine.accountState.isReady)
            #expect(await restarted.engine.endNotice == nil)
            #expect(await restarted.engine.token == token2)
            #expect(await restarted.engine.store != nil)
            #expect(FileManager.default.fileExists(atPath: sessionFile.path))
            #expect(FileManager.default.fileExists(atPath: storeFile.path))
            #expect(
                try await restarted.engine.readPendingDeletes()[accountA]
                    == AccountLifecycle.PendingDelete(scope: .accountOnly, localErased: true, secretsDeleted: false)
            )

            allowKeyDelete.set()
            await restarted.engine.setActive(true)
            try await eventually("debt phase: activation finishes account-scoped cleanup") {
                let empty = (try? await restarted.engine.readPendingDeletes().isEmpty) == true
                let connected = await restarted.probe.connection == .connected
                return empty && connected
            }
            #expect(completedDeletes.value == 1)
            #expect(try cloud.accountKey(accountA) == nil)
            #expect(await restarted.engine.accountState.isReady)
            #expect(await restarted.probe.account.isReady)
            #expect(await restarted.engine.endNotice == nil)
            #expect(await restarted.probe.sessionEnd == nil)
            #expect(await restarted.engine.token == token2)
            #expect(try secrets.read(.session) == token2Raw)
            #expect(try secrets.deviceKey()?.publicKey == deviceKey2)
            #expect(try Set(secrets.prekeyIDs()) == prekeys2)
            let restartedStore = try #require(await restarted.engine.store)
            let marker = try await restartedStore.read { db in try db.engineValue("test.sameAccountDebtMarker") }
            #expect(marker == Data("kept-debt".utf8))

            cloud.refusesDelete = nil
            try await restarted.engine.closeForTest()
            await restarted.probe.stop()
        }
    }

    /// The switch aborts and the folder-erase obligation survives a restart; B adopts a clean
    /// folder once removal works.
    @Test(.timeLimit(.minutes(2)))
    func anAccountSwitchWithFailedProfilePhotoRemovalNeverShowsOldPhotoToNextAccount() async throws {
        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-a5-photo-erase-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await phone.signUp(name: "ana", handle: "ana")
        let accountA = try #require(ID16(uuidString: await phone.accountID))
        let photoA = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x01, 0x02, 0x03, 0x04])
        try await within("set A profile photo") {
            try await phone.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: photoA))
        }
        try await eventually("A profile photo emitted") {
            await phone.probe.profile.photoJPEG == photoA
        }
        let profilePhotoFile = directory.appending(path: "profile-photo.jpg")
        let pendingEraseFile = directory.appending(path: "pending-folder-erase")
        #expect(FileManager.default.fileExists(atPath: profilePhotoFile.path))
        try await phone.engine.closeForTest()

        await #expect(throws: MessagesError.differentAccount) {
            try await phone.engine.signInForDevelopment(name: "ben")
        }
        #expect(await phone.engine.pendingSwitch != nil)
        let pendingSession = await phone.engine.session
        #expect(pendingSession?.accountID == accountA.uuidString)

        await phone.engine.setProfilePhotoRemoveFails(true)
        await #expect(throws: MessagesError.server(code: "keychain")) {
            try await phone.engine.confirmAccountSwitch()
        }
        #expect(await phone.engine.session == nil)
        #expect(await phone.engine.store == nil)
        #expect(await phone.engine.accountState == .signedOut)
        #expect(await phone.engine.hasPendingFolderErase() == true)
        #expect(FileManager.default.fileExists(atPath: profilePhotoFile.path))
        #expect(FileManager.default.fileExists(atPath: pendingEraseFile.path))
        #expect(phone.engine.publishedProfile.photoJPEG == nil)

        await #expect(throws: MessagesError.server(code: "keychain")) {
            _ = try await phone.engine.openStore()
        }
        await #expect(throws: MessagesError.server(code: "keychain")) {
            try await phone.engine.signInForDevelopment(name: "ben")
        }
        #expect(await phone.engine.session == nil)
        #expect(phone.engine.publishedProfile.photoJPEG == nil)
        try await phone.engine.closeForTest()
        await phone.probe.stop()

        let blocked = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        await blocked.engine.setProfilePhotoRemoveFails(true)
        await blocked.engine.boot()
        await blocked.engine.checkEndedAccount()
        #expect(await blocked.engine.accountState == .signedOut)
        #expect(await blocked.engine.hasPendingFolderErase() == true)
        #expect(FileManager.default.fileExists(atPath: profilePhotoFile.path))
        #expect(FileManager.default.fileExists(atPath: pendingEraseFile.path))
        await #expect(throws: MessagesError.server(code: "keychain")) {
            _ = try await blocked.engine.openStore()
        }
        await #expect(throws: MessagesError.server(code: "keychain")) {
            try await blocked.engine.signInForDevelopment(name: "ben")
        }
        #expect(await blocked.engine.session == nil)
        #expect(blocked.engine.publishedProfile.photoJPEG == nil)
        try await blocked.engine.closeForTest()
        await blocked.probe.stop()

        let recovered = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        await recovered.engine.boot()
        try await within("ben adopts after profile photo clearance succeeds") {
            try await recovered.signUp(name: "ben", handle: "ben")
        }
        let accountB = try #require(ID16(uuidString: await recovered.accountID))
        #expect(accountB != accountA)
        #expect(await recovered.engine.accountState.isReady)
        #expect(await recovered.engine.hasPendingFolderErase() == false)
        #expect(!FileManager.default.fileExists(atPath: profilePhotoFile.path))
        #expect(!FileManager.default.fileExists(atPath: pendingEraseFile.path))
        #expect(await recovered.engine.ownPhoto() == nil)
        #expect(recovered.engine.publishedProfile.photoJPEG == nil)
        let readyPhoto = await recovered.probe.profileWhenReady?.photoJPEG
        #expect(readyPhoto == nil)

        try await recovered.engine.closeForTest()
        await recovered.probe.stop()
    }

    /// Holding `.profile` events keeps the check from depending on how fast the stream delivers.
    @MainActor @Test(.timeLimit(.minutes(2)))
    func aFailedAccountSwitchClearsTheOldPhotoBeforeTheStreamEventLands() async throws {
        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-a5-photo-before-event-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await phone.signUp(name: "ana", handle: "ana")
        let photoA = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x01, 0x02, 0x03, 0x04])
        try await within("set A profile photo") {
            try await phone.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: photoA))
        }
        try await eventually("A profile photo emitted") {
            await phone.probe.profile.photoJPEG == photoA
        }

        let service = MessagesService(backend: phone.engine)
        try await eventually("service has A profile photo") {
            await MainActor.run { service.profile.photoJPEG == photoA }
        }
        try await phone.engine.closeForTest()

        await #expect(throws: MessagesError.differentAccount) {
            try await phone.engine.signInForDevelopment(name: "ben")
        }
        await phone.engine.setProfilePhotoRemoveFails(true)
        await phone.engine.setProfileEventsHeldForTest(true)
        await #expect(throws: MessagesError.server(code: "keychain")) {
            try await service.confirmAccountSwitch()
        }
        #expect(service.profile.photoJPEG == nil, "the old account's photo still showed after the failed switch")

        await phone.engine.setProfileEventsHeldForTest(false)
        try await eventually("profile photo cleared on service and probe after release") {
            let servicePhoto = await MainActor.run { service.profile.photoJPEG }
            let probePhoto = await phone.probe.profile.photoJPEG
            return servicePhoto == nil && probePhoto == nil
        }

        await phone.engine.setProfilePhotoRemoveFails(false)
        try await phone.engine.closeForTest()
        await phone.probe.stop()
    }

    // MARK: Lifecycle and revocation fixes

    /// While a newer obligation (seq 2) waits, seq 1's `active` answer must not trigger the
    /// bare-401 fallback; seq 2 asks and applies its own answer.
    @Test(.timeLimit(.minutes(2)))
    func anOlderActiveStatusAnswerNeverEndsSessionUnderneathANewerObligation() async throws {
        // 1. The first ask of seq 1.
        do {
            let phaseServer = FakeServer()
            let phone = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x",
                sleep: { _ in await Task.yield() },
                cloud: InMemorySecretStore()
            )
            try await phone.signUp(name: "ana", handle: "ana")
            let deviceID = try #require(await phone.engine.own?.device)
            try await phone.engine.closeForTest()

            let statusBefore = await phaseServer.exact("GET /v1/account/status")
            await phaseServer.holdAnswers("/v1/account/status")
            await phaseServer.refuse("GET /v1/queue", times: 1, status: 401, code: "session_invalid")
            let drain1 = Task { await phone.engine.drainQueue() }
            var drain2: Task<Bool, Never>?

            do {
                try await eventually("seq 1 initial active answer held") {
                    let waiting = await phaseServer.answersWaiting("/v1/account/status") == 1
                    let seq = await phone.engine.revocationSeq == 1
                    let state = await phone.engine.revocationState == .asking(seq: 1, failures: 0, .bare401)
                    return waiting && seq && state
                }
                await phaseServer.stopHoldingAnswers("/v1/account/status")
                await phaseServer.endSessions(of: [deviceID], except: nil, reason: "device_removed")
                await phaseServer.refuse("GET /v1/queue", times: 1, status: 401, code: "session_invalid")

                let second = Task { await phone.engine.drainQueue() }
                drain2 = second
                try await eventually("seq 2 waiting behind seq 1 initial ask") {
                    let seq = await phone.engine.revocationSeq == 2
                    let state = await phone.engine.revocationState == .owed(seq: 2, failures: 0, .bare401)
                    return seq && state
                }

                await phaseServer.releaseAnswers("/v1/account/status")
                _ = try await within("first drain finishes without bare-ending session") { await drain1.value }
                _ = try await within("second drain asks status for seq 2 and applies removed") { await second.value }
            } catch {
                await phaseServer.releaseAnswers("/v1/account/status")
                drain1.cancel()
                drain2?.cancel()
                await phone.probe.stop()
                throw error
            }

            try await eventually("session ends with device_removed from seq 2") {
                let engineEnded = await phone.engine.accountState == .signInAgain
                let probeEnded = await phone.probe.account == .signInAgain
                return engineEnded && probeEnded
            }
            #expect(await phaseServer.exact("GET /v1/account/status") - statusBefore == 2)
            #expect(await phone.engine.endNotice == .removed)
            #expect(await phone.probe.sessionEnd == .removed)
            #expect(await phone.engine.token == nil)
            #expect(await phone.engine.active == false)
            #expect(await phone.engine.streamTask == nil)

            await phone.probe.stop()
        }

        // 2. The retry of seq 1.
        do {
            let phaseServer = FakeServer()
            let retryGate = SleepGate()
            let revocationSleeps = Sleeps()
            let recordRevocationSleep: @Sendable (TimeInterval) async -> Void = { seconds in
                revocationSleeps.record(seconds)
                await retryGate.wait()
            }
            let phone = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x",
                sleep: { _ in await Task.yield() },
                revocationSleep: recordRevocationSleep,
                cloud: InMemorySecretStore()
            )
            try await phone.signUp(name: "ana", handle: "ana")
            let deviceID = try #require(await phone.engine.own?.device)
            try await phone.engine.closeForTest()

            let statusBefore = await phaseServer.exact("GET /v1/account/status")
            var drain2: Task<Bool, Never>?
            do {
                await phaseServer.refuse("GET /v1/queue", times: 1, status: 401, code: "session_invalid")
                await phaseServer.refuse("GET /v1/account/status", times: 1, status: 503, code: "unavailable")
                _ = try await within("initial drain schedules seq 1 retry after 503") {
                    await phone.engine.drainQueue()
                }
                try await eventually("seq 1 retry parked on sleep gate") {
                    await retryGate.isWaiting
                }
                #expect(await phaseServer.exact("GET /v1/account/status") - statusBefore == 1)
                #expect(await phone.engine.revocationState == .owed(seq: 1, failures: 1, .bare401))

                await phaseServer.holdAnswers("/v1/account/status")
                await retryGate.release()
                try await eventually("seq 1 retry active answer held") {
                    let waiting = await phaseServer.answersWaiting("/v1/account/status") == 1
                    let count = await phaseServer.exact("GET /v1/account/status") - statusBefore == 2
                    let state = await phone.engine.revocationState == .asking(seq: 1, failures: 1, .bare401)
                    return waiting && count && state
                }

                await phaseServer.stopHoldingAnswers("/v1/account/status")
                await phaseServer.endSessions(of: [deviceID], except: nil, reason: "device_removed")
                await phaseServer.refuse("GET /v1/queue", times: 1, status: 401, code: "session_invalid")

                let second = Task { await phone.engine.drainQueue() }
                drain2 = second
                try await eventually("seq 2 waiting behind seq 1 retry") {
                    let seq = await phone.engine.revocationSeq == 2
                    let state = await phone.engine.revocationState == .owed(seq: 2, failures: 1, .bare401)
                    return seq && state
                }

                await phaseServer.releaseAnswers("/v1/account/status")
                _ = try await within("second drain asks status for seq 2 and applies removed") { await second.value }
            } catch {
                await retryGate.release()
                await phaseServer.releaseAnswers("/v1/account/status")
                drain2?.cancel()
                await phone.probe.stop()
                throw error
            }

            try await eventually("session ends with device_removed from seq 2 after seq 1 retry active") {
                let engineEnded = await phone.engine.accountState == .signInAgain
                let probeEnded = await phone.probe.account == .signInAgain
                return engineEnded && probeEnded
            }
            #expect(await phaseServer.exact("GET /v1/account/status") - statusBefore == 3)
            #expect(await phone.engine.endNotice == .removed)
            #expect(await phone.probe.sessionEnd == .removed)
            #expect(await phone.engine.token == nil)
            #expect(revocationSleeps.all.count == 1)

            await phone.probe.stop()
        }
    }

    /// The photo survives with no `session.json` and no marker: it counts as an owed folder erase
    /// that blocks store open and adoption.
    @Test(.timeLimit(.minutes(2)))
    func ownerlessProfilePhotoWithoutSessionFileIsClearedBeforeNextAccountAdopts() async throws {
        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-c4-ownerless-photo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await phone.signUp(name: "ana", handle: "ana")
        let accountA = try #require(ID16(uuidString: await phone.accountID))
        let photoA = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x09, 0x08, 0x07, 0x06])
        try await within("set A profile photo") {
            try await phone.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: photoA))
        }
        try await eventually("A profile photo emitted") {
            await phone.probe.profile.photoJPEG == photoA
        }
        let profilePhotoFile = directory.appending(path: "profile-photo.jpg")
        #expect(FileManager.default.fileExists(atPath: profilePhotoFile.path))
        try await phone.engine.closeForTest()
        await phone.probe.stop()

        for name in ["session.json", "pending-folder-erase", "pending-deletes.json"] + MessagesEngine.storeFileNames {
            try? FileManager.default.removeItem(at: directory.appending(path: name))
        }
        try? secrets.delete(.session)
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "session.json").path))
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "pending-folder-erase").path))
        #expect(FileManager.default.fileExists(atPath: profilePhotoFile.path))

        // 1. Removing the photo fails.
        let blocked = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        await blocked.engine.setProfilePhotoRemoveFails(true)
        await blocked.engine.boot()
        #expect(await blocked.engine.accountState == .signedOut)
        #expect(await blocked.engine.hasPendingFolderErase() == true)
        #expect(await blocked.engine.ownPhoto() == nil)
        await #expect(throws: MessagesError.server(code: "keychain")) {
            _ = try await blocked.engine.openStore()
        }
        await #expect(throws: MessagesError.server(code: "keychain")) {
            try await blocked.engine.signInForDevelopment(name: "ben")
        }
        #expect(await blocked.engine.session == nil)
        #expect(await blocked.probe.profile.photoJPEG == nil)
        #expect(FileManager.default.fileExists(atPath: profilePhotoFile.path))
        try await blocked.engine.closeForTest()
        await blocked.probe.stop()

        // The failed erase above wrote a marker; the next case must run without one.
        try? FileManager.default.removeItem(at: directory.appending(path: "pending-folder-erase"))
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "pending-folder-erase").path))

        // 2. Adoption right after boot, without `checkEndedAccount()` first.
        let directAdopt = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        await directAdopt.engine.boot()
        #expect(await directAdopt.engine.hasPendingFolderErase() == true)
        await #expect(throws: MessagesError.server(code: "keychain")) {
            _ = try await directAdopt.engine.openStore()
        }
        try await within("ben adopts after ownerless photo is cleared") {
            try await directAdopt.signUp(name: "ben", handle: "ben")
        }
        let accountB = try #require(ID16(uuidString: await directAdopt.accountID))
        #expect(accountB != accountA)
        #expect(await directAdopt.engine.accountState.isReady)
        #expect(await directAdopt.engine.hasPendingFolderErase() == false)
        #expect(!FileManager.default.fileExists(atPath: profilePhotoFile.path))
        #expect(await directAdopt.engine.ownPhoto() == nil)
        #expect(await directAdopt.probe.profile.photoJPEG == nil)
        let readyPhoto = await directAdopt.probe.profileWhenReady?.photoJPEG
        #expect(readyPhoto == nil)

        try await directAdopt.engine.closeForTest()
        await directAdopt.probe.stop()
    }

    /// `.erase` aborts before it touches the session, store or photo, and a switch waits until the
    /// marker can be written.
    @Test(.timeLimit(.minutes(2)))
    func signOutWithFailedFolderEraseMarkerWriteKeepsSessionAndBlocksSwitch() async throws {
        // 1. A live Sign Out: `.keepPending` commits, `.erase` fails.
        do {
            let phaseServer = FakeServer()
            let directory = FileManager.default.temporaryDirectory.appending(path: "plain-c4-signout-marker-live-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }

            let secrets = InMemorySecretStore()
            let cloud = InMemorySecretStore()
            let phone = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                directory: directory, cloud: cloud, keyWait: 0.1
            )
            try await phone.signUp(name: "ana", handle: "ana")
            let accountA = try #require(ID16(uuidString: await phone.accountID))
            let tokenA = try #require(await phone.engine.token)
            let tokenARaw = try #require(try secrets.read(.session))
            let tokenAID = try #require(AccountLifecycle.tokenID(of: tokenARaw))
            let photoA = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x0A, 0x0B, 0x0C, 0x0D])
            try await within("set A profile photo") {
                try await phone.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: photoA))
            }
            let sessionFile = directory.appending(path: "session.json")
            let storeFile = directory.appending(path: "messages.sqlite")
            let profilePhotoFile = directory.appending(path: "profile-photo.jpg")
            #expect(FileManager.default.fileExists(atPath: sessionFile.path))
            #expect(FileManager.default.fileExists(atPath: storeFile.path))
            #expect(FileManager.default.fileExists(atPath: profilePhotoFile.path))
            try await phone.engine.closeForTest()

            await phone.engine.setPendingFolderEraseWriteFails(true)
            try await within("sign out with failing folder-erase marker write") {
                try await phone.engine.signOut()
            }
            let afterFailedSignOutSession = await phone.engine.session
            #expect(afterFailedSignOutSession?.accountID == accountA.uuidString)
            #expect(await phone.engine.token == tokenA)
            #expect(FileManager.default.fileExists(atPath: sessionFile.path))
            #expect(FileManager.default.fileExists(atPath: storeFile.path))
            #expect(FileManager.default.fileExists(atPath: profilePhotoFile.path))
            #expect(try secrets.read(.session) == tokenARaw)
            let pendingWhileMarkerFailed = try await phone.engine.readPendingSignOutIDs()
            #expect(pendingWhileMarkerFailed.contains(tokenAID))

            await #expect(throws: MessagesError.differentAccount) {
                try await phone.engine.signInForDevelopment(name: "ben")
            }
            await #expect(throws: MessagesError.server(code: "keychain")) {
                try await phone.engine.confirmAccountSwitch()
            }
            let afterFailedSwitchSession = await phone.engine.session
            #expect(afterFailedSwitchSession?.accountID == accountA.uuidString)
            #expect(FileManager.default.fileExists(atPath: sessionFile.path))
            await phone.engine.cancelAccountSwitch()

            await phone.engine.setPendingFolderEraseWriteFails(false)
            try await within("start finishes interrupted sign-out after marker writes recover") {
                await phone.engine.checkEndedAccount()
            }
            #expect(await phone.engine.session == nil)
            #expect(await phone.engine.accountState == .signedOut)
            #expect(!FileManager.default.fileExists(atPath: sessionFile.path))
            #expect(!FileManager.default.fileExists(atPath: storeFile.path))
            #expect(!FileManager.default.fileExists(atPath: profilePhotoFile.path))
            let pendingAfterMarkerRecovered = try await phone.engine.readPendingSignOutIDs()
            #expect(pendingAfterMarkerRecovered.isEmpty)

            try await phone.engine.closeForTest()
            await phone.probe.stop()

            let ben = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                directory: directory, cloud: cloud, keyWait: 0.1
            )
            try await within("ben signs up cleanly after interrupted sign-out clears") {
                try await ben.signUp(name: "ben", handle: "ben")
            }
            #expect(await ben.accountID != accountA.uuidString)
            #expect(await ben.engine.ownPhoto() == nil)
            #expect(await ben.probe.profile.photoJPEG == nil)
            let readyPhoto = await ben.probe.profileWhenReady?.photoJPEG
            #expect(readyPhoto == nil)

            try await ben.engine.closeForTest()
            await ben.probe.stop()
        }

        // 2. A Sign Out of an invalid session, whose `.erase` has the `.abort` policy.
        do {
            let phaseServer = FakeServer()
            let directory = FileManager.default.temporaryDirectory.appending(path: "plain-c4-signout-marker-invalid-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }

            let secrets = InMemorySecretStore()
            let cloud = InMemorySecretStore()
            let phone = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                directory: directory, cloud: cloud, keyWait: 0.1
            )
            try await phone.signUp(name: "ana", handle: "ana")
            let accountA = try #require(ID16(uuidString: await phone.accountID))
            try await phone.engine.closeForTest()
            await phone.engine.handleSessionError(
                APIError.http(status: 401, code: "session_invalid", body: Data(), retryAfter: nil)
            )
            #expect(await phone.engine.accountState == .signInAgain)

            let sessionFile = directory.appending(path: "session.json")
            await phone.engine.setPendingFolderEraseWriteFails(true)
            await #expect(throws: MessagesError.server(code: "keychain")) {
                try await phone.engine.signOut()
            }
            let afterInvalidSignOutSession = await phone.engine.session
            #expect(afterInvalidSignOutSession?.accountID == accountA.uuidString)
            #expect(await phone.engine.accountState == .signInAgain)
            #expect(FileManager.default.fileExists(atPath: sessionFile.path))

            try await phone.engine.closeForTest()
            await phone.probe.stop()
        }
    }

    /// The marker is read once, shared between planner and executor, and a failed read never makes
    /// `localErased = false` debt.
    @Test(.timeLimit(.minutes(2)))
    func aTransientFolderEraseMarkerReadFailureDuringStaleDeleteNeverErasesSameAccountSuccessor() async throws {
        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-a3-unreadable-marker-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await phone.signUp(name: "ana", handle: "ana")
        let accountA = try #require(ID16(uuidString: await phone.accountID))
        let store1 = try #require(await phone.engine.store)
        try await store1.write { db in
            try db.setEngineValue("test.a3SuccessorMarker", Data("survived-a3".utf8))
        }
        try await phone.engine.closeForTest()

        await phaseServer.answerRaw("/v1/account/delete", Data("{}".utf8))
        await phaseServer.holdAnswers("/v1/account/delete")
        let deleteA = Task { try await phone.engine.deleteAccount() }

        let token2: String
        let token2Raw: Data
        let deviceKey2: Bytes32
        let prekeys2: Set<ID16>
        let allowKeyDelete = Flag()
        let readsBeforeStaleAnswer: Int

        do {
            try await eventually("A3: stale deleteAccount answer held") {
                await phaseServer.answersWaiting("/v1/account/delete") == 1
            }
            try await within("A3: same-account re-sign-in") {
                try await phone.engine.signInForDevelopment(name: "ana")
            }
            try await eventually("A3: same-account successor ready") {
                await phone.probe.account.isReady
            }
            token2 = try #require(await phone.engine.token)
            token2Raw = try #require(try secrets.read(.session))
            deviceKey2 = try #require(try secrets.deviceKey()?.publicKey)
            prekeys2 = try await Self.settledPrekeys(phone, secrets)

            // So the recorded PendingDelete stays on disk for inspection.
            let gateDelete: @Sendable (SecretItem) -> Bool = { item in
                switch item {
                case .accountKey(let id) where id == accountA,
                     .syncedAccountKey(let id, _) where id == accountA:
                    return !allowKeyDelete.isSet
                default:
                    return false
                }
            }
            cloud.refusesDelete = gateDelete
            await phone.engine.setPendingFolderEraseReadFails(true)
            readsBeforeStaleAnswer = await phone.engine.pendingFolderEraseReads
        } catch {
            cloud.refusesDelete = nil
            await phone.engine.setPendingFolderEraseReadFails(false)
            await phaseServer.releaseAnswers("/v1/account/delete")
            deleteA.cancel()
            await phone.probe.stop()
            throw error
        }

        await phaseServer.releaseAnswers("/v1/account/delete")
        try await within("A3: stale deleteAccount finishes under transient marker read failure") {
            try await deleteA.value
        }

        #expect(await phone.engine.pendingFolderEraseReads - readsBeforeStaleAnswer == 1)
        #expect(
            try await phone.engine.readPendingDeletes()[accountA]
                == AccountLifecycle.PendingDelete(scope: .accountOnly, localErased: true, secretsDeleted: false)
        )
        #expect(await phone.engine.accountState.isReady)
        #expect(await phone.probe.account.isReady)

        await phone.engine.setPendingFolderEraseReadFails(false)
        #expect(await phone.engine.hasPendingFolderErase() == false)
        await phone.engine.checkEndedAccount()
        #expect(await phone.engine.accountState.isReady)
        #expect(await phone.engine.token == token2)
        #expect(await phone.engine.store != nil)

        try await phone.engine.closeForTest()
        await phone.probe.stop()

        let restarted = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        await restarted.engine.boot()
        await restarted.engine.checkEndedAccount()
        #expect(await restarted.engine.accountState.isReady)
        #expect(await restarted.engine.token == token2)
        #expect(await restarted.engine.store != nil)

        allowKeyDelete.set()
        await restarted.engine.setActive(true)
        try await eventually("A3: account-only secret debt finishes without erasing successor") {
            let empty = (try? await restarted.engine.readPendingDeletes().isEmpty) == true
            let connected = await restarted.probe.connection == .connected
            return empty && connected
        }

        let sessionFile = directory.appending(path: "session.json")
        let storeFile = directory.appending(path: "messages.sqlite")
        #expect(await restarted.engine.accountState.isReady)
        #expect(await restarted.probe.account.isReady)
        #expect(await restarted.engine.endNotice == nil)
        #expect(await restarted.probe.sessionEnd == nil)
        #expect(await restarted.engine.token == token2)
        #expect(FileManager.default.fileExists(atPath: sessionFile.path))
        #expect(FileManager.default.fileExists(atPath: storeFile.path))
        #expect(try secrets.read(.session) == token2Raw)
        #expect(try secrets.deviceKey()?.publicKey == deviceKey2)
        #expect(try Set(secrets.prekeyIDs()) == prekeys2)
        let restartedStore = try #require(await restarted.engine.store)
        let marker = try await restartedStore.read { db in try db.engineValue("test.a3SuccessorMarker") }
        #expect(marker == Data("survived-a3".utf8))

        cloud.refusesDelete = nil
        try await restarted.engine.closeForTest()
        await restarted.probe.stop()
    }

    /// Backgrounding cancelled the stream task but left the session live: the refusal still counts,
    /// and its body is read despite the cancellation.
    @Test(.timeLimit(.minutes(2)))
    func aHeldStream401ReleasedAfterBackgroundCancellationStillRevokesJoinedKey() async throws {
        // 1. A bare 401 on a scan-joined phone.
        do {
            let phaseServer = FakeServer()
            let directory = FileManager.default.temporaryDirectory.appending(path: "plain-c6-cancelled-401-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }

            let (owner, joined, account) = try await joinedPhoneByScan(directory: directory, on: phaseServer)
            let joinedDevice = try #require(await joined.engine.own?.device)
            let joinedPublicKey = try #require(try joined.secrets.localAccountKey(account)?.key.publicKey)
            #expect(try joined.secrets.localAccountKey(account)?.provenance == .joined)
            let initialSession = await joined.engine.session
            #expect(initialSession?.joinCheckpointKey == joinedPublicKey.hex)

            let oldStream = try await holdNextStreamConnect(joined, on: phaseServer)
            let enrollsBefore = await phaseServer.exact("POST /v1/devices")

            do {
                await phaseServer.endSessions(of: [joinedDevice], except: nil, reason: "device_removed")
                await joined.engine.setActive(false)
                #expect(await joined.engine.streamTask == nil)
                #expect(await joined.engine.token != nil)

                await phaseServer.release("GET /v1/events")
                try await awaitTask("cancelled stream handles already-received 401", oldStream)
            } catch {
                await phaseServer.release("GET /v1/events")
                oldStream.cancel()
                await joined.probe.stop()
                try await owner.engine.closeForTest()
                await owner.probe.stop()
                throw error
            }

            #expect(try joined.secrets.read(.localAccountKey(account)) == nil)
            let revokedSession = await joined.engine.session
            #expect(revokedSession?.joinCheckpointVersion == nil)
            #expect(revokedSession?.joinCheckpointHash == nil)
            #expect(revokedSession?.joinCheckpointKey == nil)
            #expect(revokedSession?.joinRevoked == joinedPublicKey.hex)
            #expect(await joined.engine.holdsJoinedKey() == false)
            #expect(await joined.engine.ownAccountKey(account) == nil)

            try await within("same-account sign-in after cancelled-stream 401 asks for key") {
                try await joined.engine.signInForDevelopment(name: "ana")
            }
            try await eventually("new sign-in asks for key instead of reusing joined key") {
                await joined.probe.setupStep == .keyMissing
            }
            #expect(await phaseServer.exact("POST /v1/devices") == enrollsBefore)

            try await joined.engine.closeForTest()
            await joined.probe.stop()
            try await owner.engine.closeForTest()
            await owner.probe.stop()
        }

        // 2. `403 account_banned`, whose JSON body must still be read.
        do {
            let phaseServer = FakeServer()
            let phone = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", cloud: InMemorySecretStore()
            )
            try await phone.signUp(name: "ana", handle: "ana")
            let oldStream = try await holdNextStreamConnect(phone, on: phaseServer)

            do {
                await phaseServer.ban("ana", rule: 7)
                await phaseServer.refuse("GET /v1/events", times: 1, status: 403, code: "account_banned")
                await phone.engine.setActive(false)
                #expect(await phone.engine.streamTask == nil)
                #expect(await phone.engine.token != nil)

                await phaseServer.release("GET /v1/events")
                try await awaitTask("cancelled stream handles already-received 403 account_banned", oldStream)
            } catch {
                await phaseServer.release("GET /v1/events")
                oldStream.cancel()
                await phone.probe.stop()
                throw error
            }

            try await eventually("banned state and rule applied from cancelled stream refusal") {
                let engineBanned = await phone.engine.accountState == .banned
                let probeBanned = await phone.probe.account == .banned
                let ruleLoaded = await phone.engine.session?.bannedRule == 7
                return engineBanned && probeBanned && ruleLoaded
            }
            let bannedSession = await phone.engine.session
            #expect(bannedSession?.banned == true)

            try await phone.engine.closeForTest()
            await phone.probe.stop()
        }
    }

    // MARK: Remaining subcases

    /// Each best-effort request in turn is the only one that hears `device_removed`.
    @Test(.timeLimit(.minutes(2)))
    func aJoinedPhoneReceivingDeviceRemovedOnVisibilityAndJoinBestEffortRevokesItsKey() async throws {
        do {
            let phaseServer = FakeServer()
            let directory = FileManager.default.temporaryDirectory.appending(path: "plain-c4-visible-revoked-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }

            let (owner, joined, account) = try await joinedPhoneByScan(directory: directory, on: phaseServer)
            let joinedOwn = await joined.engine.own
            let joinedDevice = try #require(joinedOwn?.device)
            let joinedPublicKey = try #require(try joined.secrets.localAccountKey(account)?.key.publicKey)
            #expect(try joined.secrets.localAccountKey(account)?.provenance == .joined)
            let initialSession = await joined.engine.session
            #expect(initialSession?.joinCheckpointKey == joinedPublicKey.hex)

            try await eventually("joined connected and quiet before visible test") {
                let connected = await joined.probe.connection == .connected
                let syncs = await joined.engine.accountDataSyncs == 0
                let history = await joined.engine.historyReading == false
                let settings = await joined.engine.settingsSyncing == false
                let profile = await joined.engine.profileSyncing == false
                let unreadDone = await joined.engine.photoCheckAt != nil
                return connected && syncs && history && settings && profile && unreadDone
            }

            let ben = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", cloud: InMemorySecretStore()
            )
            try await ben.signUp(name: "ben", handle: "ben")
            try await ben.engine.closeForTest()

            let dm = try await joined.engine.openConversation(withAccount: await ben.accountID)
            try await eventually("joined has empty DM with no pending outbox") {
                let hasDM = await joined.probe.conversations.contains { $0.id == dm }
                let connected = await joined.probe.connection == .connected
                guard let store = await joined.engine.store else { return false }
                let outbox = (try? await store.read { db in try db.int("SELECT count(*) FROM outbox") ?? -1 }) ?? -1
                return hasDM && connected && outbox == 0
            }

            let visiblePath = "POST /v1/conversations/\(dm)/visible"
            await phaseServer.hold(visiblePath)
            let visibleBefore = await phaseServer.exact(visiblePath)
            let statusBefore = await phaseServer.exact("GET /v1/account/status")
            let enrollsBefore = await phaseServer.exact("POST /v1/devices")

            do {
                await joined.engine.setVisible(true, conversationID: dm)
                try await eventually("visible request held") {
                    await phaseServer.waitingCount(visiblePath) == 1
                }
                // No `revoked` on the open stream, so only `sendVisible` hears it.
                await phaseServer.endSessionsSilently(of: [joinedDevice], reason: "device_removed")
                await phaseServer.release(visiblePath)
                try await eventually("visible device_removed ends session") {
                    let engineEnded = await joined.engine.accountState == .signInAgain
                    let probeEnded = await joined.probe.account == .signInAgain
                    return engineEnded && probeEnded
                }
            } catch {
                await phaseServer.release(visiblePath)
                await joined.probe.stop()
                await ben.probe.stop()
                try await owner.engine.closeForTest()
                await owner.probe.stop()
                throw error
            }

            #expect(await phaseServer.exact(visiblePath) - visibleBefore >= 1)
            #expect(await phaseServer.exact("GET /v1/account/status") == statusBefore)
            #expect(await joined.engine.endNotice == .removed)
            #expect(await joined.engine.token == nil)
            #expect(try joined.secrets.read(.localAccountKey(account)) == nil)
            let revokedSession = await joined.engine.session
            #expect(revokedSession?.joinCheckpointVersion == nil)
            #expect(revokedSession?.joinCheckpointHash == nil)
            #expect(revokedSession?.joinCheckpointKey == nil)
            #expect(revokedSession?.joinRevoked == joinedPublicKey.hex)
            #expect(await joined.engine.holdsJoinedKey() == false)
            let ownKeyAfter = await joined.engine.ownAccountKey(account)
            #expect(ownKeyAfter == nil)

            try await within("same-account sign-in after visible revocation asks for key") {
                try await joined.engine.signInForDevelopment(name: "ana")
            }
            try await eventually("same-account sign-in asks for key after visible revocation") {
                await joined.probe.setupStep == .keyMissing
            }
            #expect(await phaseServer.exact("POST /v1/devices") == enrollsBefore)
            #expect(await !joined.engine.accountState.isReady)

            try await joined.engine.closeForTest()
            await joined.probe.stop()
            await ben.probe.stop()
            try await owner.engine.closeForTest()
            await owner.probe.stop()
        }

        do {
            let phaseServer = FakeServer()
            let directory = FileManager.default.temporaryDirectory.appending(path: "plain-c4-join-capable-revoked-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }

            let (owner, joined, account) = try await joinedPhoneByScan(directory: directory, on: phaseServer)
            let joinedOwn = await joined.engine.own
            let joinedDevice = try #require(joinedOwn?.device)
            let joinedPublicKey = try #require(try joined.secrets.localAccountKey(account)?.key.publicKey)
            let sharedSecrets = joined.secrets
            try await joined.engine.closeForTest()
            await joined.probe.stop()

            // Not activated: `reportedCapable == false` and no loops run.
            let restarted = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: sharedSecrets,
                directory: directory, cloud: InMemorySecretStore(), keyWait: 0.1
            )
            await restarted.engine.boot()
            let bootedSession = await restarted.engine.session
            #expect(bootedSession?.enrolled == true)
            #expect(await restarted.engine.streamTask == nil)

            let putBefore = await phaseServer.exact("PUT /v1/devices/me/joins")
            let statusBefore = await phaseServer.exact("GET /v1/account/status")
            let enrollsBefore = await phaseServer.exact("POST /v1/devices")

            await phaseServer.endSessionsSilently(of: [joinedDevice], reason: "device_removed")
            try await within("reportJoinCapable receives device_removed") {
                await restarted.engine.reportJoinCapable()
            }

            #expect(await phaseServer.exact("PUT /v1/devices/me/joins") - putBefore == 1)
            #expect(await phaseServer.exact("GET /v1/account/status") == statusBefore)
            #expect(await restarted.engine.accountState == .signInAgain)
            #expect(await restarted.engine.endNotice == .removed)
            #expect(await restarted.engine.token == nil)
            #expect(try sharedSecrets.read(.localAccountKey(account)) == nil)
            let revokedSession = await restarted.engine.session
            #expect(revokedSession?.joinCheckpointVersion == nil)
            #expect(revokedSession?.joinCheckpointHash == nil)
            #expect(revokedSession?.joinCheckpointKey == nil)
            #expect(revokedSession?.joinRevoked == joinedPublicKey.hex)
            #expect(await restarted.engine.holdsJoinedKey() == false)
            let ownKeyAfter = await restarted.engine.ownAccountKey(account)
            #expect(ownKeyAfter == nil)

            try await within("same-account sign-in after reportJoinCapable revocation asks for key") {
                try await restarted.engine.signInForDevelopment(name: "ana")
            }
            try await eventually("same-account sign-in asks for key after reportJoinCapable revocation") {
                await restarted.probe.setupStep == .keyMissing
            }
            #expect(await phaseServer.exact("POST /v1/devices") == enrollsBefore)
            #expect(await !restarted.engine.accountState.isReady)

            try await restarted.engine.closeForTest()
            await restarted.probe.stop()
            try await owner.engine.closeForTest()
            await owner.probe.stop()
        }

        do {
            let phaseServer = FakeServer()
            let directory = FileManager.default.temporaryDirectory.appending(path: "plain-c4-live-joins-revoked-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }

            let (owner, joined, account) = try await joinedPhoneByScan(directory: directory, on: phaseServer)
            let joinedOwn = await joined.engine.own
            let joinedDevice = try #require(joinedOwn?.device)
            let joinedPublicKey = try #require(try joined.secrets.localAccountKey(account)?.key.publicKey)
            try await joined.engine.closeForTest()
            #expect(await joined.engine.streamTask == nil)

            let liveBefore = await phaseServer.exact("GET /v1/account/joins/live")
            let statusBefore = await phaseServer.exact("GET /v1/account/status")
            let enrollsBefore = await phaseServer.exact("POST /v1/devices")

            await phaseServer.endSessionsSilently(of: [joinedDevice], reason: "device_removed")
            try await within("refreshLiveJoins receives device_removed") {
                await joined.engine.refreshLiveJoins()
            }

            #expect(await phaseServer.exact("GET /v1/account/joins/live") - liveBefore == 1)
            #expect(await phaseServer.exact("GET /v1/account/status") == statusBefore)
            #expect(await joined.engine.accountState == .signInAgain)
            #expect(await joined.engine.endNotice == .removed)
            #expect(await joined.engine.token == nil)
            #expect(try joined.secrets.read(.localAccountKey(account)) == nil)
            let revokedSession = await joined.engine.session
            #expect(revokedSession?.joinCheckpointVersion == nil)
            #expect(revokedSession?.joinCheckpointHash == nil)
            #expect(revokedSession?.joinCheckpointKey == nil)
            #expect(revokedSession?.joinRevoked == joinedPublicKey.hex)
            #expect(await joined.engine.holdsJoinedKey() == false)
            let ownKeyAfter = await joined.engine.ownAccountKey(account)
            #expect(ownKeyAfter == nil)

            try await within("same-account sign-in after refreshLiveJoins revocation asks for key") {
                try await joined.engine.signInForDevelopment(name: "ana")
            }
            try await eventually("same-account sign-in asks for key after refreshLiveJoins revocation") {
                await joined.probe.setupStep == .keyMissing
            }
            #expect(await phaseServer.exact("POST /v1/devices") == enrollsBefore)
            #expect(await !joined.engine.accountState.isReady)

            try await joined.engine.closeForTest()
            await joined.probe.stop()
            try await owner.engine.closeForTest()
            await owner.probe.stop()
        }
    }

    /// The connect began after seq 1 existed, but was cancelled by backgrounding before its 200.
    @Test(.timeLimit(.minutes(2)))
    func aCancelledStreamConnectReturning200NeverClearsAnExistingRevocationRetry() async throws {
        let phaseServer = FakeServer()
        let retryGate = SleepGate()
        let revocationSleeps = Sleeps()
        let recordRevocationSleep: @Sendable (TimeInterval) async -> Void = { seconds in
            revocationSleeps.record(seconds)
            await retryGate.wait()
        }
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x",
            sleep: { _ in await Task.yield() },
            revocationSleep: recordRevocationSleep,
            cloud: InMemorySecretStore()
        )
        try await phone.signUp(name: "ana", handle: "ana")
        let own = await phone.engine.own
        let deviceID = try #require(own?.device)
        try await phone.engine.closeForTest()

        let statusBefore = await phaseServer.exact("GET /v1/account/status")
        let connectsBefore: Int
        let cancelledStream: Task<Void, Never>

        do {
            await phaseServer.refuse("GET /v1/queue", times: 1, status: 401, code: "session_invalid")
            await phaseServer.refuse("GET /v1/account/status", times: 1, status: 503, code: "unavailable")
            let drained = try await within("drain meets bare 401 and 503 status") {
                await phone.engine.drainQueue()
            }
            #expect(!drained)
            try await eventually("revocation retry sleeping for seq 1") {
                await retryGate.isWaiting
            }
            #expect(await phone.engine.revocationSeq == 1)
            #expect(await phone.engine.revocationState == .owed(seq: 1, failures: 1, .bare401))

            await phaseServer.hold("GET /v1/events")
            await phone.engine.setActive(true)
            try await eventually("stream connect held with seq 1 already established") {
                await phaseServer.waitingCount("GET /v1/events") == 1
            }
            cancelledStream = try #require(await phone.engine.streamTask)
            connectsBefore = await phaseServer.streamConnects

            await phone.engine.setActive(false)
            #expect(await phone.engine.streamTask == nil)

            await phaseServer.release("GET /v1/events")
            try await awaitTask("cancelled stream exits after receiving HTTP 200", cancelledStream)
        } catch {
            await phaseServer.release("GET /v1/events")
            await retryGate.release()
            await phone.probe.stop()
            throw error
        }

        #expect(await phaseServer.streamConnects > connectsBefore)
        #expect(await phone.probe.connection == .offline)
        #expect(await phone.engine.revocationSeq == 1)
        #expect(await phone.engine.revocationState == .owed(seq: 1, failures: 1, .bare401))
        #expect(await retryGate.wasCancelled == false)

        await phaseServer.endSessions(of: [deviceID], except: nil, reason: "device_removed")
        await retryGate.release()
        try await eventually("surviving revocation retry ends session") {
            let engineEnded = await phone.engine.accountState == .signInAgain
            let probeEnded = await phone.probe.account == .signInAgain
            return engineEnded && probeEnded
        }

        #expect(await phaseServer.exact("GET /v1/account/status") - statusBefore == 2)
        #expect(await phone.engine.endNotice == .removed)
        #expect(await phone.probe.sessionEnd == .removed)
        #expect(await phone.engine.token == nil)
        #expect(revocationSleeps.all.count == 1)

        await phone.probe.stop()
    }

    /// Without a racing cancel, a failed confirmation restores `pendingSwitch` and keeps the token,
    /// so the person can retry.
    @Test(.timeLimit(.minutes(2)))
    func aFailedSwitchConfirmationAfterRacingCancelDisposesTokenAndDoesNotRestorePendingSwitch() async throws {
        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-c4-failed-confirm-cancel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await phone.signUp(name: "ana", handle: "ana")
        let accountA = try #require(ID16(uuidString: await phone.accountID))
        let tokenA = try #require(await phone.engine.token)
        try await phone.engine.closeForTest()

        // 1. A cancel while the confirmation waits behind the gate; adoption then fails on the
        // marker write.
        await #expect(throws: MessagesError.differentAccount) {
            try await phone.engine.signInForDevelopment(name: "ben")
        }
        let pendingB = try #require(await phone.engine.pendingSwitch)
        await phone.engine.setPendingFolderEraseWriteFails(true)

        let acquired = await phone.engine.enterLifecycleGate()
        try #require(acquired)
        var gateHeld = true
        let signOutsBeforeCancelFail = await phaseServer.exact("POST /v1/auth/sign-out")
        let confirmB = Task { try await phone.engine.confirmAccountSwitch() }

        do {
            try await eventually("confirmB claimed pendingB and parked at gate") {
                let waiting = await phone.engine.lifecycleGateWaiters.count == 1
                let claimed = await phone.engine.pendingSwitch == nil
                let claiming = await phone.engine.claimingSwitches[pendingB.id] != nil
                return waiting && claimed && claiming
            }
            try await within("racing cancel marks claimed switch cancelled") {
                await phone.engine.cancelAccountSwitch()
            }
            let claimingEntry = await phone.engine.claimingSwitches[pendingB.id]
            let cancelledFlag = claimingEntry?.cancelled
            #expect(cancelledFlag == true)
        } catch {
            if gateHeld {
                gateHeld = false
                await phone.engine.leaveLifecycleGate()
            }
            await phone.engine.setPendingFolderEraseWriteFails(false)
            confirmB.cancel()
            await phone.probe.stop()
            throw error
        }

        gateHeld = false
        await phone.engine.leaveLifecycleGate()
        await #expect(throws: MessagesError.server(code: "keychain")) {
            try await within("confirmB fails when folder-erase marker write fails") {
                try await confirmB.value
            }
        }

        #expect(await phone.engine.pendingSwitch == nil, "cancelled switch must never be restored after failure")
        let claimingEmpty = await phone.engine.claimingSwitches.isEmpty
        #expect(claimingEmpty)
        #expect(await phaseServer.exact("POST /v1/auth/sign-out") - signOutsBeforeCancelFail == 1)
        let sessionAfterCancelFail = await phone.engine.session
        #expect(sessionAfterCancelFail?.accountID == accountA.uuidString)
        #expect(await phone.engine.token == tokenA)
        #expect(await phone.engine.accountState.isReady)

        try await within("confirm after cancelled failure is a no-op") {
            try await phone.engine.confirmAccountSwitch()
        }
        let sessionAfterNoOp = await phone.engine.session
        #expect(sessionAfterNoOp?.accountID == accountA.uuidString)
        #expect(await phone.engine.token == tokenA)

        // 2. No racing cancel.
        await #expect(throws: MessagesError.differentAccount) {
            try await phone.engine.signInForDevelopment(name: "cora")
        }
        let pendingC = try #require(await phone.engine.pendingSwitch)
        let signOutsBeforeRetryableFail = await phaseServer.exact("POST /v1/auth/sign-out")
        await #expect(throws: MessagesError.server(code: "keychain")) {
            try await phone.engine.confirmAccountSwitch()
        }
        let restoredSwitch = await phone.engine.pendingSwitch
        #expect(restoredSwitch?.id == pendingC.id, "non-cancelled failure must restore pendingSwitch")
        #expect(await phaseServer.exact("POST /v1/auth/sign-out") == signOutsBeforeRetryableFail)

        await phone.engine.setPendingFolderEraseWriteFails(false)
        try await within("retrying restored switch adopts C cleanly") {
            try await phone.engine.confirmAccountSwitch()
        }
        try await within("cora sets handle after switch") {
            try await phone.engine.setHandle("cora")
        }
        try await eventually("cora ready") { await phone.probe.account.isReady }
        let sessionC = await phone.engine.session
        #expect(sessionC?.accountID != accountA.uuidString)
        #expect(await phone.engine.pendingSwitch == nil)

        try await phone.engine.closeForTest()
        await phone.probe.stop()
    }

    /// Unknown ownership is never "ownerless": it blocks store open and adoption until the file
    /// reads again.
    @Test(.timeLimit(.minutes(2)))
    func aTransientSessionFileReadFailureAtColdStartPreservesAccountAndLocalData() async throws {
        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-r4-session-read-fail-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let sampleDir = FileManager.default.temporaryDirectory.appending(path: "plain-r4-sample-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sampleDir) }
        try FileManager.default.createDirectory(at: sampleDir, withIntermediateDirectories: true)

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let ben = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", cloud: InMemorySecretStore(), keyWait: 0.1
        )
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await ben.signUp(name: "ben", handle: "ben")
        try await phone.signUp(name: "ana", handle: "ana")
        let accountA = try #require(ID16(uuidString: await phone.accountID))
        let tokenA = try #require(await phone.engine.token)
        let tokenARaw = try #require(try secrets.read(.session))

        let friend = try await phone.engine.lookUp(handle: "ben")
        let dm = try await phone.engine.openConversation(withAccount: friend.id)
        let photoA = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x04, 0x03, 0x02, 0x01])
        try await within("set A profile photo") {
            try await phone.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: photoA))
        }
        try await eventually("A profile photo emitted") {
            await phone.probe.profile.photoJPEG == photoA
        }
        let initialStore = try #require(await phone.engine.store)
        try await initialStore.write { db in
            try db.setEngineValue("test.r4ColdStartMarker", Data("survived-r4".utf8))
        }

        // Uploads and bundle posts are held, so the queued outbox rows and the outgoing file stay
        // across restarts.
        await phaseServer.hold("POST /v1/attachments")
        await phaseServer.holdBundles(of: "ana", true)
        try await phone.engine.closeForTest()

        let textMsgID = await phone.send("queued-outbox-text", in: dm)
        let textClientID = try #require(ID16(uuidString: textMsgID))
        let samplePayload = Data("r4-attachment-payload".utf8)
        let sampleFile = sampleDir.appending(path: "notes.txt")
        try samplePayload.write(to: sampleFile)
        let fileMsgID = Identifiers.makeClientID(nowMs: await phone.engine.nowMs).uuidString
        let fileClientID = try #require(ID16(uuidString: fileMsgID))
        let storedFile = await phone.engine.send(
            OutgoingMessage(text: "queued-file", attachments: [OutgoingAttachment(kind: .file, file: sampleFile, name: "notes.txt")]),
            id: fileMsgID, sentAt: Date(), conversationID: dm
        )
        #expect(storedFile)

        let sessionFile = directory.appending(path: "session.json")
        let storeFile = directory.appending(path: "messages.sqlite")
        let profilePhotoFile = directory.appending(path: "profile-photo.jpg")
        let outgoingDir = directory.appending(path: "Attachments/Outgoing")
        let outgoingFilesBefore = try FileManager.default.contentsOfDirectory(atPath: outgoingDir.path)
        #expect(outgoingFilesBefore.count == 1)
        let attachmentFile = outgoingDir.appending(path: outgoingFilesBefore[0])
        #expect(try Data(contentsOf: attachmentFile) == samplePayload)
        #expect(FileManager.default.fileExists(atPath: sessionFile.path))
        #expect(FileManager.default.fileExists(atPath: storeFile.path))
        #expect(FileManager.default.fileExists(atPath: profilePhotoFile.path))

        try await phone.engine.closeForTest()
        await phone.engine.closeStore()
        await phone.probe.stop()

        func makeColdDevice(readFailures: Int) async -> TestDevice {
            let store: any SecretStore = SyncedSecretStore(local: secrets, cloud: cloud)
            var config = MessagesEngineConfiguration(
                server: .dev, directory: directory, clientHeader: "ios/1/1", secrets: store,
                transport: phaseServer, devAuthSecret: "x"
            )
            config.accountKeyWait = 0.1
            config.accountKeyPoll = 0.05
            config.enrollRetryDelay = nil
            config.historyUploadDelay = 0.02
            config.baseURL = Self.base
            config.typingWait = { _ in await Task.yield() }
            let engine = MessagesEngine(config)
            await engine.setSessionFileReadFailuresRemaining(readFailures)
            let probe = Probe()
            await probe.attach(engine)
            return TestDevice(engine: engine, probe: probe, secrets: secrets)
        }

        do {
            // 1. Only the first read fails.
            let restarted = await makeColdDevice(readFailures: 1)
            await restarted.engine.boot()

            #expect(await restarted.engine.sessionFileUnreadable == true)
            #expect(await restarted.engine.cachedPendingFolderErase == false)
            #expect(await restarted.engine.accountState == .loading)
            #expect(await restarted.engine.hasPendingFolderErase() == true)
            await #expect(throws: MessagesError.server(code: "keychain")) {
                _ = try await restarted.engine.openStore()
            }
            #expect(FileManager.default.fileExists(atPath: sessionFile.path))
            #expect(FileManager.default.fileExists(atPath: storeFile.path))
            #expect(FileManager.default.fileExists(atPath: profilePhotoFile.path))
            #expect(FileManager.default.fileExists(atPath: attachmentFile.path))

            await restarted.engine.checkEndedAccount()
            await restarted.engine.setActive(true)
            try await eventually("recovered account ready and connected") {
                let ready = await restarted.probe.account.isReady
                let connected = await restarted.probe.connection == .connected
                return ready && connected
            }

            #expect(await restarted.engine.sessionFileUnreadable == false)
            #expect(await restarted.engine.hasPendingFolderErase() == false)
            #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "pending-folder-erase").path))
            let recoveredSession = await restarted.engine.session
            #expect(recoveredSession?.accountID == accountA.uuidString)
            #expect(await restarted.engine.token == tokenA)
            #expect(try secrets.read(.session) == tokenARaw)
            #expect(FileManager.default.fileExists(atPath: sessionFile.path))
            #expect(FileManager.default.fileExists(atPath: storeFile.path))
            #expect(FileManager.default.fileExists(atPath: profilePhotoFile.path))
            #expect(FileManager.default.fileExists(atPath: attachmentFile.path))
            #expect(try Data(contentsOf: attachmentFile) == samplePayload)
            #expect(await restarted.engine.ownPhoto() == photoA)

            let recoveredStore = try #require(await restarted.engine.store)
            let dbFacts = try await recoveredStore.read { db -> (Data?, Int64, Int64, Int64) in
                let marker = try db.engineValue("test.r4ColdStartMarker")
                let msgs = try db.int(
                    "SELECT count(*) FROM message WHERE client_id IN (?, ?)",
                    [textClientID.bytes, fileClientID.bytes]
                ) ?? -1
                let outbox = try db.int(
                    "SELECT count(*) FROM outbox WHERE client_id IN (?, ?)",
                    [textClientID.bytes, fileClientID.bytes]
                ) ?? -1
                let atts = try db.int("SELECT count(*) FROM attachment") ?? -1
                return (marker, msgs, outbox, atts)
            }
            #expect(dbFacts.0 == Data("survived-r4".utf8))
            #expect(dbFacts.1 == 2)
            #expect(dbFacts.2 == 2)
            #expect(dbFacts.3 == 1)

            try await restarted.engine.closeForTest()
            await restarted.engine.closeStore()
            await restarted.probe.stop()

            // 2. The same, going straight into `setActive(true)`.
            let coldActive = await makeColdDevice(readFailures: 1)
            await coldActive.engine.setActive(true)
            await coldActive.engine.checkEndedAccount()
            try await eventually("cold setActive recovers account ready and connected") {
                let ready = await coldActive.probe.account.isReady
                let connected = await coldActive.probe.connection == .connected
                return ready && connected
            }
            #expect(await coldActive.engine.sessionFileUnreadable == false)
            let coldSession = await coldActive.engine.session
            #expect(coldSession?.accountID == accountA.uuidString)
            #expect(await coldActive.engine.token == tokenA)
            #expect(await coldActive.engine.ownPhoto() == photoA)
            #expect(FileManager.default.fileExists(atPath: attachmentFile.path))

            try await coldActive.engine.closeForTest()
            await coldActive.engine.closeStore()
            await coldActive.probe.stop()

            // 3. The read keeps failing.
            let blocked = await makeColdDevice(readFailures: 100)
            await blocked.engine.boot()
            await blocked.engine.checkEndedAccount()
            #expect(await blocked.engine.sessionFileUnreadable == true)
            await #expect(throws: MessagesError.server(code: "keychain")) {
                _ = try await blocked.engine.openStore()
            }
            await #expect(throws: MessagesError.server(code: "keychain")) {
                try await blocked.engine.signInForDevelopment(name: "cora")
            }
            #expect(FileManager.default.fileExists(atPath: sessionFile.path))
            #expect(FileManager.default.fileExists(atPath: storeFile.path))
            #expect(FileManager.default.fileExists(atPath: profilePhotoFile.path))
            #expect(FileManager.default.fileExists(atPath: attachmentFile.path))
            #expect(try secrets.read(.session) == tokenARaw)

            await blocked.engine.setSessionFileReadFailuresRemaining(0)
            await blocked.engine.setActive(true)
            await blocked.engine.checkEndedAccount()
            try await eventually("blocked engine recovers once session.json becomes readable") {
                let ready = await blocked.probe.account.isReady
                let connected = await blocked.probe.connection == .connected
                return ready && connected
            }
            let unblockedSession = await blocked.engine.session
            #expect(unblockedSession?.accountID == accountA.uuidString)
            #expect(await blocked.engine.ownPhoto() == photoA)
            #expect(FileManager.default.fileExists(atPath: attachmentFile.path))

            try await blocked.engine.closeForTest()
            await blocked.probe.stop()
        } catch {
            await phaseServer.release("POST /v1/attachments")
            await phaseServer.holdBundles(of: "ana", false)
            await ben.probe.stop()
            throw error
        }

        await phaseServer.release("POST /v1/attachments")
        await phaseServer.holdBundles(of: "ana", false)
        try await ben.engine.closeForTest()
        await ben.probe.stop()
    }

    // MARK: Round 11b: unreadable reads never erase, replace, or re-create local account data

    private final class ReadFailureGate: @unchecked Sendable {
        private let lock = NSLock()
        private var skip: Int
        private var remaining: Int

        init(skip: Int = 0, failCount: Int = 1) {
            self.skip = skip
            self.remaining = failCount
        }

        func shouldFail() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if skip > 0 {
                skip -= 1
                return false
            }
            guard remaining > 0 else { return false }
            remaining -= 1
            return true
        }
    }

    /// The failure must not mark the session unenrolled or trigger re-enrollment.
    @Test(.timeLimit(.minutes(2)))
    func aTransientDeviceKeyReadFailureAtOpenPreservesStoreAndRecovers() async throws {
        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-r11b-device-key-read-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await phone.signUp(name: "ana", handle: "ana")
        let accountA = try #require(ID16(uuidString: await phone.accountID))
        let originalDeviceKey = try #require(try secrets.deviceKey()?.publicKey)
        let originalDeviceID = try #require(await phone.engine.own?.device)
        let originalPrekeys = try Set(secrets.prekeyIDs())
        let initialStore = try #require(await phone.engine.store)
        try await initialStore.write { db in
            try db.setEngineValue("test.r11bDeviceKeyMarker", Data("kept-device".utf8))
        }
        try await phone.engine.closeForTest()
        await phone.engine.closeStore()
        await phone.probe.stop()

        let enrollsBefore = await phaseServer.exact("POST /v1/devices")

        let gate = ReadFailureGate(failCount: 1)
        secrets.refusesRead = { item in
            item == .deviceKey ? gate.shouldFail() : false
        }
        defer { secrets.refusesRead = nil }

        let restarted = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        await restarted.engine.boot()

        #expect(await restarted.engine.deviceKeyUnreadable == true)
        #expect(await restarted.engine.session?.enrolled == true)
        #expect(await restarted.engine.store == nil)
        #expect(try secrets.deviceKey()?.publicKey == originalDeviceKey)

        secrets.refusesRead = { $0 == .deviceKey }
        await restarted.engine.setActive(true)
        #expect(await restarted.engine.deviceKeyUnreadable == true)
        #expect(await restarted.engine.session?.enrolled == true)
        #expect(await restarted.engine.store == nil)
        #expect(await phaseServer.exact("POST /v1/devices") == enrollsBefore)

        secrets.refusesRead = nil
        await restarted.engine.setActive(true)
        try await eventually("device key recovery opens existing store and connects") {
            let ready = await restarted.probe.account.isReady
            let connected = await restarted.probe.connection == .connected
            return ready && connected
        }

        #expect(await restarted.engine.deviceKeyUnreadable == false)
        #expect(await phaseServer.exact("POST /v1/devices") == enrollsBefore)
        #expect(await restarted.engine.own?.account == accountA)
        #expect(await restarted.engine.own?.device == originalDeviceID)
        #expect(try secrets.deviceKey()?.publicKey == originalDeviceKey)
        #expect(try Set(secrets.prekeyIDs()) == originalPrekeys)
        let recoveredStore = try #require(await restarted.engine.store)
        let marker = try await recoveredStore.read { db in try db.engineValue("test.r11bDeviceKeyMarker") }
        #expect(marker == Data("kept-device".utf8))

        try await restarted.engine.closeForTest()
        await restarted.probe.stop()
    }

    /// The phone stays in `.loading`, never `.signedOut` or `.signInAgain`, and erases nothing.
    @Test(.timeLimit(.minutes(2)))
    func aTransientPendingMarkersReadFailureAtBootPreservesAccountAndRecovers() async throws {
        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-r11b-boot-markers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await phone.signUp(name: "ana", handle: "ana")
        let accountA = try #require(ID16(uuidString: await phone.accountID))
        let tokenA = try #require(await phone.engine.token)
        let deviceKeyA = try #require(try secrets.deviceKey()?.publicKey)
        let initialStore = try #require(await phone.engine.store)
        try await initialStore.write { db in
            try db.setEngineValue("test.r11bBootMarkers", Data("survived-markers".utf8))
        }
        try await phone.engine.closeForTest()
        await phone.engine.closeStore()
        await phone.probe.stop()

        let enrollsBefore = await phaseServer.exact("POST /v1/devices")

        func makeColdEngine(pendingFolderEraseFailures: Int = 0, pendingDeletesFailures: Int = 0) async -> TestDevice {
            let store: any SecretStore = SyncedSecretStore(local: secrets, cloud: cloud)
            var config = MessagesEngineConfiguration(
                server: .dev, directory: directory, clientHeader: "ios/1/1", secrets: store,
                transport: phaseServer, devAuthSecret: "x"
            )
            config.accountKeyWait = 0.1
            config.accountKeyPoll = 0.05
            config.enrollRetryDelay = nil
            config.historyUploadDelay = 0.02
            config.baseURL = Self.base
            config.typingWait = { _ in await Task.yield() }
            let engine = MessagesEngine(config)
            await engine.setPendingFolderEraseReadFailuresRemaining(pendingFolderEraseFailures)
            await engine.setPendingDeletesReadFailuresRemaining(pendingDeletesFailures)
            let probe = Probe()
            await probe.attach(engine)
            return TestDevice(engine: engine, probe: probe, secrets: secrets)
        }

        do {
            let restarted = await makeColdEngine(pendingFolderEraseFailures: 1)
            await restarted.engine.boot()
            #expect(await restarted.engine.pendingFolderEraseUnreadable == true)
            #expect(await restarted.engine.cachedPendingFolderErase == false)
            #expect(await restarted.engine.accountState == .loading)
            #expect(await restarted.engine.hasPendingFolderErase() == true)
            await #expect(throws: MessagesError.server(code: "keychain")) {
                _ = try await restarted.engine.openStore()
            }

            await restarted.engine.checkEndedAccount()
            await restarted.engine.setActive(true)
            try await eventually("recovered after pending-folder-erase read failure") {
                let ready = await restarted.probe.account.isReady
                let connected = await restarted.probe.connection == .connected
                return ready && connected
            }
            #expect(await restarted.engine.pendingFolderEraseUnreadable == false)
            #expect(await restarted.engine.session?.accountID == accountA.uuidString)
            #expect(await restarted.engine.token == tokenA)
            #expect(try secrets.deviceKey()?.publicKey == deviceKeyA)
            #expect(await phaseServer.exact("POST /v1/devices") == enrollsBefore)
            let recoveredStore = try #require(await restarted.engine.store)
            #expect(try await recoveredStore.read { db in try db.engineValue("test.r11bBootMarkers") } == Data("survived-markers".utf8))

            try await restarted.engine.closeForTest()
            await restarted.engine.closeStore()
            await restarted.probe.stop()
        }

        do {
            let restarted = await makeColdEngine(pendingDeletesFailures: 1)
            await restarted.engine.boot()
            #expect(await restarted.engine.pendingDeletesUnreadable == true)
            #expect(await restarted.engine.accountState == .loading)
            #expect(await restarted.engine.hasPendingFolderErase() == true)
            await #expect(throws: MessagesError.server(code: "keychain")) {
                _ = try await restarted.engine.openStore()
            }

            await restarted.engine.checkEndedAccount()
            await restarted.engine.setActive(true)
            try await eventually("recovered after pending-deletes read failure") {
                let ready = await restarted.probe.account.isReady
                let connected = await restarted.probe.connection == .connected
                return ready && connected
            }
            #expect(await restarted.engine.pendingDeletesUnreadable == false)
            #expect(await restarted.engine.session?.accountID == accountA.uuidString)
            #expect(await restarted.engine.token == tokenA)
            #expect(try secrets.deviceKey()?.publicKey == deviceKeyA)
            #expect(await phaseServer.exact("POST /v1/devices") == enrollsBefore)
            let recoveredStore = try #require(await restarted.engine.store)
            #expect(try await recoveredStore.read { db in try db.engineValue("test.r11bBootMarkers") } == Data("survived-markers".utf8))

            try await restarted.engine.closeForTest()
            await restarted.engine.closeStore()
            await restarted.probe.stop()
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func aTransientPendingMarkersReadFailureDuringAdoptBlocksWithoutSkippingSwitch() async throws {
        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-r11b-adopt-markers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await phone.signUp(name: "ana", handle: "ana")
        let accountA = try #require(ID16(uuidString: await phone.accountID))
        let tokenA = try #require(await phone.engine.token)
        try await phone.engine.closeForTest()

        await phone.engine.setPendingFolderEraseReadFailuresRemaining(1)
        await #expect(throws: MessagesError.server(code: "keychain")) {
            try await within("adopt fails when pending-folder-erase unreadable") {
                try await phone.engine.signInForDevelopment(name: "ben")
            }
        }
        #expect(await phone.engine.pendingSwitch == nil)
        #expect(await phone.engine.session?.accountID == accountA.uuidString)
        #expect(await phone.engine.token == tokenA)
        #expect(await phone.engine.accountState.isReady)

        await #expect(throws: MessagesError.differentAccount) {
            try await within("adopt prompts switch after folder-erase read recovers") {
                try await phone.engine.signInForDevelopment(name: "ben")
            }
        }
        #expect(await phone.engine.pendingSwitch != nil)
        await phone.engine.cancelAccountSwitch()

        await phone.engine.setPendingDeletesReadFailuresRemaining(1)
        await #expect(throws: MessagesError.server(code: "keychain")) {
            try await within("adopt fails when pending-deletes unreadable") {
                try await phone.engine.signInForDevelopment(name: "cora")
            }
        }
        #expect(await phone.engine.pendingSwitch == nil)
        #expect(await phone.engine.session?.accountID == accountA.uuidString)
        #expect(await phone.engine.token == tokenA)
        #expect(await phone.engine.accountState.isReady)

        await #expect(throws: MessagesError.differentAccount) {
            try await within("adopt prompts switch after pending-deletes read recovers") {
                try await phone.engine.signInForDevelopment(name: "cora")
            }
        }
        await phone.engine.cancelAccountSwitch()
        #expect(await phone.engine.session?.accountID == accountA.uuidString)
        #expect(await phone.engine.token == tokenA)

        try await phone.engine.closeForTest()
        await phone.probe.stop()
    }

    /// The failure must not cache `nil` or overwrite the server profile with no photo.
    @Test(.timeLimit(.minutes(2)))
    func aTransientProfilePhotoReadFailureDoesNotWipeProfileAndRecovers() async throws {
        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-r11b-profile-photo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await phone.signUp(name: "ana", handle: "ana")
        try await eventually("initial profile sync idle") {
            let syncing = await phone.engine.profileSyncing
            let accountSyncs = await phone.engine.accountDataSyncs
            return !syncing && accountSyncs == 0
        }
        try await phone.engine.closeForTest()
        let photoA = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x09, 0x08, 0x07, 0x06])

        // Keeps `profilePending == .saved` on disk.
        await phaseServer.refuse("PUT /v1/account/profile", times: 1, status: 503, code: "unavailable")
        try await within("save profile photo locally while upload fails once") {
            try await phone.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: photoA))
        }
        #expect(await phone.engine.session?.profilePending == .saved)
        try await phone.engine.closeForTest()
        await phone.engine.closeStore()
        await phone.probe.stop()

        let store: any SecretStore = SyncedSecretStore(local: secrets, cloud: cloud)
        var config = MessagesEngineConfiguration(
            server: .dev, directory: directory, clientHeader: "ios/1/1", secrets: store,
            transport: phaseServer, devAuthSecret: "x"
        )
        config.accountKeyWait = 0.1
        config.accountKeyPoll = 0.05
        config.enrollRetryDelay = nil
        config.historyUploadDelay = 0.02
        config.baseURL = Self.base
        config.typingWait = { _ in await Task.yield() }
        let restarted = MessagesEngine(config)
        await restarted.boot()
        #expect(await restarted.profilePhotoLoaded == false)

        let putsBefore = await phaseServer.exact("PUT /v1/account/profile")
        await restarted.setProfilePhotoReadFailuresRemaining(1)
        await restarted.syncProfile(force: true)

        #expect(await phaseServer.exact("PUT /v1/account/profile") == putsBefore)
        #expect(await restarted.profilePhotoLoaded == false)
        #expect(await restarted.session?.profilePending == .saved)
        #expect(try Data(contentsOf: directory.appending(path: "profile-photo.jpg")) == photoA)

        await restarted.syncProfile(force: true)
        #expect(await phaseServer.exact("PUT /v1/account/profile") == putsBefore + 1)
        #expect(await restarted.profilePhotoLoaded == true)
        #expect(await restarted.ownPhoto() == photoA)
        #expect(await restarted.session?.profilePending == nil)

        try await restarted.closeForTest()
    }

    @Test(.timeLimit(.minutes(2)))
    func aTransientSnapshotKeyReadFailureDoesNotReplaceKeyAndRecovers() async throws {
        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-r11b-snap-dir-\(UUID().uuidString)")
        let container = FileManager.default.temporaryDirectory.appending(path: "plain-r11b-snap-group-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: container)
        }
        let shared = MessagesSharedFiles(container: container)
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, shared: shared, cloud: cloud, keyWait: 0.1
        )
        try await phone.signUp(name: "ana", handle: "ana")
        await phone.engine.writeTrustSnapshotIfNeeded(force: true)
        try await eventually("initial trust snapshot written and idle") {
            let writing = await phone.engine.snapshotWriting
            let exists = FileManager.default.fileExists(atPath: shared.trustSnapshot.path)
            let hasKey = (try? secrets.read(.snapshotKey)) != nil
            return !writing && exists && hasKey
        }
        try await phone.engine.closeForTest()
        let originalKey = try #require(try secrets.read(.snapshotKey))
        #expect(FileManager.default.fileExists(atPath: shared.trustSnapshot.path))

        let gate = ReadFailureGate(failCount: 1)
        secrets.refusesRead = { item in
            item == .snapshotKey ? gate.shouldFail() : false
        }
        await phone.engine.writeTrustSnapshotIfNeeded(force: true)
        secrets.refusesRead = nil

        #expect(try secrets.read(.snapshotKey) == originalKey)
        #expect(FileManager.default.fileExists(atPath: shared.trustSnapshot.path))

        await phone.engine.writeTrustSnapshotIfNeeded(force: true)
        #expect(try secrets.read(.snapshotKey) == originalKey)
        let sessionFile = try #require(MessagesSessionFile.read(shared.session))
        #expect(shared.snapshot(secrets: secrets, session: sessionFile) != nil)

        try await phone.engine.closeForTest()
        await phone.probe.stop()
    }

    /// The failure must not overwrite an unsettled local key, create a first key over one, or
    /// delete a legacy joined key.
    @Test(.timeLimit(.minutes(2)))
    func aTransientLocalAccountKeyReadFailureDuringEnrollDoesNotOverwriteLocalKey() async throws {
        // 1. Start Fresh: an unsettled `.made` key is kept aside before it is replaced.
        do {
            let phaseServer = FakeServer()
            let ownerCloud = InMemorySecretStore()
            let owner = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", cloud: ownerCloud, keyWait: 0.1
            )
            try await owner.signUp(name: "ana", handle: "ana")
            let accountA = try #require(ID16(uuidString: await owner.accountID))
            let ownerKey = try #require(try ownerCloud.accountKey(accountA)?.publicKey)

            let phoneSecrets = InMemorySecretStore()
            let phoneCloud = InMemorySecretStore()
            let phone = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: phoneSecrets,
                cloud: phoneCloud, keyWait: 0.05
            )
            try await phone.engine.signInForDevelopment(name: "ana")
            try await eventually("phone asks for key") { await phone.probe.setupStep == .keyMissing }

            let unsettled = AccountKey()
            try phoneSecrets.storeMade(unsettled, replacing: ownerKey, account: accountA)

            // Lets the first read of the key pass.
            let gate = ReadFailureGate(skip: 1, failCount: 1)
            phoneSecrets.refusesRead = { item in
                if case .localAccountKey(let id) = item, id == accountA { return gate.shouldFail() }
                return false
            }
            defer { phoneSecrets.refusesRead = nil }

            let replacesBefore = await phaseServer.exact("POST /v1/account/identity/replace")
            await #expect(throws: (any Error).self) {
                try await within("Start Fresh aborts when localAccountKey read fails at line 945") {
                    try await phone.engine.replaceAccountKey()
                }
            }
            phoneSecrets.refusesRead = nil

            #expect(await phaseServer.exact("POST /v1/account/identity/replace") == replacesBefore)
            #expect(try phoneSecrets.localAccountKey(accountA)?.key == unsettled)

            try await within("Start Fresh succeeds after localAccountKey read recovers") {
                try await phone.engine.replaceAccountKey()
            }
            try await eventually("phone ready after Start Fresh") { await phone.probe.account.isReady }
            #expect(try phoneSecrets.keptAccountKey(accountA, signing: unsettled.publicKey) == unsettled)

            try await phone.engine.closeForTest()
            await phone.probe.stop()
            try await owner.engine.closeForTest()
            await owner.probe.stop()
        }

        // 2. The server has no list: `unsettledHere` must not be bypassed.
        do {
            let phaseServer = FakeServer()
            let secrets = InMemorySecretStore()
            let cloud = InMemorySecretStore()
            let phone = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                cloud: cloud, keyWait: 0.05
            )
            try await phone.engine.signInForDevelopment(name: "dina")
            try await eventually("dina needs handle") {
                if case .needsHandle = await phone.probe.account { true } else { false }
            }
            let accountD = try #require(ID16(uuidString: await phone.accountID))
            let unsettled = AccountKey()
            try secrets.storeMade(unsettled, replacing: unsettled.publicKey, account: accountD)

            // Lets the first read of the key pass.
            let gate = ReadFailureGate(skip: 1, failCount: 1)
            secrets.refusesRead = { item in
                if case .localAccountKey(let id) = item, id == accountD { return gate.shouldFail() }
                return false
            }
            defer { secrets.refusesRead = nil }

            let identitiesBefore = await phaseServer.exact("POST /v1/account/identity")
            try await within("setHandle runs enroll while line 1048 localAccountKey read fails once") {
                try await phone.engine.setHandle("dina")
            }
            secrets.refusesRead = nil

            #expect(await phaseServer.exact("POST /v1/account/identity") == identitiesBefore)
            #expect(try secrets.localAccountKey(accountD)?.key == unsettled)
            #expect(try cloud.accountKeys(accountD).isEmpty)

            await #expect(throws: MessagesError.server(code: "list_missing")) {
                try await phone.engine.enroll(replaceKey: false)
            }
            #expect(try secrets.localAccountKey(accountD)?.key == unsettled)

            try await phone.engine.closeForTest()
            await phone.probe.stop()
        }

        // 3. A legacy session file (`joinCheckpointKey == nil`): `isUsableJoinedKey` does not read
        // the Keychain again.
        do {
            let phaseServer = FakeServer()
            let directory = FileManager.default.temporaryDirectory.appending(path: "plain-r11b-legacy-join-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }

            let (owner, joined, account) = try await joinedPhoneByScan(directory: directory, on: phaseServer)
            let joinedPublicKey = try #require(try joined.secrets.localAccountKey(account)?.key.publicKey)
            let sharedSecrets = joined.secrets
            try await joined.engine.closeForTest()
            await joined.engine.closeStore()
            await joined.probe.stop()

            let sessionURL = directory.appending(path: "session.json")
            var stored = try JSONDecoder().decode(StoredSession.self, from: Data(contentsOf: sessionURL))
            stored.joinCheckpointKey = nil
            try JSONEncoder().encode(stored).write(to: sessionURL, options: .atomic)

            let restarted = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: sharedSecrets,
                directory: directory, cloud: InMemorySecretStore(), keyWait: 0.1
            )
            await restarted.engine.boot()

            sharedSecrets.refusesRead = { item in
                if case .localAccountKey(let id) = item, id == account { return true }
                return false
            }
            #expect(await restarted.engine.isUsableJoinedKey(joinedPublicKey, for: account) == true)
            sharedSecrets.refusesRead = nil
            #expect(try sharedSecrets.localAccountKey(account)?.key.publicKey == joinedPublicKey)

            try await restarted.engine.closeForTest()
            await restarted.probe.stop()
            try await owner.engine.closeForTest()
            await owner.probe.stop()
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func aTransientForgetLocalKeyOrLeftoversReadFailurePreservesFilesAndRecovers() async throws {
        defer {
            FileRead.FaultSeam.clearAll()
            SecretRead.FaultSeam.clearAll()
        }

        // 1. `forget-local-key`.
        do {
            let phaseServer = FakeServer()
            let directory = FileManager.default.temporaryDirectory.appending(path: "plain-r12-forget-local-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }

            let secrets = InMemorySecretStore()
            let cloud = InMemorySecretStore()
            let phone = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                directory: directory, cloud: cloud, keyWait: 0.1
            )
            try await phone.signUp(name: "ana", handle: "ana")
            let otherAccount = ID16.random()

            await phone.engine.keepLocalKeyUntilSignedOut(otherAccount)
            let forgetURL = directory.appending(path: "forget-local-key")
            #expect(FileManager.default.fileExists(atPath: forgetURL.path))
            let forgetBytes = try Data(contentsOf: forgetURL)

            FileRead.FaultSeam.fail(forgetURL, count: 1)
            await phone.engine.forgetLocalKeyAfterSignOut()
            #expect(FileManager.default.fileExists(atPath: forgetURL.path))
            #expect(try Data(contentsOf: forgetURL) == forgetBytes)
            let waiting = try await phone.engine.readAccountsWaitingForSignOut()
            #expect(waiting == [otherAccount])

            FileRead.FaultSeam.fail(forgetURL, count: 1)
            let settledWhileUnreadable = await phone.engine.settleUnresolvedKeys(token: "unused")
            #expect(settledWhileUnreadable == false)
            let settledAfterRecovery = await phone.engine.settleUnresolvedKeys(token: "unused")
            #expect(settledAfterRecovery == true)

            try await phone.engine.closeForTest()
            await phone.probe.stop()
        }

        // 2. A pending sign-out whose leftovers file cannot be read, or cannot be decoded: no
        // server sign-out, and token and file are kept.
        do {
            let phaseServer = FakeServer()
            let directory = FileManager.default.temporaryDirectory.appending(path: "plain-r12-item4-leftovers-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }

            let secrets = InMemorySecretStore()
            let cloud = InMemorySecretStore()
            let phone = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                directory: directory, cloud: cloud, keyWait: 0.1
            )
            try await phone.signUp(name: "ana", handle: "ana")
            let accountIDString = await phone.accountID
            let accountA = try #require(ID16(uuidString: accountIDString))
            let headKey = await phaseServer.headAccountKey(accountA)
            let head = try #require(headKey)
            let accountKey = try #require(try cloud.accountKey(accountA, signing: head))

            for path in ["/v1/account/settings", "/v1/auth", "/v1/devices"] {
                await phaseServer.fail(path, times: 1000)
            }
            try await within("queue pending setting offline") {
                try await phone.engine.setReadReceipts(false)
            }
            try await within("sign out offline with leftovers") {
                try await phone.engine.signOut()
            }
            await phone.engine.leavingTask?.value
            for path in ["/v1/account/settings", "/v1/auth", "/v1/devices"] {
                await phaseServer.fail(path, times: 0)
            }

            let pendingIDs = try await phone.engine.readPendingSignOutIDs()
            #expect(pendingIDs.count == 1)
            let pendingID = try #require(pendingIDs.first)
            let leftoverURL = directory.appending(path: "signout-\(pendingID.hex).json")
            #expect(FileManager.default.fileExists(atPath: leftoverURL.path))
            let originalLeftoverBytes = try Data(contentsOf: leftoverURL)
            let signOutsBefore = await phaseServer.exact("POST /v1/auth/sign-out")
            let settingsBefore = await phaseServer.exact("PUT /v1/account/settings")
            #expect(signOutsBefore == 0)
            #expect(settingsBefore == 0)

            FileRead.FaultSeam.fail(leftoverURL)
            await phone.engine.retryPendingSignOut()
            let signOutsAfterIO = await phaseServer.exact("POST /v1/auth/sign-out")
            let settingsAfterIO = await phaseServer.exact("PUT /v1/account/settings")
            #expect(signOutsAfterIO == signOutsBefore)
            #expect(settingsAfterIO == settingsBefore)
            #expect(try secrets.read(.signOutToken(pendingID)) != nil)
            let pendingAfterIO = try await phone.engine.readPendingSignOutIDs()
            #expect(pendingAfterIO == [pendingID])
            #expect(try Data(contentsOf: leftoverURL) == originalLeftoverBytes)
            FileRead.FaultSeam.clear(leftoverURL)

            let corruptBytes = Data("{not valid leftovers json".utf8)
            try corruptBytes.write(to: leftoverURL, options: [.atomic])
            await phone.engine.retryPendingSignOut()
            let signOutsAfterDecode = await phaseServer.exact("POST /v1/auth/sign-out")
            let settingsAfterDecode = await phaseServer.exact("PUT /v1/account/settings")
            #expect(signOutsAfterDecode == signOutsBefore)
            #expect(settingsAfterDecode == settingsBefore)
            #expect(try secrets.read(.signOutToken(pendingID)) != nil)
            let pendingAfterDecode = try await phone.engine.readPendingSignOutIDs()
            #expect(pendingAfterDecode == [pendingID])
            #expect(try Data(contentsOf: leftoverURL) == corruptBytes)

            try originalLeftoverBytes.write(to: leftoverURL, options: [.atomic])
            await phone.engine.retryPendingSignOut()
            let signOutsAfterRecovery = await phaseServer.exact("POST /v1/auth/sign-out")
            let settingsAfterRecovery = await phaseServer.exact("PUT /v1/account/settings")
            #expect(signOutsAfterRecovery == signOutsBefore + 1)
            #expect(settingsAfterRecovery == settingsBefore + 1)
            #expect(try secrets.read(.signOutToken(pendingID)) == nil)
            let pendingAfterRecovery = try await phone.engine.readPendingSignOutIDs()
            #expect(pendingAfterRecovery.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: leftoverURL.path))
            let settingsEntry = await phaseServer.settings["ana"]
            let settingsBlob = try #require(settingsEntry?.blob)
            guard case .plaintext(let json) = AccountData.Keys(accountKey, account: accountA).openSettings(settingsBlob) else {
                Issue.record("expected flushed settings blob to decrypt under account key")
                return
            }
            #expect(MessagesEngine.settingsJSON(json)["read_receipts"] as? Bool == false)

            try await phone.engine.closeForTest()
            await phone.probe.stop()
        }

        // 3. `signouts.json` is a regular file with known ids and only the read fails: no
        // `.signOutToken` item is written, no device item is deleted, and `PlainMessagesInstalled`
        // stays false.
        do {
            let freshDir = FileManager.default.temporaryDirectory.appending(path: "plain-r12-item5-fresh-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: freshDir) }
            try FileManager.default.createDirectory(at: freshDir, withIntermediateDirectories: true)

            let existingID1 = ID16.random()
            let existingID2 = ID16.random()
            try PendingSignOuts.write([existingID1, existingID2], in: freshDir)
            let signOutsURL = freshDir.appending(path: PendingSignOuts.fileName)
            var isDir: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: signOutsURL.path, isDirectory: &isDir))
            #expect(!isDir.boolValue)
            let originalSignOutsBytes = try Data(contentsOf: signOutsURL)

            let suiteName = "plain-r12-item5-fresh-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let base = InMemorySecretStore()
            let deviceKey = DeviceKey()
            try base.store(deviceKey)
            let oldSessionRaw = Crypto.random32()
            let oldSessionID = try #require(PendingSignOuts.id(of: oldSessionRaw))
            try base.write(.session, oldSessionRaw)
            let fresh = FreshInstallSecrets(base, defaults: defaults, directory: freshDir)

            FileRead.FaultSeam.fail(signOutsURL)
            #expect(throws: FileRead.InjectedFaultError.self) {
                _ = try fresh.read(.session)
            }
            #expect(try Data(contentsOf: signOutsURL) == originalSignOutsBytes)
            #expect(try base.signOutTokenIDs().isEmpty)
            #expect(try base.deviceKey() == deviceKey)
            #expect(try base.read(.session) == oldSessionRaw)
            #expect(defaults.bool(forKey: FreshInstallSecrets.installedKey) == false)

            FileRead.FaultSeam.clear(signOutsURL)
            #expect(try fresh.read(.session) == nil)
            #expect(defaults.bool(forKey: FreshInstallSecrets.installedKey) == true)
            #expect(try base.deviceKey() == nil)
            #expect(try base.read(.signOutToken(oldSessionID)) == oldSessionRaw)
            #expect(try PendingSignOuts.readChecked(in: freshDir) == [existingID1, existingID2, oldSessionID])
        }
    }

    /// A failed modification-date read must skip the removal, not count as `.distantPast`.
    @Test(.timeLimit(.minutes(2)))
    func aTransientFileModDateReadFailureSkipsAttachmentTransferAndNotificationSweeps() async throws {
        do {
            let phaseServer = FakeServer()
            let directory = FileManager.default.temporaryDirectory.appending(path: "plain-r11b-sweep-att-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }

            let phone = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x",
                directory: directory, cloud: InMemorySecretStore(), keyWait: 0.1
            )
            try await phone.signUp(name: "ana", handle: "ana")
            try await phone.engine.closeForTest()
            let outgoingDir = directory.appending(path: "Attachments/Outgoing")
            try FileManager.default.createDirectory(at: outgoingDir, withIntermediateDirectories: true)
            let activeFile = outgoingDir.appending(path: "in-flight.bin")
            try Data("in-flight-upload".utf8).write(to: activeFile)

            await phone.engine.setFileModDateReadFailuresRemaining(1)
            await phone.engine.sweepAttachmentFiles()
            #expect(FileManager.default.fileExists(atPath: activeFile.path))

            // An aged file (over 60 s) is swept.
            await phone.engine.sweepAttachmentFiles()
            #expect(FileManager.default.fileExists(atPath: activeFile.path))
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSinceNow: -120)], ofItemAtPath: activeFile.path
            )
            await phone.engine.sweepAttachmentFiles()
            #expect(!FileManager.default.fileExists(atPath: activeFile.path))

            try await phone.engine.closeForTest()
            await phone.probe.stop()
        }

        do {
            let folder = FileManager.default.temporaryDirectory.appending(path: "plain-r11b-sweep-xfer-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: folder) }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appending(path: "active.tmp")
            try Data("sealed".utf8).write(to: file)

            let gate = ReadFailureGate(failCount: 1)
            let now = Date()
            MessagesEngine.sweepTransfersFolder(folder, now: now) { url in
                if gate.shouldFail() { return nil }
                return try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
            }
            #expect(FileManager.default.fileExists(atPath: file.path))

            // An aged file (over 3600 s) is removed.
            MessagesEngine.sweepTransfersFolder(folder, now: now)
            #expect(FileManager.default.fileExists(atPath: file.path))
            MessagesEngine.sweepTransfersFolder(folder, now: now.addingTimeInterval(3601))
            #expect(!FileManager.default.fileExists(atPath: file.path))
        }

        do {
            let folder = FileManager.default.temporaryDirectory.appending(path: "plain-r11b-sweep-notif-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: folder) }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appending(path: "push.jpg")
            try Data("jpeg".utf8).write(to: file)

            let gate = ReadFailureGate(failCount: 1)
            let now = Date()
            NotificationPictureLoad.sweep(folder, olderThan: 120, now: now) { url in
                if gate.shouldFail() { return nil }
                return try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
            }
            #expect(FileManager.default.fileExists(atPath: file.path))

            // An aged file (over 120 s) is removed.
            NotificationPictureLoad.sweep(folder, olderThan: 120, now: now)
            #expect(FileManager.default.fileExists(atPath: file.path))
            NotificationPictureLoad.sweep(folder, olderThan: 120, now: now.addingTimeInterval(121))
            #expect(!FileManager.default.fileExists(atPath: file.path))
        }
    }

    // MARK: Round 12 Stage A: three-way FileRead primitive & LEAK group (rows 12–20)

    private enum LeakGroupSite: CaseIterable, Sendable {
        case sessionFileRemoval          // row 12 (+ row 32 readSessionFile)
        case localFilesStorePresence     // row 13
        case localFilesPhotoPresence     // row 14
        case removeStoreFiles            // row 15
        case removeProfilePhotoFile      // row 16
        case freshInstallHasInstallFiles // row 17
        case pendingSignOutsEmptyRemoval // row 18
        case forgetJoinedKeyRemoval      // row 19
        case trustSnapshotFailClosed     // row 20
    }

    /// Faults each path in turn: nothing is erased, no marker cleared and no adoption succeeds;
    /// once the fault clears, the flow completes.
    @Test(.timeLimit(.minutes(2)))
    func leakGroupUnreadableFaultPreservesStateAndRecovers() async throws {
        let photoA = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x0A, 0x0B, 0x0C, 0x0D])

        for site in LeakGroupSite.allCases {
            defer { FileRead.FaultSeam.clearAll() }

            switch site {
            case .sessionFileRemoval, .localFilesStorePresence, .localFilesPhotoPresence,
                 .removeStoreFiles, .removeProfilePhotoFile:
                let phaseServer = FakeServer()
                let directory = FileManager.default.temporaryDirectory
                    .appending(path: "plain-r12-leak-\(site)-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: directory) }

                let secrets = InMemorySecretStore()
                let cloud = InMemorySecretStore()
                let phone = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                    directory: directory, cloud: cloud, keyWait: 0.1
                )
                try await phone.signUp(name: "ana", handle: "ana")
                try await within("save A profile photo for \(site)") {
                    try await phone.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: photoA))
                }
                try await eventually("A profile synced for \(site)") {
                    let syncing = await phone.engine.profileSyncing
                    let photo = await phone.probe.profile.photoJPEG
                    return !syncing && photo == photoA
                }
                try await phone.engine.closeForTest()

                let sessionURL = directory.appending(path: "session.json")
                let storeURL = directory.appending(path: "messages.sqlite")
                let photoURL = directory.appending(path: "profile-photo.jpg")
                let markerURL = directory.appending(path: "pending-folder-erase")
                #expect(FileManager.default.fileExists(atPath: sessionURL.path))
                #expect(FileManager.default.fileExists(atPath: storeURL.path))
                #expect(FileManager.default.fileExists(atPath: photoURL.path))

                let faultURL: URL = switch site {
                case .sessionFileRemoval: sessionURL
                case .localFilesStorePresence, .removeStoreFiles: storeURL
                case .localFilesPhotoPresence, .removeProfilePhotoFile: photoURL
                default: sessionURL
                }

                // Planted for the sites that check presence or removal: the marker must not be
                // cleared while the path is unreadable.
                let plantMarker = (site == .localFilesStorePresence || site == .localFilesPhotoPresence)
                if plantMarker {
                    try Data([1]).write(to: markerURL, options: [.atomic])
                }

                FileRead.FaultSeam.fail(faultURL)

                let currentKey = await phone.engine.currentSessionKey
                switch site {
                case .sessionFileRemoval:
                    #expect(await phone.engine.removeSessionFile(expected: currentKey) == false)
                    #expect(FileManager.default.fileExists(atPath: sessionURL.path))
                case .removeStoreFiles:
                    #expect(await phone.engine.removeStoreFiles(expected: currentKey) == false)
                    #expect(FileManager.default.fileExists(atPath: storeURL.path))
                case .removeProfilePhotoFile:
                    #expect(await phone.engine.removeProfilePhotoFile(expected: currentKey) == false)
                    #expect(FileManager.default.fileExists(atPath: photoURL.path))
                case .localFilesStorePresence:
                    #expect(await phone.engine.localFilesState().storeFilesUnreadable == true)
                case .localFilesPhotoPresence:
                    #expect(await phone.engine.localFilesState().profilePhotoUnreadable == true)
                default:
                    break
                }

                #expect(await phone.engine.hasPendingFolderErase() == true)
                await #expect(throws: MessagesError.server(code: "keychain")) {
                    try await within("signOut blocked while \(site) unreadable") {
                        try await phone.engine.signOut()
                    }
                }
                await phone.engine.checkEndedAccount()
                if plantMarker {
                    await #expect(throws: MessagesError.server(code: "keychain")) {
                        try await within("adopt B blocked while \(site) unreadable") {
                            try await phone.engine.signInForDevelopment(name: "ben")
                        }
                    }
                    #expect(FileManager.default.fileExists(atPath: markerURL.path))
                } else {
                    await #expect(throws: MessagesError.differentAccount) {
                        try await within("switch prompt for B while \(site) unreadable") {
                            try await phone.engine.signInForDevelopment(name: "ben")
                        }
                    }
                    await #expect(throws: MessagesError.server(code: "keychain")) {
                        try await within("confirmSwitch blocked while \(site) unreadable") {
                            try await phone.engine.confirmAccountSwitch()
                        }
                    }
                }

                #expect(FileManager.default.fileExists(atPath: sessionURL.path))
                #expect(FileManager.default.fileExists(atPath: storeURL.path))
                #expect(FileManager.default.fileExists(atPath: photoURL.path))

                FileRead.FaultSeam.clear(faultURL)
                try await within("signOut completes after clearing \(site)") {
                    try await phone.engine.signOut()
                }
                await phone.engine.leavingTask?.value
                #expect(!FileManager.default.fileExists(atPath: sessionURL.path))
                #expect(!FileManager.default.fileExists(atPath: storeURL.path))
                #expect(!FileManager.default.fileExists(atPath: photoURL.path))
                #expect(!FileManager.default.fileExists(atPath: markerURL.path))

                try await within("B adopts cleanly after clearing \(site)") {
                    try await phone.engine.signInForDevelopment(name: "ben")
                }
                #expect(await phone.engine.ownPhoto() == nil)
                try await phone.engine.closeForTest()
                await phone.probe.stop()

            case .freshInstallHasInstallFiles:
                let freshDir = FileManager.default.temporaryDirectory
                    .appending(path: "plain-r12-leak-fresh-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: freshDir) }
                try FileManager.default.createDirectory(at: freshDir, withIntermediateDirectories: true)
                let sessionURL = freshDir.appending(path: "session.json")
                try Data("{}".utf8).write(to: sessionURL, options: [.atomic])

                let suiteName = "plain-r12-leak-fresh-\(UUID().uuidString)"
                let defaults = try #require(UserDefaults(suiteName: suiteName))
                defer { defaults.removePersistentDomain(forName: suiteName) }

                let base = InMemorySecretStore()
                let deviceKey = DeviceKey()
                let liveToken = Crypto.random32()
                try base.store(deviceKey)
                try base.write(.session, liveToken)
                let fresh = FreshInstallSecrets(base, defaults: defaults, directory: freshDir)

                FileRead.FaultSeam.fail(sessionURL)
                #expect(throws: FileRead.InjectedFaultError.self) {
                    _ = try fresh.read(.session)
                }
                #expect(try base.deviceKey() == deviceKey)
                #expect(try base.read(.session) == liveToken)
                #expect(try base.signOutTokenIDs().isEmpty)
                #expect(defaults.bool(forKey: FreshInstallSecrets.installedKey) == false)

                FileRead.FaultSeam.clear(sessionURL)
                #expect(try fresh.read(.session) == liveToken)
                #expect(try base.deviceKey() == deviceKey)
                #expect(defaults.bool(forKey: FreshInstallSecrets.installedKey) == true)

            case .pendingSignOutsEmptyRemoval:
                let dir = FileManager.default.temporaryDirectory
                    .appending(path: "plain-r12-leak-signouts-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: dir) }
                let tokenID = ID16.random()
                try PendingSignOuts.write([tokenID], in: dir)
                let listURL = dir.appending(path: PendingSignOuts.fileName)
                #expect(FileManager.default.fileExists(atPath: listURL.path))

                FileRead.FaultSeam.fail(listURL)
                #expect(throws: FileRead.InjectedFaultError.self) {
                    try PendingSignOuts.write([], in: dir)
                }
                #expect(FileManager.default.fileExists(atPath: listURL.path))

                FileRead.FaultSeam.clear(listURL)
                #expect(try PendingSignOuts.readChecked(in: dir) == [tokenID])
                try PendingSignOuts.write([], in: dir)
                #expect(!FileManager.default.fileExists(atPath: listURL.path))

            case .forgetJoinedKeyRemoval:
                let phaseServer = FakeServer()
                let directory = FileManager.default.temporaryDirectory
                    .appending(path: "plain-r12-leak-joined-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: directory) }

                let phone = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x",
                    directory: directory, cloud: InMemorySecretStore(), keyWait: 0.1
                )
                let noteAccount = ID16.random()
                let noteKey = AccountKey().publicKey
                let noteURL = directory.appending(path: "forget-joined-key")
                try await phone.engine.writeJoinedKeysToForget(["\(noteAccount.hex):\(noteKey.hex)"])
                #expect(FileManager.default.fileExists(atPath: noteURL.path))

                FileRead.FaultSeam.fail(noteURL)
                await #expect(throws: FileRead.InjectedFaultError.self) {
                    try await phone.engine.writeJoinedKeysToForget([])
                }
                #expect(FileManager.default.fileExists(atPath: noteURL.path))
                #expect(await phone.engine.forgetNotedJoinedKeys() == nil)
                await #expect(throws: MessagesError.server(code: "keychain")) {
                    try await within("adopt blocked while forget-joined-key unreadable") {
                        try await phone.engine.signInForDevelopment(name: "ana")
                    }
                }
                #expect(FileManager.default.fileExists(atPath: noteURL.path))

                FileRead.FaultSeam.clear(noteURL)
                #expect(await phone.engine.forgetNotedJoinedKeys() == [])
                #expect(!FileManager.default.fileExists(atPath: noteURL.path))
                try await within("adopt succeeds after forget-joined-key clears") {
                    try await phone.engine.signInForDevelopment(name: "ana")
                }
                try await phone.engine.closeForTest()
                await phone.probe.stop()

            case .trustSnapshotFailClosed:
                let phaseServer = FakeServer()
                let directory = FileManager.default.temporaryDirectory
                    .appending(path: "plain-r12-leak-snap-dir-\(UUID().uuidString)")
                let container = FileManager.default.temporaryDirectory
                    .appending(path: "plain-r12-leak-snap-grp-\(UUID().uuidString)")
                defer {
                    try? FileManager.default.removeItem(at: directory)
                    try? FileManager.default.removeItem(at: container)
                }

                let shared = MessagesSharedFiles(container: container)
                let secrets = InMemorySecretStore()
                let cloud = InMemorySecretStore()
                let phone = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                    directory: directory, shared: shared, cloud: cloud, keyWait: 0.1
                )
                try await phone.signUp(name: "ana", handle: "ana")
                await phone.engine.writeTrustSnapshotIfNeeded(force: true)
                try await eventually("initial trust snapshot written") {
                    let writing = await phone.engine.snapshotWriting
                    return !writing && FileManager.default.fileExists(atPath: shared.trustSnapshot.path)
                }
                try await phone.engine.closeForTest()

                // With the store lease revoked, `writeTrustSnapshotOnce` fails its read and calls
                // `failClosed(files:own:)`, which removes `trust.snapshot`.
                let store = try #require(await phone.engine.store)
                store.lease.revoke()

                // `failClosed` keeps `snapshotInputs == nil`, so it tries again and never claims
                // the removal.
                FileRead.FaultSeam.fail(shared.trustSnapshot)
                await phone.engine.writeTrustSnapshotIfNeeded(force: true)
                #expect(FileManager.default.fileExists(atPath: shared.trustSnapshot.path))
                #expect(await phone.engine.snapshotInputs == nil)

                FileRead.FaultSeam.clear(shared.trustSnapshot)
                await phone.engine.writeTrustSnapshotIfNeeded(force: true)
                #expect(!FileManager.default.fileExists(atPath: shared.trustSnapshot.path))

                await phone.engine.closeStore()
                await phone.probe.stop()
            }
        }
    }

    /// B must never see A's photo: its adoption is blocked until the photo is verified removed.
    @Test(.timeLimit(.minutes(2)))
    func profilePhotoPresenceFailureNeverLeaksAccountAPhotoToAccountB() async throws {
        defer { FileRead.FaultSeam.clearAll() }

        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "plain-r12-e2e-photo-leak-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await phone.signUp(name: "ana", handle: "ana")
        let photoA = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x11, 0x22, 0x33, 0x44])
        try await within("save A's profile photo") {
            try await phone.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: photoA))
        }
        try await eventually("A's profile photo synced") {
            let syncing = await phone.engine.profileSyncing
            let photo = await phone.probe.profile.photoJPEG
            return !syncing && photo == photoA
        }
        try await phone.engine.closeForTest()

        let photoURL = directory.appending(path: "profile-photo.jpg")
        let markerURL = directory.appending(path: "pending-folder-erase")
        #expect(try Data(contentsOf: photoURL) == photoA)

        FileRead.FaultSeam.fail(photoURL)
        await #expect(throws: MessagesError.server(code: "keychain")) {
            try await within("A signOut blocked while photo unreadable") {
                try await phone.engine.signOut()
            }
        }
        await #expect(throws: MessagesError.differentAccount) {
            try await within("B sign-in triggers switch confirmation") {
                try await phone.engine.signInForDevelopment(name: "ben")
            }
        }
        await #expect(throws: MessagesError.server(code: "keychain")) {
            try await within("B confirmSwitch blocked while photo unreadable") {
                try await phone.engine.confirmAccountSwitch()
            }
        }
        #expect(try Data(contentsOf: photoURL) == photoA)

        // 2. A partial sign-out: A's session and store went, but the photo survived beside
        // `pending-folder-erase`. Its checks fail on the live engine and after a cold restart.
        FileRead.FaultSeam.clear(photoURL)
        await phone.engine.setProfilePhotoRemoveFails(true)
        try await within("A signs out leaving profile-photo.jpg behind with erase debt") {
            try await phone.engine.signOut()
        }
        await phone.engine.leavingTask?.value
        await phone.engine.setProfilePhotoRemoveFails(false)

        #expect(FileManager.default.fileExists(atPath: photoURL.path))
        #expect(FileManager.default.fileExists(atPath: markerURL.path))
        #expect(await phone.engine.ownPhoto() == nil)

        FileRead.FaultSeam.fail(photoURL)
        await phone.engine.checkEndedAccount()
        #expect(FileManager.default.fileExists(atPath: markerURL.path))
        #expect(FileManager.default.fileExists(atPath: photoURL.path))

        await #expect(throws: MessagesError.server(code: "keychain")) {
            try await within("B adoption blocked on live engine while photo unreadable") {
                try await phone.engine.signInForDevelopment(name: "ben")
            }
        }
        #expect(await phone.engine.ownPhoto() == nil)
        #expect(FileManager.default.fileExists(atPath: markerURL.path))

        try await phone.engine.closeForTest()
        await phone.engine.closeStore()
        await phone.probe.stop()

        let restarted = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: InMemorySecretStore(), keyWait: 0.1
        )
        await restarted.engine.boot()
        #expect(await restarted.engine.localFilesUnreadable == true)
        #expect(await restarted.engine.ownPhoto() == nil)
        await #expect(throws: MessagesError.server(code: "keychain")) {
            try await within("B adoption blocked after cold restart while photo unreadable") {
                try await restarted.engine.signInForDevelopment(name: "ben")
            }
        }
        #expect(await restarted.engine.ownPhoto() == nil)
        #expect(FileManager.default.fileExists(atPath: photoURL.path))

        FileRead.FaultSeam.clear(photoURL)
        try await within("B signs in once photo path recovers") {
            try await restarted.engine.signInForDevelopment(name: "ben")
        }
        #expect(!FileManager.default.fileExists(atPath: photoURL.path))
        #expect(!FileManager.default.fileExists(atPath: markerURL.path))
        #expect(await restarted.engine.ownPhoto() == nil)
        #expect(await restarted.probe.profile.photoJPEG == nil)

        try await within("B sets handle and becomes ready") {
            try await restarted.engine.setHandle("ben")
        }
        try await eventually("B ready with nil photo") {
            await restarted.probe.account.isReady
        }
        #expect(!FileManager.default.fileExists(atPath: photoURL.path))
        #expect(await restarted.engine.ownPhoto() == nil)
        #expect(await restarted.probe.profile.photoJPEG == nil)

        try await restarted.engine.closeForTest()
        await restarted.probe.stop()
    }

    /// The store's read fails once, then the device key is missing on the retry: that definitive
    /// answer clears the transient flag, so Sign Out, enrollment and Start Fresh are not held by
    /// it.
    @Test(.timeLimit(.minutes(2)))
    func aTransientStoreFailureThenAMissingKeyLeavesNoWedge() async throws {
        let server = FakeServer()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "plain-wedge-missing-key-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let phone = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await phone.signUp(name: "ana", handle: "ana")
        try await phone.engine.closeForTest()
        await phone.engine.closeStore()
        await phone.probe.stop()

        // The engine's own seam, not the shared file-read faults other suites use.
        let restarted = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        await restarted.engine.setStoreOpenFailuresRemaining(1)
        await restarted.engine.boot()
        #expect(await restarted.engine.storeOpenUnreadable == true)
        #expect(await restarted.engine.store == nil)

        try secrets.delete(.deviceKey)
        await restarted.engine.reconcileSessionItem()
        #expect(await restarted.engine.storeOpenUnreadable == false, "the definitive answer clears the transient flag")
        #expect(await restarted.engine.session?.enrolled == false, "the device goes to ordinary unenrolled recovery")
        #expect(await restarted.engine.hasUnreadableBootState == false, "nothing holds Sign Out, enrolment or Start Fresh")

        try await restarted.engine.closeForTest()
        await restarted.probe.stop()
    }

    @Test(.timeLimit(.minutes(2)))
    func leakGroupTransientThreeFailuresDoNotWedgeAndAccountRemainsUsable() async throws {
        defer { FileRead.FaultSeam.clearAll() }

        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "plain-r12-nowedge-signedin-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let ben = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", cloud: InMemorySecretStore(), keyWait: 0.1
        )
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await ben.signUp(name: "ben", handle: "ben")
        try await phone.signUp(name: "ana", handle: "ana")
        let friend = try await phone.engine.lookUp(handle: "ben")
        let dm = try await phone.engine.openConversation(withAccount: friend.id)
        let photoA = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x55, 0x66, 0x77, 0x88])
        try await within("save A photo before no-wedge test") {
            try await phone.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: photoA))
        }
        try await eventually("A photo synced before restart") {
            let syncing = await phone.engine.profileSyncing
            let photo = await phone.probe.profile.photoJPEG
            return !syncing && photo == photoA
        }
        let initialStore = try #require(await phone.engine.store)
        try await initialStore.write { db in
            try db.setEngineValue("test.r12NoWedge", Data("survived-3-failures".utf8))
        }
        try await phone.engine.closeForTest()
        await phone.engine.closeStore()
        await phone.probe.stop()

        let storeURL = directory.appending(path: "messages.sqlite")
        FileRead.FaultSeam.fail(storeURL, count: 3)

        let restarted = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        await restarted.engine.boot() // failure 1
        #expect(await restarted.engine.storeOpenUnreadable == true)
        #expect(await restarted.engine.store == nil)
        #expect(await restarted.engine.session?.enrolled == true)

        await restarted.engine.reconcileSessionItem() // failure 2
        #expect(await restarted.engine.storeOpenUnreadable == true)
        #expect(await restarted.engine.store == nil)

        await restarted.engine.reconcileSessionItem() // failure 3
        #expect(await restarted.engine.storeOpenUnreadable == true)
        #expect(await restarted.engine.store == nil)

        await restarted.engine.setActive(true)
        try await eventually("account recovers after 3 transient presence failures") {
            let ready = await restarted.probe.account.isReady
            let connected = await restarted.probe.connection == .connected
            return ready && connected
        }

        #expect(await restarted.engine.storeOpenUnreadable == false)
        #expect(await restarted.engine.localFilesUnreadable == false)
        #expect(await restarted.engine.hasPendingFolderErase() == false)
        #expect(await restarted.engine.ownPhoto() == photoA)
        let recoveredStore = try #require(await restarted.engine.store)
        let sentinel = try await recoveredStore.read { db in try db.engineValue("test.r12NoWedge") }
        #expect(sentinel == Data("survived-3-failures".utf8))
        let sentID = await restarted.send("usable-after-3-failures", in: dm)
        #expect(!sentID.isEmpty)

        try await restarted.engine.closeForTest()
        await restarted.probe.stop()
        try await ben.engine.closeForTest()
        await ben.probe.stop()

        // 2. Signed out: the photo's check fails, and a new account must still sign in.
        let signedOutDir = FileManager.default.temporaryDirectory
            .appending(path: "plain-r12-nowedge-signedout-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: signedOutDir) }
        try FileManager.default.createDirectory(at: signedOutDir, withIntermediateDirectories: true)
        let signedOutPhotoURL = signedOutDir.appending(path: "profile-photo.jpg")
        FileRead.FaultSeam.fail(signedOutPhotoURL, count: 3)

        let freshPhone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x",
            directory: signedOutDir, cloud: InMemorySecretStore(), keyWait: 0.1
        )
        await freshPhone.engine.boot() // failure 1
        #expect(await freshPhone.engine.localFilesUnreadable == true)
        #expect(await freshPhone.engine.accountState == .loading)

        await freshPhone.engine.reconcileSessionItem() // failure 2
        #expect(await freshPhone.engine.localFilesUnreadable == true)

        await freshPhone.engine.reconcileSessionItem() // failure 3
        #expect(await freshPhone.engine.localFilesUnreadable == true)

        try await within("sign-in succeeds after 3 transient signed-out local-files failures") {
            try await freshPhone.engine.signInForDevelopment(name: "cora")
        }
        #expect(await freshPhone.engine.localFilesUnreadable == false)
        try await within("cora sets handle and becomes ready") {
            try await freshPhone.engine.setHandle("cora")
        }
        try await eventually("cora ready") {
            await freshPhone.probe.account.isReady
        }
        try await freshPhone.engine.closeForTest()
        await freshPhone.probe.stop()
    }

    /// Sign Out is not committed while the pending profile's photo cannot be read; after recovery
    /// it goes into the leftovers with the photo.
    @Test(.timeLimit(.minutes(2)))
    func signOutAbortsWhenSavedPendingProfilePhotoIsUnreadableAndRecovers() async throws {
        defer {
            FileRead.FaultSeam.clearAll()
            SecretRead.FaultSeam.clearAll()
        }

        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "plain-r12-c1-profile-signout-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await phone.signUp(name: "ana", handle: "ana")
        let accountIDString = await phone.accountID
        let accountA = try #require(ID16(uuidString: accountIDString))
        let headKey = await phaseServer.headAccountKey(accountA)
        let head = try #require(headKey)
        let accountKey = try #require(try cloud.accountKey(accountA, signing: head))
        let tokenRaw = try #require(try secrets.read(.session))
        let tokenID = try #require(PendingSignOuts.id(of: tokenRaw))

        let photoA = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0xAA, 0xBB, 0xCC, 0xDD])
        await phaseServer.fail("/v1/account/profile", times: 1000)
        try await within("save pending profile while upload fails") {
            try await phone.engine.setProfile(MessagesProfile(name: "Ana Pending", photoJPEG: photoA))
        }
        try await eventually("failed profile sync settles") {
            let syncing = await phone.engine.profileSyncing
            return !syncing
        }
        let savedSession = await phone.engine.session
        #expect(savedSession?.profileName == "Ana Pending")
        #expect(savedSession?.profilePending == .saved)
        let photoURL = directory.appending(path: "profile-photo.jpg")
        let sessionURL = directory.appending(path: "session.json")
        #expect(try Data(contentsOf: photoURL) == photoA)

        try await phone.engine.closeForTest()
        await phone.engine.closeStore()
        await phone.probe.stop()

        // No Probe, so `profilePhotoLoaded` stays false before Sign Out.
        var config = MessagesEngineConfiguration(
            server: .dev,
            directory: directory,
            clientHeader: "ios/1/1",
            secrets: SyncedSecretStore(local: secrets, cloud: cloud),
            transport: phaseServer,
            devAuthSecret: "x"
        )
        config.accountKeyWait = 0.1
        config.accountKeyPoll = 0.05
        config.enrollRetryDelay = nil
        config.baseURL = Self.base
        let restarted = MessagesEngine(config)
        await restarted.boot()
        let bootedStore = await restarted.store
        #expect(bootedStore != nil)
        let bootedSession = await restarted.session
        #expect(bootedSession?.profileName == "Ana Pending")
        #expect(bootedSession?.profilePending == .saved)

        // Only the one photo read inside `accountDataLeftovers()` fails, so the later
        // `localFilesState()` would not catch a leftovers step that gave up instead of throwing.
        for path in ["/v1/account/profile", "/v1/auth", "/v1/devices"] {
            await phaseServer.fail(path, times: 1000)
        }
        FileRead.FaultSeam.fail(photoURL, count: 1)
        await #expect(throws: MessagesError.server(code: "keychain")) {
            try await within("signOut aborts when pending profile photo read fails") {
                try await restarted.signOut()
            }
        }

        let keptSession = await restarted.session
        #expect(keptSession?.accountID == accountA.uuidString)
        #expect(keptSession?.profileName == "Ana Pending")
        #expect(keptSession?.profilePending == .saved)
        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(try Data(contentsOf: photoURL) == photoA)
        #expect(try secrets.read(.session) == tokenRaw)
        #expect(try secrets.signOutTokenIDs().isEmpty)
        let pendingAfterAbort = try await restarted.readPendingSignOutIDs()
        #expect(pendingAfterAbort.isEmpty)
        let signOutsAfterAbort = await phaseServer.exact("POST /v1/auth/sign-out")
        #expect(signOutsAfterAbort == 0)

        try await within("signOut completes with profile in leftovers after recovery") {
            try await restarted.signOut()
        }
        await restarted.leavingTask?.value
        let stateAfterSignOut = await restarted.accountState
        #expect(stateAfterSignOut == .signedOut)
        let pendingAfterSignOut = try await restarted.readPendingSignOutIDs()
        #expect(pendingAfterSignOut == [tokenID])
        let leftovers = try await restarted.readLeftovers(tokenID)
        let sealedProfile = try #require(leftovers?.profile)
        guard case .profile(let openedLeftover) = ProfileSeal.open(sealedProfile, accountKey: accountKey, account: accountA) else {
            Issue.record("expected leftovers profile blob to decrypt under account key")
            return
        }
        #expect(openedLeftover.name == "Ana Pending")
        #expect(openedLeftover.photo == photoA)

        // `phone.signUp` already wrote the first profile, at revision 1.
        let leftoverURL = directory.appending(path: "signout-\(tokenID.hex).json")
        #expect(FileManager.default.fileExists(atPath: leftoverURL.path))
        let profileWritesBeforeFlush = await phaseServer.exact("PUT /v1/account/profile")
        let signOutsBeforeFlush = await phaseServer.exact("POST /v1/auth/sign-out")
        #expect(profileWritesBeforeFlush == 1)
        #expect(signOutsBeforeFlush == 0)
        for path in ["/v1/account/profile", "/v1/auth", "/v1/devices"] {
            await phaseServer.fail(path, times: 0)
        }
        await restarted.retryPendingSignOut()
        let profileWritesAfterFlush = await phaseServer.exact("PUT /v1/account/profile")
        let signOutsAfterFlush = await phaseServer.exact("POST /v1/auth/sign-out")
        #expect(profileWritesAfterFlush - profileWritesBeforeFlush == 1)
        #expect(signOutsAfterFlush == 1)
        let finalPending = try await restarted.readPendingSignOutIDs()
        #expect(finalPending.isEmpty)
        let finalLeftovers = try await restarted.readLeftovers(tokenID)
        #expect(finalLeftovers == nil)
        #expect(!FileManager.default.fileExists(atPath: leftoverURL.path))
        let serverProfileEntry = await phaseServer.profiles["ana"]
        #expect(serverProfileEntry?.revision == 2)
        let serverProfileBlob = try #require(serverProfileEntry?.blob)
        guard case .profile(let openedServer) = ProfileSeal.open(serverProfileBlob, accountKey: accountKey, account: accountA) else {
            Issue.record("expected flushed server profile blob to decrypt under account key")
            return
        }
        #expect(openedServer.name == "Ana Pending")
        #expect(openedServer.photo == photoA)

        try await restarted.closeForTest()
    }

    /// Faults each read of the sign-out leftovers and the pending list in turn: nothing is erased,
    /// no marker cleared, no pending sign-out dropped and nothing adopted; once the fault clears,
    /// the flow completes.
    @Test(.timeLimit(.minutes(2)))
    func signOutLeftoversAndListGroupUnreadableFaultPreservesStateAndRecovers() async throws {
        defer {
            FileRead.FaultSeam.clearAll()
            SecretRead.FaultSeam.clearAll()
        }

        enum Site: String, CaseIterable {
            case leftoversProfilePhoto          // row 1
            case leftoversAccountKey            // row 2
            case leftoversSettings              // row 3
            case leftoversHistory               // row 4
            case signOutJoinedKeyProvenance     // row 5
            case retryPendingLeftovers          // rows 6, 7, 8
            case flushLeftoversAccountKey       // rows 9, 10
            case flushLeftoversDeviceListParse  // row 11
            case pendingSignOutsCorruptJSON     // rows 22, 23, 24, 28, 29
            case bootReconcilePendingSignOuts   // rows 25, 26
            case enrollmentPendingSignOuts      // rows 25, 27
            case signOutPendingTokensAndSettle  // row 31 + Finding 5
        }

        for site in Site.allCases {
            FileRead.FaultSeam.clearAll()
            SecretRead.FaultSeam.clearAll()

            switch site {
            case .leftoversProfilePhoto:
                let phaseServer = FakeServer()
                let directory = FileManager.default.temporaryDirectory
                    .appending(path: "plain-r12-b-photo-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: directory) }

                let secrets = InMemorySecretStore()
                let cloud = InMemorySecretStore()
                let phone = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                    directory: directory, cloud: cloud, keyWait: 0.1
                )
                try await phone.signUp(name: "ana", handle: "ana")
                let photo = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x01, 0x02])
                await phaseServer.fail("/v1/account/profile", times: 1000)
                try await within("save pending profile") {
                    try await phone.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: photo))
                }
                try await eventually("profile sync settles") {
                    let syncing = await phone.engine.profileSyncing
                    return !syncing
                }
                try await phone.engine.closeForTest()
                await phone.engine.closeStore()
                await phone.probe.stop()

                var config = MessagesEngineConfiguration(
                    server: .dev, directory: directory, clientHeader: "ios/1/1",
                    secrets: SyncedSecretStore(local: secrets, cloud: cloud),
                    transport: phaseServer, devAuthSecret: "x"
                )
                config.accountKeyWait = 0.1
                config.accountKeyPoll = 0.05
                config.enrollRetryDelay = nil
                config.baseURL = Self.base
                let cold = MessagesEngine(config)
                await cold.boot()

                let photoURL = directory.appending(path: "profile-photo.jpg")
                let sessionURL = directory.appending(path: "session.json")
                FileRead.FaultSeam.fail(photoURL, count: 1)
                await #expect(throws: MessagesError.server(code: "keychain")) {
                    try await cold.signOut()
                }
                #expect(FileManager.default.fileExists(atPath: sessionURL.path))
                #expect(try Data(contentsOf: photoURL) == photo)
                #expect(try secrets.signOutTokenIDs().isEmpty)

                for path in ["/v1/account/profile", "/v1/auth", "/v1/devices"] {
                    await phaseServer.fail(path, times: 1000)
                }
                try await cold.signOut()
                await cold.leavingTask?.value
                let ids = try await cold.readPendingSignOutIDs()
                let id = try #require(ids.first)
                let left = try await cold.readLeftovers(id)
                #expect(left?.profile != nil)
                try await cold.closeForTest()

            case .leftoversAccountKey:
                let phaseServer = FakeServer()
                let directory = FileManager.default.temporaryDirectory
                    .appending(path: "plain-r12-b-key-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: directory) }

                let secrets = InMemorySecretStore()
                let cloud = InMemorySecretStore()
                let phone = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                    directory: directory, cloud: cloud, keyWait: 0.1
                )
                try await phone.signUp(name: "ana", handle: "ana")
                let accountIDString = await phone.accountID
                let accountA = try #require(ID16(uuidString: accountIDString))
                let headKey = await phaseServer.headAccountKey(accountA)
                let head = try #require(headKey)
                for path in ["/v1/account/settings", "/v1/auth", "/v1/devices"] {
                    await phaseServer.fail(path, times: 1000)
                }
                try await phone.engine.setReadReceipts(false)
                let sessionURL = directory.appending(path: "session.json")

                SecretRead.FaultSeam.fail(.syncedAccountKey(accountA, head))
                await #expect(throws: MessagesError.server(code: "keychain")) {
                    try await phone.engine.signOut()
                }
                #expect(FileManager.default.fileExists(atPath: sessionURL.path))
                #expect(try secrets.signOutTokenIDs().isEmpty)
                let readyWhileBlocked = await phone.engine.accountState.isReady
                #expect(readyWhileBlocked)

                SecretRead.FaultSeam.clear(.syncedAccountKey(accountA, head))
                try await phone.engine.signOut()
                await phone.engine.leavingTask?.value
                let ids = try await phone.engine.readPendingSignOutIDs()
                let id = try #require(ids.first)
                let left = try await phone.engine.readLeftovers(id)
                #expect(left?.settings.isEmpty == false)
                try await phone.engine.closeForTest()
                await phone.probe.stop()

            case .leftoversSettings:
                let phaseServer = FakeServer()
                let directory = FileManager.default.temporaryDirectory
                    .appending(path: "plain-r12-b-settings-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: directory) }

                let secrets = InMemorySecretStore()
                let cloud = InMemorySecretStore()
                let phone = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                    directory: directory, cloud: cloud, keyWait: 0.1
                )
                try await phone.signUp(name: "ana", handle: "ana")
                for path in ["/v1/account/settings", "/v1/auth", "/v1/devices"] {
                    await phaseServer.fail(path, times: 1000)
                }
                try await phone.engine.setReadReceipts(false)
                let engineStore = await phone.engine.store
                let store = try #require(engineStore)
                let pendingData = try await store.read { db in try db.engineValue("settings.pending") }
                let originalPending = try #require(pendingData)
                let sessionURL = directory.appending(path: "session.json")

                try await store.write { db in
                    try db.setEngineValue("settings.pending", Data("{corrupt".utf8))
                }
                await #expect(throws: MessagesError.server(code: "keychain")) {
                    try await phone.engine.signOut()
                }
                #expect(FileManager.default.fileExists(atPath: sessionURL.path))
                #expect(try secrets.signOutTokenIDs().isEmpty)

                try await store.write { db in
                    try db.setEngineValue("settings.pending", originalPending)
                }
                try await phone.engine.signOut()
                await phone.engine.leavingTask?.value
                let ids = try await phone.engine.readPendingSignOutIDs()
                let id = try #require(ids.first)
                let left = try await phone.engine.readLeftovers(id)
                #expect(left?.settings.isEmpty == false)
                try await phone.engine.closeForTest()
                await phone.probe.stop()

            case .leftoversHistory:
                let phaseServer = FakeServer()
                let directory = FileManager.default.temporaryDirectory
                    .appending(path: "plain-r12-b-history-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: directory) }

                let secrets = InMemorySecretStore()
                let cloud = InMemorySecretStore()
                let phone = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                    directory: directory, cloud: cloud, keyWait: 0.1
                )
                try await phone.signUp(name: "ana", handle: "ana")
                for path in ["/v1/history", "/v1/auth", "/v1/devices"] {
                    await phaseServer.fail(path, times: 1000)
                }
                let engineStore = await phone.engine.store
                let store = try #require(engineStore)
                let forgetID = Data(repeating: 0xCD, count: 16)
                try await store.write { db in
                    try db.execute(sql: "INSERT INTO history_forget (record_id) VALUES (?)", arguments: [forgetID])
                    try db.execute(sql: "ALTER TABLE history_forget RENAME TO history_forget_bak")
                }
                let sessionURL = directory.appending(path: "session.json")

                await #expect(throws: MessagesError.server(code: "keychain")) {
                    try await phone.engine.signOut()
                }
                #expect(FileManager.default.fileExists(atPath: sessionURL.path))
                #expect(try secrets.signOutTokenIDs().isEmpty)

                try await store.write { db in
                    try db.execute(sql: "ALTER TABLE history_forget_bak RENAME TO history_forget")
                }
                try await phone.engine.signOut()
                await phone.engine.leavingTask?.value
                let ids = try await phone.engine.readPendingSignOutIDs()
                let id = try #require(ids.first)
                let left = try await phone.engine.readLeftovers(id)
                #expect(left?.forget == [forgetID])
                try await phone.engine.closeForTest()
                await phone.probe.stop()

            case .signOutJoinedKeyProvenance:
                let phaseServer = FakeServer()
                let directory = FileManager.default.temporaryDirectory
                    .appending(path: "plain-r12-b-joined-prov-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: directory) }

                let (owner, joined, accountA) = try await joinedPhoneByScan(directory: directory, on: phaseServer)
                let sessionURL = directory.appending(path: "session.json")

                SecretRead.FaultSeam.fail(.localAccountKey(accountA))
                await #expect(throws: MessagesError.server(code: "keychain")) {
                    try await joined.engine.signOut()
                }
                #expect(FileManager.default.fileExists(atPath: sessionURL.path))
                #expect(try joined.secrets.read(.session) != nil)
                #expect(try joined.secrets.signOutTokenIDs().isEmpty)

                SecretRead.FaultSeam.clear(.localAccountKey(accountA))
                try await joined.engine.signOut()
                await joined.engine.leavingTask?.value
                let stateAfter = await joined.engine.accountState
                #expect(stateAfter == .signedOut)
                #expect(try joined.secrets.read(.localAccountKey(accountA)) == nil)

                try await joined.engine.closeForTest()
                await joined.probe.stop()
                try await owner.engine.closeForTest()
                await owner.probe.stop()

            case .retryPendingLeftovers:
                let phaseServer = FakeServer()
                let directory = FileManager.default.temporaryDirectory
                    .appending(path: "plain-r12-b-retry-left-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: directory) }

                let secrets = InMemorySecretStore()
                let cloud = InMemorySecretStore()
                let phone = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                    directory: directory, cloud: cloud, keyWait: 0.1
                )
                try await phone.signUp(name: "ana", handle: "ana")
                for path in ["/v1/account/settings", "/v1/auth", "/v1/devices"] {
                    await phaseServer.fail(path, times: 1000)
                }
                try await phone.engine.setReadReceipts(false)
                try await phone.engine.signOut()
                await phone.engine.leavingTask?.value
                for path in ["/v1/account/settings", "/v1/auth", "/v1/devices"] {
                    await phaseServer.fail(path, times: 0)
                }
                let ids = try await phone.engine.readPendingSignOutIDs()
                let id = try #require(ids.first)
                let leftoverURL = directory.appending(path: "signout-\(id.hex).json")
                let validBytes = try Data(contentsOf: leftoverURL)

                FileRead.FaultSeam.fail(leftoverURL)
                await phone.engine.retryPendingSignOut()
                let signOutsIO = await phaseServer.exact("POST /v1/auth/sign-out")
                #expect(signOutsIO == 0)
                #expect(try Data(contentsOf: leftoverURL) == validBytes)
                #expect(try secrets.read(.signOutToken(id)) != nil)
                FileRead.FaultSeam.clear(leftoverURL)

                let badBytes = Data("not-json".utf8)
                try badBytes.write(to: leftoverURL, options: [.atomic])
                await phone.engine.retryPendingSignOut()
                let signOutsBad = await phaseServer.exact("POST /v1/auth/sign-out")
                #expect(signOutsBad == 0)
                #expect(try Data(contentsOf: leftoverURL) == badBytes)
                #expect(try secrets.read(.signOutToken(id)) != nil)

                try validBytes.write(to: leftoverURL, options: [.atomic])
                await phone.engine.retryPendingSignOut()
                let signOutsDone = await phaseServer.exact("POST /v1/auth/sign-out")
                #expect(signOutsDone == 1)
                let pendingDone = try await phone.engine.readPendingSignOutIDs()
                #expect(pendingDone.isEmpty)
                #expect(!FileManager.default.fileExists(atPath: leftoverURL.path))
                try await phone.engine.closeForTest()
                await phone.probe.stop()

            case .flushLeftoversAccountKey:
                let phaseServer = FakeServer()
                let directory = FileManager.default.temporaryDirectory
                    .appending(path: "plain-r12-b-flush-key-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: directory) }

                let secrets = InMemorySecretStore()
                let cloud = InMemorySecretStore()
                let phone = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                    directory: directory, cloud: cloud, keyWait: 0.1
                )
                try await phone.signUp(name: "ana", handle: "ana")
                let accountIDString = await phone.accountID
                let accountA = try #require(ID16(uuidString: accountIDString))
                let headKey = await phaseServer.headAccountKey(accountA)
                let head = try #require(headKey)
                for path in ["/v1/account/settings", "/v1/auth", "/v1/devices"] {
                    await phaseServer.fail(path, times: 1000)
                }
                try await phone.engine.setReadReceipts(false)
                try await phone.engine.signOut()
                await phone.engine.leavingTask?.value
                for path in ["/v1/account/settings", "/v1/auth", "/v1/devices"] {
                    await phaseServer.fail(path, times: 0)
                }
                let ids = try await phone.engine.readPendingSignOutIDs()
                let id = try #require(ids.first)
                let leftoverURL = directory.appending(path: "signout-\(id.hex).json")

                SecretRead.FaultSeam.fail(.syncedAccountKey(accountA, head))
                await phone.engine.retryPendingSignOut()
                let signOutsRow9 = await phaseServer.exact("POST /v1/auth/sign-out")
                #expect(signOutsRow9 == 0)
                #expect(try secrets.read(.signOutToken(id)) != nil)
                #expect(FileManager.default.fileExists(atPath: leftoverURL.path))
                SecretRead.FaultSeam.clear(.syncedAccountKey(accountA, head))

                // A legacy leftover (`accountKey == nil`) must wait too, not be deleted.
                let loadedLegacyLeft = try await phone.engine.readLeftovers(id)
                var legacyLeft = try #require(loadedLegacyLeft)
                legacyLeft.accountKey = nil
                try await phone.engine.saveLeftovers(legacyLeft, id: id)
                SecretRead.FaultSeam.fail(.localAccountKey(accountA))
                await phone.engine.retryPendingSignOut()
                let signOutsRow10 = await phaseServer.exact("POST /v1/auth/sign-out")
                #expect(signOutsRow10 == 0)
                #expect(try secrets.read(.signOutToken(id)) != nil)
                #expect(FileManager.default.fileExists(atPath: leftoverURL.path))

                SecretRead.FaultSeam.clear(.localAccountKey(accountA))
                await phone.engine.retryPendingSignOut()
                let signOutsDone = await phaseServer.exact("POST /v1/auth/sign-out")
                let settingsDone = await phaseServer.exact("PUT /v1/account/settings")
                #expect(signOutsDone == 1)
                #expect(settingsDone == 1)
                let pendingDone = try await phone.engine.readPendingSignOutIDs()
                #expect(pendingDone.isEmpty)
                try await phone.engine.closeForTest()
                await phone.probe.stop()

            case .flushLeftoversDeviceListParse:
                let phaseServer = FakeServer()
                let directory = FileManager.default.temporaryDirectory
                    .appending(path: "plain-r12-b-flush-list-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: directory) }

                let secrets = InMemorySecretStore()
                let cloud = InMemorySecretStore()
                let phone = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                    directory: directory, cloud: cloud, keyWait: 0.1
                )
                try await phone.signUp(name: "ana", handle: "ana")
                for path in ["/v1/account/settings", "/v1/auth", "/v1/devices"] {
                    await phaseServer.fail(path, times: 1000)
                }
                try await phone.engine.setReadReceipts(false)
                try await phone.engine.signOut()
                await phone.engine.leavingTask?.value
                for path in ["/v1/account/settings", "/v1/auth", "/v1/devices"] {
                    await phaseServer.fail(path, times: 0)
                }
                let ids = try await phone.engine.readPendingSignOutIDs()
                let id = try #require(ids.first)

                let malformedList: [String: Any] = [
                    "dl": Base64URL.encode(Data([0x01, 0x02, 0x03])),
                    "sig": Base64URL.encode(Data(repeating: 0, count: 64)),
                ]
                await phaseServer.showList(of: "ana", malformedList)
                await phone.engine.retryPendingSignOut()
                let signOutsMalformed = await phaseServer.exact("POST /v1/auth/sign-out")
                let settingsMalformed = await phaseServer.exact("PUT /v1/account/settings")
                #expect(signOutsMalformed == 0)
                #expect(settingsMalformed == 0)
                let preservedLeft = try await phone.engine.readLeftovers(id)
                #expect(preservedLeft?.settings.isEmpty == false)
                #expect(try secrets.read(.signOutToken(id)) != nil)

                await phaseServer.showRealList(of: "ana")
                await phone.engine.retryPendingSignOut()
                let signOutsDone = await phaseServer.exact("POST /v1/auth/sign-out")
                let settingsDone = await phaseServer.exact("PUT /v1/account/settings")
                #expect(signOutsDone == 1)
                #expect(settingsDone == 1)
                let pendingDone = try await phone.engine.readPendingSignOutIDs()
                #expect(pendingDone.isEmpty)
                try await phone.engine.closeForTest()
                await phone.probe.stop()

            case .pendingSignOutsCorruptJSON:
                let phaseServer = FakeServer()
                let directory = FileManager.default.temporaryDirectory
                    .appending(path: "plain-r12-b-corrupt-list-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: directory) }

                let secrets = InMemorySecretStore()
                defer { secrets.refusesSignOutListing = nil }
                let cloud = InMemorySecretStore()
                let phone = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                    directory: directory, cloud: cloud, keyWait: 0.1
                )
                let accountA = ID16.random()
                let keyA = AccountKey()
                try cloud.store(keyA, account: accountA)
                try secrets.storeMade(keyA, replacing: AccountKey().publicKey, account: accountA)
                await phone.engine.keepLocalKeyUntilSignedOut(accountA)

                let signOutsURL = directory.appending(path: PendingSignOuts.fileName)
                let forgetURL = directory.appending(path: "forget-local-key")
                let corruptBytes = Data("{corrupt".utf8)
                try corruptBytes.write(to: signOutsURL, options: [.atomic])

                #expect(throws: DecodingError.self) {
                    _ = try PendingSignOuts.readChecked(in: directory)
                }

                // 1. The file cannot be read.
                FileRead.FaultSeam.fail(signOutsURL)
                #expect(throws: FileRead.InjectedFaultError.self) {
                    _ = try PendingSignOuts.readChecked(in: directory, secrets: secrets)
                }
                await phone.engine.forgetLocalKeyAfterSignOut()
                #expect(FileManager.default.fileExists(atPath: forgetURL.path))
                #expect(try secrets.localAccountKey(accountA) != nil)
                #expect(try Data(contentsOf: signOutsURL) == corruptBytes)

                let suiteIO = "plain-r12-b-io-fresh-\(UUID().uuidString)"
                let defaultsIO = try #require(UserDefaults(suiteName: suiteIO))
                defer { defaultsIO.removePersistentDomain(forName: suiteIO) }
                let freshBaseIO = InMemorySecretStore()
                let devKeyIO = DeviceKey()
                try freshBaseIO.store(devKeyIO)
                try freshBaseIO.write(.session, Crypto.random32())
                let freshIO = FreshInstallSecrets(freshBaseIO, defaults: defaultsIO, directory: directory)
                #expect(throws: FileRead.InjectedFaultError.self) {
                    _ = try freshIO.read(.session)
                }
                #expect(try freshBaseIO.deviceKey() == devKeyIO)
                #expect(defaultsIO.bool(forKey: FreshInstallSecrets.installedKey) == false)
                #expect(try Data(contentsOf: signOutsURL) == corruptBytes)
                FileRead.FaultSeam.clear(signOutsURL)

                // 2. The file is malformed and the Keychain listing fails.
                secrets.refusesSignOutListing = { true }
                #expect(throws: SecretStoreError.keychain(-25308)) {
                    _ = try PendingSignOuts.readChecked(in: directory, secrets: secrets)
                }
                await phone.engine.forgetLocalKeyAfterSignOut()
                #expect(FileManager.default.fileExists(atPath: forgetURL.path))
                #expect(try secrets.localAccountKey(accountA) != nil)
                #expect(try Data(contentsOf: signOutsURL) == corruptBytes)
                secrets.refusesSignOutListing = nil

                let suiteKC = "plain-r12-b-kc-fresh-\(UUID().uuidString)"
                let defaultsKC = try #require(UserDefaults(suiteName: suiteKC))
                defer { defaultsKC.removePersistentDomain(forName: suiteKC) }
                let freshBaseKC = InMemorySecretStore()
                defer { freshBaseKC.refusesSignOutListing = nil }
                let devKeyKC = DeviceKey()
                try freshBaseKC.store(devKeyKC)
                let freshSessionRaw = Crypto.random32()
                let freshSessionID = try #require(PendingSignOuts.id(of: freshSessionRaw))
                try freshBaseKC.write(.session, freshSessionRaw)
                // `vault.sweep()`'s listing passes (call 1); only the rebuild's listing fails (call
                // 2).
                let kcListingCounts = Mutex<(calls: Int, failed: Int)>((0, 0))
                freshBaseKC.refusesSignOutListing = {
                    kcListingCounts.withLock { state in
                        state.calls += 1
                        if state.calls == 2 {
                            state.failed += 1
                            return true
                        }
                        return false
                    }
                }
                let freshKC = FreshInstallSecrets(freshBaseKC, defaults: defaultsKC, directory: directory)
                #expect(throws: SecretStoreError.keychain(-25308)) {
                    _ = try freshKC.read(.session)
                }
                let kcCounts = kcListingCounts.withLock { $0 }
                #expect(kcCounts.calls == 2)
                #expect(kcCounts.failed == 1)
                #expect(try freshBaseKC.deviceKey() == devKeyKC)
                #expect(defaultsKC.bool(forKey: FreshInstallSecrets.installedKey) == false)
                #expect(try Data(contentsOf: signOutsURL) == corruptBytes)

                // 3. Malformed file, readable Keychain: rebuilt from the `.signOutToken` items.
                let keptRaw = Crypto.random32()
                let keptID = try #require(PendingSignOuts.id(of: keptRaw))
                try secrets.write(.signOutToken(keptID), keptRaw)
                await phone.engine.forgetLocalKeyAfterSignOut()
                #expect(FileManager.default.fileExists(atPath: forgetURL.path))
                #expect(try secrets.localAccountKey(accountA) != nil)
                #expect(try PendingSignOuts.readChecked(in: directory) == [keptID])

                try corruptBytes.write(to: signOutsURL, options: [.atomic])
                freshBaseKC.refusesSignOutListing = nil
                #expect(try freshKC.read(.session) == nil)
                #expect(defaultsKC.bool(forKey: FreshInstallSecrets.installedKey) == true)
                #expect(try freshBaseKC.read(.signOutToken(freshSessionID)) == freshSessionRaw)
                #expect(try PendingSignOuts.readChecked(in: directory) == [freshSessionID])

                // With no `.signOutToken` items the list rebuilds to empty, and
                // `forgetLocalKeyAfterSignOut` drops the settled key.
                try secrets.delete(.signOutToken(keptID))
                try corruptBytes.write(to: signOutsURL, options: [.atomic])
                await phone.engine.forgetLocalKeyAfterSignOut()
                #expect(!FileManager.default.fileExists(atPath: signOutsURL.path))
                #expect(!FileManager.default.fileExists(atPath: forgetURL.path))
                #expect(try secrets.localAccountKey(accountA) == nil)
                try await phone.engine.closeForTest()
                await phone.probe.stop()

            case .bootReconcilePendingSignOuts:
                let phaseServer = FakeServer()
                let directory = FileManager.default.temporaryDirectory
                    .appending(path: "plain-r12-b-boot-signouts-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: directory) }

                let secrets = InMemorySecretStore()
                let cloud = InMemorySecretStore()
                let phone = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                    directory: directory, cloud: cloud, keyWait: 0.1
                )
                try await phone.signUp(name: "ana", handle: "ana")
                try await phone.engine.closeForTest()
                await phone.engine.closeStore()
                await phone.probe.stop()

                let signOutsURL = directory.appending(path: PendingSignOuts.fileName)
                try PendingSignOuts.write([ID16.random()], in: directory)
                let sessionURL = directory.appending(path: "session.json")
                let storeURL = directory.appending(path: "messages.sqlite")

                FileRead.FaultSeam.fail(signOutsURL)
                let restarted = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                    directory: directory, cloud: cloud, keyWait: 0.1
                )
                await restarted.engine.boot()
                let unreadableFlag = await restarted.engine.pendingSignOutsUnreadable
                let stateWhileBlocked = await restarted.engine.accountState
                let storeWhileBlocked = await restarted.engine.store
                let tokenWhileBlocked = await restarted.engine.token
                let sessionWhileBlocked = await restarted.engine.session
                #expect(unreadableFlag == true)
                #expect(stateWhileBlocked == .loading)
                #expect(storeWhileBlocked == nil)
                #expect(tokenWhileBlocked == nil)
                #expect(sessionWhileBlocked?.invalid == false)
                #expect(FileManager.default.fileExists(atPath: sessionURL.path))
                #expect(FileManager.default.fileExists(atPath: storeURL.path))

                await #expect(throws: MessagesError.server(code: "keychain")) {
                    try await within("adopt blocked while boot pending sign-outs unreadable") {
                        try await restarted.engine.signInForDevelopment(name: "ben")
                    }
                }
                #expect(FileManager.default.fileExists(atPath: sessionURL.path))

                FileRead.FaultSeam.clear(signOutsURL)
                await restarted.engine.setActive(true)
                try await eventually("restarted engine recovers after signouts.json becomes readable") {
                    let ready = await restarted.probe.account.isReady
                    let connected = await restarted.probe.connection == .connected
                    return ready && connected
                }
                let flagAfter = await restarted.engine.pendingSignOutsUnreadable
                #expect(flagAfter == false)
                try await restarted.engine.closeForTest()
                await restarted.probe.stop()

            case .enrollmentPendingSignOuts:
                let phaseServer = FakeServer()
                let oldDir = FileManager.default.temporaryDirectory
                    .appending(path: "plain-r12-b-enroll-old-\(UUID().uuidString)")
                let newDir = FileManager.default.temporaryDirectory
                    .appending(path: "plain-r12-b-enroll-new-\(UUID().uuidString)")
                defer {
                    try? FileManager.default.removeItem(at: oldDir)
                    try? FileManager.default.removeItem(at: newDir)
                }

                let cloud = InMemorySecretStore()
                let oldSecrets = InMemorySecretStore()
                let old = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: oldSecrets,
                    directory: oldDir, cloud: cloud, keyWait: 0.1
                )
                try await old.signUp(name: "ana", handle: "ana")
                let oldRaw = try #require(try oldSecrets.read(.session))
                let oldID = try #require(PendingSignOuts.id(of: oldRaw))
                try await old.engine.closeForTest()
                await old.probe.stop()

                let newSecrets = InMemorySecretStore()
                try newSecrets.write(.signOutToken(oldID), oldRaw)
                try PendingSignOuts.write([oldID], in: newDir)
                let signOutsURL = newDir.appending(path: PendingSignOuts.fileName)
                let newPhone = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: newSecrets,
                    directory: newDir, cloud: cloud, keyWait: 0.1
                )
                let enrollsBefore = await phaseServer.exact("POST /v1/devices")

                FileRead.FaultSeam.fail(signOutsURL)
                try await within("sign-in adopts but enrollment defers on unreadable signouts.json") {
                    try await newPhone.engine.signInForDevelopment(name: "ana")
                }
                let enrollsBlocked = await phaseServer.exact("POST /v1/devices")
                let signOutsBlocked = await phaseServer.exact("POST /v1/auth/sign-out")
                let sessionBlocked = await newPhone.engine.session
                #expect(enrollsBlocked == enrollsBefore)
                #expect(signOutsBlocked == 0)
                #expect(sessionBlocked?.enrolled == false)
                #expect(try newSecrets.read(.signOutToken(oldID)) == oldRaw)

                FileRead.FaultSeam.clear(signOutsURL)
                await newPhone.engine.retrySetup()
                try await eventually("new device finishes pending sign-out and enrolls") {
                    await newPhone.probe.account.isReady
                }
                let signOutsDone = await phaseServer.exact("POST /v1/auth/sign-out")
                let enrollsDone = await phaseServer.exact("POST /v1/devices")
                let pendingDone = try await newPhone.engine.readPendingSignOutIDs()
                #expect(signOutsDone == 1)
                #expect(enrollsDone == enrollsBefore + 1)
                #expect(pendingDone.isEmpty)
                try await newPhone.engine.closeForTest()
                await newPhone.probe.stop()

            case .signOutPendingTokensAndSettle:
                let phaseServer = FakeServer()
                let directory = FileManager.default.temporaryDirectory
                    .appending(path: "plain-r12-b-settle-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: directory) }

                let secrets = InMemorySecretStore()
                let cloud = InMemorySecretStore()
                let phone = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                    directory: directory, cloud: cloud, keyWait: 0.1
                )
                try await phone.signUp(name: "ana", handle: "ana")
                let accountIDString = await phone.accountID
                let accountA = try #require(ID16(uuidString: accountIDString))
                let headKey = await phaseServer.headAccountKey(accountA)
                let head = try #require(headKey)
                let servingKey = try #require(try cloud.accountKey(accountA, signing: head))

                for path in ["/v1/auth", "/v1/devices"] {
                    await phaseServer.fail(path, times: 1000)
                }
                try await phone.engine.signOut()
                await phone.engine.leavingTask?.value
                for path in ["/v1/auth", "/v1/devices"] {
                    await phaseServer.fail(path, times: 0)
                }

                let ids = try await phone.engine.readPendingSignOutIDs()
                let pendingID = try #require(ids.first)
                let pendingRaw = try #require(try secrets.read(.signOutToken(pendingID)))
                try secrets.storePending(servingKey, replacing: servingKey.publicKey, account: accountA)
                await phone.engine.keepLocalKeyUntilSignedOut(accountA)

                let forgetURL = directory.appending(path: "forget-local-key")
                let signOutsURL = directory.appending(path: PendingSignOuts.fileName)
                let forgetBytes = try Data(contentsOf: forgetURL)

                FileRead.FaultSeam.fail(forgetURL)
                await phone.engine.retryPendingSignOut()
                let signOuts1 = await phaseServer.exact("POST /v1/auth/sign-out")
                #expect(signOuts1 == 0)
                #expect(try secrets.read(.signOutToken(pendingID)) == pendingRaw)
                #expect(try Data(contentsOf: forgetURL) == forgetBytes)
                #expect(try secrets.pendingAccountKey(accountA) != nil)
                FileRead.FaultSeam.clear(forgetURL)

                SecretRead.FaultSeam.fail(.pendingAccountKey(accountA))
                await phone.engine.retryPendingSignOut()
                let signOuts2 = await phaseServer.exact("POST /v1/auth/sign-out")
                #expect(signOuts2 == 0)
                #expect(try secrets.read(.signOutToken(pendingID)) == pendingRaw)
                #expect(try Data(contentsOf: forgetURL) == forgetBytes)
                SecretRead.FaultSeam.clear(.pendingAccountKey(accountA))

                FileRead.FaultSeam.fail(signOutsURL)
                let settledWithUnreadableList = await phone.engine.settleUnresolvedKeys(token: Base64URL.encode(pendingRaw))
                #expect(settledWithUnreadableList == false)
                await phone.engine.retryPendingSignOut()
                let signOuts3 = await phaseServer.exact("POST /v1/auth/sign-out")
                #expect(signOuts3 == 0)
                #expect(try secrets.read(.signOutToken(pendingID)) == pendingRaw)
                #expect(try secrets.pendingAccountKey(accountA) != nil)
                #expect(FileManager.default.fileExists(atPath: forgetURL.path))
                FileRead.FaultSeam.clear(signOutsURL)

                await phone.engine.retryPendingSignOut()
                let signOutsDone = await phaseServer.exact("POST /v1/auth/sign-out")
                let pendingDone = try await phone.engine.readPendingSignOutIDs()
                #expect(signOutsDone == 1)
                #expect(pendingDone.isEmpty)
                #expect(try secrets.read(.signOutToken(pendingID)) == nil)
                #expect(try secrets.pendingAccountKey(accountA) == nil)
                #expect(!FileManager.default.fileExists(atPath: forgetURL.path))

                try await phone.engine.closeForTest()
                await phone.probe.stop()
            }
        }
    }

    // MARK: Round 12 Stage C: Keychain & shared/extension reads (rows 39, 40, 42, 43, 44, 46, 47, 48, 52, 53, 56, 57)

    private final class HandoffCommitCapture: @unchecked Sendable {
        private let lock = NSLock()
        private var records: [HandoffRecord] = []

        func append(_ record: HandoffRecord) {
            lock.lock()
            records.append(record)
            lock.unlock()
        }

        func snapshot() -> [HandoffRecord] {
            lock.lock()
            defer { lock.unlock() }
            return records
        }
    }

    /// Faults each Keychain and shared-file read in turn: nothing is erased, cleared, replaced or
    /// adopted; once the fault clears, the flow completes.
    @Test(.timeLimit(.minutes(2)))
    func keychainAndSharedGroupUnreadableFaultPreservesStateAndRecovers() async throws {
        enum Site: String, CaseIterable {
            case recordAnswerSessionHolder        // row 39
            case sweepTokensSessionRead           // row 40
            case revalidateEraseDeleteAccount     // row 42
            case finishStatusCheckCredential      // row 43
            case enrollLocalAccountKey            // row 44
            case enrollKeptAccountKey             // row 46
            case joinCheckpointLegacyLocalKey     // row 47
            case headPassesJoinCheckpointSynced   // row 48
            case sharedWriteSessionFile           // row 52
            case sharedCheckSessionEndMark        // row 53
            case handoffImportSidecars            // row 56
            case shareSessionUnreadableKeeps      // row 57
        }

        for site in Site.allCases {
            switch site {
            case .recordAnswerSessionHolder:
                let phaseServer = FakeServer()
                let directory = FileManager.default.temporaryDirectory
                    .appending(path: "plain-r12-c-holder-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: directory) }

                let secrets = InMemorySecretStore()
                defer { secrets.refusesRead = nil }
                let cloud = InMemorySecretStore()
                let ana = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                    directory: directory, cloud: cloud, keyWait: 0.1
                )
                let ben = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x",
                    cloud: InMemorySecretStore(), keyWait: 0.1
                )
                try await ana.signUp(name: "ana", handle: "ana")
                try await ben.signUp(name: "ben", handle: "ben")
                try await ana.engine.closeForTest()

                let benRaw = try #require(try ben.secrets.read(.session))
                let benTokenID = try #require(PendingSignOuts.id(of: benRaw))
                await phaseServer.endAsProof(Base64URL.encode(benRaw), of: "ben")

                let vault = ResetProofVault(secrets)
                try vault.record(benRaw, .found(.none), nowMs: 1_000)
                let beforeEntries = try vault.entries()
                #expect(beforeEntries[benTokenID] == ResetProofVault.Entry(.toAsk, ResetProofVault.unknownAccount))

                // The status call is held so that `.session` can fail between `beginStatusCheck`
                // and `finishStatusCheck`.
                await phaseServer.hold("GET /v1/account/status")
                let checkTask = Task { await ana.engine.checkEndedAccount() }
                try await eventually("status check held for row 39") {
                    let count = await phaseServer.waitingCount("GET /v1/account/status")
                    return count > 0
                }
                secrets.refusesRead = { $0 == .session }
                await phaseServer.release("GET /v1/account/status")
                await checkTask.value

                // Otherwise `fileNamesSignedIn` reads as false and the vault entry is rewritten
                // under Ben's account.
                let entriesWhileFaulted = try vault.entries()
                #expect(entriesWhileFaulted[benTokenID] == ResetProofVault.Entry(.toAsk, ResetProofVault.unknownAccount))
                #expect(FileManager.default.fileExists(atPath: directory.appending(path: "session.json").path))

                secrets.refusesRead = nil
                await ana.engine.checkEndedAccount()
                let entriesAfter = try vault.entries()
                #expect(entriesAfter[benTokenID] == nil)

                try await ana.engine.closeForTest()
                await ana.probe.stop()
                try await ben.engine.closeForTest()
                await ben.probe.stop()

            case .sweepTokensSessionRead:
                let phaseServer = FakeServer()
                let directory = FileManager.default.temporaryDirectory
                    .appending(path: "plain-r12-c-sweep-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: directory) }

                let oldSecrets = InMemorySecretStore()
                let old = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: oldSecrets,
                    cloud: InMemorySecretStore(), keyWait: 0.1
                )
                try await old.signUp(name: "ben", handle: "ben")
                let pendingRaw = try #require(try oldSecrets.read(.session))
                let pendingID = try #require(PendingSignOuts.id(of: pendingRaw))
                try await old.engine.closeForTest()
                await old.probe.stop()

                let secrets = InMemorySecretStore()
                defer { secrets.refusesRead = nil }
                let cloud = InMemorySecretStore()
                let phone = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                    directory: directory, cloud: cloud, keyWait: 0.1
                )
                try await phone.signUp(name: "ana", handle: "ana")
                try secrets.write(.signOutToken(pendingID), pendingRaw)
                try PendingSignOuts.write([pendingID], in: directory)

                secrets.refusesRead = { $0 == .session }
                await #expect(throws: (any Error).self) {
                    try await phone.engine.sweepTokens(ending: false)
                }
                await phone.engine.retryPendingSignOut()
                let signOutsWhileFaulted = await phaseServer.exact("POST /v1/auth/sign-out")
                #expect(signOutsWhileFaulted == 0)
                let vaultWhileFaulted = try ResetProofVault(secrets).entries()
                #expect(vaultWhileFaulted[pendingID] == nil)
                #expect(try secrets.read(.signOutToken(pendingID)) == pendingRaw)
                let pendingWhileFaulted = try await phone.engine.readPendingSignOutIDs()
                #expect(pendingWhileFaulted == [pendingID])

                secrets.refusesRead = nil
                await phone.engine.retryPendingSignOut()
                let signOutsAfter = await phaseServer.exact("POST /v1/auth/sign-out")
                #expect(signOutsAfter == 1)
                #expect(try secrets.read(.signOutToken(pendingID)) == nil)
                let pendingAfter = try await phone.engine.readPendingSignOutIDs()
                #expect(pendingAfter.isEmpty)

                try await phone.engine.closeForTest()
                await phone.probe.stop()

            case .revalidateEraseDeleteAccount:
                let phaseServer = FakeServer()
                let directory = FileManager.default.temporaryDirectory
                    .appending(path: "plain-r12-c-reval-del-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: directory) }

                let secrets = InMemorySecretStore()
                defer { secrets.refusesRead = nil }
                let cloud = InMemorySecretStore()
                let phone = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                    directory: directory, cloud: cloud, keyWait: 0.1
                )
                try await phone.signUp(name: "ana", handle: "ana")
                let accountIDString = await phone.accountID
                let accountA = try #require(ID16(uuidString: accountIDString))
                let sessionURL = directory.appending(path: "session.json")
                let storeURL = directory.appending(path: "messages.sqlite")
                #expect(FileManager.default.fileExists(atPath: sessionURL.path))
                #expect(FileManager.default.fileExists(atPath: storeURL.path))

                // The server confirms the deletion, then `.session` fails before `revalidateErase`
                // runs.
                await phaseServer.hold("POST /v1/account/delete")
                let deleteTask = Task { try await phone.engine.deleteAccount() }
                try await eventually("delete request held for row 42") {
                    let count = await phaseServer.waitingCount("POST /v1/account/delete")
                    return count > 0
                }
                secrets.refusesRead = { $0 == .session }
                await phaseServer.release("POST /v1/account/delete")
                _ = try await within("deleteAccount finishes with erase deferred on unreadable .session") {
                    try await deleteTask.value
                }

                #expect(FileManager.default.fileExists(atPath: sessionURL.path))
                #expect(FileManager.default.fileExists(atPath: storeURL.path))
                let pendingDeletesWhileFaulted = try await phone.engine.readPendingDeletes()
                #expect(pendingDeletesWhileFaulted[accountA]?.localErased == false)

                secrets.refusesRead = nil
                await phone.engine.checkEndedAccount()
                #expect(!FileManager.default.fileExists(atPath: sessionURL.path))
                #expect(!FileManager.default.fileExists(atPath: storeURL.path))
                let pendingDeletesAfter = try await phone.engine.readPendingDeletes()
                #expect(pendingDeletesAfter.isEmpty)

                try await phone.engine.closeForTest()
                await phone.probe.stop()

            case .finishStatusCheckCredential:
                let phaseServer = FakeServer()
                let directory = FileManager.default.temporaryDirectory
                    .appending(path: "plain-r12-c-check-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: directory) }

                let secrets = InMemorySecretStore()
                defer { secrets.refusesRead = nil }
                let cloud = InMemorySecretStore()
                let phone = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                    directory: directory, cloud: cloud, keyWait: 0.1
                )
                try await phone.signUp(name: "ana", handle: "ana")
                let second = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x",
                    cloud: cloud, keyWait: 0.1
                )
                try await within("second device signs in for row 43") {
                    try await second.engine.signInForDevelopment(name: "ana")
                }
                try await eventually("second device ready for row 43") {
                    await second.probe.account.isReady
                }

                let phoneOwn = await phone.engine.own
                let phoneDevice = try #require(phoneOwn?.device)
                await phaseServer.setProofOnReplace(true)
                await phaseServer.endSessionsSilently(of: [phoneDevice], reason: "device_replaced")
                // Not by a return to the front: that starts a status check of its own, and one answered
                // after the deletion below leaves the check here nothing to ask.
                await phone.engine.syncSettings()
                try await eventually("phone enters signInAgain with check credential") {
                    let state = await phone.probe.account
                    return state == .signInAgain
                }
                await phone.engine.setActive(false)

                let checkRaw = try #require(try secrets.read(.endedSession))
                let checkID = try #require(PendingSignOuts.id(of: checkRaw))
                let sessionURL = directory.appending(path: "session.json")
                #expect(try ResetProofVault(secrets).entries()[checkID] != nil)

                try await within("second device deletes account") {
                    try await second.engine.deleteAccount()
                }

                await phaseServer.hold("GET /v1/account/status")
                let checkTask = Task { await phone.engine.checkEndedAccount() }
                try await eventually("status check held for row 43") {
                    let count = await phaseServer.waitingCount("GET /v1/account/status")
                    return count > 0
                }
                secrets.refusesRead = { $0 == .endedSession }
                await phaseServer.release("GET /v1/account/status")
                await checkTask.value

                // Otherwise `isActiveCheck` reads as false and the token is dropped from
                // `ResetProofVault`.
                let entriesWhileFaulted = try ResetProofVault(secrets).entries()
                #expect(entriesWhileFaulted[checkID] != nil)
                #expect(FileManager.default.fileExists(atPath: sessionURL.path))

                secrets.refusesRead = nil
                #expect(try secrets.read(.endedSession) == checkRaw)

                await phone.engine.checkEndedAccount()
                #expect(!FileManager.default.fileExists(atPath: sessionURL.path))
                let stateAfter = await phone.engine.accountState
                #expect(stateAfter == .signedOut)

                try await phone.engine.closeForTest()
                await phone.probe.stop()
                try await second.engine.closeForTest()
                await second.probe.stop()

            case .enrollLocalAccountKey:
                let phaseServer = FakeServer()
                let ownerCloud = InMemorySecretStore()
                let owner = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x",
                    cloud: ownerCloud, keyWait: 0.1
                )
                try await owner.signUp(name: "ana", handle: "ana")
                let accountIDString = await owner.accountID
                let accountA = try #require(ID16(uuidString: accountIDString))
                let ownerKey = try #require(try ownerCloud.accountKey(accountA))

                let phoneSecrets = InMemorySecretStore()
                let phoneCloud = InMemorySecretStore()
                try phoneSecrets.storeMade(ownerKey, replacing: ownerKey.publicKey, account: accountA)
                let phone = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: phoneSecrets,
                    cloud: phoneCloud, keyWait: 0.05
                )

                let faultItem = SecretItem.localAccountKey(accountA)
                defer { SecretRead.FaultSeam.clear(faultItem) }
                let enrollsBefore = await phaseServer.exact("POST /v1/devices")

                SecretRead.FaultSeam.fail(faultItem)
                try await within("sign-in adopts while enroll aborts on unreadable localAccountKey") {
                    try await phone.engine.signInForDevelopment(name: "ana")
                }
                let stepBlocked = await phone.engine.setupStep
                let sessionBlocked = await phone.engine.session
                let enrollsBlocked = await phaseServer.exact("POST /v1/devices")
                let replacesBlocked = await phaseServer.count("/v1/account/identity/replace")
                #expect(stepBlocked != .keyMissing)
                #expect(sessionBlocked?.enrolled == false)
                #expect(sessionBlocked?.keyAsked != true)
                #expect(enrollsBlocked == enrollsBefore)
                #expect(replacesBlocked == 0)

                SecretRead.FaultSeam.clear(faultItem)
                #expect(try phoneSecrets.localAccountKey(accountA)?.key == ownerKey)
                await phone.engine.retrySetup()
                try await eventually("phone enrolls with local key after clearing fault") {
                    await phone.probe.account.isReady
                }
                let enrollsAfter = await phaseServer.exact("POST /v1/devices")
                let replacesAfter = await phaseServer.count("/v1/account/identity/replace")
                #expect(enrollsAfter == enrollsBefore + 1)
                #expect(replacesAfter == 0)

                try await phone.engine.closeForTest()
                await phone.probe.stop()
                try await owner.engine.closeForTest()
                await owner.probe.stop()

            case .enrollKeptAccountKey:
                let phaseServer = FakeServer()
                let ownerCloud = InMemorySecretStore()
                let owner = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x",
                    cloud: ownerCloud, keyWait: 0.1
                )
                try await owner.signUp(name: "ana", handle: "ana")
                let accountIDString = await owner.accountID
                let accountA = try #require(ID16(uuidString: accountIDString))
                let ownerKey = try #require(try ownerCloud.accountKey(accountA))

                let phoneSecrets = InMemorySecretStore()
                let phoneCloud = InMemorySecretStore()
                try phoneSecrets.keepAside(ownerKey, account: accountA)
                let phone = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: phoneSecrets,
                    cloud: phoneCloud, keyWait: 0.05
                )

                let faultItem = SecretItem.keptAccountKey(accountA, ownerKey.publicKey)
                defer { SecretRead.FaultSeam.clear(faultItem) }
                let enrollsBefore = await phaseServer.exact("POST /v1/devices")

                SecretRead.FaultSeam.fail(faultItem)
                try await within("sign-in adopts while enroll aborts on unreadable keptAccountKey") {
                    try await phone.engine.signInForDevelopment(name: "ana")
                }
                let stepBlocked = await phone.engine.setupStep
                let sessionBlocked = await phone.engine.session
                let enrollsBlocked = await phaseServer.exact("POST /v1/devices")
                let replacesBlocked = await phaseServer.count("/v1/account/identity/replace")
                #expect(stepBlocked != .keyMissing)
                #expect(sessionBlocked?.enrolled == false)
                #expect(sessionBlocked?.keyAsked != true)
                #expect(enrollsBlocked == enrollsBefore)
                #expect(replacesBlocked == 0)

                SecretRead.FaultSeam.clear(faultItem)
                #expect(try phoneSecrets.keptAccountKey(accountA, signing: ownerKey.publicKey) == ownerKey)
                await phone.engine.retrySetup()
                try await eventually("phone enrolls with kept key after clearing fault") {
                    await phone.probe.account.isReady
                }
                let enrollsAfter = await phaseServer.exact("POST /v1/devices")
                let replacesAfter = await phaseServer.count("/v1/account/identity/replace")
                #expect(enrollsAfter == enrollsBefore + 1)
                #expect(replacesAfter == 0)

                try await phone.engine.closeForTest()
                await phone.probe.stop()
                try await owner.engine.closeForTest()
                await owner.probe.stop()

            case .joinCheckpointLegacyLocalKey:
                let phaseServer = FakeServer()
                let directory = FileManager.default.temporaryDirectory
                    .appending(path: "plain-r12-c-legacy-cp-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: directory) }

                let ownerCloud = InMemorySecretStore()
                let owner = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x",
                    cloud: ownerCloud, keyWait: 0.1
                )
                try await owner.signUp(name: "ana", handle: "ana")
                let accountIDString = await owner.accountID
                let accountA = try #require(ID16(uuidString: accountIDString))
                let ownerKey = try #require(try ownerCloud.accountKey(accountA))
                let ownerPin = await owner.engine.pin(of: accountA)
                let realHead = try #require(ownerPin?.head)

                let phoneSecrets = InMemorySecretStore()
                defer { phoneSecrets.refusesRead = nil }
                let phoneCloud = InMemorySecretStore()
                let phone = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: phoneSecrets,
                    directory: directory, cloud: phoneCloud, keyWait: 0.05
                )
                try await within("phone signs in without key to obtain unenrolled session") {
                    try await phone.engine.signInForDevelopment(name: "ana")
                }
                try await eventually("phone asks for key before legacy checkpoint setup") {
                    let step = await phone.probe.setupStep
                    return step == .keyMissing
                }
                try await phone.engine.closeForTest()
                await phone.engine.closeStore()
                await phone.probe.stop()

                // A legacy checkpoint (`joinCheckpointKey == nil`) ahead of the server's head.
                let sessionURL = directory.appending(path: "session.json")
                var stored = try JSONDecoder().decode(StoredSession.self, from: Data(contentsOf: sessionURL))
                stored.enrolled = false
                stored.joinCheckpointVersion = 99
                stored.joinCheckpointHash = Bytes32(Data(repeating: 0xAA, count: 32))!.hex
                stored.joinCheckpointKey = nil
                try JSONEncoder().encode(stored).write(to: sessionURL, options: [.atomic])
                try phoneSecrets.storeJoined(ownerKey, account: accountA)
                try phoneCloud.store(ownerKey, account: accountA)

                let restarted = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: phoneSecrets,
                    directory: directory, cloud: phoneCloud, keyWait: 0.05
                )
                await restarted.engine.boot()

                let faultItem = SecretItem.localAccountKey(accountA)
                defer { SecretRead.FaultSeam.clear(faultItem) }
                SecretRead.FaultSeam.fail(faultItem)
                await #expect(throws: SecretRead.InjectedFaultError.self) {
                    _ = try await restarted.engine.readJoinCheckpoint(for: ownerKey.publicKey)
                }
                SecretRead.FaultSeam.clear(faultItem)

                // The first read passes and the checkpoint's own read fails: enrollment must abort,
                // not skip the replay protection and take the older server head.
                let enrollsBefore = await phaseServer.exact("POST /v1/devices")
                let gate = ReadFailureGate(skip: 1, failCount: 1)
                phoneSecrets.refusesRead = { item in
                    if case .localAccountKey(let id) = item, id == accountA { return gate.shouldFail() }
                    return false
                }
                await #expect(throws: (any Error).self) {
                    try await within("enroll fails closed when legacy checkpoint local key is unreadable") {
                        try await restarted.engine.enroll(replaceKey: false)
                    }
                }
                phoneSecrets.refusesRead = nil
                let enrollsWhileBlocked = await phaseServer.exact("POST /v1/devices")
                #expect(enrollsWhileBlocked == enrollsBefore)
                #expect(try phoneSecrets.localAccountKey(accountA)?.key == ownerKey)

                stored.joinCheckpointVersion = realHead.list.version
                stored.joinCheckpointHash = realHead.listHash.hex
                try JSONEncoder().encode(stored).write(to: sessionURL, options: [.atomic])
                try await restarted.engine.closeForTest()
                await restarted.engine.closeStore()
                await restarted.probe.stop()

                let recovered = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: phoneSecrets,
                    directory: directory, cloud: phoneCloud, keyWait: 0.05
                )
                await recovered.engine.boot()
                try await within("enroll completes once legacy checkpoint key is readable and valid") {
                    try await recovered.engine.enroll(replaceKey: false)
                }
                let enrollsAfter = await phaseServer.exact("POST /v1/devices")
                #expect(enrollsAfter == enrollsBefore + 1)

                try await recovered.engine.closeForTest()
                await recovered.probe.stop()
                try await owner.engine.closeForTest()
                await owner.probe.stop()

            case .headPassesJoinCheckpointSynced:
                let phaseServer = FakeServer()
                let directory = FileManager.default.temporaryDirectory
                    .appending(path: "plain-r12-c-cp-synced-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: directory) }

                let ownerCloud = InMemorySecretStore()
                let owner = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x",
                    cloud: ownerCloud, keyWait: 0.1
                )
                try await owner.signUp(name: "ana", handle: "ana")
                let accountIDString = await owner.accountID
                let accountA = try #require(ID16(uuidString: accountIDString))
                let ownerKey = try #require(try ownerCloud.accountKey(accountA))

                // A second device moves the server's head to version 2, so `verifyJoinCheckpoint`
                // fetches the device history.
                let second = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x",
                    cloud: ownerCloud, keyWait: 0.1
                )
                try await within("second device enrolls to bump list version") {
                    try await second.engine.signInForDevelopment(name: "ana")
                }
                try await eventually("second device ready for row 48") {
                    await second.probe.account.isReady
                }

                let phoneSecrets = InMemorySecretStore()
                let phoneCloud = InMemorySecretStore()
                let phone = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: phoneSecrets,
                    directory: directory, cloud: phoneCloud, keyWait: 0.05
                )
                try await within("phone signs in to get unenrolled session for row 48") {
                    try await phone.engine.signInForDevelopment(name: "ana")
                }
                try await eventually("phone asks for key before checkpoint test") {
                    let step = await phone.probe.setupStep
                    return step == .keyMissing
                }
                try await phone.engine.closeForTest()
                await phone.engine.closeStore()
                await phone.probe.stop()

                // A checkpoint at version 1 with the wrong hash makes `verifyJoinCheckpoint` throw
                // `JoinRefusal.failed`.
                let sessionURL = directory.appending(path: "session.json")
                var stored = try JSONDecoder().decode(StoredSession.self, from: Data(contentsOf: sessionURL))
                stored.enrolled = false
                stored.keyAsked = false
                stored.joinCheckpointVersion = 1
                stored.joinCheckpointHash = Bytes32(Data(repeating: 0xBB, count: 32))!.hex
                stored.joinCheckpointKey = ownerKey.publicKey.hex
                try JSONEncoder().encode(stored).write(to: sessionURL, options: [.atomic])
                try phoneCloud.store(ownerKey, account: accountA)

                let restarted = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: phoneSecrets,
                    directory: directory, cloud: phoneCloud, keyWait: 0.05
                )
                await restarted.engine.boot()

                let faultItem = SecretItem.syncedAccountKey(accountA, ownerKey.publicKey)
                defer { SecretRead.FaultSeam.clear(faultItem) }

                // Held so that the first key read passes and only the one after the refusal fails.
                await phaseServer.hold("devices/history")
                let enrollTask = Task { try await restarted.engine.enroll(replaceKey: false) }
                try await eventually("devices/history held for row 48") {
                    let count = await phaseServer.waitingCount("devices/history")
                    return count > 0
                }
                SecretRead.FaultSeam.fail(faultItem)
                await phaseServer.release("devices/history")

                await #expect(throws: SecretRead.InjectedFaultError.self) {
                    try await enrollTask.value
                }
                let stepWhileFaulted = await restarted.engine.setupStep
                let sessionWhileFaulted = await restarted.engine.session
                #expect(stepWhileFaulted != .keyMissing)
                #expect(sessionWhileFaulted?.keyAsked != true)

                SecretRead.FaultSeam.clear(faultItem)
                await #expect(throws: MessagesError.server(code: "join_checkpoint")) {
                    try await within("headPassesJoinCheckpoint throws join_checkpoint after recovery") {
                        try await restarted.engine.enroll(replaceKey: false)
                    }
                }

                try await restarted.engine.closeForTest()
                await restarted.probe.stop()
                try await second.engine.closeForTest()
                await second.probe.stop()
                try await owner.engine.closeForTest()
                await owner.probe.stop()

            case .sharedWriteSessionFile:
                let phaseServer = FakeServer()
                let directory = FileManager.default.temporaryDirectory
                    .appending(path: "plain-r12-c-shared-write-\(UUID().uuidString)")
                let shared = ShareSnapshotTests.folder()
                defer {
                    FileRead.FaultSeam.clear(shared.session)
                    try? FileManager.default.removeItem(at: directory)
                    try? FileManager.default.removeItem(at: shared.root.deletingLastPathComponent())
                }

                let secrets = InMemorySecretStore()
                let cloud = InMemorySecretStore()
                let phone = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                    directory: directory, shared: shared, cloud: cloud, keyWait: 0.1
                )
                try await phone.signUp(name: "ana", handle: "ana")
                let phoneOwn = await phone.engine.own
                let own = try #require(phoneOwn)
                let tokenRaw = try #require(try secrets.read(.session))

                let gen5 = MessagesSessionFile(
                    signedIn: true, generation: 5, accountID: own.account, deviceID: own.device, ended: nil
                )
                try gen5.write(to: shared.session)
                let mark = MessagesSessionEndMark(generation: 5, token: tokenRaw, ended: .signInAgain)
                #expect(mark.publish(in: shared) == true)
                let originalBytes = try Data(contentsOf: shared.session)

                // The write must not reset the generation to 1 or clear `session-ended`.
                FileRead.FaultSeam.fail(shared.session)
                await phone.engine.writeSessionFile(signedIn: false)
                #expect(try Data(contentsOf: shared.session) == originalBytes)
                #expect(FileManager.default.fileExists(atPath: shared.sessionEndMark.path))

                FileRead.FaultSeam.clear(shared.session)
                await phone.engine.writeSessionFile(signedIn: false)
                let updated = try #require(MessagesSessionFile.read(shared.session))
                #expect(updated.signedIn == false)
                #expect(updated.generation == 6)
                #expect(!FileManager.default.fileExists(atPath: shared.sessionEndMark.path))

                try await phone.engine.closeForTest()
                await phone.probe.stop()

            case .sharedCheckSessionEndMark:
                let phaseServer = FakeServer()
                let directory = FileManager.default.temporaryDirectory
                    .appending(path: "plain-r12-c-end-mark-\(UUID().uuidString)")
                let shared = ShareSnapshotTests.folder()
                defer {
                    FileRead.FaultSeam.clear(shared.session)
                    try? FileManager.default.removeItem(at: directory)
                    try? FileManager.default.removeItem(at: shared.root.deletingLastPathComponent())
                }

                let secrets = InMemorySecretStore()
                let cloud = InMemorySecretStore()
                let phone = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                    directory: directory, shared: shared, cloud: cloud, keyWait: 0.1
                )
                try await phone.signUp(name: "ana", handle: "ana")
                let tokenRaw = try #require(try secrets.read(.session))
                let initialSession = try #require(MessagesSessionFile.read(shared.session))
                let mark = MessagesSessionEndMark(generation: initialSession.generation, token: tokenRaw, ended: .banned)
                #expect(mark.publish(in: shared) == true)
                // Otherwise the sign-up settings fetch, still in flight, can learn of the ban first
                // (403 account_banned) and the mark check never asks.
                await phaseServer.banShowsOnlyInStatus("ana")
                await phaseServer.ban("ana", rule: 1)

                FileRead.FaultSeam.fail(shared.session)
                await phone.engine.checkSessionEndMark()
                #expect(FileManager.default.fileExists(atPath: shared.sessionEndMark.path))
                let asksWhileFaulted = await phaseServer.exact("GET /v1/account/status")
                #expect(asksWhileFaulted == 0)

                FileRead.FaultSeam.clear(shared.session)
                await phone.engine.checkSessionEndMark()
                let asksAfter = await phaseServer.exact("GET /v1/account/status")
                #expect(asksAfter == 1)
                let afterSession = try #require(MessagesSessionFile.read(shared.session))
                #expect(afterSession.ended == .banned)
                #expect(!FileManager.default.fileExists(atPath: shared.sessionEndMark.path))

                try await phone.engine.closeForTest()
                await phone.probe.stop()

            case .handoffImportSidecars:
                let files = ShareSnapshotTests.folder()
                defer { try? FileManager.default.removeItem(at: files.root.deletingLastPathComponent()) }
                let store = HandoffStore(files: files)
                let account = ID16.random()
                let device = ID16.random()
                let conversation = ID16.random()
                let nowMs: UInt64 = 1_750_000_000_000
                let clientID = Identifiers.makeClientID(nowMs: nowMs)
                let jpegBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x01, 0x02])
                let record = HandoffRecord(
                    clientID: clientID, generation: 2, accountID: account, deviceID: device,
                    conversationID: conversation,
                    content: .init(url: URL(string: "https://example.com/item"), title: "Item", text: "note", picture: jpegBytes),
                    createdAt: nowMs
                )
                try store.publish(record)
                let folder = store.directory.appending(path: clientID.uuidString, directoryHint: .isDirectory)
                let pictureURL = folder.appending(path: HandoffStore.pictureName)
                let bundleURL = folder.appending(path: HandoffStore.bundleName)
                let sentURL = folder.appending(path: HandoffStore.sentName)
                let pictureRefURL = folder.appending(path: HandoffStore.pictureRefName)

                let bundleBytes = Data("sealed-bundle-bytes".utf8)
                let expectedSent = HandoffRecord.Sent(seq: 7, acceptedAt: nowMs)
                let expectedRef = HandoffRecord.Picture(
                    id: ID16.random().uuidString, key: Crypto.random32(), sha256: Crypto.sha256(jpegBytes).raw,
                    sealedSize: 512, expiresAt: nowMs + 86_400_000, width: 320, height: 240, thumb: nil
                )
                let validSentData = try JSONEncoder().encode(expectedSent)
                let validRefData = try JSONEncoder().encode(expectedRef)
                try bundleBytes.write(to: bundleURL, options: [.atomic])
                try validSentData.write(to: sentURL, options: [.atomic])
                try validRefData.write(to: pictureRefURL, options: [.atomic])

                // Each optional sidecar in turn: the import must neither commit an incomplete
                // record nor delete the handoff folder.
                for sidecarURL in [pictureURL, bundleURL, sentURL, pictureRefURL] {
                    defer { FileRead.FaultSeam.clear(sidecarURL) }
                    FileRead.FaultSeam.fail(sidecarURL)
                    let capture = HandoffCommitCapture()
                    let count = await store.importAll(
                        generation: 2, accountID: account, deviceID: device, nowMs: nowMs
                    ) { rec in
                        capture.append(rec)
                        return true
                    }
                    #expect(count == 0)
                    #expect(capture.snapshot().isEmpty)
                    #expect(FileManager.default.fileExists(atPath: folder.path))
                    FileRead.FaultSeam.clear(sidecarURL)
                }

                try Data("{corrupt".utf8).write(to: sentURL, options: [.atomic])
                let corruptCapture = HandoffCommitCapture()
                let corruptCount = await store.importAll(
                    generation: 2, accountID: account, deviceID: device, nowMs: nowMs
                ) { rec in
                    corruptCapture.append(rec)
                    return true
                }
                #expect(corruptCount == 0)
                #expect(corruptCapture.snapshot().isEmpty)
                #expect(FileManager.default.fileExists(atPath: folder.path))

                try validSentData.write(to: sentURL, options: [.atomic])
                let finalCapture = HandoffCommitCapture()
                let finalCount = await store.importAll(
                    generation: 2, accountID: account, deviceID: device, nowMs: nowMs
                ) { rec in
                    finalCapture.append(rec)
                    return true
                }
                #expect(finalCount == 1)
                let committed = try #require(finalCapture.snapshot().first)
                #expect(committed.content.picture == jpegBytes)
                #expect(committed.bundle == bundleBytes)
                #expect(committed.sent == expectedSent)
                #expect(committed.pictureRef == expectedRef)
                #expect(!FileManager.default.fileExists(atPath: folder.path))

            case .shareSessionUnreadableKeeps:
                let w = try await ShareSendTests.world(activate: false)
                defer {
                    FileRead.FaultSeam.clear(w.files.session)
                    w.pair.ana.secrets.refusesRead = nil
                }

                // An `.offline` failure keeps a locked `OpenHandoff` record on disk.
                await w.pair.server.fail("/v1/bundles", times: 1)
                let first = await w.share.send(ShareSendTests.link, to: [w.ben])
                #expect(first.sent.isEmpty)
                #expect(first.failed.map(\.reason) == [.offline])
                #expect(w.waiting == 1)
                let keptFolders = try FileManager.default.contentsOfDirectory(
                    at: w.files.handoff, includingPropertiesForKeys: nil
                ).filter { !$0.lastPathComponent.hasPrefix(".") }
                let keptFolder = try #require(keptFolders.first)

                FileRead.FaultSeam.fail(w.files.session)
                let whileSessionUnreadable = await w.share.send(ShareSendTests.link, to: [w.ben])
                #expect(whileSessionUnreadable.sent.isEmpty)
                #expect(whileSessionUnreadable.failed.map(\.reason) == [.needsPlain])
                #expect(whileSessionUnreadable.isSignedOut == false)
                #expect(w.waiting == 1)
                #expect(FileManager.default.fileExists(atPath: keptFolder.path))
                FileRead.FaultSeam.clear(w.files.session)

                w.pair.ana.secrets.refusesRead = { $0 == .session }
                let whileKeychainUnreadable = await w.share.send(ShareSendTests.link, to: [w.ben])
                #expect(whileKeychainUnreadable.sent.isEmpty)
                #expect(whileKeychainUnreadable.failed.map(\.reason) == [.needsPlain])
                #expect(whileKeychainUnreadable.isSignedOut == false)
                #expect(w.waiting == 1)
                #expect(FileManager.default.fileExists(atPath: keptFolder.path))
                w.pair.ana.secrets.refusesRead = nil

                let recovered = await w.share.send(ShareSendTests.link, to: [w.ben])
                #expect(recovered == ShareResult(sent: [w.ben], failed: []))
                #expect(w.waiting == 1)
                #expect(FileManager.default.fileExists(atPath: keptFolder.path))
                let imported = await w.importRecords()
                #expect(imported == 1)
                #expect(w.waiting == 0)

                await w.stop()
            }
        }
    }

    // MARK: Round 6: Q1 (ii)-(iii), Q2, Q3

    /// Injects malformed bytes or decode errors for `.deviceKey` and `.signOutToken` reads without
    /// changing the backing store.
    private final class MalformedSecretStore: SecretStore, @unchecked Sendable {
        enum Override: Sendable {
            case bytes(Data)
            case error(any Error)
        }

        private let base: any SecretStore
        private let lock = NSLock()
        private var readOverrides: [SecretItem: Override] = [:]
        private var extraSignOutIDs: [ID16] = []

        init(_ base: any SecretStore) {
            self.base = base
        }

        func setReadOverride(_ override: Override?, for item: SecretItem) {
            lock.withLock { readOverrides[item] = override }
        }

        func setExtraSignOutIDs(_ ids: [ID16]) {
            lock.withLock { extraSignOutIDs = ids }
        }

        func read(_ item: SecretItem) throws -> Data? {
            if let override = lock.withLock({ readOverrides[item] }) {
                switch override {
                case .bytes(let data): return data
                case .error(let error): throw error
                }
            }
            return try base.read(item)
        }

        func write(_ item: SecretItem, _ value: Data) throws { try base.write(item, value) }
        func delete(_ item: SecretItem) throws { try base.delete(item) }
        func prekeyIDs() throws -> [ID16] { try base.prekeyIDs() }
        func syncedAccountKeyIDs(_ account: ID16) throws -> [Bytes32] { try base.syncedAccountKeyIDs(account) }
        func localAccountKeyAccounts() throws -> [ID16] { try base.localAccountKeyAccounts() }
        func keptAccountKeyIDs(_ account: ID16) throws -> [Bytes32] { try base.keptAccountKeyIDs(account) }
        func resetProofNames() throws -> [ResetProofName] { try base.resetProofNames() }

        func signOutTokenIDs() throws -> [ID16] {
            var ids = try base.signOutTokenIDs()
            let extra = lock.withLock { extraSignOutIDs }
            for id in extra where !ids.contains(id) { ids.append(id) }
            return ids.sorted { $0.hex < $1.hex }
        }

        func deleteDeviceItems() throws { try base.deleteDeviceItems() }
    }

    /// Bad token bytes stay unreadable: no rebuild, and the corrupt file is kept.
    @Test(.timeLimit(.minutes(2)))
    func malformedSignOutsWithBadKeychainTokenBytesNeverRebuildsOrCleansPendingKey() async throws {
        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "plain-r6-q1-rebuild-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let rawSecrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let badSecrets = MalformedSecretStore(SyncedSecretStore(local: rawSecrets, cloud: cloud))
        var config = MessagesEngineConfiguration(
            server: .dev,
            directory: directory,
            clientHeader: "ios/1/1",
            secrets: badSecrets,
            transport: phaseServer,
            devAuthSecret: "x"
        )
        config.accountKeyWait = 0.1
        config.accountKeyPoll = 0.05
        config.enrollRetryDelay = nil
        config.baseURL = Self.base
        config.sleep = { _ in }
        let engine = MessagesEngine(config)
        let accountA = ID16.random()
        let keyA = AccountKey()
        try cloud.store(keyA, account: accountA)
        try rawSecrets.storeMade(keyA, replacing: AccountKey().publicKey, account: accountA)
        await engine.keepLocalKeyUntilSignedOut(accountA)

        let signOutsURL = directory.appending(path: PendingSignOuts.fileName)
        let forgetURL = directory.appending(path: "forget-local-key")
        let corruptBytes = Data("{corrupt".utf8)
        try corruptBytes.write(to: signOutsURL, options: [.atomic])

        let validToken = Crypto.random32()
        let tokenID = try #require(PendingSignOuts.id(of: validToken))
        var mismatchedToken = Crypto.random32()
        while PendingSignOuts.id(of: mismatchedToken) == tokenID {
            mismatchedToken = Crypto.random32()
        }

        badSecrets.setExtraSignOutIDs([tokenID])
        badSecrets.setReadOverride(.bytes(Data(repeating: 0x11, count: 16)), for: .signOutToken(tokenID))
        #expect(throws: SecretStoreError.badLength) {
            _ = try PendingSignOuts.readChecked(in: directory, secrets: badSecrets)
        }
        await engine.forgetLocalKeyAfterSignOut()
        #expect(try Data(contentsOf: signOutsURL) == corruptBytes)
        #expect(FileManager.default.fileExists(atPath: forgetURL.path))
        #expect(try rawSecrets.localAccountKey(accountA) != nil)

        badSecrets.setReadOverride(.bytes(mismatchedToken), for: .signOutToken(tokenID))
        #expect(throws: SecretStoreError.badLength) {
            _ = try PendingSignOuts.readChecked(in: directory, secrets: badSecrets)
        }
        await engine.forgetLocalKeyAfterSignOut()
        #expect(try Data(contentsOf: signOutsURL) == corruptBytes)
        #expect(FileManager.default.fileExists(atPath: forgetURL.path))
        #expect(try rawSecrets.localAccountKey(accountA) != nil)

        badSecrets.setReadOverride(nil, for: .signOutToken(tokenID))
        badSecrets.setExtraSignOutIDs([])
        try rawSecrets.write(.signOutToken(tokenID), validToken)
        let rebuilt = try PendingSignOuts.readChecked(in: directory, secrets: badSecrets)
        #expect(rebuilt == [tokenID])
        #expect(try PendingSignOuts.readChecked(in: directory) == [tokenID])
        await engine.forgetLocalKeyAfterSignOut()
        #expect(FileManager.default.fileExists(atPath: forgetURL.path))
        #expect(try rawSecrets.localAccountKey(accountA) != nil)

        try await engine.closeForTest()
    }

    /// Unreadable, never absent.
    @Test(.timeLimit(.minutes(2)))
    func malformedDeviceKeyAtBootNeverTriggersReEnrollment() async throws {
        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "plain-r6-q1-devkey-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let rawSecrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let initial = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: rawSecrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await initial.signUp(name: "ana", handle: "ana")
        let enrollsBefore = await phaseServer.exact("POST /v1/devices")
        try await initial.engine.closeForTest()
        await initial.engine.closeStore()
        await initial.probe.stop()

        let badSecrets = MalformedSecretStore(SyncedSecretStore(local: rawSecrets, cloud: cloud))
        badSecrets.setReadOverride(.bytes(Data(repeating: 0x55, count: 16)), for: .deviceKey)
        var config = MessagesEngineConfiguration(
            server: .dev,
            directory: directory,
            clientHeader: "ios/1/1",
            secrets: badSecrets,
            transport: phaseServer,
            devAuthSecret: "x"
        )
        config.accountKeyWait = 0.1
        config.accountKeyPoll = 0.05
        config.enrollRetryDelay = nil
        config.baseURL = Self.base
        config.sleep = { _ in }
        let restarted = MessagesEngine(config)
        await restarted.boot()
        await restarted.setActive(true)
        let unreadableWhileBad = await restarted.deviceKeyUnreadable
        let storeWhileBad = await restarted.store
        let sessionWhileBad = await restarted.session
        let enrollsWhileBad = await phaseServer.exact("POST /v1/devices")
        #expect(unreadableWhileBad == true)
        #expect(storeWhileBad == nil)
        #expect(sessionWhileBad?.enrolled == true)
        #expect(enrollsWhileBad == enrollsBefore)

        badSecrets.setReadOverride(nil, for: .deviceKey)
        await restarted.setActive(true)
        try await eventually("device recovers to ready without re-enrollment") {
            let state = await restarted.accountState
            let conn = await restarted.connection
            return state.isReady && conn == .connected
        }
        let unreadableAfter = await restarted.deviceKeyUnreadable
        let storeAfter = await restarted.store
        let enrollsAfter = await phaseServer.exact("POST /v1/devices")
        #expect(unreadableAfter == false)
        #expect(storeAfter != nil)
        #expect(enrollsAfter == enrollsBefore)

        try await restarted.closeForTest()
    }

    /// Sign Out remembers the intent, erases nothing and shows `.loading`; it completes, with the
    /// unsynced data in the leftovers, once the read recovers.
    @Test(.timeLimit(.minutes(2)))
    func explicitSignOutWhilePendingSignOutsUnreadableDefersInProgressAndCompletesWithLeftovers() async throws {
        defer {
            FileRead.FaultSeam.clearAll()
            SecretRead.FaultSeam.clearAll()
        }

        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "plain-r6-q2-signout-unresolved-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await phone.signUp(name: "ana", handle: "ana")
        let accountIDString = await phone.accountID
        let accountA = try #require(ID16(uuidString: accountIDString))
        let tokenRaw = try #require(try secrets.read(.session))
        let tokenID = try #require(PendingSignOuts.id(of: tokenRaw))
        let expectedIntent = MessagesEngine.PendingSignOutIntent(accountID: accountA.uuidString, tokenID: tokenID.hex)

        for path in ["/v1/account/settings", "/v1/auth", "/v1/devices"] {
            await phaseServer.fail(path, times: 1000)
        }
        try await within("queue unsynced readReceipts change") {
            try await phone.engine.setReadReceipts(false)
        }
        try await phone.engine.closeForTest()
        await phone.engine.closeStore()
        await phone.probe.stop()

        let signOutsURL = directory.appending(path: PendingSignOuts.fileName)
        let otherPendingID = ID16.random()
        try PendingSignOuts.write([otherPendingID], in: directory)
        let sessionURL = directory.appending(path: "session.json")
        let storeURL = directory.appending(path: "messages.sqlite")
        let intentURL = directory.appending(path: "pending-signout-intent")

        FileRead.FaultSeam.fail(signOutsURL)
        let restarted = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        await restarted.engine.boot()
        let unreadableAtBoot = await restarted.engine.pendingSignOutsUnreadable
        let storeAtBoot = await restarted.engine.store
        let tokenAtBoot = await restarted.engine.token
        #expect(unreadableAtBoot == true)
        #expect(storeAtBoot == nil)
        #expect(tokenAtBoot == nil)

        try await within("explicit signOut defers in progress while pending list is unreadable") {
            try await restarted.engine.signOut()
        }
        let stateWhilePending = await restarted.engine.accountState
        let intentCached = await restarted.engine.cachedPendingSignOutIntent
        #expect(stateWhilePending == .loading)
        #expect(intentCached == expectedIntent)
        #expect(FileManager.default.fileExists(atPath: intentURL.path))
        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(FileManager.default.fileExists(atPath: storeURL.path))
        #expect(try secrets.read(.session) == tokenRaw)
        #expect(try secrets.signOutTokenIDs().isEmpty)

        FileRead.FaultSeam.clear(signOutsURL)
        await restarted.engine.setActive(true)
        try await eventually("deferred Sign Out completes after foreground retry") {
            let state = await restarted.probe.account
            return state == .signedOut
        }
        let leaving = await restarted.engine.leavingTask
        await leaving?.value
        let intentAfter = await restarted.engine.cachedPendingSignOutIntent
        let unreadableAfter = await restarted.engine.pendingSignOutsUnreadable
        let pendingIDsAfter = try await restarted.engine.readPendingSignOutIDs()
        let leftovers = try await restarted.engine.readLeftovers(tokenID)
        #expect(intentAfter == nil)
        #expect(unreadableAfter == false)
        #expect(!FileManager.default.fileExists(atPath: intentURL.path))
        #expect(!FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))
        #expect(pendingIDsAfter.contains(tokenID))
        #expect(leftovers?.settings.isEmpty == false)

        try await restarted.engine.closeForTest()
        await restarted.probe.stop()
    }

    /// A row that can never be sent is skipped with one log line without content; a failed database
    /// read still defers Sign Out and keeps the row.
    @Test(.timeLimit(.minutes(2)))
    func signOutDropsAnUnsendableHistoryRowAndCompletes() async throws {
        // 1. A row that does not parse and one whose sealed id disagrees with `record_id`, beside
        // valid rows.
        do {
            final class DroppedLogCapture: Sendable {
                private let lines = Mutex<[String]>([])
                func append(_ line: String) { lines.withLock { $0.append(line) } }
                func snapshot() -> [String] { lines.withLock { $0 } }
            }
            let capturedLogs = DroppedLogCapture()
            MessagesEngine.droppedHistoryRowLog = { line in
                capturedLogs.append(line)
            }
            defer { MessagesEngine.droppedHistoryRowLog = nil }

            let phaseServer = FakeServer()
            let directory = FileManager.default.temporaryDirectory
                .appending(path: "plain-r14-b4-drop-history-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }

            let secrets = InMemorySecretStore()
            let cloud = InMemorySecretStore()
            let phone = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                directory: directory, cloud: cloud, keyWait: 0.1
            )
            try await phone.signUp(name: "ana", handle: "ana")
            let accountIDString = await phone.accountID
            let accountA = try #require(ID16(uuidString: accountIDString))
            let tokenRaw = try #require(try secrets.read(.session))
            let tokenID = try #require(PendingSignOuts.id(of: tokenRaw))
            let keysOpt = await phone.engine.accountDataKeys()
            let keys = try #require(keysOpt)
            let storeOpt = await phone.engine.store
            let store = try #require(storeOpt)

            for path in ["/v1/history", "/v1/auth", "/v1/devices"] {
                await phaseServer.fail(path, times: 1000)
            }

            let badParseID = Data(repeating: 0xB1, count: 16)
            let parseSecret = "SECRET_PARSE_ROW_CONTENT_DO_NOT_LOG"
            let badParsePlain = Data([0xFF, 0x00, 0x01]) + Data(parseSecret.utf8)
            let badParsePlainHex = Hex.encode(badParsePlain)

            let mismatchSecret = "SECRET_MISMATCH_ROW_CONTENT_DO_NOT_LOG"
            let mismatchRecord = HistoryRecord.snapshot(.init(
                conversation: ID16.random(),
                seq: 1,
                at: 1_750_000_000_000,
                author: accountA,
                client: ID16.random(),
                json: Data("{\"text\":\"\(mismatchSecret)\"}".utf8)
            ))
            let mismatchPlain = try mismatchRecord.plaintext()
            let mismatchPlainHex = Hex.encode(mismatchPlain)
            let wrongID = Data(repeating: 0xAA, count: 16)
            #expect(wrongID != keys.recordID(of: mismatchRecord))

            let validRecord = HistoryRecord.deleted(.init(
                conversation: ID16.random(),
                seq: 2,
                at: 1_750_000_000_001,
                author: accountA,
                client: ID16.random()
            ))
            let validPlain = try validRecord.plaintext()
            let validID = keys.recordID(of: validRecord)

            try await store.write { db in
                try db.execute(
                    sql: "INSERT INTO history_out (record_id, record, created_at) VALUES (?, ?, 1)",
                    arguments: [badParseID, badParsePlain]
                )
                try db.execute(
                    sql: "INSERT INTO history_out (record_id, record, created_at) VALUES (?, ?, 2)",
                    arguments: [wrongID, mismatchPlain]
                )
                try db.execute(
                    sql: "INSERT INTO history_out (record_id, record, created_at) VALUES (?, ?, 3)",
                    arguments: [validID, validPlain]
                )
            }

            let sessionURL = directory.appending(path: "session.json")
            let storeURL = directory.appending(path: "messages.sqlite")
            let intentURL = directory.appending(path: "pending-signout-intent")

            try await within("Sign Out drops unsendable history_out rows and completes") {
                try await phone.engine.signOut()
            }
            try await eventually("probe reaches signedOut") {
                let state = await phone.probe.account
                return state == .signedOut
            }
            let leaving = await phone.engine.leavingTask
            await leaving?.value

            let stateAfter = await phone.engine.accountState
            let intentAfter = await phone.engine.cachedPendingSignOutIntent
            let pendingIDsAfter = try await phone.engine.readPendingSignOutIDs()
            let leftovers = try await phone.engine.readLeftovers(tokenID)
            let uploadedHistory = await phaseServer.historyCount("ana")

            #expect(stateAfter == .signedOut)
            #expect(intentAfter == nil)
            #expect(!FileManager.default.fileExists(atPath: intentURL.path))
            #expect(!FileManager.default.fileExists(atPath: sessionURL.path))
            #expect(!FileManager.default.fileExists(atPath: storeURL.path))
            #expect(pendingIDsAfter == [tokenID])
            #expect(leftovers?.records.map(\.id) == [validID])
            #expect(leftovers?.records.contains(where: { $0.id == badParseID || $0.id == wrongID }) == false)
            #expect(uploadedHistory == 0)

            let logs = capturedLogs.snapshot()
            #expect(logs.count == 2)
            let parseLine = try #require(logs.first(where: { $0.contains(Hex.encode(badParseID)) }))
            #expect(parseLine.contains("parse"))
            #expect(!parseLine.contains(parseSecret))
            #expect(!parseLine.contains(badParsePlainHex))

            let mismatchLine = try #require(logs.first(where: { $0.contains(Hex.encode(wrongID)) }))
            #expect(mismatchLine.contains("idMismatch"))
            #expect(!mismatchLine.contains(mismatchSecret))
            #expect(!mismatchLine.contains(mismatchPlainHex))

            try await phone.engine.closeForTest()
            await phone.probe.stop()
        }

        // 2. The read of `history_out` fails.
        do {
            let phaseServer = FakeServer()
            let directory = FileManager.default.temporaryDirectory
                .appending(path: "plain-r14-b4-readfail-history-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }

            let secrets = InMemorySecretStore()
            let cloud = InMemorySecretStore()
            let phone = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                directory: directory, cloud: cloud, keyWait: 0.1
            )
            try await phone.signUp(name: "ana", handle: "ana")
            let accountIDString = await phone.accountID
            let accountA = try #require(ID16(uuidString: accountIDString))
            let tokenRaw = try #require(try secrets.read(.session))
            let tokenID = try #require(PendingSignOuts.id(of: tokenRaw))
            let expectedIntent = MessagesEngine.PendingSignOutIntent(accountID: accountA.uuidString, tokenID: tokenID.hex)
            let keysOpt = await phone.engine.accountDataKeys()
            let keys = try #require(keysOpt)
            let storeOpt = await phone.engine.store
            let store = try #require(storeOpt)

            for path in ["/v1/history", "/v1/auth", "/v1/devices"] {
                await phaseServer.fail(path, times: 1000)
            }

            let validRecord = HistoryRecord.deleted(.init(
                conversation: ID16.random(),
                seq: 1,
                at: 1_750_000_000_000,
                author: accountA,
                client: ID16.random()
            ))
            let validPlain = try validRecord.plaintext()
            let validID = keys.recordID(of: validRecord)

            try await store.write { db in
                try db.execute(
                    sql: "INSERT INTO history_out (record_id, record, created_at) VALUES (?, ?, 1)",
                    arguments: [validID, validPlain]
                )
                try db.execute(sql: "ALTER TABLE history_out RENAME TO history_out_bak")
            }

            let sessionURL = directory.appending(path: "session.json")
            let storeURL = directory.appending(path: "messages.sqlite")
            let intentURL = directory.appending(path: "pending-signout-intent")

            try await within("Sign Out defers when reading history_out fails") {
                try await phone.engine.signOut()
            }
            let stateWhileFailed = await phone.engine.accountState
            let intentWhileFailed = await phone.engine.cachedPendingSignOutIntent
            #expect(stateWhileFailed == .loading)
            #expect(intentWhileFailed == expectedIntent)
            try await eventually("probe shows loading while history_out read fails") {
                let state = await phone.probe.account
                return state == .loading
            }
            #expect(FileManager.default.fileExists(atPath: intentURL.path))
            #expect(FileManager.default.fileExists(atPath: sessionURL.path))
            #expect(FileManager.default.fileExists(atPath: storeURL.path))
            #expect(try secrets.read(.session) == tokenRaw)
            #expect(try secrets.signOutTokenIDs().isEmpty)

            try await store.write { db in
                try db.execute(sql: "ALTER TABLE history_out_bak RENAME TO history_out")
            }
            await phone.engine.setActive(true)
            try await eventually("Sign Out completes once history_out is readable") {
                let state = await phone.probe.account
                return state == .signedOut
            }
            let leaving = await phone.engine.leavingTask
            await leaving?.value

            let stateAfter = await phone.engine.accountState
            let intentAfter = await phone.engine.cachedPendingSignOutIntent
            let pendingIDsAfter = try await phone.engine.readPendingSignOutIDs()
            let leftovers = try await phone.engine.readLeftovers(tokenID)
            #expect(stateAfter == .signedOut)
            #expect(intentAfter == nil)
            #expect(!FileManager.default.fileExists(atPath: intentURL.path))
            #expect(!FileManager.default.fileExists(atPath: sessionURL.path))
            #expect(!FileManager.default.fileExists(atPath: storeURL.path))
            #expect(pendingIDsAfter == [tokenID])
            #expect(leftovers?.records.map(\.id) == [validID])

            try await phone.engine.closeForTest()
            await phone.probe.stop()
        }
    }

    /// Only `AccountData.SealError` and CryptoKit's size errors are deterministic and drop the row
    /// at once. Any other seal error defers Sign Out and counts per row, across relaunches; the row
    /// is dropped after `FixedChoices.unsendableHistoryRowSealAttempts` activations in a row. Log
    /// lines carry no content.
    @Test(.timeLimit(.minutes(2)))
    func signOutSealFailuresDropOnlyDeterministicRows() async throws {
        defer {
            MessagesEngine.droppedHistoryRowLog = nil
            MessagesEngine.historyRecordSealerOverride = nil
        }

        final class DroppedLogCapture: Sendable {
            private let lines = Mutex<[String]>([])
            func append(_ line: String) { lines.withLock { $0.append(line) } }
            func snapshot() -> [String] { lines.withLock { $0 } }
        }

        final class CallCounter: Sendable {
            private let count = Mutex(0)
            @discardableResult
            func increment() -> Int {
                count.withLock { value in
                    value += 1
                    return value
                }
            }
            var value: Int { count.withLock { $0 } }
        }

        #expect(FixedChoices.unsendableHistoryRowSealAttempts == 3)
        #expect(MessagesEngine.isDeterministicSealFailure(AccountData.SealError.tooLarge) == true)
        #expect(MessagesEngine.isDeterministicSealFailure(CryptoKitError.incorrectKeySize) == true)
        #expect(MessagesEngine.isDeterministicSealFailure(CryptoKitError.incorrectParameterSize) == true)
        #expect(MessagesEngine.isDeterministicSealFailure(CryptoKitError.underlyingCoreCryptoError(error: 1)) == false)
        let legacyIntentJSON = Data(
            #"{"accountID":"00000000-0000-0000-0000-000000000001","tokenID":"00000000000000000000000000000001"}"#.utf8
        )
        let decodedLegacyIntent = try JSONDecoder().decode(
            MessagesEngine.PendingSignOutIntent.self, from: legacyIntentJSON
        )
        #expect(decodedLegacyIntent.sealFailures.isEmpty)

        // (a) A deterministic failure.
        do {
            let capturedLogs = DroppedLogCapture()
            MessagesEngine.droppedHistoryRowLog = { line in
                capturedLogs.append(line)
            }
            defer {
                MessagesEngine.droppedHistoryRowLog = nil
                MessagesEngine.historyRecordSealerOverride = nil
            }

            let phaseServer = FakeServer()
            let directory = FileManager.default.temporaryDirectory
                .appending(path: "plain-r14b-seal-deterministic-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }

            let secrets = InMemorySecretStore()
            let cloud = InMemorySecretStore()
            let phone = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                directory: directory, cloud: cloud, keyWait: 0.1
            )
            try await phone.signUp(name: "ana", handle: "ana")
            let accountIDString = await phone.accountID
            let accountA = try #require(ID16(uuidString: accountIDString))
            let tokenRaw = try #require(try secrets.read(.session))
            let tokenID = try #require(PendingSignOuts.id(of: tokenRaw))
            let keysOpt = await phone.engine.accountDataKeys()
            let keys = try #require(keysOpt)
            let storeOpt = await phone.engine.store
            let store = try #require(storeOpt)

            await phaseServer.fail("/v1/history", times: 1000)

            let secretText = "SECRET_DETERMINISTIC_SEAL_ROW_CONTENT"
            let record = HistoryRecord.snapshot(.init(
                conversation: ID16.random(),
                seq: 1,
                at: 1_750_000_000_000,
                author: accountA,
                client: ID16.random(),
                json: Data("{\"text\":\"\(secretText)\"}".utf8)
            ))
            let recordPlain = try record.plaintext()
            let recordPlainHex = Hex.encode(recordPlain)
            let recordID = keys.recordID(of: record)
            let recordIDHex = Hex.encode(recordID)

            try await store.write { db in
                try db.execute(
                    sql: "INSERT INTO history_out (record_id, record, created_at) VALUES (?, ?, 1)",
                    arguments: [recordID, recordPlain]
                )
            }

            MessagesEngine.historyRecordSealerOverride = { candidate in
                if candidate == record {
                    throw AccountData.SealError.tooLarge
                }
                return try keys.sealRecord(candidate)
            }

            let sessionURL = directory.appending(path: "session.json")
            let storeURL = directory.appending(path: "messages.sqlite")
            let intentURL = directory.appending(path: "pending-signout-intent")

            try await within("Sign Out drops deterministically unsealable history_out row") {
                try await phone.engine.signOut()
            }
            try await eventually("probe reaches signedOut after deterministic seal failure") {
                let engineState = await phone.engine.accountState
                let probeState = await phone.probe.account
                return engineState == .signedOut && probeState == .signedOut
            }
            let leaving = await phone.engine.leavingTask
            await leaving?.value
            let signOutTask = await phone.engine.signOutTask
            await signOutTask?.value

            let engineAfter = await phone.engine.accountState
            let probeAfter = await phone.probe.account
            let signOutsAfter = await phaseServer.exact("POST /v1/auth/sign-out")
            let intentAfter = await phone.engine.cachedPendingSignOutIntent
            let leftoversAfter = try await phone.engine.readLeftovers(tokenID)
            let pendingIDsAfter = try await phone.engine.readPendingSignOutIDs()
            let uploadedHistory = await phaseServer.historyCount("ana")

            #expect(engineAfter == .signedOut)
            #expect(probeAfter == .signedOut)
            #expect(signOutsAfter == 1)
            #expect(intentAfter == nil)
            #expect(leftoversAfter == nil)
            #expect(pendingIDsAfter.isEmpty)
            #expect(uploadedHistory == 0)
            #expect(!FileManager.default.fileExists(atPath: intentURL.path))
            #expect(!FileManager.default.fileExists(atPath: sessionURL.path))
            #expect(!FileManager.default.fileExists(atPath: storeURL.path))

            let logs = capturedLogs.snapshot()
            #expect(logs.count == 1)
            let sealLine = try #require(logs.first)
            #expect(sealLine.contains(recordIDHex))
            #expect(sealLine.contains("seal"))
            #expect(!sealLine.contains(secretText))
            #expect(!sealLine.contains(recordPlainHex))

            try await phone.engine.closeForTest()
            await phone.probe.stop()
        }

        // (b) A transient failure.
        do {
            let capturedLogs = DroppedLogCapture()
            MessagesEngine.droppedHistoryRowLog = { line in
                capturedLogs.append(line)
            }
            defer {
                MessagesEngine.droppedHistoryRowLog = nil
                MessagesEngine.historyRecordSealerOverride = nil
            }

            let phaseServer = FakeServer()
            let directory = FileManager.default.temporaryDirectory
                .appending(path: "plain-r14b-seal-transient-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }

            let secrets = InMemorySecretStore()
            let cloud = InMemorySecretStore()
            let phone = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                directory: directory, cloud: cloud, keyWait: 0.1
            )
            try await phone.signUp(name: "ana", handle: "ana")
            let accountIDString = await phone.accountID
            let accountA = try #require(ID16(uuidString: accountIDString))
            let tokenRaw = try #require(try secrets.read(.session))
            let tokenID = try #require(PendingSignOuts.id(of: tokenRaw))
            let keysOpt = await phone.engine.accountDataKeys()
            let keys = try #require(keysOpt)
            let storeOpt = await phone.engine.store
            let store = try #require(storeOpt)

            await phaseServer.fail("/v1/history", times: 1000)

            let record = HistoryRecord.snapshot(.init(
                conversation: ID16.random(),
                seq: 1,
                at: 1_750_000_000_000,
                author: accountA,
                client: ID16.random(),
                json: Data("{\"text\":\"TRANSIENT_SEAL_KEPT_ROW\"}".utf8)
            ))
            let recordPlain = try record.plaintext()
            let recordID = keys.recordID(of: record)
            let recordIDHex = Hex.encode(recordID)

            try await store.write { db in
                try db.execute(
                    sql: "INSERT INTO history_out (record_id, record, created_at) VALUES (?, ?, 1)",
                    arguments: [recordID, recordPlain]
                )
            }

            MessagesEngine.historyRecordSealerOverride = { candidate in
                if candidate == record {
                    throw CryptoKitError.underlyingCoreCryptoError(error: 1)
                }
                return try keys.sealRecord(candidate)
            }

            let sessionURL = directory.appending(path: "session.json")
            let storeURL = directory.appending(path: "messages.sqlite")
            let intentURL = directory.appending(path: "pending-signout-intent")

            try await within("Sign Out defers on transient seal failure") {
                try await phone.engine.signOut()
            }
            let engineWhileFailed = await phone.engine.accountState
            let intentWhileFailed = await phone.engine.cachedPendingSignOutIntent
            let signOutsWhileFailed = await phaseServer.exact("POST /v1/auth/sign-out")
            #expect(engineWhileFailed == .loading)
            #expect(
                intentWhileFailed == MessagesEngine.PendingSignOutIntent(
                    accountID: accountA.uuidString,
                    tokenID: tokenID.hex,
                    sealFailures: [recordIDHex: 1]
                )
            )
            #expect(signOutsWhileFailed == 0)
            try await eventually("probe shows loading after transient seal failure") {
                let state = await phone.probe.account
                return state == .loading
            }
            #expect(FileManager.default.fileExists(atPath: intentURL.path))
            #expect(FileManager.default.fileExists(atPath: sessionURL.path))
            #expect(FileManager.default.fileExists(atPath: storeURL.path))
            #expect(try secrets.read(.session) == tokenRaw)
            #expect(try secrets.signOutTokenIDs().isEmpty)

            let keptRows = try await store.read { db in
                try Row.fetchAll(db, sql: "SELECT record_id, record FROM history_out")
                    .map { (id: $0["record_id"] as Data, plain: $0["record"] as Data) }
            }
            #expect(keptRows.count == 1)
            #expect(keptRows.first?.id == recordID)
            #expect(keptRows.first?.plain == recordPlain)
            #expect(capturedLogs.snapshot().isEmpty)

            MessagesEngine.historyRecordSealerOverride = nil
            await phone.engine.setActive(true)
            try await eventually("Sign Out completes after clearing transient seal override") {
                let engineState = await phone.engine.accountState
                let probeState = await phone.probe.account
                return engineState == .signedOut && probeState == .signedOut
            }
            let leaving = await phone.engine.leavingTask
            await leaving?.value
            let signOutTask = await phone.engine.signOutTask
            await signOutTask?.value

            let engineAfter = await phone.engine.accountState
            let probeAfter = await phone.probe.account
            let intentAfter = await phone.engine.cachedPendingSignOutIntent
            let leftoversAfter = try await phone.engine.readLeftovers(tokenID)
            #expect(engineAfter == .signedOut)
            #expect(probeAfter == .signedOut)
            #expect(intentAfter == nil)
            #expect(!FileManager.default.fileExists(atPath: intentURL.path))
            #expect(!FileManager.default.fileExists(atPath: sessionURL.path))
            #expect(!FileManager.default.fileExists(atPath: storeURL.path))
            #expect(capturedLogs.snapshot().isEmpty)

            let keptLeftovers = try #require(leftoversAfter)
            #expect(keptLeftovers.records.map(\.id) == [recordID])
            let sealedRow = try #require(keptLeftovers.records.first)
            #expect(keys.openRecord(id: sealedRow.id, blob: sealedRow.blob) == .record(record))

            await phaseServer.fail("/v1/history", times: 0)
            await phone.engine.retryPendingSignOut()
            try await eventually("pending sign-out and leftovers flush to server") {
                let signOuts = await phaseServer.exact("POST /v1/auth/sign-out")
                let pendingIDs: [ID16]
                let leftovers: MessagesEngine.SignOutLeftovers?
                do {
                    pendingIDs = try await phone.engine.readPendingSignOutIDs()
                    leftovers = try await phone.engine.readLeftovers(tokenID)
                } catch {
                    return false
                }
                return signOuts == 1 && pendingIDs.isEmpty && leftovers == nil
            }
            let signOutsFlushed = await phaseServer.exact("POST /v1/auth/sign-out")
            let historyCountFlushed = await phaseServer.historyCount("ana")
            let serverHistory = await phaseServer.history["ana"]
            let leftoversFlushed = try await phone.engine.readLeftovers(tokenID)
            let pendingFlushed = try await phone.engine.readPendingSignOutIDs()
            #expect(signOutsFlushed == 1)
            #expect(historyCountFlushed == 1)
            let uploaded = try #require(serverHistory?.first)
            #expect(uploaded.id == recordID)
            #expect(keys.openRecord(id: uploaded.id, blob: uploaded.blob) == .record(record))
            #expect(leftoversFlushed == nil)
            #expect(pendingFlushed.isEmpty)

            try await phone.engine.closeForTest()
            await phone.probe.stop()
        }

        // (c) An unknown error that stays, with a relaunch between attempts 1 and 2.
        do {
            let capturedLogs = DroppedLogCapture()
            MessagesEngine.droppedHistoryRowLog = { line in
                capturedLogs.append(line)
            }
            defer {
                MessagesEngine.droppedHistoryRowLog = nil
                MessagesEngine.historyRecordSealerOverride = nil
            }

            let phaseServer = FakeServer()
            let directory = FileManager.default.temporaryDirectory
                .appending(path: "plain-r14b-seal-bounded-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }

            let secrets = InMemorySecretStore()
            let cloud = InMemorySecretStore()
            let phone = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                directory: directory, cloud: cloud, keyWait: 0.1
            )
            try await phone.signUp(name: "ana", handle: "ana")
            let accountIDString = await phone.accountID
            let accountA = try #require(ID16(uuidString: accountIDString))
            let tokenRaw = try #require(try secrets.read(.session))
            let tokenID = try #require(PendingSignOuts.id(of: tokenRaw))
            let keysOpt = await phone.engine.accountDataKeys()
            let keys = try #require(keysOpt)
            let storeOpt = await phone.engine.store
            let store = try #require(storeOpt)

            await phaseServer.fail("/v1/history", times: 1000)

            let secretText = "SECRET_BOUNDED_UNKNOWN_SEAL_ROW_CONTENT"
            let record = HistoryRecord.snapshot(.init(
                conversation: ID16.random(),
                seq: 1,
                at: 1_750_000_000_000,
                author: accountA,
                client: ID16.random(),
                json: Data("{\"text\":\"\(secretText)\"}".utf8)
            ))
            let recordPlain = try record.plaintext()
            let recordPlainHex = Hex.encode(recordPlain)
            let recordID = keys.recordID(of: record)
            let recordIDHex = Hex.encode(recordID)

            try await store.write { db in
                try db.execute(
                    sql: "INSERT INTO history_out (record_id, record, created_at) VALUES (?, ?, 1)",
                    arguments: [recordID, recordPlain]
                )
            }

            let sealerCalls = CallCounter()
            MessagesEngine.historyRecordSealerOverride = { candidate in
                if candidate == record {
                    sealerCalls.increment()
                    throw CryptoKitError.underlyingCoreCryptoError(error: 1)
                }
                return try keys.sealRecord(candidate)
            }

            let sessionURL = directory.appending(path: "session.json")
            let storeURL = directory.appending(path: "messages.sqlite")
            let intentURL = directory.appending(path: "pending-signout-intent")

            try await within("attempt 1 defers on unknown seal error") {
                try await phone.engine.signOut()
            }
            let engineState1 = await phone.engine.accountState
            let intent1 = await phone.engine.cachedPendingSignOutIntent
            let signOuts1 = await phaseServer.exact("POST /v1/auth/sign-out")
            #expect(engineState1 == .loading)
            #expect(
                intent1 == MessagesEngine.PendingSignOutIntent(
                    accountID: accountA.uuidString,
                    tokenID: tokenID.hex,
                    sealFailures: [recordIDHex: 1]
                )
            )
            #expect(signOuts1 == 0)
            #expect(sealerCalls.value == 1)
            try await eventually("probe shows loading after attempt 1") {
                let state = await phone.probe.account
                return state == .loading
            }
            #expect(FileManager.default.fileExists(atPath: intentURL.path))
            #expect(FileManager.default.fileExists(atPath: sessionURL.path))
            #expect(FileManager.default.fileExists(atPath: storeURL.path))
            let rowsAfterAttempt1 = try await store.read { db in
                try Row.fetchAll(db, sql: "SELECT record_id, record FROM history_out")
                    .map { (id: $0["record_id"] as Data, plain: $0["record"] as Data) }
            }
            #expect(rowsAfterAttempt1.count == 1)
            #expect(rowsAfterAttempt1.first?.id == recordID)
            #expect(rowsAfterAttempt1.first?.plain == recordPlain)
            #expect(capturedLogs.snapshot().isEmpty)

            try await phone.engine.closeForTest()
            await phone.engine.closeStore()
            await phone.probe.stop()

            let persisted1 = try JSONDecoder().decode(
                MessagesEngine.PendingSignOutIntent.self, from: Data(contentsOf: intentURL)
            )
            #expect(persisted1.sealFailures[recordIDHex] == 1)

            let relaunched = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                directory: directory, cloud: cloud, keyWait: 0.1
            )
            await relaunched.engine.boot()
            let intentAfterBoot = await relaunched.engine.cachedPendingSignOutIntent
            let stateAfterBoot = await relaunched.engine.accountState
            #expect(intentAfterBoot == persisted1)
            #expect(stateAfterBoot == .loading)
            #expect(sealerCalls.value == 1)

            await relaunched.engine.setActive(true)
            let engineState2 = await relaunched.engine.accountState
            let intent2 = await relaunched.engine.cachedPendingSignOutIntent
            let signOuts2 = await phaseServer.exact("POST /v1/auth/sign-out")
            #expect(engineState2 == .loading)
            #expect(
                intent2 == MessagesEngine.PendingSignOutIntent(
                    accountID: accountA.uuidString,
                    tokenID: tokenID.hex,
                    sealFailures: [recordIDHex: 2]
                )
            )
            #expect(signOuts2 == 0)
            #expect(sealerCalls.value == 2)
            try await eventually("probe shows loading after attempt 2") {
                let state = await relaunched.probe.account
                return state == .loading
            }
            let persisted2 = try JSONDecoder().decode(
                MessagesEngine.PendingSignOutIntent.self, from: Data(contentsOf: intentURL)
            )
            #expect(persisted2.sealFailures[recordIDHex] == 2)
            let store2Opt = await relaunched.engine.store
            let store2 = try #require(store2Opt)
            let rowsAfterAttempt2 = try await store2.read { db in
                try Row.fetchAll(db, sql: "SELECT record_id, record FROM history_out")
                    .map { (id: $0["record_id"] as Data, plain: $0["record"] as Data) }
            }
            #expect(rowsAfterAttempt2.count == 1)
            #expect(rowsAfterAttempt2.first?.id == recordID)
            #expect(rowsAfterAttempt2.first?.plain == recordPlain)
            #expect(capturedLogs.snapshot().isEmpty)

            await relaunched.engine.setActive(true)
            try await eventually("Sign Out completes on attempt 3 after dropping row") {
                let engineState = await relaunched.engine.accountState
                let probeState = await relaunched.probe.account
                return engineState == .signedOut && probeState == .signedOut
            }
            let leaving3 = await relaunched.engine.leavingTask
            await leaving3?.value
            let signOutTask3 = await relaunched.engine.signOutTask
            await signOutTask3?.value

            let engineState3 = await relaunched.engine.accountState
            let probeState3 = await relaunched.probe.account
            let signOuts3 = await phaseServer.exact("POST /v1/auth/sign-out")
            let intent3 = await relaunched.engine.cachedPendingSignOutIntent
            let leftovers3 = try await relaunched.engine.readLeftovers(tokenID)
            let pending3 = try await relaunched.engine.readPendingSignOutIDs()
            let uploaded3 = await phaseServer.historyCount("ana")

            #expect(engineState3 == .signedOut)
            #expect(probeState3 == .signedOut)
            #expect(signOuts3 == 1)
            #expect(intent3 == nil)
            #expect(leftovers3 == nil)
            #expect(pending3.isEmpty)
            #expect(uploaded3 == 0)
            #expect(sealerCalls.value == 3)
            #expect(!FileManager.default.fileExists(atPath: intentURL.path))
            #expect(!FileManager.default.fileExists(atPath: sessionURL.path))
            #expect(!FileManager.default.fileExists(atPath: storeURL.path))

            let logs = capturedLogs.snapshot()
            #expect(logs.count == 1)
            let sealLine = try #require(logs.first)
            #expect(sealLine.contains(recordIDHex))
            #expect(sealLine.contains("seal"))
            #expect(!sealLine.contains(secretText))
            #expect(!sealLine.contains(recordPlainHex))

            try await relaunched.engine.closeForTest()
            await relaunched.probe.stop()
        }

        // (d) An unknown error on attempt 1 only.
        do {
            let capturedLogs = DroppedLogCapture()
            MessagesEngine.droppedHistoryRowLog = { line in
                capturedLogs.append(line)
            }
            defer {
                MessagesEngine.droppedHistoryRowLog = nil
                MessagesEngine.historyRecordSealerOverride = nil
            }

            let phaseServer = FakeServer()
            let directory = FileManager.default.temporaryDirectory
                .appending(path: "plain-r14b-seal-recover2-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }

            let secrets = InMemorySecretStore()
            let cloud = InMemorySecretStore()
            let phone = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                directory: directory, cloud: cloud, keyWait: 0.1
            )
            try await phone.signUp(name: "ana", handle: "ana")
            let accountIDString = await phone.accountID
            let accountA = try #require(ID16(uuidString: accountIDString))
            let tokenRaw = try #require(try secrets.read(.session))
            let tokenID = try #require(PendingSignOuts.id(of: tokenRaw))
            let keysOpt = await phone.engine.accountDataKeys()
            let keys = try #require(keysOpt)
            let storeOpt = await phone.engine.store
            let store = try #require(storeOpt)

            await phaseServer.fail("/v1/history", times: 1000)

            let record = HistoryRecord.snapshot(.init(
                conversation: ID16.random(),
                seq: 1,
                at: 1_750_000_000_000,
                author: accountA,
                client: ID16.random(),
                json: Data("{\"text\":\"RECOVERED_ON_ATTEMPT_2\"}".utf8)
            ))
            let recordPlain = try record.plaintext()
            let recordID = keys.recordID(of: record)
            let recordIDHex = Hex.encode(recordID)

            try await store.write { db in
                try db.execute(
                    sql: "INSERT INTO history_out (record_id, record, created_at) VALUES (?, ?, 1)",
                    arguments: [recordID, recordPlain]
                )
            }

            let sealerCalls = CallCounter()
            MessagesEngine.historyRecordSealerOverride = { candidate in
                if candidate == record {
                    let call = sealerCalls.increment()
                    if call == 1 {
                        throw CryptoKitError.underlyingCoreCryptoError(error: 1)
                    }
                }
                return try keys.sealRecord(candidate)
            }

            let sessionURL = directory.appending(path: "session.json")
            let storeURL = directory.appending(path: "messages.sqlite")
            let intentURL = directory.appending(path: "pending-signout-intent")

            try await within("attempt 1 defers on transient seal error") {
                try await phone.engine.signOut()
            }
            let engineState1 = await phone.engine.accountState
            let intent1 = await phone.engine.cachedPendingSignOutIntent
            let signOuts1 = await phaseServer.exact("POST /v1/auth/sign-out")
            #expect(engineState1 == .loading)
            #expect(
                intent1 == MessagesEngine.PendingSignOutIntent(
                    accountID: accountA.uuidString,
                    tokenID: tokenID.hex,
                    sealFailures: [recordIDHex: 1]
                )
            )
            #expect(signOuts1 == 0)
            #expect(sealerCalls.value == 1)
            try await eventually("probe shows loading after attempt 1 (case d)") {
                let state = await phone.probe.account
                return state == .loading
            }
            let rowsAfterAttempt1 = try await store.read { db in
                try Row.fetchAll(db, sql: "SELECT record_id, record FROM history_out")
                    .map { (id: $0["record_id"] as Data, plain: $0["record"] as Data) }
            }
            #expect(rowsAfterAttempt1.count == 1)
            #expect(rowsAfterAttempt1.first?.id == recordID)
            #expect(rowsAfterAttempt1.first?.plain == recordPlain)
            #expect(capturedLogs.snapshot().isEmpty)

            await phone.engine.setActive(true)
            try await eventually("Sign Out completes on attempt 2 after seal recovers") {
                let engineState = await phone.engine.accountState
                let probeState = await phone.probe.account
                return engineState == .signedOut && probeState == .signedOut
            }
            let leaving2 = await phone.engine.leavingTask
            await leaving2?.value
            let signOutTask2 = await phone.engine.signOutTask
            await signOutTask2?.value

            let engineState2 = await phone.engine.accountState
            let probeState2 = await phone.probe.account
            let intent2 = await phone.engine.cachedPendingSignOutIntent
            let leftovers2 = try await phone.engine.readLeftovers(tokenID)
            #expect(engineState2 == .signedOut)
            #expect(probeState2 == .signedOut)
            #expect(intent2 == nil)
            #expect(sealerCalls.value == 2)
            #expect(capturedLogs.snapshot().isEmpty)
            #expect(!FileManager.default.fileExists(atPath: intentURL.path))
            #expect(!FileManager.default.fileExists(atPath: sessionURL.path))
            #expect(!FileManager.default.fileExists(atPath: storeURL.path))

            let keptLeftovers = try #require(leftovers2)
            #expect(keptLeftovers.records.map(\.id) == [recordID])
            let sealedRow = try #require(keptLeftovers.records.first)
            #expect(keys.openRecord(id: sealedRow.id, blob: sealedRow.blob) == .record(record))

            await phaseServer.fail("/v1/history", times: 0)
            await phone.engine.retryPendingSignOut()
            try await eventually("pending sign-out and leftovers flush to server after transient recovery") {
                let signOuts = await phaseServer.exact("POST /v1/auth/sign-out")
                let pendingIDs: [ID16]
                let leftovers: MessagesEngine.SignOutLeftovers?
                do {
                    pendingIDs = try await phone.engine.readPendingSignOutIDs()
                    leftovers = try await phone.engine.readLeftovers(tokenID)
                } catch {
                    return false
                }
                return signOuts == 1 && pendingIDs.isEmpty && leftovers == nil
            }
            let signOutsFlushed = await phaseServer.exact("POST /v1/auth/sign-out")
            let historyCountFlushed = await phaseServer.historyCount("ana")
            let serverHistory = await phaseServer.history["ana"]
            let leftoversFlushed = try await phone.engine.readLeftovers(tokenID)
            let pendingFlushed = try await phone.engine.readPendingSignOutIDs()
            #expect(signOutsFlushed == 1)
            #expect(historyCountFlushed == 1)
            let uploaded = try #require(serverHistory?.first)
            #expect(uploaded.id == recordID)
            #expect(keys.openRecord(id: uploaded.id, blob: uploaded.blob) == .record(record))
            #expect(leftoversFlushed == nil)
            #expect(pendingFlushed.isEmpty)

            try await phone.engine.closeForTest()
            await phone.probe.stop()
        }
    }

    /// The marker of A's Sign Out cannot be removed. It is scoped to A's `(accountID, tokenID)`, so
    /// on relaunch it goes with no effect on B.
    @Test(.timeLimit(.minutes(2)))
    func aSignOutMarkerFromAnEarlierAccountNeverSignsOutTheNextOne() async throws {
        defer {
            FileRead.FaultSeam.clearAll()
            SecretRead.FaultSeam.clearAll()
        }

        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "plain-r14-b1-marker-owner-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let initial = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await initial.signUp(name: "ana", handle: "ana")
        let accountAString = await initial.accountID
        let accountA = try #require(ID16(uuidString: accountAString))
        let tokenARaw = try #require(try secrets.read(.session))
        let tokenAEncoded = Base64URL.encode(tokenARaw)
        let tokenAID = try #require(AccountLifecycle.tokenID(of: tokenARaw))
        let ownerA = MessagesEngine.PendingSignOutIntent(accountID: accountA.uuidString, tokenID: tokenAID.hex)
        try await initial.engine.closeForTest()
        await initial.engine.closeStore()
        await initial.probe.stop()

        let signOutsURL = directory.appending(path: PendingSignOuts.fileName)
        let sessionURL = directory.appending(path: "session.json")
        let storeURL = directory.appending(path: "messages.sqlite")
        let intentURL = directory.appending(path: "pending-signout-intent")

        // An unreadable `signouts.json` defers A's Sign Out, which writes the marker.
        FileRead.FaultSeam.fail(signOutsURL)
        let engineA = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        await engineA.engine.boot()
        let unreadableAtBoot = await engineA.engine.pendingSignOutsUnreadable
        #expect(unreadableAtBoot == true)
        try await within("A defers Sign Out and persists owner-bound marker") {
            try await engineA.engine.signOut()
        }
        let stateWhilePending = await engineA.engine.accountState
        let intentWhilePending = await engineA.engine.cachedPendingSignOutIntent
        #expect(stateWhilePending == .loading)
        #expect(intentWhilePending == ownerA)
        #expect(FileManager.default.fileExists(atPath: intentURL.path))

        FileRead.FaultSeam.fail(intentURL)
        FileRead.FaultSeam.clear(signOutsURL)
        await engineA.engine.setActive(true)
        try await eventually("A finishes signing out locally despite marker removal failure") {
            let state = await engineA.probe.account
            return state == .signedOut
        }
        let leavingA = await engineA.engine.leavingTask
        await leavingA?.value
        let signOutTaskA = await engineA.engine.signOutTask
        await signOutTaskA?.value

        let stateAfterA = await engineA.engine.accountState
        let intentAfterA = await engineA.engine.cachedPendingSignOutIntent
        let clearOwedAfterA = await engineA.engine.pendingSignOutIntentClearOwed
        #expect(stateAfterA == .signedOut)
        #expect(intentAfterA == ownerA)
        #expect(clearOwedAfterA == true)
        #expect(FileManager.default.fileExists(atPath: intentURL.path))
        #expect(!FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))

        try await within("B signs in while stale marker removal is still failing") {
            try await engineA.signUp(name: "ben", handle: "ben")
        }
        let accountBString = await engineA.accountID
        let accountB = try #require(ID16(uuidString: accountBString))
        #expect(accountB != accountA)
        let tokenBRaw = try #require(try secrets.read(.session))
        let tokenBEncoded = Base64URL.encode(tokenBRaw)
        let ownB = await engineA.engine.own
        let deviceB = try #require(ownB?.device)
        #expect(FileManager.default.fileExists(atPath: intentURL.path))
        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(FileManager.default.fileExists(atPath: storeURL.path))

        try await engineA.engine.closeForTest()
        await engineA.engine.closeStore()
        await engineA.probe.stop()

        FileRead.FaultSeam.clear(intentURL)
        let relaunched = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        await relaunched.engine.boot()
        await relaunched.engine.setActive(true)
        try await eventually("B stays signed in, ready, and connected after relaunch") {
            let state = await relaunched.probe.account
            let conn = await relaunched.probe.connection
            return state.isReady && conn == .connected
        }
        let signOutTaskB = await relaunched.engine.signOutTask
        await signOutTaskB?.value

        let finalEngineState = await relaunched.engine.accountState
        let finalProbeState = await relaunched.probe.account
        let finalSession = await relaunched.engine.session
        let finalStore = await relaunched.engine.store
        let finalIntent = await relaunched.engine.cachedPendingSignOutIntent
        let finalClearOwed = await relaunched.engine.pendingSignOutIntentClearOwed
        let signOutTokens = await phaseServer.signOutTokens
        let signedOutDevices = await phaseServer.signedOut

        #expect(finalEngineState.isReady)
        #expect(finalProbeState.isReady)
        #expect(finalSession?.accountID == accountB.uuidString)
        #expect(finalStore != nil)
        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(FileManager.default.fileExists(atPath: storeURL.path))
        #expect(try secrets.read(.session) == tokenBRaw)
        #expect(signOutTokens.contains(tokenAEncoded))
        #expect(!signOutTokens.contains(tokenBEncoded))
        #expect(!signedOutDevices.contains(deviceB))
        #expect(finalIntent == nil)
        #expect(finalClearOwed == false)
        #expect(!FileManager.default.fileExists(atPath: intentURL.path))

        try await relaunched.engine.closeForTest()
        await relaunched.probe.stop()
    }

    /// A's retry is suspended in its flush while A is erased and B signs in.
    @Test(.timeLimit(.minutes(2)))
    func aDeferredSignOutNeverReArmsAgainstTheAccountThatReplacedIt() async throws {
        defer {
            FileRead.FaultSeam.clearAll()
            SecretRead.FaultSeam.clearAll()
        }

        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "plain-r14-b2-rearm-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let initial = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await initial.signUp(name: "ana", handle: "ana")
        let accountAString = await initial.accountID
        let accountA = try #require(ID16(uuidString: accountAString))
        let tokenARaw = try #require(try secrets.read(.session))
        let tokenAID = try #require(AccountLifecycle.tokenID(of: tokenARaw))
        let ownerA = MessagesEngine.PendingSignOutIntent(accountID: accountA.uuidString, tokenID: tokenAID.hex)
        let keysOpt = await initial.engine.accountDataKeys()
        let keys = try #require(keysOpt)
        let storeOpt = await initial.engine.store
        let store = try #require(storeOpt)

        try await initial.engine.closeForTest()
        let pendingRecord = HistoryRecord.deleted(.init(
            conversation: ID16.random(),
            seq: 1,
            at: 1_750_000_000_000,
            author: accountA,
            client: ID16.random()
        ))
        let pendingPlain = try pendingRecord.plaintext()
        let pendingID = keys.recordID(of: pendingRecord)
        try await store.write { db in
            try db.execute(
                sql: "INSERT INTO history_out (record_id, record, created_at) VALUES (?, ?, 1)",
                arguments: [pendingID, pendingPlain]
            )
        }
        await initial.engine.closeStore()
        await initial.probe.stop()

        let signOutsURL = directory.appending(path: PendingSignOuts.fileName)
        let sessionURL = directory.appending(path: "session.json")
        let storeURL = directory.appending(path: "messages.sqlite")
        let intentURL = directory.appending(path: "pending-signout-intent")

        // An unreadable `signouts.json` defers A's Sign Out, which writes the marker.
        FileRead.FaultSeam.fail(signOutsURL)
        let engine = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        await engine.engine.boot()
        try await within("A defers Sign Out while pending list is unreadable") {
            try await engine.engine.signOut()
        }
        let intentWhileDeferred = await engine.engine.cachedPendingSignOutIntent
        #expect(intentWhileDeferred == ownerA)
        #expect(FileManager.default.fileExists(atPath: intentURL.path))

        FileRead.FaultSeam.clear(signOutsURL)
        await phaseServer.hold("POST /v1/history/records")
        let retryTask = Task { await engine.engine.setActive(true) }

        let accountB: ID16
        let tokenBRaw: Data
        let tokenBEncoded: String
        let deviceB: ID16
        do {
            try await eventually("A's retried Sign Out suspended in history flush") {
                let waiting = await phaseServer.waitingCount("POST /v1/history/records")
                return waiting == 1
            }

            let erased = await engine.engine.eraseLocal(deleteAccountKey: false)
            #expect(erased == true)
            let intentAfterErase = await engine.engine.cachedPendingSignOutIntent
            #expect(intentAfterErase == nil)
            #expect(!FileManager.default.fileExists(atPath: intentURL.path))

            try await within("B signs in while A's deferred Sign Out is suspended mid-flush") {
                try await engine.signUp(name: "ben", handle: "ben")
            }
            let accountBString = await engine.accountID
            accountB = try #require(ID16(uuidString: accountBString))
            #expect(accountB != accountA)
            tokenBRaw = try #require(try secrets.read(.session))
            tokenBEncoded = Base64URL.encode(tokenBRaw)
            let ownB = await engine.engine.own
            deviceB = try #require(ownB?.device)
        } catch {
            await phaseServer.release("POST /v1/history/records")
            retryTask.cancel()
            try? await engine.engine.closeForTest()
            await engine.probe.stop()
            throw error
        }

        await phaseServer.fail("/v1/history/records", times: 1)
        await phaseServer.release("POST /v1/history/records")
        try await within("suspended Sign Out retry settles") {
            await retryTask.value
        }
        let pendingTask = await engine.engine.pendingSignOutIntentTask
        await pendingTask?.value

        let stateAfterRelease = await engine.engine.accountState
        let probeAfterRelease = await engine.probe.account
        let intentAfterRelease = await engine.engine.cachedPendingSignOutIntent
        let unreadableAfterRelease = await engine.engine.pendingSignOutsUnreadable
        #expect(stateAfterRelease.isReady)
        #expect(probeAfterRelease.isReady)
        #expect(intentAfterRelease == nil)
        #expect(unreadableAfterRelease == false)
        #expect(!FileManager.default.fileExists(atPath: intentURL.path))

        await engine.engine.setActive(true)
        let finalEngineState = await engine.engine.accountState
        let finalProbeState = await engine.probe.account
        let finalSession = await engine.engine.session
        let finalStore = await engine.engine.store
        let finalIntent = await engine.engine.cachedPendingSignOutIntent
        let signOutTokens = await phaseServer.signOutTokens
        let signedOutDevices = await phaseServer.signedOut

        #expect(finalEngineState.isReady)
        #expect(finalProbeState.isReady)
        #expect(finalSession?.accountID == accountB.uuidString)
        #expect(finalStore != nil)
        #expect(finalIntent == nil)
        #expect(!FileManager.default.fileExists(atPath: intentURL.path))
        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(FileManager.default.fileExists(atPath: storeURL.path))
        #expect(try secrets.read(.session) == tokenBRaw)
        #expect(!signOutTokens.contains(tokenBEncoded))
        #expect(!signedOutDevices.contains(deviceB))

        try await engine.engine.closeForTest()
        await engine.probe.stop()
    }

    /// A clean boot already read the list; Sign Out must read it and the Keychain inventory again
    /// before it commits or erases.
    @Test(.timeLimit(.minutes(2)))
    func signOutAfterABootThatReadTheListRereadsItAndWaitsWhenItTurnsUnreadable() async throws {
        enum FaultKind: String, CaseIterable {
            case signOutsFile
            case keychainInventory
        }

        for faultKind in FaultKind.allCases {
            let secrets = InMemorySecretStore()
            defer {
                FileRead.FaultSeam.clearAll()
                SecretRead.FaultSeam.clearAll()
                secrets.refusesSignOutListing = nil
            }

            let phaseServer = FakeServer()
            let directory = FileManager.default.temporaryDirectory
                .appending(path: "plain-r14-b3-\(faultKind.rawValue)-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }

            let cloud = InMemorySecretStore()
            let initial = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                directory: directory, cloud: cloud, keyWait: 0.1
            )
            try await initial.signUp(name: "ana", handle: "ana")
            let accountAString = await initial.accountID
            let accountA = try #require(ID16(uuidString: accountAString))
            let tokenRaw = try #require(try secrets.read(.session))
            let tokenID = try #require(AccountLifecycle.tokenID(of: tokenRaw))
            let expectedOwner = MessagesEngine.PendingSignOutIntent(accountID: accountA.uuidString, tokenID: tokenID.hex)
            try await initial.engine.closeForTest()
            await initial.engine.closeStore()
            await initial.probe.stop()

            let signOutsURL = directory.appending(path: PendingSignOuts.fileName)
            let sessionURL = directory.appending(path: "session.json")
            let storeURL = directory.appending(path: "messages.sqlite")
            let intentURL = directory.appending(path: "pending-signout-intent")

            let restarted = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                directory: directory, cloud: cloud, keyWait: 0.1
            )
            await restarted.engine.boot()
            await restarted.engine.setActive(true)
            try await eventually("clean boot reaches ready (\(faultKind.rawValue))") {
                let engineState = await restarted.engine.accountState
                let probeState = await restarted.probe.account
                return engineState.isReady && probeState.isReady
            }
            let unreadableAtBoot = await restarted.engine.pendingSignOutsUnreadable
            #expect(unreadableAtBoot == false)

            let signOutsBefore = await phaseServer.exact("POST /v1/auth/sign-out")

            switch faultKind {
            case .signOutsFile:
                FileRead.FaultSeam.fail(signOutsURL)
            case .keychainInventory:
                secrets.refusesSignOutListing = { true }
            }

            try await within("explicit signOut defers on fresh unreadable (\(faultKind.rawValue))") {
                try await restarted.engine.signOut()
            }
            let engineWhileDeferred = await restarted.engine.accountState
            let unreadableWhileDeferred = await restarted.engine.pendingSignOutsUnreadable
            let intentWhileDeferred = await restarted.engine.cachedPendingSignOutIntent
            let signOutsWhileDeferred = await phaseServer.exact("POST /v1/auth/sign-out")
            #expect(engineWhileDeferred == .loading)
            #expect(unreadableWhileDeferred == true)
            #expect(intentWhileDeferred == expectedOwner)
            try await eventually("probe shows loading while deferred (\(faultKind.rawValue))") {
                let state = await restarted.probe.account
                return state == .loading
            }
            #expect(FileManager.default.fileExists(atPath: intentURL.path))
            #expect(FileManager.default.fileExists(atPath: sessionURL.path))
            #expect(FileManager.default.fileExists(atPath: storeURL.path))
            #expect(try secrets.read(.session) == tokenRaw)
            #expect(signOutsWhileDeferred == signOutsBefore)

            switch faultKind {
            case .signOutsFile:
                FileRead.FaultSeam.clear(signOutsURL)
            case .keychainInventory:
                secrets.refusesSignOutListing = nil
            }
            await restarted.engine.setActive(true)
            try await eventually("deferred Sign Out completes (\(faultKind.rawValue))") {
                let engineState = await restarted.engine.accountState
                let probeState = await restarted.probe.account
                return engineState == .signedOut && probeState == .signedOut
            }
            let leaving = await restarted.engine.leavingTask
            await leaving?.value
            let signOutTask = await restarted.engine.signOutTask
            await signOutTask?.value

            let engineAfter = await restarted.engine.accountState
            let probeAfter = await restarted.probe.account
            let intentAfter = await restarted.engine.cachedPendingSignOutIntent
            let unreadableAfter = await restarted.engine.pendingSignOutsUnreadable
            let signOutsAfter = await phaseServer.exact("POST /v1/auth/sign-out")
            #expect(engineAfter == .signedOut)
            #expect(probeAfter == .signedOut)
            #expect(intentAfter == nil)
            #expect(unreadableAfter == false)
            #expect(!FileManager.default.fileExists(atPath: intentURL.path))
            #expect(!FileManager.default.fileExists(atPath: sessionURL.path))
            #expect(!FileManager.default.fileExists(atPath: storeURL.path))
            #expect(signOutsAfter - signOutsBefore == 1)

            try await restarted.engine.closeForTest()
            await restarted.probe.stop()
        }
    }

    // MARK: Round 15: Sign Out quarantine gate & pending-intent pins (1–7)

    #if os(iOS)
    @MainActor
    private final class Round15FakeBadgeCenter: BadgeCenter {
        var calls: [String] = []
        func setBadge(_ count: Int) { calls.append("badge \(count)") }
        func removeAllRows() { calls.append("rows") }
    }
    #endif

    /// Only foreground activation finishes a remembered Sign Out.
    @Test(.timeLimit(.minutes(2)))
    func backgroundRefreshDoesNotFinishRememberedSignOutOrAdvanceSealAttempts() async throws {
        defer {
            FileRead.FaultSeam.clearAll()
            SecretRead.FaultSeam.clearAll()
            MessagesEngine.droppedHistoryRowLog = nil
            MessagesEngine.historyRecordSealerOverride = nil
        }

        final class DroppedLogCapture: Sendable {
            private let lines = Mutex<[String]>([])
            func append(_ line: String) { lines.withLock { $0.append(line) } }
            func snapshot() -> [String] { lines.withLock { $0 } }
        }

        final class CallCounter: Sendable {
            private let count = Mutex(0)
            @discardableResult
            func increment() -> Int {
                count.withLock { value in
                    value += 1
                    return value
                }
            }
            var value: Int { count.withLock { $0 } }
        }

        let capturedLogs = DroppedLogCapture()
        MessagesEngine.droppedHistoryRowLog = { line in capturedLogs.append(line) }

        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "plain-r15-1-bg-refresh-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await phone.signUp(name: "ana", handle: "ana")
        let accountIDString = await phone.accountID
        let accountA = try #require(ID16(uuidString: accountIDString))
        let tokenRaw = try #require(try secrets.read(.session))
        let tokenID = try #require(AccountLifecycle.tokenID(of: tokenRaw))
        let keysOpt = await phone.engine.accountDataKeys()
        let keys = try #require(keysOpt)
        let storeOpt = await phone.engine.store
        let store = try #require(storeOpt)

        await phaseServer.fail("/v1/history", times: 1000)
        await phaseServer.fail("/v1/account/settings", times: 1000)
        try await within("queue unsynced setting") {
            try await phone.engine.setReadReceipts(false)
        }

        let record = HistoryRecord.snapshot(.init(
            conversation: ID16.random(),
            seq: 1,
            at: 1_750_000_000_000,
            author: accountA,
            client: ID16.random(),
            json: Data(#"{"text":"KEEP_DURING_BACKGROUND_REFRESH"}"#.utf8)
        ))
        let recordPlain = try record.plaintext()
        let recordID = keys.recordID(of: record)
        let recordIDHex = Hex.encode(recordID)

        try await store.write { db in
            try db.execute(
                sql: "INSERT INTO history_out (record_id, record, created_at) VALUES (?, ?, 1)",
                arguments: [recordID, recordPlain]
            )
        }

        let sealerCalls = CallCounter()
        MessagesEngine.historyRecordSealerOverride = { candidate in
            if candidate == record {
                sealerCalls.increment()
                throw CryptoKitError.underlyingCoreCryptoError(error: 1)
            }
            return try keys.sealRecord(candidate)
        }

        let intentURL = directory.appending(path: "pending-signout-intent")
        let sessionURL = directory.appending(path: "session.json")
        let storeURL = directory.appending(path: "messages.sqlite")

        try await within("attempt 1 defers with count 1") {
            try await phone.engine.signOut()
        }
        let intentAfter1 = await phone.engine.cachedPendingSignOutIntent
        #expect(
            intentAfter1 == MessagesEngine.PendingSignOutIntent(
                accountID: accountA.uuidString,
                tokenID: tokenID.hex,
                sealFailures: [recordIDHex: 1]
            )
        )
        #expect(sealerCalls.value == 1)
        #expect(capturedLogs.snapshot().isEmpty)

        try await phone.engine.closeForTest()
        await phone.engine.closeStore()
        await phone.probe.stop()

        // Healthy endpoints, so any request that leaks is seen.
        await phaseServer.fail("/v1/history", times: 0)
        await phaseServer.fail("/v1/account/settings", times: 0)
        let requestsBefore = await phaseServer.requests.count

        let relaunched = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        await relaunched.engine.boot()
        await relaunched.engine.backgroundRefresh()
        await relaunched.engine.backgroundRefresh()
        try await within("repeated explicit signOut joins remembered intent without work") {
            try await relaunched.engine.signOut()
        }

        let probeRequest = URLRequest(url: Self.base.appending(path: "v1/account/status"))
        await #expect(throws: MessagesError.notSignedIn) {
            _ = try await relaunched.engine.authorizedData(for: probeRequest)
        }
        await #expect(throws: MessagesError.notSignedIn) {
            _ = try await relaunched.engine.accountData(for: probeRequest)
        }

        let requestsAfter = await phaseServer.requests.count
        let stateWhileQuarantined = await relaunched.engine.accountState
        let quarantinedFlag = await relaunched.engine.signOutQuarantined
        let intentWhileQuarantined = await relaunched.engine.cachedPendingSignOutIntent
        let persistedIntent = try JSONDecoder().decode(
            MessagesEngine.PendingSignOutIntent.self, from: Data(contentsOf: intentURL)
        )

        #expect(requestsAfter == requestsBefore)
        #expect(sealerCalls.value == 1)
        #expect(stateWhileQuarantined == .loading)
        #expect(quarantinedFlag == true)
        #expect(intentWhileQuarantined?.sealFailures[recordIDHex] == 1)
        #expect(persistedIntent.sealFailures[recordIDHex] == 1)
        #expect(capturedLogs.snapshot().isEmpty)
        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(FileManager.default.fileExists(atPath: storeURL.path))

        try await relaunched.engine.closeForTest()
        await relaunched.engine.closeStore()
        await relaunched.probe.stop()

        let verifyStore = try MessagesStore.open(directory: directory)
        defer { verifyStore.close() }
        let keptRows = try await verifyStore.read { db in
            try Row.fetchAll(db, sql: "SELECT record_id, record FROM history_out")
                .map { (id: $0["record_id"] as Data, plain: $0["record"] as Data) }
        }
        #expect(keptRows.count == 1)
        #expect(keptRows.first?.id == recordID)
        #expect(keptRows.first?.plain == recordPlain)
    }

    /// The refused flush must clear `historyFlushScheduled` first, or later flushes and
    /// `closeForTest()` stick.
    @Test(.timeLimit(.minutes(2)))
    func aHistoryFlushScheduledDuringQuarantineNeverSticks() async throws {
        defer {
            FileRead.FaultSeam.clearAll()
            SecretRead.FaultSeam.clearAll()
            MessagesEngine.historyRecordSealerOverride = nil
        }

        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "plain-r15-history-flush-quarantine-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await phone.signUp(name: "ana", handle: "ana")
        let accountIDString = await phone.accountID
        let accountA = try #require(ID16(uuidString: accountIDString))
        let keysOpt = await phone.engine.accountDataKeys()
        let keys = try #require(keysOpt)
        let storeOpt = await phone.engine.store
        let store = try #require(storeOpt)
        try await phone.engine.closeForTest()

        await phaseServer.fail("/v1/history", times: 1000)

        let record = HistoryRecord.snapshot(.init(
            conversation: ID16.random(),
            seq: 1,
            at: 1_750_000_000_000,
            author: accountA,
            client: ID16.random(),
            json: Data(#"{"text":"KEEP_DURING_QUARANTINE_FLUSH"}"#.utf8)
        ))
        let recordPlain = try record.plaintext()
        let recordID = keys.recordID(of: record)

        try await store.write { db in
            try db.execute(
                sql: "INSERT INTO history_out (record_id, record, created_at) VALUES (?, ?, 1)",
                arguments: [recordID, recordPlain]
            )
        }

        MessagesEngine.historyRecordSealerOverride = { candidate in
            if candidate == record {
                throw CryptoKitError.underlyingCoreCryptoError(error: 1)
            }
            return try keys.sealRecord(candidate)
        }

        try await within("signOut defers into quarantine") {
            try await phone.engine.signOut()
        }

        let quarantined = await phone.engine.signOutQuarantined
        #expect(quarantined == true)

        // Healthy, so an unrefused flush would upload.
        await phaseServer.fail("/v1/history", times: 0)
        let historyBefore = await phaseServer.historyCount("ana")
        let historyPostsBefore = await phaseServer.exact("POST /v1/history/records")
        let scheduledBefore = await phone.engine.historyFlushScheduled
        #expect(scheduledBefore == false)

        await phone.engine.scheduleHistoryFlush()

        try await eventually("the refused scheduled flush clears its flag") {
            let scheduled = await phone.engine.historyFlushScheduled
            return !scheduled
        }

        try await phone.engine.closeForTest()

        let historyAfter = await phaseServer.historyCount("ana")
        let historyPostsAfter = await phaseServer.exact("POST /v1/history/records")
        #expect(historyAfter == historyBefore)
        #expect(historyPostsAfter == historyPostsBefore)

        await phone.engine.closeStore()
        await phone.probe.stop()
    }

    /// A remembered Sign Out closes every surface at once: extensions, badges, delivered
    /// notifications, Share, and conversation previews.
    @Test(.timeLimit(.minutes(2)))
    func pendingSignOutColdBootHidesAccountFromExtensionsAndSubscribers() async throws {
        defer {
            FileRead.FaultSeam.clearAll()
            SecretRead.FaultSeam.clearAll()
        }

        final class FetchCounter: Sendable {
            private let count = Mutex(0)
            func increment() { count.withLock { $0 += 1 } }
            var value: Int { count.withLock { $0 } }
        }

        let phaseServer = FakeServer()
        let anaDir = FileManager.default.temporaryDirectory
            .appending(path: "plain-r15-2-quarantine-ana-\(UUID().uuidString)")
        let shared = ShareSnapshotTests.folder()
        defer {
            try? FileManager.default.removeItem(at: anaDir)
            try? FileManager.default.removeItem(at: shared.root.deletingLastPathComponent())
        }

        let anaSecrets = InMemorySecretStore()
        let anaCloud = InMemorySecretStore()
        let benSecrets = InMemorySecretStore()
        let benCloud = InMemorySecretStore()

        let ana = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: anaSecrets,
            directory: anaDir, shared: shared, cloud: anaCloud, keyWait: 0.1
        )
        let ben = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: benSecrets,
            cloud: benCloud, keyWait: 0.1
        )
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        try await eventually("Ana and Ben ready and connected") {
            let aReady = await ana.probe.account.isReady
            let aConn = await ana.probe.connection
            let bReady = await ben.probe.account.isReady
            let bConn = await ben.probe.connection
            return aReady && aConn == .connected && bReady && bConn == .connected
        }

        let anaIDString = await ana.accountID
        let conversation = try await ben.engine.openConversation(withAccount: anaIDString)
        let sentPreview = await ben.send("Secret conversation preview", in: conversation)
        #expect(!sentPreview.isEmpty)
        try await eventually("Ana received Ben's message and published trust snapshot") {
            let texts = await ana.texts(in: conversation)
            let titles = ShareSnapshotTests.titles(shared, ana)
            return texts.contains("Secret conversation preview") && titles == ["ben"]
        }

        let convID = try #require(ID16(uuidString: conversation))
        let anaOwnOpt = await ana.engine.own
        let anaOwn = try #require(anaOwnOpt)
        let benOwnOpt = await ben.engine.own
        let benOwn = try #require(benOwnOpt)
        let benDeviceKey = try #require(try benSecrets.deviceKey())

        // All valid before Sign Out, so a refusal below comes from the Sign Out alone.
        let preSessionBytes = try Data(contentsOf: shared.session)
        let preSnapshotBytes = try Data(contentsOf: shared.trustSnapshot)
        let preSession = try #require(MessagesSessionFile.read(shared.session))
        #expect(preSession.signedIn == true)
        let preSnapshot = try #require(shared.snapshot(secrets: anaSecrets, session: preSession))
        let convSnapshot = try #require(preSnapshot.conversation(convID))

        let shareEnv = ShareSendTests.environment(shared, api: Self.base)
        let shareSession = ShareSession(
            environment: shareEnv, secrets: anaSecrets.view(as: .appExtension),
            transport: phaseServer, clientHeader: ShareSendTests.sheet
        )
        let preShareState = shareSession.state()
        let benTarget: ShareTarget
        if case .ready(let targets) = preShareState, let found = targets.first(where: { $0.title == "ben" }) {
            benTarget = found
        } else {
            Issue.record("expected Ben in Share targets before Sign Out, got \(preShareState)")
            return
        }

        let pushSecret = try PushSecret.ensure(in: anaSecrets)
        let pushPrekey = PrekeyPrivate()
        try anaSecrets.store(pushPrekey)
        let nowMs: UInt64 = 1_796_342_400_000
        let pushClientID = Identifiers.makeClientID(nowMs: nowMs)
        let pushBody = Data(#"{"t":"text","text":"Readable push secret","mentions":[]}"#.utf8)
        let pushHeader = EnvelopeHeader(
            envelopeClass: .message, notify: .normal, conversationID: convID,
            membershipVersion: convSnapshot.membershipVersion, membershipHash: convSnapshot.membershipHash,
            senderAccount: benOwn.account, senderDevice: benOwn.device,
            recipientAccount: anaOwn.account, recipientDevice: anaOwn.device,
            prekeyID: pushPrekey.prekeyID, clientID: pushClientID, senderTs: nowMs,
            reply: nil, bodyLen: UInt32(pushBody.count), bodyHash: Crypto.sha256(pushBody)
        )
        let sealedPush = try Envelope.seal(
            header: pushHeader, body: pushBody, deviceKey: benDeviceKey, recipientPrekey: pushPrekey.publicKey
        )
        let rowJSON = #"{"kind":"envelope","q":99,"seq":42,"at":1,"conversation_id":""# + convID.uuidString
            + #"","sender_account":""# + benOwn.account.uuidString
            + #"","sender_device":""# + benOwn.device.uuidString
            + #"","client_id":""# + pushClientID.uuidString
            + #"","class":"message","notify":"normal","retract_seq":null,"prekey_id":""# + Base64URL.encode(pushPrekey.prekeyID.bytes)
            + #"","enc":""# + Base64URL.encode(sealedPush.enc.raw)
            + #"","ct":""# + Base64URL.encode(sealedPush.ct) + #""}"#
        let pushRow = try Wire.decode(Wire.EnvelopeRow.self, from: Data(rowJSON.utf8))
        let pushRef = PushRef.ref(pushSecret: pushSecret, conversation: convID)
        let fetchPushInfo: [AnyHashable: Any] = [
            "aps": ["alert": ["loc-key": "NEW_MESSAGE"], "mutable-content": 1],
            "p": ["k": "m", "r": pushRef, "s": 42, "rs": 41, "n": 1, "w": 0, "f": 99],
        ]
        let inlinePushInfo: [AnyHashable: Any] = [
            "aps": ["alert": ["loc-key": "NEW_MESSAGE"], "mutable-content": 1],
            "p": [
                "k": "m", "r": pushRef, "s": 42, "rs": 41, "n": 1, "w": 0,
                "e": Base64URL.encode(pushPrekey.prekeyID.bytes + sealedPush.enc.raw + sealedPush.ct),
            ],
        ]

        let preFetchCounter = FetchCounter()
        let preProcessor = NotificationProcessor(
            secrets: anaSecrets.view(as: .appExtension), files: shared,
            fetch: { q in
                preFetchCounter.increment()
                return q == 99 ? pushRow : nil
            },
            nowMs: { nowMs }
        )
        let preDecision = await preProcessor.decide(
            userInfo: fetchPushInfo, presentation: PushPresentation(sound: true, passive: false)
        )
        if case .show(let plan) = preDecision {
            #expect(plan.body == "Readable push secret")
        } else {
            Issue.record("expected readable notification before Sign Out, got \(preDecision)")
        }
        #expect(preFetchCounter.value == 1)

        let signOutsURL = anaDir.appending(path: PendingSignOuts.fileName)
        FileRead.FaultSeam.fail(signOutsURL)
        try await within("Ana defers Sign Out") {
            try await ana.engine.signOut()
        }
        let sessionAfterDefer = try #require(MessagesSessionFile.read(shared.session))
        #expect(sessionAfterDefer.signedIn == false)
        #expect(!FileManager.default.fileExists(atPath: shared.trustSnapshot.path))

        try await ana.engine.closeForTest()
        await ana.engine.closeStore()
        await ana.probe.stop()

        // Stale signed-in shared files, which the cold boot must invalidate before anything else.
        FileRead.FaultSeam.clear(signOutsURL)
        try preSessionBytes.write(to: shared.session, options: [.atomic])
        try preSnapshotBytes.write(to: shared.trustSnapshot, options: [.atomic])
        #expect(MessagesSessionFile.read(shared.session)?.signedIn == true)
        #expect(FileManager.default.fileExists(atPath: shared.trustSnapshot.path))

        let requestsBefore = await phaseServer.requests.count
        let bundlesBefore = await phaseServer.acceptedBundles

        let relaunched = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: anaSecrets,
            directory: anaDir, shared: shared, cloud: anaCloud, keyWait: 0.1
        )
        let service = await MainActor.run { MessagesService(backend: relaunched.engine) }
        #if os(iOS)
        let badgeCenter = await MainActor.run { Round15FakeBadgeCenter() }
        let notifications = await MainActor.run {
            MessagesNotifications(
                service: service, secrets: nil, environment: nil, outbox: nil,
                registerForRemote: {}, keepAlive: { {} }, open: { _ in },
                badgeCenter: badgeCenter
            )
        }
        #endif

        await relaunched.engine.boot()
        try await eventually("initial subscriber observes quarantined loading face") {
            await MainActor.run { service.isSignOutQuarantined && service.account == .loading }
        }

        let bootedSharedSession = try #require(MessagesSessionFile.read(shared.session))
        #expect(bootedSharedSession.signedIn == false)
        #expect(!FileManager.default.fileExists(atPath: shared.trustSnapshot.path))

        let postFetchCounter = FetchCounter()
        let postProcessor = NotificationProcessor(
            secrets: anaSecrets.view(as: .appExtension), files: shared,
            fetch: { q in
                postFetchCounter.increment()
                return q == 99 ? pushRow : nil
            },
            nowMs: { nowMs }
        )
        let fetchDecision = await postProcessor.decide(
            userInfo: fetchPushInfo, presentation: PushPresentation(sound: true, passive: false)
        )
        let inlineDecision = await postProcessor.decide(
            userInfo: inlinePushInfo, presentation: PushPresentation(sound: true, passive: false)
        )
        #expect(fetchDecision == .signedOut)
        #expect(inlineDecision == .signedOut)
        #expect(postFetchCounter.value == 0)

        let postShareState = shareSession.state()
        #expect(postShareState == .signedOut)
        let shareResult = await shareSession.send(ShareSendTests.link, to: [benTarget])
        #expect(shareResult.sent.isEmpty)
        #expect(shareResult.isSignedOut == true)
        #expect(shareResult.failed.map(\.reason) == [.signedOut])
        #expect(HandoffStore(files: shared).waitingCount == 0)

        let subscriberSnapshot = await MainActor.run {
            (
                account: service.account,
                connection: service.connection,
                quarantined: service.isSignOutQuarantined,
                conversations: service.conversations,
                requests: service.requests,
                friends: service.friends,
                sessionAccountID: service.sessionAccountID,
                unread: service.unreadCount
            )
        }
        #expect(subscriberSnapshot.account == .loading)
        #expect(subscriberSnapshot.quarantined == true)
        #expect(subscriberSnapshot.conversations.isEmpty)
        #expect(subscriberSnapshot.requests.isEmpty)
        #expect(subscriberSnapshot.friends.isEmpty)
        #expect(subscriberSnapshot.sessionAccountID == nil)
        #expect(subscriberSnapshot.unread == 0)

        let badgeRule = NotificationBadge.rule(
            account: subscriberSnapshot.account,
            connection: subscriberSnapshot.connection,
            unread: subscriberSnapshot.unread,
            signOutQuarantined: subscriberSnapshot.quarantined
        )
        #expect(badgeRule == .clear)

        #if os(iOS)
        let badgeCalls = await MainActor.run {
            notifications.apply()
            notifications.clearIfSignedOut()
            return badgeCenter.calls
        }
        #expect(badgeCalls == ["badge 0", "rows", "badge 0", "rows"])
        #endif

        let requestsAfter = await phaseServer.requests.count
        let bundlesAfter = await phaseServer.acceptedBundles
        #expect(requestsAfter == requestsBefore)
        #expect(bundlesAfter == bundlesBefore)

        try await relaunched.engine.closeForTest()
        await relaunched.probe.stop()
        try await ben.engine.closeForTest()
        await ben.probe.stop()
    }

    /// Not activated, a notification reply, a thread lookup, a queue drain and due sends are all
    /// refused; due outbox items stay.
    @Test(.timeLimit(.minutes(2)))
    func pendingSignOutBackgroundNotificationCannotReplyOrDrainQueue() async throws {
        defer {
            FileRead.FaultSeam.clearAll()
            SecretRead.FaultSeam.clearAll()
        }

        let phaseServer = FakeServer()
        let anaDir = FileManager.default.temporaryDirectory
            .appending(path: "plain-r15-3-bg-reply-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: anaDir) }

        let anaSecrets = InMemorySecretStore()
        let anaCloud = InMemorySecretStore()
        let benSecrets = InMemorySecretStore()
        let benCloud = InMemorySecretStore()

        let ana = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: anaSecrets,
            directory: anaDir, cloud: anaCloud, keyWait: 0.1
        )
        let ben = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: benSecrets,
            cloud: benCloud, keyWait: 0.1
        )
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        try await eventually("Ana and Ben ready and connected") {
            let aReady = await ana.probe.account.isReady
            let aConn = await ana.probe.connection
            let bReady = await ben.probe.account.isReady
            let bConn = await ben.probe.connection
            return aReady && aConn == .connected && bReady && bConn == .connected
        }

        let anaIDString = await ana.accountID
        let knownConversation = try await ben.engine.openConversation(withAccount: anaIDString)
        let initialSent = await ben.send("Hello Ana", in: knownConversation)
        #expect(!initialSent.isEmpty)
        try await eventually("Ana received initial message") {
            let texts = await ana.texts(in: knownConversation)
            return texts.contains("Hello Ana")
        }

        let pushSecret = try PushSecret.ensure(in: anaSecrets)
        let knownConvID = try #require(ID16(uuidString: knownConversation))
        let knownThread = PushRef.ref(pushSecret: pushSecret, conversation: knownConvID)
        let unknownThread = PushRef.ref(pushSecret: pushSecret, conversation: ID16.random())

        await phaseServer.fail("/v1/bundles", times: 1000)
        await ana.engine.setActive(false)
        let queuedOutbox = await ana.send("Existing due outbox item", in: knownConversation)
        #expect(!queuedOutbox.isEmpty)
        let anaStoreOpt = await ana.engine.store
        let anaStore = try #require(anaStoreOpt)
        try await anaStore.write { db in
            try db.execute(sql: "UPDATE outbox SET next_attempt_at = 0 WHERE kind = 0")
        }
        let dueBefore = try await anaStore.read { db in
            try db.int("SELECT count(*) FROM outbox WHERE kind = 0 AND state IN (1, 2)") ?? 0
        }
        #expect(dueBefore == 1)

        // An unreadable `signouts.json` defers Sign Out, which writes the marker.
        let signOutsURL = anaDir.appending(path: PendingSignOuts.fileName)
        FileRead.FaultSeam.fail(signOutsURL)
        try await within("Ana defers Sign Out with matching marker") {
            try await ana.engine.signOut()
        }
        try await ana.engine.closeForTest()
        await ana.engine.closeStore()
        await ana.probe.stop()

        // No faults, so an unguarded reply, send or fetch would reach the server.
        FileRead.FaultSeam.clear(signOutsURL)
        await phaseServer.fail("/v1/bundles", times: 0)

        let benSentWhileClosed = await ben.send("Queued while signing out", in: knownConversation)
        #expect(!benSentWhileClosed.isEmpty)
        try await eventually("Ben's message queued on server for Ana") {
            let queued = await phaseServer.queuedEnvelopes("ana")
            return queued > 0
        }

        try await ben.engine.closeForTest()
        await ben.probe.stop()

        let anaRequestsBefore = await phaseServer.requests(forAccount: "ana")
        let totalBefore = await phaseServer.requests.count
        let bundlesBefore = await phaseServer.acceptedBundles
        let queueFetchesBefore = await phaseServer.count("GET /v1/queue")
        let queueAcksBefore = await phaseServer.count("POST /v1/queue")

        let relaunched = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: anaSecrets,
            directory: anaDir, cloud: anaCloud, keyWait: 0.1
        )
        await relaunched.engine.boot()

        let directOutcome = await relaunched.engine.replyFromNotification(
            "Direct reply while quarantined",
            conversationID: knownConversation,
            pushThread: knownThread,
            originAccount: anaIDString,
            within: 1.0
        )
        let genericOutcome = await relaunched.engine.replyFromNotification(
            "Generic reply while quarantined",
            conversationID: nil,
            pushThread: unknownThread,
            originAccount: anaIDString,
            within: 1.0
        )
        let lookedUp = await relaunched.engine.conversationID(forPushThread: unknownThread)
        let drained = await relaunched.engine.drainQueue()
        let sentDue = await relaunched.engine.sendDueNow(within: 1.0)

        #expect(directOutcome == .stale)
        #expect(genericOutcome == .stale)
        #expect(lookedUp == nil)
        #expect(drained == false)
        #expect(sentDue == false)

        let anaRequestsAfter = await phaseServer.requests(forAccount: "ana")
        let allRequestsAfter = await phaseServer.requests
        let bundlesAfter = await phaseServer.acceptedBundles
        let queueFetchesAfter = await phaseServer.count("GET /v1/queue")
        let queueAcksAfter = await phaseServer.count("POST /v1/queue")
        let newAnaRequests = Array(anaRequestsAfter.dropFirst(anaRequestsBefore.count))
        let newAllRequests = Array(allRequestsAfter.dropFirst(totalBefore))
        #expect(
            newAnaRequests.isEmpty,
            "Ana's requests while quarantined: \(newAnaRequests); all new requests (\(newAllRequests.count), total \(totalBefore) -> \(allRequestsAfter.count)): \(newAllRequests)"
        )
        #expect(bundlesAfter == bundlesBefore)
        #expect(queueFetchesAfter == queueFetchesBefore)
        #expect(queueAcksAfter == queueAcksBefore)

        try await relaunched.engine.closeForTest()
        await relaunched.engine.closeStore()
        await relaunched.probe.stop()

        let verifyStore = try MessagesStore.open(directory: anaDir)
        defer { verifyStore.close() }
        let postState = try await verifyStore.read { db -> (outbox: Int64, drafts: Int64, waiting: Data?, replyMessages: Int64) in
            let outbox = try db.int("SELECT count(*) FROM outbox WHERE kind = 0 AND state IN (1, 2)") ?? 0
            let drafts = try db.int("SELECT count(*) FROM draft") ?? 0
            let waiting = try db.engineValue(MessagesEngine.waitingRepliesKey)
            let replyMessages = try db.int(
                "SELECT count(*) FROM message WHERE body IN (?, ?)",
                ["Direct reply while quarantined", "Generic reply while quarantined"]
            ) ?? 0
            return (outbox, drafts, waiting, replyMessages)
        }
        #expect(postState.outbox == 1)
        #expect(postState.drafts == 0)
        #expect(postState.waiting == nil)
        #expect(postState.replyMessages == 0)
    }

    /// An older build's marker is the single byte 1 and names no owner: it is removed with no other
    /// action. A marker that cannot be read stays unreadable.
    @Test(.timeLimit(.minutes(2)))
    func legacyOneByteSignOutMarkerCannotPermanentlyBlockAccount() async throws {
        defer {
            FileRead.FaultSeam.clearAll()
            SecretRead.FaultSeam.clearAll()
        }

        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "plain-r15-4-legacy-marker-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let initial = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await initial.signUp(name: "ana", handle: "ana")
        let accountAString = await initial.accountID
        let tokenRaw = try #require(try secrets.read(.session))
        try await initial.engine.closeForTest()
        await initial.engine.closeStore()
        await initial.probe.stop()

        let intentURL = directory.appending(path: "pending-signout-intent")
        let sessionURL = directory.appending(path: "session.json")
        let storeURL = directory.appending(path: "messages.sqlite")

        try Data([1]).write(to: intentURL, options: [.atomic])
        FileRead.FaultSeam.fail(intentURL)
        let ioFaulted = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        await ioFaulted.engine.boot()
        let unreadableWhileFaulted = await ioFaulted.engine.pendingSignOutIntentUnreadable
        let stateWhileFaulted = await ioFaulted.engine.accountState
        #expect(unreadableWhileFaulted == true)
        #expect(stateWhileFaulted == .loading)
        #expect(FileManager.default.fileExists(atPath: intentURL.path))

        FileRead.FaultSeam.clear(intentURL)
        await ioFaulted.engine.setActive(true)
        try await eventually("Ana recovers after I/O fault clears on legacy marker") {
            let state = await ioFaulted.probe.account
            let conn = await ioFaulted.probe.connection
            return state.isReady && conn == .connected
        }
        let unreadableAfterIO = await ioFaulted.engine.pendingSignOutIntentUnreadable
        let signOutsAfterIO = await phaseServer.exact("POST /v1/auth/sign-out")
        #expect(unreadableAfterIO == false)
        #expect(signOutsAfterIO == 0)
        #expect(!FileManager.default.fileExists(atPath: intentURL.path))
        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(FileManager.default.fileExists(atPath: storeURL.path))
        try await ioFaulted.engine.closeForTest()
        await ioFaulted.engine.closeStore()
        await ioFaulted.probe.stop()

        try Data([1]).write(to: intentURL, options: [.atomic])
        let booted = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        await booted.engine.boot()
        await booted.engine.setActive(true)
        try await eventually("Ana reaches ready and connected with legacy marker removed") {
            let state = await booted.probe.account
            let conn = await booted.probe.connection
            return state.isReady && conn == .connected
        }
        let finalState = await booted.engine.accountState
        let finalSession = await booted.engine.session
        let finalStore = await booted.engine.store
        let finalIntent = await booted.engine.cachedPendingSignOutIntent
        let finalUnreadable = await booted.engine.pendingSignOutIntentUnreadable
        let finalSignOuts = await phaseServer.exact("POST /v1/auth/sign-out")

        #expect(finalState.isReady)
        #expect(finalSession?.accountID == accountAString)
        #expect(finalStore != nil)
        #expect(finalIntent == nil)
        #expect(finalUnreadable == false)
        #expect(finalSignOuts == 0)
        #expect(!FileManager.default.fileExists(atPath: intentURL.path))
        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(FileManager.default.fileExists(atPath: storeURL.path))
        #expect(try secrets.read(.session) == tokenRaw)

        try await booted.engine.closeForTest()
        await booted.probe.stop()
    }

    /// Sign Out cannot tell whose session it is, so it throws, remembers nothing and leaves the
    /// account as it is.
    @Test(.timeLimit(.minutes(2)))
    func signOutWithUnreadableOwnerFailsVisiblyAndTouchesNothing() async throws {
        enum OwnerFaultCase: String, CaseIterable {
            case sessionFileOnly
            case legacySessionItemOnly
            case both
        }

        for faultCase in OwnerFaultCase.allCases {
            let secrets = InMemorySecretStore()
            defer {
                FileRead.FaultSeam.clearAll()
                SecretRead.FaultSeam.clearAll()
                secrets.refusesRead = nil
            }

            let phaseServer = FakeServer()
            let directory = FileManager.default.temporaryDirectory
                .appending(path: "plain-r16-a-\(faultCase.rawValue)-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }

            let cloud = InMemorySecretStore()
            let initial = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                directory: directory, cloud: cloud, keyWait: 0.1
            )
            try await initial.signUp(name: "ana", handle: "ana")
            let tokenARaw = try #require(try secrets.read(.session))
            let deviceKeyARaw = try #require(try secrets.read(.deviceKey))
            try await initial.engine.closeForTest()
            await initial.engine.closeStore()
            await initial.probe.stop()

            let sessionURL = directory.appending(path: "session.json")
            let storeURL = directory.appending(path: "messages.sqlite")
            let intentURL = directory.appending(path: "pending-signout-intent")

            if faultCase == .legacySessionItemOnly || faultCase == .both {
                var stored = try JSONDecoder().decode(StoredSession.self, from: Data(contentsOf: sessionURL))
                stored.tokenID = nil
                try JSONEncoder().encode(stored).write(to: sessionURL, options: [.atomic])
            }
            let sessionBytesBefore = try Data(contentsOf: sessionURL)

            switch faultCase {
            case .sessionFileOnly:
                FileRead.FaultSeam.fail(sessionURL)
            case .legacySessionItemOnly:
                secrets.refusesRead = { $0 == .session }
            case .both:
                FileRead.FaultSeam.fail(sessionURL)
                secrets.refusesRead = { $0 == .session }
            }

            let restarted = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                directory: directory, cloud: cloud, keyWait: 0.1
            )
            await restarted.engine.boot()

            let signOutsBefore = await phaseServer.exact("POST /v1/auth/sign-out")
            do {
                try await within("signOut fails visibly with keychain error (\(faultCase.rawValue))") {
                    try await restarted.engine.signOut()
                }
                Issue.record("expected signOut() to throw MessagesError.server(code: \"keychain\") for \(faultCase.rawValue)")
            } catch let error as MessagesError {
                #expect(error == .server(code: "keychain"))
            } catch {
                Issue.record("unexpected error for \(faultCase.rawValue): \(error)")
            }

            let quarantinedAfter = await restarted.engine.signOutQuarantined
            let cachedIntentAfter = await restarted.engine.cachedPendingSignOutIntent
            let signOutsAfter = await phaseServer.exact("POST /v1/auth/sign-out")
            #expect(quarantinedAfter == false)
            #expect(cachedIntentAfter == nil)
            #expect(signOutsAfter == signOutsBefore)
            #expect(!FileManager.default.fileExists(atPath: intentURL.path))
            #expect(FileManager.default.fileExists(atPath: sessionURL.path))
            #expect(try Data(contentsOf: sessionURL) == sessionBytesBefore)
            #expect(FileManager.default.fileExists(atPath: storeURL.path))

            let savedRefuses = secrets.refusesRead
            secrets.refusesRead = nil
            #expect(try secrets.read(.session) == tokenARaw)
            #expect(try secrets.read(.deviceKey) == deviceKeyARaw)
            #expect(try secrets.signOutTokenIDs().isEmpty)
            secrets.refusesRead = savedRefuses

            if faultCase == .both {
                let benDir = FileManager.default.temporaryDirectory
                    .appending(path: "plain-r16-a-ben-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: benDir) }

                let benSecrets = InMemorySecretStore()
                let benCloud = InMemorySecretStore()
                let ben = await TestDevice.make(
                    transport: phaseServer, baseURL: Self.base, secret: "x", secrets: benSecrets,
                    directory: benDir, cloud: benCloud, keyWait: 0.1
                )
                try await ben.signUp(name: "ben", handle: "ben")
                let accountBString = await ben.accountID
                let accountB = try #require(ID16(uuidString: accountBString))
                let benTokenRaw = try #require(try benSecrets.read(.session))
                let benTokenEncoded = Base64URL.encode(benTokenRaw)
                let benDeviceKeyRaw = try #require(try benSecrets.read(.deviceKey))
                let benAccountKey = try #require(try benCloud.accountKey(accountB))
                try await ben.engine.closeForTest()
                await ben.engine.closeStore()
                await ben.probe.stop()

                for name in ["session.json", "messages.sqlite", "messages.sqlite-wal", "messages.sqlite-shm"] {
                    try? FileManager.default.removeItem(at: directory.appending(path: name))
                    let src = benDir.appending(path: name)
                    if FileManager.default.fileExists(atPath: src.path) {
                        try FileManager.default.copyItem(at: src, to: directory.appending(path: name))
                    }
                }
                secrets.refusesRead = nil
                try secrets.write(.session, benTokenRaw)
                try secrets.write(.deviceKey, benDeviceKeyRaw)
                try cloud.store(benAccountKey, account: accountB)
                FileRead.FaultSeam.clear(sessionURL)

                await restarted.engine.setActive(true)
                try await eventually("account B is ready and connected after recovery") {
                    let state = await restarted.probe.account
                    let conn = await restarted.probe.connection
                    return state.isReady && conn == .connected
                }

                let finalState = await restarted.engine.accountState
                let finalSession = await restarted.engine.session
                let finalIntent = await restarted.engine.cachedPendingSignOutIntent
                let finalQuarantined = await restarted.engine.signOutQuarantined
                let finalSignOuts = await phaseServer.exact("POST /v1/auth/sign-out")
                let signOutTokens = await phaseServer.signOutTokens
                #expect(finalState.isReady)
                #expect(finalSession?.accountID == accountBString)
                #expect(finalIntent == nil)
                #expect(finalQuarantined == false)
                #expect(finalSignOuts == signOutsBefore)
                #expect(!signOutTokens.contains(benTokenEncoded))
                #expect(!FileManager.default.fileExists(atPath: intentURL.path))
                #expect(FileManager.default.fileExists(atPath: sessionURL.path))
                #expect(FileManager.default.fileExists(atPath: storeURL.path))
                #expect(try secrets.read(.session) == benTokenRaw)
            }

            try await restarted.engine.closeForTest()
            await restarted.probe.stop()
        }
    }

    /// Both preflight reads pass, and the gated `lifecycleState()` read fails.
    @Test(.timeLimit(.minutes(2)))
    func explicitSignOutDefersWhenGatedInventoryReadFailsAfterSuccessfulPreflights() async throws {
        enum FaultKind: String, CaseIterable {
            case pendingList
            case pendingItems
        }

        final class ListingCounter: Sendable {
            private let count = Mutex(0)
            func next() -> Int {
                count.withLock { value in
                    value += 1
                    return value
                }
            }
            var value: Int { count.withLock { $0 } }
        }

        for faultKind in FaultKind.allCases {
            let secrets = InMemorySecretStore()
            defer {
                FileRead.FaultSeam.clearAll()
                SecretRead.FaultSeam.clearAll()
                secrets.refusesSignOutListing = nil
            }

            let phaseServer = FakeServer()
            let directory = FileManager.default.temporaryDirectory
                .appending(path: "plain-r15-6-gated-inv-\(faultKind.rawValue)-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }

            let cloud = InMemorySecretStore()
            let initial = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                directory: directory, cloud: cloud, keyWait: 0.1
            )
            try await initial.signUp(name: "ana", handle: "ana")
            let accountAString = await initial.accountID
            let accountA = try #require(ID16(uuidString: accountAString))
            let tokenRaw = try #require(try secrets.read(.session))
            let tokenID = try #require(AccountLifecycle.tokenID(of: tokenRaw))
            let expectedOwner = MessagesEngine.PendingSignOutIntent(accountID: accountA.uuidString, tokenID: tokenID.hex)
            try await initial.engine.closeForTest()
            await initial.engine.closeStore()
            await initial.probe.stop()

            let signOutsURL = directory.appending(path: PendingSignOuts.fileName)
            let sessionURL = directory.appending(path: "session.json")
            let storeURL = directory.appending(path: "messages.sqlite")
            let intentURL = directory.appending(path: "pending-signout-intent")

            let restarted = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                directory: directory, cloud: cloud, keyWait: 0.1
            )
            await restarted.engine.boot()
            try await eventually("clean boot reaches ready (\(faultKind.rawValue))") {
                let engineState = await restarted.engine.accountState
                let probeState = await restarted.probe.account
                return engineState.isReady && probeState.isReady
            }
            let unreadableBefore = await restarted.engine.pendingSignOutsUnreadable
            #expect(unreadableBefore == false)

            let signOutsBefore = await phaseServer.exact("POST /v1/auth/sign-out")
            let listingCounter = ListingCounter()

            // Reads 1 and 2 are the preflights; read 3 is inside `lifecycleState()`.
            switch faultKind {
            case .pendingList:
                FileRead.FaultSeam.failAfter(signOutsURL, skip: 2, count: 1)
            case .pendingItems:
                secrets.refusesSignOutListing = {
                    let call = listingCounter.next()
                    return call >= 3
                }
            }

            try await within("explicit signOut defers on gated snapshot read failure (\(faultKind.rawValue))") {
                try await restarted.engine.signOut()
            }

            switch faultKind {
            case .pendingList:
                if case .absent = FileRead.bytes(at: signOutsURL) {
                } else {
                    Issue.record("expected 3rd signouts.json read to consume the 1-shot fault")
                }
            case .pendingItems:
                #expect(listingCounter.value >= 3)
                secrets.refusesSignOutListing = nil
            }

            let stateWhileDeferred = await restarted.engine.accountState
            let unreadableWhileDeferred = await restarted.engine.pendingSignOutsUnreadable
            let intentWhileDeferred = await restarted.engine.cachedPendingSignOutIntent
            let quarantinedWhileDeferred = await restarted.engine.signOutQuarantined
            let signOutsWhileDeferred = await phaseServer.exact("POST /v1/auth/sign-out")

            #expect(stateWhileDeferred == .loading)
            #expect(unreadableWhileDeferred == true)
            #expect(intentWhileDeferred == expectedOwner)
            #expect(quarantinedWhileDeferred == true)
            try await eventually("probe shows loading while deferred (\(faultKind.rawValue))") {
                let state = await restarted.probe.account
                return state == .loading
            }
            #expect(FileManager.default.fileExists(atPath: intentURL.path))
            #expect(FileManager.default.fileExists(atPath: sessionURL.path))
            #expect(FileManager.default.fileExists(atPath: storeURL.path))
            #expect(try secrets.read(.session) == tokenRaw)
            #expect(try secrets.signOutTokenIDs().isEmpty)
            #expect(signOutsWhileDeferred == signOutsBefore)

            FileRead.FaultSeam.clear(signOutsURL)
            secrets.refusesSignOutListing = nil
            await restarted.engine.setActive(true)
            try await eventually("deferred Sign Out completes (\(faultKind.rawValue))") {
                let engineState = await restarted.engine.accountState
                let probeState = await restarted.probe.account
                return engineState == .signedOut && probeState == .signedOut
            }
            let leaving = await restarted.engine.leavingTask
            await leaving?.value
            let signOutTask = await restarted.engine.signOutTask
            await signOutTask?.value

            let signOutsAfter = await phaseServer.exact("POST /v1/auth/sign-out")
            #expect(signOutsAfter - signOutsBefore == 1)
            #expect(!FileManager.default.fileExists(atPath: intentURL.path))
            #expect(!FileManager.default.fileExists(atPath: sessionURL.path))
            #expect(!FileManager.default.fileExists(atPath: storeURL.path))

            try await restarted.engine.closeForTest()
            await restarted.probe.stop()
        }
    }

    /// Counts outside the bound are read as 0, so they never drop a row early.
    @Test(.timeLimit(.minutes(2)))
    func invalidPersistedSealCountsCannotCrashOrPrematurelyDropHistory() async throws {
        defer {
            FileRead.FaultSeam.clearAll()
            SecretRead.FaultSeam.clearAll()
            MessagesEngine.droppedHistoryRowLog = nil
            MessagesEngine.historyRecordSealerOverride = nil
        }

        final class DroppedLogCapture: Sendable {
            private let lines = Mutex<[String]>([])
            func append(_ line: String) { lines.withLock { $0.append(line) } }
            func snapshot() -> [String] { lines.withLock { $0 } }
        }

        let maxAttempts = FixedChoices.unsendableHistoryRowSealAttempts
        #expect(maxAttempts == 3)

        let sampleJSON = Data(
            """
            {
                "accountID": "00000000-0000-0000-0000-000000000001",
                "tokenID": "00000000000000000000000000000001",
                "sealFailures": {
                    "max": \(Int.max),
                    "neg": -5,
                    "over": \(maxAttempts + 1),
                    "ok": 2
                }
            }
            """.utf8
        )
        let decodedSample = try JSONDecoder().decode(MessagesEngine.PendingSignOutIntent.self, from: sampleJSON)
        #expect(decodedSample.sealFailures["max"] == 0)
        #expect(decodedSample.sealFailures["neg"] == 0)
        #expect(decodedSample.sealFailures["over"] == 0)
        #expect(decodedSample.sealFailures["ok"] == 2)

        for invalidCount in [Int.max, -7, maxAttempts + 5] {
            let capturedLogs = DroppedLogCapture()
            MessagesEngine.droppedHistoryRowLog = { line in capturedLogs.append(line) }
            defer {
                MessagesEngine.droppedHistoryRowLog = nil
                MessagesEngine.historyRecordSealerOverride = nil
            }

            let phaseServer = FakeServer()
            let directory = FileManager.default.temporaryDirectory
                .appending(path: "plain-r15-7-seal-count-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }

            let secrets = InMemorySecretStore()
            let cloud = InMemorySecretStore()
            let initial = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                directory: directory, cloud: cloud, keyWait: 0.1
            )
            try await initial.signUp(name: "ana", handle: "ana")
            let accountAString = await initial.accountID
            let accountA = try #require(ID16(uuidString: accountAString))
            let tokenRaw = try #require(try secrets.read(.session))
            let tokenID = try #require(AccountLifecycle.tokenID(of: tokenRaw))
            let keysOpt = await initial.engine.accountDataKeys()
            let keys = try #require(keysOpt)
            let storeOpt = await initial.engine.store
            let store = try #require(storeOpt)

            await phaseServer.fail("/v1/history", times: 1000)

            let record = HistoryRecord.snapshot(.init(
                conversation: ID16.random(),
                seq: 1,
                at: 1_750_000_000_000,
                author: accountA,
                client: ID16.random(),
                json: Data(#"{"text":"DO_NOT_CRASH_OR_DROP_EARLY"}"#.utf8)
            ))
            let recordPlain = try record.plaintext()
            let recordID = keys.recordID(of: record)
            let recordIDHex = Hex.encode(recordID)

            try await store.write { db in
                try db.execute(
                    sql: "INSERT INTO history_out (record_id, record, created_at) VALUES (?, ?, 1)",
                    arguments: [recordID, recordPlain]
                )
            }

            try await initial.engine.closeForTest()
            await initial.engine.closeStore()
            await initial.probe.stop()

            let intentURL = directory.appending(path: "pending-signout-intent")
            let sessionURL = directory.appending(path: "session.json")
            let storeURL = directory.appending(path: "messages.sqlite")
            let rawMarkerJSON = Data(
                """
                {"accountID":"\(accountA.uuidString)","tokenID":"\(tokenID.hex)","sealFailures":{"\(recordIDHex)":\(invalidCount)}}
                """.utf8
            )
            try rawMarkerJSON.write(to: intentURL, options: [.atomic])

            MessagesEngine.historyRecordSealerOverride = { candidate in
                if candidate == record {
                    throw CryptoKitError.underlyingCoreCryptoError(error: 1)
                }
                return try keys.sealRecord(candidate)
            }

            let relaunched = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                directory: directory, cloud: cloud, keyWait: 0.1
            )
            await relaunched.engine.boot()
            let intentAtBoot = await relaunched.engine.cachedPendingSignOutIntent
            #expect(intentAtBoot?.sealFailures[recordIDHex] == 0)

            await relaunched.engine.setActive(true)
            let state1 = await relaunched.engine.accountState
            let intent1 = await relaunched.engine.cachedPendingSignOutIntent
            let signOuts1 = await phaseServer.exact("POST /v1/auth/sign-out")
            #expect(state1 == .loading)
            #expect(intent1?.sealFailures[recordIDHex] == 1)
            #expect(signOuts1 == 0)
            #expect(capturedLogs.snapshot().isEmpty)
            #expect(FileManager.default.fileExists(atPath: sessionURL.path))
            #expect(FileManager.default.fileExists(atPath: storeURL.path))

            let store1Opt = await relaunched.engine.store
            let store1 = try #require(store1Opt)
            let rows1 = try await store1.read { db in
                try Row.fetchAll(db, sql: "SELECT record_id FROM history_out")
                    .map { $0["record_id"] as Data }
            }
            #expect(rows1 == [recordID])

            await relaunched.engine.setActive(true)
            let state2 = await relaunched.engine.accountState
            let intent2 = await relaunched.engine.cachedPendingSignOutIntent
            #expect(state2 == .loading)
            #expect(intent2?.sealFailures[recordIDHex] == 2)
            #expect(capturedLogs.snapshot().isEmpty)

            await relaunched.engine.setActive(true)
            try await eventually("Sign Out completes on attempt 3 after restarted count") {
                let engineState = await relaunched.engine.accountState
                let probeState = await relaunched.probe.account
                return engineState == .signedOut && probeState == .signedOut
            }
            let leaving = await relaunched.engine.leavingTask
            await leaving?.value
            let signOutTask = await relaunched.engine.signOutTask
            await signOutTask?.value

            let finalLogs = capturedLogs.snapshot()
            #expect(finalLogs.count == 1)
            #expect(finalLogs.first?.contains(recordIDHex) == true)
            #expect(finalLogs.first?.contains("DO_NOT_CRASH_OR_DROP_EARLY") == false)
            #expect(!FileManager.default.fileExists(atPath: intentURL.path))
            #expect(!FileManager.default.fileExists(atPath: sessionURL.path))
            #expect(!FileManager.default.fileExists(atPath: storeURL.path))

            try await relaunched.engine.closeForTest()
            await relaunched.probe.stop()
        }
    }

    /// A failure on activation 1 defers Sign Out and must not wedge activation 2, with no restart
    /// between.
    @Test(.timeLimit(.minutes(2)))
    func pendingSignOutRetriesTransientStoreAndDeviceKeyFailuresOnNextActivation() async throws {
        enum RetryFaultKind: String, CaseIterable {
            case storeOpen
            case deviceKey
        }

        for faultKind in RetryFaultKind.allCases {
            let secrets = InMemorySecretStore()
            defer {
                FileRead.FaultSeam.clearAll()
                SecretRead.FaultSeam.clearAll()
                secrets.refusesRead = nil
            }

            let phaseServer = FakeServer()
            let directory = FileManager.default.temporaryDirectory
                .appending(path: "plain-r16-b-\(faultKind.rawValue)-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }

            let cloud = InMemorySecretStore()
            let initial = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                directory: directory, cloud: cloud, keyWait: 0.1
            )
            try await initial.signUp(name: "ana", handle: "ana")
            let accountAString = await initial.accountID
            let accountA = try #require(ID16(uuidString: accountAString))
            let keysOpt = await initial.engine.accountDataKeys()
            let keys = try #require(keysOpt)
            let storeOpt = await initial.engine.store
            let store = try #require(storeOpt)
            try await initial.engine.closeForTest()

            let historyRecord = HistoryRecord.snapshot(.init(
                conversation: ID16.random(),
                seq: 1,
                at: 1_750_000_000_000,
                author: accountA,
                client: ID16.random(),
                json: Data(#"{"text":"PRESERVE_ME_ACROSS_RETRY_FAULT"}"#.utf8)
            ))
            let recordPlain = try historyRecord.plaintext()
            let recordID = keys.recordID(of: historyRecord)
            try await store.write { db in
                try MessagesEngine.keepSettings([.readReceipts(false)], in: db)
                try db.execute(
                    sql: "INSERT INTO history_out (record_id, record, created_at) VALUES (?, ?, 1)",
                    arguments: [recordID, recordPlain]
                )
            }

            let signOutsURL = directory.appending(path: PendingSignOuts.fileName)
            let sessionURL = directory.appending(path: "session.json")
            let storeURL = directory.appending(path: "messages.sqlite")
            let intentURL = directory.appending(path: "pending-signout-intent")

            FileRead.FaultSeam.fail(signOutsURL)
            try await within("defer Sign Out before cold relaunch (\(faultKind.rawValue))") {
                try await initial.engine.signOut()
            }
            let settingsPutsBefore = await phaseServer.exact("PUT /v1/account/settings")
            let historyPostsBefore = await phaseServer.exact("POST /v1/history/records")
            #expect(settingsPutsBefore == 0)
            #expect(historyPostsBefore == 0)
            #expect(FileManager.default.fileExists(atPath: intentURL.path))

            try await initial.engine.closeForTest()
            await initial.engine.closeStore()
            await initial.probe.stop()
            FileRead.FaultSeam.clear(signOutsURL)

            let relaunched = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
                directory: directory, cloud: cloud, keyWait: 0.1
            )
            await relaunched.engine.boot()
            let quarantinedAtBoot = await relaunched.engine.signOutQuarantined
            let storeAtBoot = await relaunched.engine.store
            #expect(quarantinedAtBoot == true)
            #expect(storeAtBoot == nil)

            switch faultKind {
            case .storeOpen:
                await relaunched.engine.setStoreOpenFailuresRemaining(1)
            case .deviceKey:
                secrets.refusesRead = { $0 == .deviceKey }
            }

            await relaunched.engine.setActive(true)
            let state1 = await relaunched.engine.accountState
            let quarantined1 = await relaunched.engine.signOutQuarantined
            let store1 = await relaunched.engine.store
            let signOuts1 = await phaseServer.exact("POST /v1/auth/sign-out")
            #expect(state1 == .loading)
            #expect(quarantined1 == true)
            #expect(store1 == nil)
            #expect(signOuts1 == 0)
            #expect(FileManager.default.fileExists(atPath: intentURL.path))
            #expect(FileManager.default.fileExists(atPath: sessionURL.path))
            #expect(FileManager.default.fileExists(atPath: storeURL.path))
            switch faultKind {
            case .storeOpen:
                let flag = await relaunched.engine.storeOpenUnreadable
                #expect(flag == true)
            case .deviceKey:
                let flag = await relaunched.engine.deviceKeyUnreadable
                #expect(flag == true)
            }

            secrets.refusesRead = nil
            await relaunched.engine.setActive(true)
            try await eventually("activation 2 completes Sign Out (\(faultKind.rawValue))") {
                let engineState = await relaunched.engine.accountState
                let probeState = await relaunched.probe.account
                return engineState == .signedOut && probeState == .signedOut
            }
            let leaving = await relaunched.engine.leavingTask
            await leaving?.value
            let signOutTask = await relaunched.engine.signOutTask
            await signOutTask?.value

            let finalQuarantined = await relaunched.engine.signOutQuarantined
            let finalIntent = await relaunched.engine.cachedPendingSignOutIntent
            let finalStoreUnreadable = await relaunched.engine.storeOpenUnreadable
            let finalDeviceKeyUnreadable = await relaunched.engine.deviceKeyUnreadable
            let finalSignOuts = await phaseServer.exact("POST /v1/auth/sign-out")
            let historyByAccount = await phaseServer.history
            let uploadedHistory = historyByAccount["ana"] ?? []
            let settingsByAccount = await phaseServer.settings
            let uploadedSettings = settingsByAccount["ana"]

            #expect(finalQuarantined == false)
            #expect(finalIntent == nil)
            #expect(finalStoreUnreadable == false)
            #expect(finalDeviceKeyUnreadable == false)
            #expect(finalSignOuts == 1)
            #expect(!FileManager.default.fileExists(atPath: intentURL.path))
            #expect(!FileManager.default.fileExists(atPath: sessionURL.path))
            #expect(!FileManager.default.fileExists(atPath: storeURL.path))
            #expect(uploadedHistory.contains(where: { $0.id == recordID }))
            let settingsBlob = try #require(uploadedSettings?.blob)
            if case .plaintext(let json) = keys.openSettings(settingsBlob) {
                let dict = MessagesEngine.settingsJSON(json)
                #expect(dict["read_receipts"] as? Bool == false)
            } else {
                Issue.record("expected preserved settings record on server for \(faultKind.rawValue)")
            }

            try await relaunched.engine.closeForTest()
            await relaunched.probe.stop()
        }
    }

    /// `Messages/session` cannot be read or written and `trust.snapshot` stays on disk: extensions
    /// still refuse, and the invalidation is retried at launch and activation until every part
    /// succeeds.
    @Test(.timeLimit(.minutes(2)))
    func pendingSignOutFailsClosedWhenSharedSessionInvalidationFails() async throws {
        enum SharedFaultKind: String, CaseIterable {
            case readFailure
            case writeFailure
        }

        final class FetchCounter: Sendable {
            private let count = Mutex(0)
            func increment() { count.withLock { $0 += 1 } }
            var value: Int { count.withLock { $0 } }
        }

        #if os(iOS)
        func assertPresentedSignedOut(
            decision: NotificationDecision,
            userInfo: [AnyHashable: Any],
            files: MessagesSharedFiles
        ) async {
            let original = UNMutableNotificationContent()
            original.userInfo = userInfo
            original.title = "ben"
            original.subtitle = "2 new"
            original.body = "Readable push secret"
            original.sound = .default
            original.badge = NSNumber(value: 3)
            original.interruptionLevel = .active

            let pictureLoads = FetchCounter()
            let pictureLoader: NotificationPictureLoad.Load = { _ in
                pictureLoads.increment()
                return nil
            }
            let shown = await NotificationPresenter.content(
                for: decision,
                original: original,
                files: files,
                picture: pictureLoader,
                originAccount: nil,
                recheck: { _ in true }
            )
            #expect(shown.title.isEmpty)
            #expect(shown.subtitle.isEmpty)
            #expect(shown.body == NotificationChoices.genericBody)
            #expect(shown.sound == nil)
            #expect(shown.badge == NSNumber(value: 0))
            #expect(shown.interruptionLevel == .passive)
            #expect(!shown.body.contains("Readable push secret"))
            #expect(!shown.body.contains("Shared snapshot secret"))
            #expect(pictureLoads.value == 0)
        }
        #endif

        for faultKind in SharedFaultKind.allCases {
            let phaseServer = FakeServer()
            let anaDir = FileManager.default.temporaryDirectory
                .appending(path: "plain-r16-c-\(faultKind.rawValue)-\(UUID().uuidString)")
            let shared = ShareSnapshotTests.folder()
            defer {
                FileRead.FaultSeam.clearAll()
                SecretRead.FaultSeam.clearAll()
                try? FileManager.default.removeItem(at: anaDir)
                try? FileManager.default.removeItem(at: shared.root.deletingLastPathComponent())
            }

            let anaSecrets = InMemorySecretStore()
            let anaCloud = InMemorySecretStore()
            let benSecrets = InMemorySecretStore()
            let benCloud = InMemorySecretStore()

            let ana = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: anaSecrets,
                directory: anaDir, shared: shared, cloud: anaCloud, keyWait: 0.1
            )
            let ben = await TestDevice.make(
                transport: phaseServer, baseURL: Self.base, secret: "x", secrets: benSecrets,
                cloud: benCloud, keyWait: 0.1
            )
            try await ana.signUp(name: "ana", handle: "ana")
            try await ben.signUp(name: "ben", handle: "ben")
            await ana.engine.setActive(true)
            await ben.engine.setActive(true)
            try await eventually("Ana and Ben ready and connected (\(faultKind.rawValue))") {
                let aReady = await ana.probe.account.isReady
                let aConn = await ana.probe.connection
                let bReady = await ben.probe.account.isReady
                let bConn = await ben.probe.connection
                return aReady && aConn == .connected && bReady && bConn == .connected
            }

            let anaIDString = await ana.accountID
            let conversation = try await ben.engine.openConversation(withAccount: anaIDString)
            let sentID = await ben.send("Shared snapshot secret", in: conversation)
            #expect(!sentID.isEmpty)
            try await eventually("Ana received message and published trust snapshot (\(faultKind.rawValue))") {
                let texts = await ana.texts(in: conversation)
                let titles = ShareSnapshotTests.titles(shared, ana)
                return texts.contains("Shared snapshot secret") && titles == ["ben"]
            }

            let convID = try #require(ID16(uuidString: conversation))
            let anaOwnOpt = await ana.engine.own
            let anaOwn = try #require(anaOwnOpt)
            let benOwnOpt = await ben.engine.own
            let benOwn = try #require(benOwnOpt)
            let benDeviceKey = try #require(try benSecrets.deviceKey())

            let preSessionBytes = try Data(contentsOf: shared.session)
            let preSnapshotBytes = try Data(contentsOf: shared.trustSnapshot)
            let preSession = try #require(MessagesSessionFile.read(shared.session))
            let anaTokenRaw = try #require(try anaSecrets.read(.session))
            #expect(preSession.signedIn == true)
            let preSnapshot = try #require(shared.snapshot(secrets: anaSecrets, session: preSession))
            let convSnapshot = try #require(preSnapshot.conversation(convID))

            let shareEnv = ShareSendTests.environment(shared, api: Self.base)
            let shareSession = ShareSession(
                environment: shareEnv, secrets: anaSecrets.view(as: .appExtension),
                transport: phaseServer, clientHeader: ShareSendTests.sheet
            )
            let preShareState = shareSession.state()
            let benTarget: ShareTarget
            if case .ready(let targets) = preShareState, let found = targets.first(where: { $0.title == "ben" }) {
                benTarget = found
            } else {
                Issue.record("expected Ben in Share targets before Sign Out, got \(preShareState)")
                return
            }

            let pushSecret = try PushSecret.ensure(in: anaSecrets)
            let pushPrekey = PrekeyPrivate()
            try anaSecrets.store(pushPrekey)
            let nowMs: UInt64 = 1_796_342_400_000
            let pushClientID = Identifiers.makeClientID(nowMs: nowMs)
            let pushBody = Data(#"{"t":"text","text":"Readable push secret","mentions":[]}"#.utf8)
            let pushHeader = EnvelopeHeader(
                envelopeClass: .message, notify: .normal, conversationID: convID,
                membershipVersion: convSnapshot.membershipVersion, membershipHash: convSnapshot.membershipHash,
                senderAccount: benOwn.account, senderDevice: benOwn.device,
                recipientAccount: anaOwn.account, recipientDevice: anaOwn.device,
                prekeyID: pushPrekey.prekeyID, clientID: pushClientID, senderTs: nowMs,
                reply: nil, bodyLen: UInt32(pushBody.count), bodyHash: Crypto.sha256(pushBody)
            )
            let sealedPush = try Envelope.seal(
                header: pushHeader, body: pushBody, deviceKey: benDeviceKey, recipientPrekey: pushPrekey.publicKey
            )
            let rowJSON = #"{"kind":"envelope","q":99,"seq":42,"at":1,"conversation_id":""# + convID.uuidString
                + #"","sender_account":""# + benOwn.account.uuidString
                + #"","sender_device":""# + benOwn.device.uuidString
                + #"","client_id":""# + pushClientID.uuidString
                + #"","class":"message","notify":"normal","retract_seq":null,"prekey_id":""# + Base64URL.encode(pushPrekey.prekeyID.bytes)
                + #"","enc":""# + Base64URL.encode(sealedPush.enc.raw)
                + #"","ct":""# + Base64URL.encode(sealedPush.ct) + #""}"#
            let pushRow = try Wire.decode(Wire.EnvelopeRow.self, from: Data(rowJSON.utf8))
            let pushRef = PushRef.ref(pushSecret: pushSecret, conversation: convID)
            let fetchPushInfo: [AnyHashable: Any] = [
                "aps": ["alert": ["loc-key": "NEW_MESSAGE"], "mutable-content": 1],
                "p": ["k": "m", "r": pushRef, "s": 42, "rs": 41, "n": 1, "w": 0, "f": 99],
            ]
            let inlinePushInfo: [AnyHashable: Any] = [
                "aps": ["alert": ["loc-key": "NEW_MESSAGE"], "mutable-content": 1],
                "p": [
                    "k": "m", "r": pushRef, "s": 42, "rs": 41, "n": 1, "w": 0,
                    "e": Base64URL.encode(pushPrekey.prekeyID.bytes + sealedPush.enc.raw + sealedPush.ct),
                ],
            ]

            let preFetchCounter = FetchCounter()
            let preProcessor = NotificationProcessor(
                secrets: anaSecrets.view(as: .appExtension), files: shared,
                fetch: { q in
                    preFetchCounter.increment()
                    return q == 99 ? pushRow : nil
                },
                nowMs: { nowMs }
            )
            let preDecision = await preProcessor.decide(
                userInfo: fetchPushInfo, presentation: PushPresentation(sound: true, passive: false)
            )
            if case .show(let plan) = preDecision {
                #expect(plan.body == "Readable push secret")
            } else {
                Issue.record("expected readable notification before Sign Out, got \(preDecision)")
            }
            #expect(preFetchCounter.value == 1)

            // The snapshot's removal fails too, so a valid one stays on disk.
            let signOutsURL = anaDir.appending(path: PendingSignOuts.fileName)
            FileRead.FaultSeam.fail(signOutsURL)
            FileRead.FaultSeam.fail(shared.trustSnapshot)
            switch faultKind {
            case .readFailure:
                FileRead.FaultSeam.fail(shared.session)
            case .writeFailure:
                await ana.engine.setSessionFileWriteFails(true)
            }

            try await within("Ana remembers Sign Out while shared invalidation fails (\(faultKind.rawValue))") {
                try await ana.engine.signOut()
            }

            let quarantinedAfterDefer = await ana.engine.signOutQuarantined
            let obligationAfterDefer = await ana.engine.sharedSignOutInvalidation
            #expect(quarantinedAfterDefer == true)
            #expect(obligationAfterDefer != nil)
            #expect(FileManager.default.fileExists(atPath: shared.trustSnapshot.path))
            #expect(FileManager.default.fileExists(atPath: shared.signOutMark.path))
            #expect(!FileManager.default.fileExists(atPath: shared.sessionEndMark.path))
            if case .present(let mark) = MessagesSignOutMark.readThreeWay(shared.signOutMark) {
                #expect(mark.applies(to: preSession, token: anaTokenRaw))
                #expect(!mark.applies(to: preSession, token: Data(repeating: 9, count: 32)))
            } else {
                Issue.record("expected MessagesSignOutMark for \(faultKind.rawValue)")
            }
            #expect(try Data(contentsOf: shared.session) == preSessionBytes)

            let requestsBefore = await phaseServer.requests.count
            let bundlesBefore = await phaseServer.acceptedBundles
            let blockedFetchCounter = FetchCounter()
            let blockedProcessor = NotificationProcessor(
                secrets: anaSecrets.view(as: .appExtension), files: shared,
                fetch: { q in
                    blockedFetchCounter.increment()
                    return q == 99 ? pushRow : nil
                },
                nowMs: { nowMs }
            )
            let fetchDecision = await blockedProcessor.decide(
                userInfo: fetchPushInfo, presentation: PushPresentation(sound: true, passive: false)
            )
            let inlineDecision = await blockedProcessor.decide(
                userInfo: inlinePushInfo, presentation: PushPresentation(sound: true, passive: false)
            )
            #expect(blockedFetchCounter.value == 0)
            #expect(fetchDecision == .signedOut)
            #expect(inlineDecision == .signedOut)
            #expect(blockedProcessor.isSessionSignedOut == true)
            #if os(iOS)
            await assertPresentedSignedOut(decision: fetchDecision, userInfo: fetchPushInfo, files: shared)
            await assertPresentedSignedOut(decision: inlineDecision, userInfo: inlinePushInfo, files: shared)
            #endif

            let blockedShareState = shareSession.state()
            #expect(blockedShareState == .signedOut)
            let blockedShareResult = await shareSession.send(ShareSendTests.link, to: [benTarget])
            #expect(blockedShareResult.sent.isEmpty)
            switch faultKind {
            case .readFailure:
                #expect(blockedShareResult.failed.map(\.reason) == [.needsPlain])
            case .writeFailure:
                #expect(blockedShareResult.failed.map(\.reason) == [.signedOut])
            }
            #expect(HandoffStore(files: shared).waitingCount == 0)

            let requestsAfter = await phaseServer.requests.count
            let bundlesAfter = await phaseServer.acceptedBundles
            #expect(requestsAfter == requestsBefore)
            #expect(bundlesAfter == bundlesBefore)

            // Once `Messages/session` reads again, still signed in, only `Messages/sign-out` blocks
            // the extensions until Plain rewrites it.
            if faultKind == .readFailure {
                FileRead.FaultSeam.clear(shared.session)
                let readableSessionBeforeRetry = try #require(MessagesSessionFile.read(shared.session))
                #expect(readableSessionBeforeRetry.signedIn == true)
                let markFetchCounter = FetchCounter()
                let markProcessor = NotificationProcessor(
                    secrets: anaSecrets.view(as: .appExtension), files: shared,
                    fetch: { q in
                        markFetchCounter.increment()
                        return q == 99 ? pushRow : nil
                    },
                    nowMs: { nowMs }
                )
                let markFetchDecision = await markProcessor.decide(
                    userInfo: fetchPushInfo, presentation: PushPresentation(sound: true, passive: false)
                )
                let markInlineDecision = await markProcessor.decide(
                    userInfo: inlinePushInfo, presentation: PushPresentation(sound: true, passive: false)
                )
                #expect(markFetchCounter.value == 0)
                #expect(markFetchDecision == .signedOut)
                #expect(markInlineDecision == .signedOut)
                #expect(markProcessor.isSessionSignedOut == true)
                #if os(iOS)
                await assertPresentedSignedOut(decision: markFetchDecision, userInfo: fetchPushInfo, files: shared)
                await assertPresentedSignedOut(decision: markInlineDecision, userInfo: inlinePushInfo, files: shared)
                #endif
                #expect(shareSession.state() == .signedOut)
                let markShareResult = await shareSession.send(ShareSendTests.link, to: [benTarget])
                #expect(markShareResult.sent.isEmpty)
                #expect(markShareResult.failed.map(\.reason) == [.signedOut])
                #expect(HandoffStore(files: shared).waitingCount == 0)
                let requestsAfterMarkCheck = await phaseServer.requests.count
                let bundlesAfterMarkCheck = await phaseServer.acceptedBundles
                #expect(requestsAfterMarkCheck == requestsBefore)
                #expect(bundlesAfterMarkCheck == bundlesBefore)
                FileRead.FaultSeam.fail(shared.session)
            }

            FileRead.FaultSeam.clear(shared.session)
            FileRead.FaultSeam.clear(shared.trustSnapshot)
            await ana.engine.setSessionFileWriteFails(false)
            await ana.engine.setActive(true)

            let obligationAfterActivation = await ana.engine.sharedSignOutInvalidation
            let sessionAfterActivation = try #require(MessagesSessionFile.read(shared.session))
            #expect(obligationAfterActivation == nil)
            #expect(sessionAfterActivation.signedIn == false)
            #expect(!FileManager.default.fileExists(atPath: shared.signOutMark.path))
            #expect(!FileManager.default.fileExists(atPath: shared.sessionEndMark.path))
            #expect(!FileManager.default.fileExists(atPath: shared.trustSnapshot.path))

            try await ana.engine.closeForTest()
            await ana.engine.closeStore()
            await ana.probe.stop()

            // Launch must derive the obligation again from the remembered marker. The faults go in
            // before `boot()`.
            try preSessionBytes.write(to: shared.session, options: [.atomic])
            try preSnapshotBytes.write(to: shared.trustSnapshot, options: [.atomic])

            let relaunchStore: any SecretStore = SyncedSecretStore(local: anaSecrets, cloud: anaCloud)
            var relaunchConfig = MessagesEngineConfiguration(
                server: .dev, directory: anaDir, clientHeader: "ios/1/1", secrets: relaunchStore,
                transport: phaseServer, devAuthSecret: "x"
            )
            relaunchConfig.accountKeyWait = 0.1
            relaunchConfig.accountKeyPoll = 0.05
            relaunchConfig.enrollRetryDelay = nil
            relaunchConfig.historyUploadDelay = 0.02
            relaunchConfig.baseURL = Self.base
            relaunchConfig.shared = shared
            let relaunchedEngine = MessagesEngine(relaunchConfig)

            FileRead.FaultSeam.fail(shared.trustSnapshot)
            switch faultKind {
            case .readFailure:
                FileRead.FaultSeam.fail(shared.session)
            case .writeFailure:
                await relaunchedEngine.setSessionFileWriteFails(true)
            }
            await relaunchedEngine.boot()

            let obligationAtRelaunch = await relaunchedEngine.sharedSignOutInvalidation
            #expect(obligationAtRelaunch != nil)
            #expect(FileManager.default.fileExists(atPath: shared.signOutMark.path))
            if case .present(let relaunchMark) = MessagesSignOutMark.readThreeWay(shared.signOutMark) {
                if faultKind == .readFailure {
                    #expect(relaunchMark.generation == 0)
                }
                #expect(relaunchMark.applies(to: preSession, token: anaTokenRaw))
                #expect(!relaunchMark.applies(to: preSession, token: Data(repeating: 9, count: 32)))
            } else {
                Issue.record("expected MessagesSignOutMark at relaunch for \(faultKind.rawValue)")
            }

            let relaunchedProbe = Probe()
            await relaunchedProbe.attach(relaunchedEngine)

            FileRead.FaultSeam.clear(shared.session)
            FileRead.FaultSeam.clear(shared.trustSnapshot)
            FileRead.FaultSeam.clear(signOutsURL)
            await relaunchedEngine.setSessionFileWriteFails(false)
            await relaunchedEngine.setActive(true)
            try await eventually("relaunch recovery completes shared invalidation and Sign Out (\(faultKind.rawValue))") {
                let engineState = await relaunchedEngine.accountState
                let probeState = await relaunchedProbe.account
                return engineState == .signedOut && probeState == .signedOut
            }
            let leaving = await relaunchedEngine.leavingTask
            await leaving?.value
            let signOutTask = await relaunchedEngine.signOutTask
            await signOutTask?.value

            let finalObligation = await relaunchedEngine.sharedSignOutInvalidation
            let finalSharedSession = try #require(MessagesSessionFile.read(shared.session))
            #expect(finalObligation == nil)
            #expect(finalSharedSession.signedIn == false)
            #expect(!FileManager.default.fileExists(atPath: shared.signOutMark.path))
            #expect(!FileManager.default.fileExists(atPath: shared.sessionEndMark.path))
            #expect(!FileManager.default.fileExists(atPath: shared.trustSnapshot.path))

            try await relaunchedEngine.closeForTest()
            await relaunchedProbe.stop()
            try await ben.engine.closeForTest()
            await ben.probe.stop()
        }
    }

    /// The subscriber waits inside `commentsDeletingForSubscriber()` while a Sign Out is
    /// remembered: it checks the session again when it resumes.
    @Test(.timeLimit(.minutes(2)))
    func initialSubscriberSuspendedDuringSignOutNeverReceivesAccountMetadata() async throws {
        final class OneShotGate: Sendable {
            private struct State {
                var signaled = false
                var waiters: [CheckedContinuation<Void, Never>] = []
            }
            private let state = Mutex(State())
            func signal() {
                let pending = state.withLock { s -> [CheckedContinuation<Void, Never>] in
                    guard !s.signaled else { return [] }
                    s.signaled = true
                    let w = s.waiters
                    s.waiters = []
                    return w
                }
                for w in pending { w.resume() }
            }
            func wait() async {
                let already = state.withLock { $0.signaled }
                if already { return }
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    let resumeNow = state.withLock { s -> Bool in
                        if s.signaled { return true }
                        s.waiters.append(c)
                        return false
                    }
                    if resumeNow { c.resume() }
                }
            }
        }

        final class EventRecorder: Sendable {
            private let events = Mutex<[MessagesBackendEvent]>([])
            func append(_ event: MessagesBackendEvent) { events.withLock { $0.append(event) } }
            func snapshot() -> [MessagesBackendEvent] { events.withLock { $0 } }
        }

        defer {
            FileRead.FaultSeam.clearAll()
            SecretRead.FaultSeam.clearAll()
        }

        let phaseServer = FakeServer()
        let anaDir = FileManager.default.temporaryDirectory
            .appending(path: "plain-r16-d-subscriber-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: anaDir) }

        let anaSecrets = InMemorySecretStore()
        let anaCloud = InMemorySecretStore()
        let benSecrets = InMemorySecretStore()
        let benCloud = InMemorySecretStore()

        let initial = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: anaSecrets,
            directory: anaDir, cloud: anaCloud, keyWait: 0.1
        )
        let ben = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: benSecrets,
            cloud: benCloud, keyWait: 0.1
        )
        try await initial.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await initial.engine.setActive(true)
        await ben.engine.setActive(true)
        try await eventually("Ana and Ben connected") {
            let aReady = await initial.probe.account.isReady
            let aConn = await initial.probe.connection
            let bReady = await ben.probe.account.isReady
            let bConn = await ben.probe.connection
            return aReady && aConn == .connected && bReady && bConn == .connected
        }

        try await initial.engine.setProfile(MessagesProfile(name: "Ana Secret Name"))
        let anaIDString = await initial.accountID
        let conversation = try await ben.engine.openConversation(withAccount: anaIDString)
        let sentID = await ben.send("Private DM preview", in: conversation)
        #expect(!sentID.isEmpty)
        try await eventually("Ana has Ben's DM") {
            let texts = await initial.texts(in: conversation)
            return texts.contains("Private DM preview")
        }

        // So `commentsDeletingForSubscriber()` has something to read.
        let pendingCommentID = UUID()
        let initialStoreOpt = await initial.engine.store
        let initialStore = try #require(initialStoreOpt)
        try await initialStore.write { db in
            try db.execute(
                sql: "INSERT OR IGNORE INTO comment_retraction (comment_id, host, tapped_at) VALUES (?, 'example.com', 1)",
                arguments: [pendingCommentID.uuidString.lowercased()]
            )
        }

        try await initial.engine.closeForTest()
        await initial.engine.closeStore()
        await initial.probe.stop()
        try await ben.engine.closeForTest()
        await ben.probe.stop()

        // No `Probe`, so `commentsDeletingKnown` is still nil when the test's subscriber comes.
        let store: any SecretStore = SyncedSecretStore(local: anaSecrets, cloud: anaCloud)
        var config = MessagesEngineConfiguration(
            server: .dev, directory: anaDir, clientHeader: "ios/1/1", secrets: store,
            transport: phaseServer, devAuthSecret: "x"
        )
        config.accountKeyWait = 0.1
        config.accountKeyPoll = 0.05
        config.enrollRetryDelay = nil
        config.historyUploadDelay = 0.02
        config.baseURL = Self.base
        let engine = MessagesEngine(config)
        await engine.boot()
        let stateAtBoot = await engine.accountState
        #expect(stateAtBoot.isReady)

        let entered = OneShotGate()
        let release = OneShotGate()
        let fired = Flag()
        await engine.setCommentsDeletingAfterRead {
            guard !fired.isSet else { return }
            fired.set()
            entered.signal()
            await release.wait()
        }

        let recorder = EventRecorder()
        let stream = engine.events()
        let collector = Task {
            for await event in stream {
                recorder.append(event)
            }
        }
        defer { collector.cancel() }

        try await within("initial subscriber pauses inside commentsDeletingAfterRead") {
            await entered.wait()
        }

        let signOutsURL = anaDir.appending(path: PendingSignOuts.fileName)
        FileRead.FaultSeam.fail(signOutsURL)
        try await within("remember Sign Out while subscriber suspended") {
            try await engine.signOut()
        }
        let quarantined = await engine.signOutQuarantined
        #expect(quarantined == true)

        // Counted after the quarantine's own broadcast, so the wait below is for
        // `publishInitialState` alone.
        try await eventually("quarantine broadcast delivered before release") {
            let emitted = recorder.snapshot()
            return emitted.contains {
                if case .joinedKey(false) = $0 { return true }
                return false
            }
        }
        let joinedKeyFalseBeforeRelease = recorder.snapshot().filter {
            if case .joinedKey(false) = $0 { return true }
            return false
        }.count

        release.signal()
        try await eventually("publishInitialState finished its post-release quarantine snapshot") {
            let underWay = await engine.initialStatePublicationsUnderWay
            let count = recorder.snapshot().filter {
                if case .joinedKey(false) = $0 { return true }
                return false
            }.count
            return underWay == 0 && count > joinedKeyFalseBeforeRelease
        }
        collector.cancel()
        await collector.value

        let emitted = recorder.snapshot()
        #expect(!emitted.isEmpty)
        for event in emitted {
            switch event {
            case .account(let state):
                #expect(state == .loading)
            case .sessionAccountID(let id):
                #expect(id == nil)
            case .signInMethod(let method):
                #expect(method == nil)
            case .profile(let profile):
                #expect(profile.name.isEmpty)
                #expect(profile.photoJPEG == nil)
                #expect(profile.needsName == false)
            case .bannedRule(let rule):
                #expect(rule == nil)
            case .conversations(let list):
                #expect(list.isEmpty)
            case .requests(let list):
                #expect(list.isEmpty)
            case .friends(let list):
                #expect(list.isEmpty)
            case .blocked(let set):
                #expect(set.isEmpty)
            case .commentsDeleting(let ids):
                #expect(ids.isEmpty)
            case .photos(let dict):
                #expect(dict.isEmpty)
            case .photo(_, let file):
                #expect(file == nil)
            case .unsentCount(let count):
                #expect(count == 0)
            case .codeFingerprint(let fp):
                #expect(fp == nil)
            case .sessionEnd(let end):
                #expect(end == nil)
            case .joinedKey(let joined):
                #expect(joined == false)
            case .quickReactions(let row):
                #expect(row == .defaults)
            case .loss(let hasLoss):
                #expect(!hasLoss)
            case .connection(let conn):
                #expect(conn == .offline)
            case .setupStep(let step):
                #expect(step == .publishing)
            case .typing(_, let people):
                #expect(people.isEmpty)
            case .pendingJoins(let joins):
                #expect(joins.isEmpty)
            case .joinCode(let code):
                #expect(code == .idle)
            case .joinAvailability(let avail):
                #expect(avail == .none)
            case .setupProblem(let problem):
                #expect(problem == nil)
            case .messagesCommitted, .messagesChanged, .transfer, .load,
                 .commentDeleteRefused, .commentDeleteConfirmed,
                 .commentDeletesCancelled, .commentNameRemoved, .teamAnswer, .teamChatCleared:
                Issue.record("unexpected account-bearing event emitted while quarantined: \(event)")
            }
        }

        try await engine.closeForTest()
        await engine.closeStore()
    }

    /// A flush that outlived its deadline is released after the quarantine starts: requests are
    /// refused locally (`APIError.noLocalToken`) and the data stays until the foreground retry.
    @Test(.timeLimit(.minutes(2)))
    func expiredSignOutFlushCannotStartRequestsAfterQuarantine() async throws {
        defer {
            FileRead.FaultSeam.clearAll()
            SecretRead.FaultSeam.clearAll()
            MessagesEngine.historyRecordSealerOverride = nil
        }

        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "plain-r16-e-fence-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let initial = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1, signOutFlushWait: 0.25
        )
        try await initial.signUp(name: "ana", handle: "ana")
        let accountAString = await initial.accountID
        let accountA = try #require(ID16(uuidString: accountAString))
        let keysOpt = await initial.engine.accountDataKeys()
        let keys = try #require(keysOpt)
        let storeOpt = await initial.engine.store
        let store = try #require(storeOpt)
        try await initial.engine.closeForTest()

        // Seeded while the engine is idle, so `flushBeforeSignOut()` is what starts all three.
        let historyRecord = HistoryRecord.snapshot(.init(
            conversation: ID16.random(),
            seq: 1,
            at: 1_750_000_000_000,
            author: accountA,
            client: ID16.random(),
            json: Data(#"{"text":"FENCED_HISTORY_ROW"}"#.utf8)
        ))
        let recordPlain = try historyRecord.plaintext()
        let recordID = keys.recordID(of: historyRecord)
        try await store.write { db in
            try MessagesEngine.keepSettings([.readReceipts(false)], in: db)
            try db.execute(
                sql: "INSERT INTO history_out (record_id, record, created_at) VALUES (?, ?, 1)",
                arguments: [recordID, recordPlain]
            )
        }
        await initial.engine.closeStore()
        await initial.probe.stop()

        let sessionURL = directory.appending(path: "session.json")
        let storeURL = directory.appending(path: "messages.sqlite")
        let intentURL = directory.appending(path: "pending-signout-intent")
        var stored = try JSONDecoder().decode(StoredSession.self, from: Data(contentsOf: sessionURL))
        stored.profileName = "Ana Pending Profile"
        stored.profilePending = .saved
        try JSONEncoder().encode(stored).write(to: sessionURL, options: [.atomic])

        let device = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1, signOutFlushWait: 0.25
        )
        await device.engine.boot()
        let stateAtBoot = await device.engine.accountState
        #expect(stateAtBoot.isReady)

        // Held past the 0.25 s flush deadline, and leftovers fail, so Sign Out is remembered.
        await phaseServer.hold("GET /v1/account/settings")
        MessagesEngine.historyRecordSealerOverride = { candidate in
            if candidate == historyRecord {
                throw CryptoKitError.underlyingCoreCryptoError(error: 1)
            }
            return try keys.sealRecord(candidate)
        }

        do {
            try await within("signOut expires flush and defers on leftover collection") {
                try await device.engine.signOut()
            }
        } catch {
            await phaseServer.release("GET /v1/account/settings")
            throw error
        }

        let quarantined = await device.engine.signOutQuarantined
        let stateWhileQuarantined = await device.engine.accountState
        let waitingSettings = await phaseServer.waitingCount("GET /v1/account/settings")
        #expect(quarantined == true)
        #expect(stateWhileQuarantined == .loading)
        #expect(waitingSettings == 1)
        #expect(FileManager.default.fileExists(atPath: intentURL.path))

        let settingsPutsBefore = await phaseServer.exact("PUT /v1/account/settings")
        let historyPostsBefore = await phaseServer.exact("POST /v1/history/records")
        let profileGetsBefore = await phaseServer.exact("GET /v1/account/profile")
        let profilePutsBefore = await phaseServer.exact("PUT /v1/account/profile")

        await phaseServer.release("GET /v1/account/settings")
        let expiredFlush = await device.engine.signOutFlushTask
        let flushHandle = try #require(expiredFlush)
        try await within("expired flush task completes") {
            await flushHandle.value
        }
        try await eventually("expired flush unwinds cleanly") {
            await device.engine.loopsWorkEnded
        }

        let settingsPutsAfterRelease = await phaseServer.exact("PUT /v1/account/settings")
        let historyPostsAfterRelease = await phaseServer.exact("POST /v1/history/records")
        let profileGetsAfterRelease = await phaseServer.exact("GET /v1/account/profile")
        let profilePutsAfterRelease = await phaseServer.exact("PUT /v1/account/profile")
        #expect(settingsPutsAfterRelease == settingsPutsBefore)
        #expect(historyPostsAfterRelease == historyPostsBefore)
        #expect(profileGetsAfterRelease == profileGetsBefore)
        #expect(profilePutsAfterRelease == profilePutsBefore)

        let pendingSettingsAfterRelease = await device.engine.pendingSettings()
        let profilePendingAfterRelease = await device.engine.session?.profilePending
        let deviceStoreOpt = await device.engine.store
        let deviceStore = try #require(deviceStoreOpt)
        let historyRowsAfterRelease = try await deviceStore.read { db in
            try Row.fetchAll(db, sql: "SELECT record_id FROM history_out").map { $0["record_id"] as Data }
        }
        #expect(pendingSettingsAfterRelease.contains(.readReceipts(false)))
        #expect(profilePendingAfterRelease == .saved)
        #expect(historyRowsAfterRelease == [recordID])

        MessagesEngine.historyRecordSealerOverride = nil
        await device.engine.setActive(true)
        try await eventually("foreground retry completes Sign Out") {
            let engineState = await device.engine.accountState
            let probeState = await device.probe.account
            return engineState == .signedOut && probeState == .signedOut
        }
        let leaving = await device.engine.leavingTask
        await leaving?.value
        let signOutTask = await device.engine.signOutTask
        await signOutTask?.value

        let finalQuarantined = await device.engine.signOutQuarantined
        let finalSignOuts = await phaseServer.exact("POST /v1/auth/sign-out")
        let finalSettingsPuts = await phaseServer.exact("PUT /v1/account/settings")
        let finalHistoryPosts = await phaseServer.exact("POST /v1/history/records")
        let finalProfilePuts = await phaseServer.exact("PUT /v1/account/profile")
        #expect(finalQuarantined == false)
        #expect(finalSignOuts == 1)
        #expect(finalSettingsPuts > settingsPutsBefore)
        #expect(finalHistoryPosts > historyPostsBefore)
        #expect(finalProfilePuts > profilePutsBefore)
        #expect(!FileManager.default.fileExists(atPath: intentURL.path))
        #expect(!FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))

        try await device.engine.closeForTest()
        await device.probe.stop()
    }

    /// The Keychain token is unreadable and shared writes fail, so only `MessagesSignOutMark`,
    /// keyed by `session.json`'s `tokenID`, tells the extensions. Restoring the Keychain alone must
    /// not let them in.
    @Test(.timeLimit(.minutes(2)))
    func pendingSignOutWithUnreadableTokenAndFailedSharedWriteBlocksExtensions() async throws {
        final class FetchCounter: Sendable {
            private let count = Mutex(0)
            func increment() { count.withLock { $0 += 1 } }
            var value: Int { count.withLock { $0 } }
        }

        let phaseServer = FakeServer()
        let anaDir = FileManager.default.temporaryDirectory
            .appending(path: "plain-r17-1-tokenid-mark-\(UUID().uuidString)")
        let shared = ShareSnapshotTests.folder()
        let anaSecrets = InMemorySecretStore()
        let anaCloud = InMemorySecretStore()
        let benSecrets = InMemorySecretStore()
        let benCloud = InMemorySecretStore()
        defer {
            FileRead.FaultSeam.clearAll()
            SecretRead.FaultSeam.clearAll()
            anaSecrets.refusesRead = nil
            try? FileManager.default.removeItem(at: anaDir)
            try? FileManager.default.removeItem(at: shared.root.deletingLastPathComponent())
        }

        let ana = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: anaSecrets,
            directory: anaDir, shared: shared, cloud: anaCloud, keyWait: 0.1
        )
        let ben = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: benSecrets,
            cloud: benCloud, keyWait: 0.1
        )
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        try await eventually("Ana and Ben ready and connected") {
            let aReady = await ana.probe.account.isReady
            let aConn = await ana.probe.connection
            let bReady = await ben.probe.account.isReady
            let bConn = await ben.probe.connection
            return aReady && aConn == .connected && bReady && bConn == .connected
        }

        let anaIDString = await ana.accountID
        let conversation = try await ben.engine.openConversation(withAccount: anaIDString)
        let sentID = await ben.send("Token-ID mark secret", in: conversation)
        #expect(!sentID.isEmpty)
        try await eventually("Ana received message and published trust snapshot") {
            let texts = await ana.texts(in: conversation)
            let titles = ShareSnapshotTests.titles(shared, ana)
            return texts.contains("Token-ID mark secret") && titles == ["ben"]
        }

        let convID = try #require(ID16(uuidString: conversation))
        let anaOwnOpt = await ana.engine.own
        let anaOwn = try #require(anaOwnOpt)
        let benOwnOpt = await ben.engine.own
        let benOwn = try #require(benOwnOpt)
        let benDeviceKey = try #require(try benSecrets.deviceKey())

        let preSessionBytes = try Data(contentsOf: shared.session)
        let preSession = try #require(MessagesSessionFile.read(shared.session))
        let anaTokenRaw = try #require(try anaSecrets.read(.session))
        let anaTokenID = try #require(AccountLifecycle.tokenID(of: anaTokenRaw))
        #expect(preSession.signedIn == true)
        let preSnapshot = try #require(shared.snapshot(secrets: anaSecrets, session: preSession))
        let convSnapshot = try #require(preSnapshot.conversation(convID))

        let shareEnv = ShareSendTests.environment(shared, api: Self.base)
        let shareSession = ShareSession(
            environment: shareEnv, secrets: anaSecrets.view(as: .appExtension),
            transport: phaseServer, clientHeader: ShareSendTests.sheet
        )
        let preShareState = shareSession.state()
        let benTarget: ShareTarget
        if case .ready(let targets) = preShareState, let found = targets.first(where: { $0.title == "ben" }) {
            benTarget = found
        } else {
            Issue.record("expected Ben in Share targets before Sign Out, got \(preShareState)")
            return
        }

        let pushSecret = try PushSecret.ensure(in: anaSecrets)
        let pushPrekey = PrekeyPrivate()
        try anaSecrets.store(pushPrekey)
        let nowMs: UInt64 = 1_796_342_400_000
        let pushClientID = Identifiers.makeClientID(nowMs: nowMs)
        let pushBody = Data(#"{"t":"text","text":"Readable push secret","mentions":[]}"#.utf8)
        let pushHeader = EnvelopeHeader(
            envelopeClass: .message, notify: .normal, conversationID: convID,
            membershipVersion: convSnapshot.membershipVersion, membershipHash: convSnapshot.membershipHash,
            senderAccount: benOwn.account, senderDevice: benOwn.device,
            recipientAccount: anaOwn.account, recipientDevice: anaOwn.device,
            prekeyID: pushPrekey.prekeyID, clientID: pushClientID, senderTs: nowMs,
            reply: nil, bodyLen: UInt32(pushBody.count), bodyHash: Crypto.sha256(pushBody)
        )
        let sealedPush = try Envelope.seal(
            header: pushHeader, body: pushBody, deviceKey: benDeviceKey, recipientPrekey: pushPrekey.publicKey
        )
        let rowJSON = #"{"kind":"envelope","q":99,"seq":42,"at":1,"conversation_id":""# + convID.uuidString
            + #"","sender_account":""# + benOwn.account.uuidString
            + #"","sender_device":""# + benOwn.device.uuidString
            + #"","client_id":""# + pushClientID.uuidString
            + #"","class":"message","notify":"normal","retract_seq":null,"prekey_id":""# + Base64URL.encode(pushPrekey.prekeyID.bytes)
            + #"","enc":""# + Base64URL.encode(sealedPush.enc.raw)
            + #"","ct":""# + Base64URL.encode(sealedPush.ct) + #""}"#
        let pushRow = try Wire.decode(Wire.EnvelopeRow.self, from: Data(rowJSON.utf8))
        let pushRef = PushRef.ref(pushSecret: pushSecret, conversation: convID)
        let fetchPushInfo: [AnyHashable: Any] = [
            "aps": ["alert": ["loc-key": "NEW_MESSAGE"], "badge": 4, "mutable-content": 1],
            "p": ["k": "m", "r": pushRef, "s": 42, "rs": 41, "n": 1, "w": 0, "f": 99],
        ]
        let inlinePushInfo: [AnyHashable: Any] = [
            "aps": ["alert": ["loc-key": "NEW_MESSAGE"], "badge": 4, "mutable-content": 1],
            "p": [
                "k": "m", "r": pushRef, "s": 42, "rs": 41, "n": 1, "w": 0,
                "e": Base64URL.encode(pushPrekey.prekeyID.bytes + sealedPush.enc.raw + sealedPush.ct),
            ],
        ]

        let preFetchCounter = FetchCounter()
        let preProcessor = NotificationProcessor(
            secrets: anaSecrets.view(as: .appExtension), files: shared,
            fetch: { q in
                preFetchCounter.increment()
                return q == 99 ? pushRow : nil
            },
            nowMs: { nowMs }
        )
        let preDecision = await preProcessor.decide(
            userInfo: fetchPushInfo, presentation: PushPresentation(sound: true, passive: false)
        )
        if case .show(let plan) = preDecision {
            #expect(plan.body == "Readable push secret")
        } else {
            Issue.record("expected readable notification before Sign Out, got \(preDecision)")
        }
        #expect(preFetchCounter.value == 1)

        try await ana.engine.closeForTest()
        await ana.engine.closeStore()
        await ana.probe.stop()

        let relaunchStore: any SecretStore = SyncedSecretStore(local: anaSecrets, cloud: anaCloud)
        var relaunchConfig = MessagesEngineConfiguration(
            server: .dev, directory: anaDir, clientHeader: "ios/1/1", secrets: relaunchStore,
            transport: phaseServer, devAuthSecret: "x"
        )
        relaunchConfig.accountKeyWait = 0.1
        relaunchConfig.accountKeyPoll = 0.05
        relaunchConfig.enrollRetryDelay = nil
        relaunchConfig.historyUploadDelay = 0.02
        relaunchConfig.baseURL = Self.base
        relaunchConfig.shared = shared
        let relaunched = MessagesEngine(relaunchConfig)

        anaSecrets.refusesRead = { $0 == .session }
        await relaunched.setSessionFileWriteFails(true)
        FileRead.FaultSeam.fail(shared.trustSnapshot)
        await relaunched.boot()

        let itemUnreadable = await relaunched.sessionItemUnreadable
        let tokenAtBoot = await relaunched.token
        let storedTokenID = await relaunched.session?.tokenID
        #expect(itemUnreadable == true)
        #expect(tokenAtBoot == nil)
        #expect(storedTokenID == anaTokenID.hex)

        try await within("remember Sign Out with unreadable token and failed shared write") {
            try await relaunched.signOut()
        }
        let quarantined = await relaunched.signOutQuarantined
        let obligation = await relaunched.sharedSignOutInvalidation
        #expect(quarantined == true)
        #expect(obligation != nil)
        #expect(try Data(contentsOf: shared.session) == preSessionBytes)
        #expect(FileManager.default.fileExists(atPath: shared.trustSnapshot.path))
        #expect(FileManager.default.fileExists(atPath: shared.signOutMark.path))
        if case .present(let mark) = MessagesSignOutMark.readThreeWay(shared.signOutMark) {
            #expect(mark.tokenID == anaTokenID)
            #expect(mark.generation == preSession.generation)
            #expect(mark.applies(to: preSession, token: anaTokenRaw))
            #expect(!mark.applies(to: preSession, token: Data(repeating: 9, count: 32)))
        } else {
            Issue.record("expected tokenID-keyed MessagesSignOutMark on disk")
        }

        // `Messages/session` is still the old signed-in file.
        anaSecrets.refusesRead = nil
        FileRead.FaultSeam.clear(shared.trustSnapshot)

        let requestsBefore = await phaseServer.requests.count
        let bundlesBefore = await phaseServer.acceptedBundles

        let blockedFetchCounter = FetchCounter()
        let blockedProcessor = NotificationProcessor(
            secrets: anaSecrets.view(as: .appExtension), files: shared,
            fetch: { q in
                blockedFetchCounter.increment()
                return q == 99 ? pushRow : nil
            },
            nowMs: { nowMs }
        )
        let fetchDecision = await blockedProcessor.decide(
            userInfo: fetchPushInfo, presentation: PushPresentation(sound: true, passive: false)
        )
        let inlineDecision = await blockedProcessor.decide(
            userInfo: inlinePushInfo, presentation: PushPresentation(sound: true, passive: false)
        )
        #expect(blockedFetchCounter.value == 0)
        #expect(fetchDecision == .signedOut)
        #expect(inlineDecision == .signedOut)
        #expect(blockedProcessor.isSessionSignedOut == true)

        #if os(iOS)
        let original = UNMutableNotificationContent()
        original.userInfo = fetchPushInfo
        original.title = "ben"
        original.body = "Readable push secret"
        original.badge = NSNumber(value: 4)
        original.sound = .default
        original.interruptionLevel = .active
        let shown = await NotificationPresenter.content(
            for: fetchDecision, original: original, files: shared,
            originAccount: nil, recheck: { _ in true }, isSignedOut: { blockedProcessor.isSessionSignedOut }
        )
        #expect(shown.title.isEmpty)
        #expect(shown.body == NotificationChoices.genericBody)
        #expect(shown.badge == NSNumber(value: 0))
        #expect(shown.sound == nil)
        #expect(shown.interruptionLevel == .passive)
        #endif

        let blockedShareState = shareSession.state()
        #expect(blockedShareState == .signedOut)
        let blockedShareResult = await shareSession.send(ShareSendTests.link, to: [benTarget])
        #expect(blockedShareResult.sent.isEmpty)
        #expect(blockedShareResult.failed.map(\.reason) == [.signedOut])
        #expect(HandoffStore(files: shared).waitingCount == 0)

        let requestsAfter = await phaseServer.requests.count
        let bundlesAfter = await phaseServer.acceptedBundles
        #expect(requestsAfter == requestsBefore)
        #expect(bundlesAfter == bundlesBefore)

        await relaunched.setSessionFileWriteFails(false)
        await relaunched.setActive(true)
        try await eventually("foreground retry finishes Sign Out") {
            let state = await relaunched.accountState
            return state == .signedOut
        }
        let leaving = await relaunched.leavingTask
        await leaving?.value
        let signOutTask = await relaunched.signOutTask
        await signOutTask?.value

        try await relaunched.closeForTest()
        try await ben.engine.closeForTest()
        await ben.probe.stop()
    }

    /// Every push goes to `.signedOut` (generic, badge 0) while the shared session or the mark is
    /// unreadable, or an ended session has a mark. With no Sign Out, the next foreground restores
    /// the real badge.
    @Test(.timeLimit(.minutes(2)))
    func unreadableSharedSessionAndSignOutMarkNeverRestoreBadge() async throws {
        final class FetchCounter: Sendable {
            private let count = Mutex(0)
            func increment() { count.withLock { $0 += 1 } }
            var value: Int { count.withLock { $0 } }
        }

        #if os(iOS)
        @MainActor
        final class TestBadgeCenter: BadgeCenter {
            var calls: [String] = []
            func setBadge(_ count: Int) { calls.append("badge \(count)") }
            func removeAllRows() { calls.append("rows") }
        }

        func assertSignedOutPresentation(
            kind: String,
            decision: NotificationDecision,
            userInfo: [AnyHashable: Any],
            category: String,
            expectedBody: String,
            processor: NotificationProcessor,
            files: MessagesSharedFiles
        ) async {
            let original = UNMutableNotificationContent()
            original.categoryIdentifier = category
            original.userInfo = userInfo
            original.title = "ben"
            original.subtitle = "2 new"
            original.body = "Secret notification body"
            original.badge = NSNumber(value: 5)
            original.sound = .default
            original.interruptionLevel = .active

            let shown = await NotificationPresenter.content(
                for: decision,
                original: original,
                files: files,
                originAccount: nil,
                recheck: { _ in true },
                isSignedOut: { processor.isSessionSignedOut }
            )
            #expect(shown.title.isEmpty, "title must be empty for \(kind)")
            #expect(shown.subtitle.isEmpty, "subtitle must be empty for \(kind)")
            #expect(shown.body == expectedBody, "generic body for \(kind)")
            #expect(shown.badge == NSNumber(value: 0), "badge must be 0 for \(kind)")
            #expect(shown.sound == nil, "sound must be nil for \(kind)")
            #expect(shown.interruptionLevel == .passive, "passive for \(kind)")

            if NotificationChoices.isAccountUpdate(category: category, userInfo: userInfo) {
                let accountShown = NotificationPresenter.accountUpdate(original, processor: processor)
                #expect(accountShown.title.isEmpty)
                #expect(accountShown.subtitle.isEmpty)
                #expect(accountShown.body == NotificationChoices.genericBody)
                #expect(accountShown.badge == NSNumber(value: 0))
                #expect(accountShown.sound == nil)
                #expect(accountShown.interruptionLevel == .passive)
            }
        }
        #endif

        let phaseServer = FakeServer()
        let anaDir = FileManager.default.temporaryDirectory
            .appending(path: "plain-r17-2-badge-failclosed-\(UUID().uuidString)")
        let shared = ShareSnapshotTests.folder()
        let anaSecrets = InMemorySecretStore()
        let anaCloud = InMemorySecretStore()
        let benSecrets = InMemorySecretStore()
        let benCloud = InMemorySecretStore()
        defer {
            FileRead.FaultSeam.clearAll()
            SecretRead.FaultSeam.clearAll()
            anaSecrets.refusesRead = nil
            try? FileManager.default.removeItem(at: anaDir)
            try? FileManager.default.removeItem(at: shared.root.deletingLastPathComponent())
        }

        let ana = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: anaSecrets,
            directory: anaDir, shared: shared, cloud: anaCloud, keyWait: 0.1
        )
        let ben = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: benSecrets,
            cloud: benCloud, keyWait: 0.1
        )
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        try await eventually("Ana and Ben ready and connected") {
            let aReady = await ana.probe.account.isReady
            let aConn = await ana.probe.connection
            let bReady = await ben.probe.account.isReady
            let bConn = await ben.probe.connection
            return aReady && aConn == .connected && bReady && bConn == .connected
        }

        let anaIDString = await ana.accountID
        let conversation = try await ben.engine.openConversation(withAccount: anaIDString)
        let firstSent = await ben.send("Unread one", in: conversation)
        let secondSent = await ben.send("Unread two", in: conversation)
        #expect(!firstSent.isEmpty)
        #expect(!secondSent.isEmpty)
        try await eventually("Ana has 2 unread messages and trust snapshot") {
            let texts = await ana.texts(in: conversation)
            let titles = ShareSnapshotTests.titles(shared, ana)
            return texts.contains("Unread one") && texts.contains("Unread two") && titles == ["ben"]
        }

        let convID = try #require(ID16(uuidString: conversation))
        let anaOwnOpt = await ana.engine.own
        let anaOwn = try #require(anaOwnOpt)
        let benOwnOpt = await ben.engine.own
        let benOwn = try #require(benOwnOpt)
        let benDeviceKey = try #require(try benSecrets.deviceKey())

        let preSessionBytes = try Data(contentsOf: shared.session)
        let preSession = try #require(MessagesSessionFile.read(shared.session))
        let anaTokenRaw = try #require(try anaSecrets.read(.session))
        let anaTokenID = try #require(AccountLifecycle.tokenID(of: anaTokenRaw))
        let preSnapshot = try #require(shared.snapshot(secrets: anaSecrets, session: preSession))
        let convSnapshot = try #require(preSnapshot.conversation(convID))

        let pushSecret = try PushSecret.ensure(in: anaSecrets)
        let pushPrekey = PrekeyPrivate()
        try anaSecrets.store(pushPrekey)
        let nowMs: UInt64 = 1_796_342_400_000
        let pushClientID = Identifiers.makeClientID(nowMs: nowMs)
        let pushBody = Data(#"{"t":"text","text":"Readable push secret","mentions":[]}"#.utf8)
        let pushHeader = EnvelopeHeader(
            envelopeClass: .message, notify: .normal, conversationID: convID,
            membershipVersion: convSnapshot.membershipVersion, membershipHash: convSnapshot.membershipHash,
            senderAccount: benOwn.account, senderDevice: benOwn.device,
            recipientAccount: anaOwn.account, recipientDevice: anaOwn.device,
            prekeyID: pushPrekey.prekeyID, clientID: pushClientID, senderTs: nowMs,
            reply: nil, bodyLen: UInt32(pushBody.count), bodyHash: Crypto.sha256(pushBody)
        )
        let sealedPush = try Envelope.seal(
            header: pushHeader, body: pushBody, deviceKey: benDeviceKey, recipientPrekey: pushPrekey.publicKey
        )
        let rowJSON = #"{"kind":"envelope","q":99,"seq":42,"at":1,"conversation_id":""# + convID.uuidString
            + #"","sender_account":""# + benOwn.account.uuidString
            + #"","sender_device":""# + benOwn.device.uuidString
            + #"","client_id":""# + pushClientID.uuidString
            + #"","class":"message","notify":"normal","retract_seq":null,"prekey_id":""# + Base64URL.encode(pushPrekey.prekeyID.bytes)
            + #"","enc":""# + Base64URL.encode(sealedPush.enc.raw)
            + #"","ct":""# + Base64URL.encode(sealedPush.ct) + #""}"#
        let pushRow = try Wire.decode(Wire.EnvelopeRow.self, from: Data(rowJSON.utf8))
        let pushRef = PushRef.ref(pushSecret: pushSecret, conversation: convID)

        let messagePushInfo: [AnyHashable: Any] = [
            "aps": ["alert": ["loc-key": "NEW_MESSAGE"], "badge": 5, "mutable-content": 1],
            "p": ["k": "m", "r": pushRef, "s": 42, "rs": 41, "n": 1, "w": 0, "f": 99],
        ]
        let requestPushInfo = try NotificationsTests.requestPush(
            pushSecret: pushSecret, from: benOwn.account, handle: "ben", in: ID16.random(), badge: 5
        )
        let accountUpdatePushInfo: [AnyHashable: Any] = [
            "aps": ["alert": ["loc-key": NotificationChoices.accountUpdateKey], "badge": 5, "mutable-content": 1],
        ]

        func assertAllThreeSignedOut(label: String) async {
            let fetchCounter = FetchCounter()
            let processor = NotificationProcessor(
                secrets: anaSecrets.view(as: .appExtension), files: shared,
                fetch: { q in
                    fetchCounter.increment()
                    return q == 99 ? pushRow : nil
                },
                nowMs: { nowMs }
            )
            let msgDecision = await processor.decide(
                userInfo: messagePushInfo, presentation: PushPresentation(sound: true, passive: false)
            )
            let reqDecision = await processor.decide(
                userInfo: requestPushInfo, presentation: PushPresentation(sound: true, passive: false)
            )
            let acctDecision = await processor.decide(
                userInfo: accountUpdatePushInfo, presentation: PushPresentation(sound: true, passive: false)
            )
            #expect(msgDecision == .signedOut, "message push under \(label)")
            #expect(reqDecision == .signedOut, "request push under \(label)")
            #expect(acctDecision == .signedOut, "account-update push under \(label)")
            #expect(processor.isSessionSignedOut == true, "isSessionSignedOut under \(label)")
            #expect(fetchCounter.value == 0, "zero fetches under \(label)")
            #if os(iOS)
            await assertSignedOutPresentation(
                kind: "\(label) message", decision: msgDecision, userInfo: messagePushInfo,
                category: NotificationChoices.category, expectedBody: NotificationChoices.genericBody,
                processor: processor, files: shared
            )
            await assertSignedOutPresentation(
                kind: "\(label) request", decision: reqDecision, userInfo: requestPushInfo,
                category: NotificationChoices.requestCategory, expectedBody: NotificationChoices.requestGenericBody,
                processor: processor, files: shared
            )
            await assertSignedOutPresentation(
                kind: "\(label) account-update", decision: acctDecision, userInfo: accountUpdatePushInfo,
                category: "", expectedBody: NotificationChoices.genericBody,
                processor: processor, files: shared
            )
            #endif
        }

        await ana.engine.setActive(false)
        try await eventually("Ana offline after backgrounding") {
            let conn = await ana.probe.connection
            return conn == .offline
        }
        let quarantinedNormal = await ana.engine.signOutQuarantined
        #expect(quarantinedNormal == false)
        #expect(!FileManager.default.fileExists(atPath: shared.signOutMark.path))

        // (d) No Sign Out: a transient read failure fails closed, and the next foreground restores
        // the badge (2).
        FileRead.FaultSeam.fail(shared.session)
        await assertAllThreeSignedOut(label: "(d) transient unreadable shared session")
        FileRead.FaultSeam.clear(shared.session)

        let recoveredFetches = FetchCounter()
        let recoveredProcessor = NotificationProcessor(
            secrets: anaSecrets.view(as: .appExtension), files: shared,
            fetch: { q in
                recoveredFetches.increment()
                return q == 99 ? pushRow : nil
            },
            nowMs: { nowMs }
        )
        let recoveredDecision = await recoveredProcessor.decide(
            userInfo: messagePushInfo, presentation: PushPresentation(sound: true, passive: false)
        )
        if case .show(let plan) = recoveredDecision {
            #expect(plan.body == "Readable push secret")
        } else {
            Issue.record("expected normal notification after read recovery, got \(recoveredDecision)")
        }
        #expect(recoveredFetches.value == 1)

        let service = await MainActor.run { MessagesService(backend: ana.engine) }
        await ana.engine.setActive(true)
        try await eventually("foreground service reports ready, connected, and 2 unread") {
            await MainActor.run {
                service.account.isReady
                    && service.connection == .connected
                    && service.unreadCount == 2
                    && !service.isSignOutQuarantined
            }
        }
        let (restoredAccount, restoredConnection, restoredUnread, restoredQuarantined) = await MainActor.run {
            (service.account, service.connection, service.unreadCount, service.isSignOutQuarantined)
        }
        let restoredBadge = NotificationBadge.rule(
            account: restoredAccount,
            connection: restoredConnection,
            unread: restoredUnread,
            signOutQuarantined: restoredQuarantined
        )
        #expect(restoredBadge == .set(2))
        #if os(iOS)
        let badgeCalls: [String] = await MainActor.run {
            let badgeCenter = TestBadgeCenter()
            let notifications = MessagesNotifications(
                service: service,
                secrets: nil,
                environment: nil,
                outbox: nil,
                registerForRemote: {},
                keepAlive: { {} },
                open: { _ in },
                badgeCenter: badgeCenter
            )
            notifications.clearIfSignedOut()
            // `apply()` reaches `UNUserNotificationCenter.current()`, which crashes the unhosted
            // package test runner, so `applyBadge(...)` is called here; `PlainTests` covers
            // `apply()`.
            notifications.applyBadge(NotificationBadge.rule(
                account: service.account,
                connection: service.connection,
                unread: service.unreadCount,
                signOutQuarantined: service.isSignOutQuarantined
            ))
            return badgeCenter.calls
        }
        #expect(badgeCalls == ["badge 2"])
        #endif

        await ana.engine.setActive(false)
        try await eventually("Ana offline before (a)/(b)/(c) checks") {
            let conn = await ana.probe.connection
            return conn == .offline
        }

        FileRead.FaultSeam.fail(shared.session)
        FileRead.FaultSeam.fail(shared.signOutMark)
        await assertAllThreeSignedOut(label: "(a) shared file unreadable")
        FileRead.FaultSeam.clear(shared.session)
        FileRead.FaultSeam.clear(shared.signOutMark)

        FileRead.FaultSeam.fail(shared.signOutMark)
        await assertAllThreeSignedOut(label: "(b) sign-out mark unreadable")
        FileRead.FaultSeam.clear(shared.signOutMark)

        // (c) The mark must be read before the shortcut for an ended session.
        let endedSession = MessagesSessionFile(
            signedIn: true, generation: preSession.generation,
            accountID: preSession.accountID, deviceID: preSession.deviceID, ended: .signInAgain
        )
        try endedSession.write(to: shared.session)
        let mark = MessagesSignOutMark(generation: preSession.generation, tokenID: anaTokenID)
        #expect(mark.publish(in: shared) == true)
        await assertAllThreeSignedOut(label: "(c) ended session + sign-out mark present")

        _ = MessagesSignOutMark.remove(in: shared, ifStill: nil)
        try preSessionBytes.write(to: shared.session, options: [.atomic])
        try await ana.engine.closeForTest()
        await ana.probe.stop()
        try await ben.engine.closeForTest()
        await ben.probe.stop()
    }

    #if os(iOS)
    /// Sign Out is remembered while the presenter is suspended in `previewsShow()`: it checks again
    /// before it starts the picture.
    @Test(.timeLimit(.minutes(2)))
    func notificationPictureDoesNotStartAfterRememberedSignOut() async throws {
        final class OneShotGate: Sendable {
            private struct State {
                var signaled = false
                var waiters: [CheckedContinuation<Void, Never>] = []
            }
            private let state = Mutex(State())
            func signal() {
                let pending = state.withLock { s -> [CheckedContinuation<Void, Never>] in
                    guard !s.signaled else { return [] }
                    s.signaled = true
                    let w = s.waiters
                    s.waiters = []
                    return w
                }
                for w in pending { w.resume() }
            }
            func wait() async {
                let already = state.withLock { $0.signaled }
                if already { return }
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    let resumeNow = state.withLock { s -> Bool in
                        if s.signaled { return true }
                        s.waiters.append(c)
                        return false
                    }
                    if resumeNow { c.resume() }
                }
            }
        }

        final class CallCounter: Sendable {
            private let count = Mutex(0)
            func increment() { count.withLock { $0 += 1 } }
            var value: Int { count.withLock { $0 } }
        }

        let w = try NotificationsTests.World()
        let mediaData = NotificationPictureTests.mediaBody()
        let mediaJSON = try #require(String(data: mediaData, encoding: .utf8))
        let sealed = try w.seal(mediaJSON, from: w.ana, in: w.dm)
        let userInfo = w.push(sealed, k: "m", conversation: w.dm)

        let openedSession = try #require(MessagesSessionFile.read(w.files.session))
        let tokenRaw = try #require(try w.secrets.read(.session))
        let tokenID = try #require(AccountLifecycle.tokenID(of: tokenRaw))

        let processor = NotificationProcessor(
            secrets: w.secrets.view(as: .appExtension), files: w.files,
            fetch: { _ in nil }, nowMs: { NotificationsTests.now }
        )
        let decision = await processor.decide(
            userInfo: userInfo, presentation: PushPresentation(sound: true, passive: false)
        )
        if case .show(let plan) = decision {
            #expect(plan.picture != nil)
        } else {
            Issue.record("expected picture-bearing .show decision, got \(decision)")
            return
        }

        struct PresentedSnapshot: Sendable {
            let title: String
            let subtitle: String
            let body: String
            let hasSound: Bool
            let isPassive: Bool
            let badge: Int?
            let attachmentCount: Int
        }

        let original = UNMutableNotificationContent()
        original.userInfo = userInfo
        original.title = "Ana"
        original.subtitle = "1 new"
        original.body = "Photo"
        original.badge = NSNumber(value: 4)
        original.sound = .default
        original.interruptionLevel = .active

        let enteredPreviews = OneShotGate()
        let releasePreviews = OneShotGate()
        let pictureCalls = CallCounter()
        nonisolated(unsafe) let capturedOriginal: UNNotificationContent = original
        let files = w.files
        let originAccount = w.me.id.uuidString

        let presenterTask = Task<PresentedSnapshot, Never> {
            let shown = await NotificationPresenter.content(
                for: decision,
                original: capturedOriginal,
                files: files,
                picture: { _ in
                    pictureCalls.increment()
                    return nil
                },
                originAccount: originAccount,
                recheck: { processor.stillShows($0, session: openedSession) },
                isSignedOut: { processor.isSessionSignedOut },
                previewsShow: {
                    enteredPreviews.signal()
                    await releasePreviews.wait()
                    return true
                }
            )
            return PresentedSnapshot(
                title: shown.title,
                subtitle: shown.subtitle,
                body: shown.body,
                hasSound: shown.sound != nil,
                isPassive: shown.interruptionLevel == .passive,
                badge: shown.badge?.intValue,
                attachmentCount: shown.attachments.count
            )
        }

        try await within("presenter pauses inside previewsShow") {
            await enteredPreviews.wait()
        }
        #expect(pictureCalls.value == 0)

        let mark = MessagesSignOutMark(generation: openedSession.generation, tokenID: tokenID)
        #expect(mark.publish(in: w.files) == true)
        #expect(processor.isSessionSignedOut == true)
        #expect(processor.validatedSessionToken(for: openedSession) == nil)

        releasePreviews.signal()
        let shown = await presenterTask.value
        #expect(pictureCalls.value == 0)
        #expect(shown.title.isEmpty)
        #expect(shown.subtitle.isEmpty)
        #expect(shown.body == NotificationChoices.genericBody)
        #expect(shown.hasSound == false)
        #expect(shown.isPassive == true)
        #expect(shown.badge == 0)
        #expect(shown.attachmentCount == 0)
    }
    #endif

    /// The generation is `UInt64.max`: the increment saturates instead of trapping, and extensions
    /// treat that value as unreadable.
    @Test(.timeLimit(.minutes(2)))
    func pendingSignOutHandlesMaximumSharedGeneration() async throws {
        final class FetchCounter: Sendable {
            private let count = Mutex(0)
            func increment() { count.withLock { $0 += 1 } }
            var value: Int { count.withLock { $0 } }
        }

        let phaseServer = FakeServer()
        let anaDir = FileManager.default.temporaryDirectory
            .appending(path: "plain-r17-4-max-gen-\(UUID().uuidString)")
        let shared = ShareSnapshotTests.folder()
        let anaSecrets = InMemorySecretStore()
        let anaCloud = InMemorySecretStore()
        let benSecrets = InMemorySecretStore()
        let benCloud = InMemorySecretStore()
        defer {
            FileRead.FaultSeam.clearAll()
            SecretRead.FaultSeam.clearAll()
            try? FileManager.default.removeItem(at: anaDir)
            try? FileManager.default.removeItem(at: shared.root.deletingLastPathComponent())
        }

        let ana = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: anaSecrets,
            directory: anaDir, shared: shared, cloud: anaCloud, keyWait: 0.1
        )
        let ben = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: benSecrets,
            cloud: benCloud, keyWait: 0.1
        )
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        try await eventually("Ana and Ben ready and connected") {
            let aReady = await ana.probe.account.isReady
            let aConn = await ana.probe.connection
            let bReady = await ben.probe.account.isReady
            let bConn = await ben.probe.connection
            return aReady && aConn == .connected && bReady && bConn == .connected
        }

        let anaIDString = await ana.accountID
        let conversation = try await ben.engine.openConversation(withAccount: anaIDString)
        let sentID = await ben.send("Max generation secret", in: conversation)
        #expect(!sentID.isEmpty)
        try await eventually("Ana received message and published trust snapshot") {
            let texts = await ana.texts(in: conversation)
            let titles = ShareSnapshotTests.titles(shared, ana)
            return texts.contains("Max generation secret") && titles == ["ben"]
        }

        let convID = try #require(ID16(uuidString: conversation))
        let anaOwnOpt = await ana.engine.own
        let anaOwn = try #require(anaOwnOpt)
        let benOwnOpt = await ben.engine.own
        let benOwn = try #require(benOwnOpt)
        let benDeviceKey = try #require(try benSecrets.deviceKey())
        let preSnapshotBytes = try Data(contentsOf: shared.trustSnapshot)
        let preSession = try #require(MessagesSessionFile.read(shared.session))
        let preSnapshot = try #require(shared.snapshot(secrets: anaSecrets, session: preSession))
        let convSnapshot = try #require(preSnapshot.conversation(convID))

        let shareEnv = ShareSendTests.environment(shared, api: Self.base)
        let shareSession = ShareSession(
            environment: shareEnv, secrets: anaSecrets.view(as: .appExtension),
            transport: phaseServer, clientHeader: ShareSendTests.sheet
        )
        let preShareState = shareSession.state()
        let benTarget: ShareTarget
        if case .ready(let targets) = preShareState, let found = targets.first(where: { $0.title == "ben" }) {
            benTarget = found
        } else {
            Issue.record("expected Ben in Share targets before seeding UInt64.max, got \(preShareState)")
            return
        }

        let pushSecret = try PushSecret.ensure(in: anaSecrets)
        let pushPrekey = PrekeyPrivate()
        try anaSecrets.store(pushPrekey)
        let nowMs: UInt64 = 1_796_342_400_000
        let pushClientID = Identifiers.makeClientID(nowMs: nowMs)
        let pushBody = Data(#"{"t":"text","text":"Readable push secret","mentions":[]}"#.utf8)
        let pushHeader = EnvelopeHeader(
            envelopeClass: .message, notify: .normal, conversationID: convID,
            membershipVersion: convSnapshot.membershipVersion, membershipHash: convSnapshot.membershipHash,
            senderAccount: benOwn.account, senderDevice: benOwn.device,
            recipientAccount: anaOwn.account, recipientDevice: anaOwn.device,
            prekeyID: pushPrekey.prekeyID, clientID: pushClientID, senderTs: nowMs,
            reply: nil, bodyLen: UInt32(pushBody.count), bodyHash: Crypto.sha256(pushBody)
        )
        let sealedPush = try Envelope.seal(
            header: pushHeader, body: pushBody, deviceKey: benDeviceKey, recipientPrekey: pushPrekey.publicKey
        )
        let rowJSON = #"{"kind":"envelope","q":99,"seq":42,"at":1,"conversation_id":""# + convID.uuidString
            + #"","sender_account":""# + benOwn.account.uuidString
            + #"","sender_device":""# + benOwn.device.uuidString
            + #"","client_id":""# + pushClientID.uuidString
            + #"","class":"message","notify":"normal","retract_seq":null,"prekey_id":""# + Base64URL.encode(pushPrekey.prekeyID.bytes)
            + #"","enc":""# + Base64URL.encode(sealedPush.enc.raw)
            + #"","ct":""# + Base64URL.encode(sealedPush.ct) + #""}"#
        let pushRow = try Wire.decode(Wire.EnvelopeRow.self, from: Data(rowJSON.utf8))
        let pushRef = PushRef.ref(pushSecret: pushSecret, conversation: convID)
        let fetchPushInfo: [AnyHashable: Any] = [
            "aps": ["alert": ["loc-key": "NEW_MESSAGE"], "badge": 3, "mutable-content": 1],
            "p": ["k": "m", "r": pushRef, "s": 42, "rs": 41, "n": 1, "w": 0, "f": 99],
        ]

        let maxSignedIn = MessagesSessionFile(
            signedIn: true, generation: .max, accountID: anaOwn.account, deviceID: anaOwn.device
        )
        try maxSignedIn.write(to: shared.session)

        // Only the Share sheet's requests are counted (its `Plain-Client`) and the extension's
        // fetches: Ana's and Ben's engines stay connected and make requests of their own.
        let preExhaustedRequests = await phaseServer.count("/", by: ShareSendTests.sheet)
        let preExhaustedFetches = FetchCounter()
        let preExhaustedProcessor = NotificationProcessor(
            secrets: anaSecrets.view(as: .appExtension), files: shared,
            fetch: { q in
                preExhaustedFetches.increment()
                return q == 99 ? pushRow : nil
            },
            nowMs: { nowMs }
        )
        let preExhaustedDecision = await preExhaustedProcessor.decide(
            userInfo: fetchPushInfo, presentation: PushPresentation(sound: true, passive: false)
        )
        #expect(preExhaustedDecision == .signedOut)
        #expect(preExhaustedFetches.value == 0)
        #expect(shareSession.state() == .signedOut)
        let preExhaustedShareResult = await shareSession.send(ShareSendTests.link, to: [benTarget])
        #expect(preExhaustedShareResult.sent.isEmpty)
        #expect(HandoffStore(files: shared).waitingCount == 0)
        let postExhaustedRequests = await phaseServer.count("/", by: ShareSendTests.sheet)
        #expect(postExhaustedRequests == preExhaustedRequests)

        let signOutsURL = anaDir.appending(path: PendingSignOuts.fileName)
        let sessionURL = anaDir.appending(path: "session.json")
        let storeURL = anaDir.appending(path: "messages.sqlite")
        let intentURL = anaDir.appending(path: "pending-signout-intent")
        FileRead.FaultSeam.fail(signOutsURL)

        try await within("remember Sign Out at UInt64.max shared generation") {
            try await ana.engine.signOut()
        }

        let quarantinedAfterDefer = await ana.engine.signOutQuarantined
        let obligationAfterDefer = await ana.engine.sharedSignOutInvalidation
        #expect(quarantinedAfterDefer == true)
        #expect(obligationAfterDefer == nil)
        #expect(FileManager.default.fileExists(atPath: intentURL.path))
        let afterDeferShared = try #require(MessagesSessionFile.read(shared.session))
        #expect(afterDeferShared.signedIn == false)
        #expect(afterDeferShared.generation == .max)
        #expect(!FileManager.default.fileExists(atPath: shared.trustSnapshot.path))
        #expect(!FileManager.default.fileExists(atPath: shared.signOutMark.path))

        try await ana.engine.closeForTest()
        await ana.engine.closeStore()
        await ana.probe.stop()

        try maxSignedIn.write(to: shared.session)
        try preSnapshotBytes.write(to: shared.trustSnapshot, options: [.atomic])

        let relaunchStore: any SecretStore = SyncedSecretStore(local: anaSecrets, cloud: anaCloud)
        var relaunchConfig = MessagesEngineConfiguration(
            server: .dev, directory: anaDir, clientHeader: "ios/1/1", secrets: relaunchStore,
            transport: phaseServer, devAuthSecret: "x"
        )
        relaunchConfig.accountKeyWait = 0.1
        relaunchConfig.accountKeyPoll = 0.05
        relaunchConfig.enrollRetryDelay = nil
        relaunchConfig.historyUploadDelay = 0.02
        relaunchConfig.baseURL = Self.base
        relaunchConfig.shared = shared
        let relaunched = MessagesEngine(relaunchConfig)
        await relaunched.boot()

        let quarantinedAtRelaunch = await relaunched.signOutQuarantined
        let obligationAtRelaunch = await relaunched.sharedSignOutInvalidation
        #expect(quarantinedAtRelaunch == true)
        #expect(obligationAtRelaunch == nil)
        let afterRelaunchShared = try #require(MessagesSessionFile.read(shared.session))
        #expect(afterRelaunchShared.signedIn == false)
        #expect(afterRelaunchShared.generation == .max)
        #expect(!FileManager.default.fileExists(atPath: shared.trustSnapshot.path))
        #expect(!FileManager.default.fileExists(atPath: shared.signOutMark.path))

        let blockedRequestsBefore = await phaseServer.count("/", by: ShareSendTests.sheet)
        let blockedFetches = FetchCounter()
        let blockedProcessor = NotificationProcessor(
            secrets: anaSecrets.view(as: .appExtension), files: shared,
            fetch: { q in
                blockedFetches.increment()
                return q == 99 ? pushRow : nil
            },
            nowMs: { nowMs }
        )
        let blockedDecision = await blockedProcessor.decide(
            userInfo: fetchPushInfo, presentation: PushPresentation(sound: true, passive: false)
        )
        #expect(blockedDecision == .signedOut)
        #expect(blockedFetches.value == 0)
        #expect(shareSession.state() == .signedOut)
        let blockedShareResult = await shareSession.send(ShareSendTests.link, to: [benTarget])
        #expect(blockedShareResult.sent.isEmpty)
        #expect(blockedShareResult.failed.map(\.reason) == [.signedOut])
        #expect(HandoffStore(files: shared).waitingCount == 0)
        let blockedRequestsAfter = await phaseServer.count("/", by: ShareSendTests.sheet)
        #expect(blockedRequestsAfter == blockedRequestsBefore)

        let relaunchedProbe = Probe()
        await relaunchedProbe.attach(relaunched)
        FileRead.FaultSeam.clear(signOutsURL)
        await relaunched.setActive(true)
        try await eventually("cold-launch retry completes Sign Out at UInt64.max generation") {
            let engineState = await relaunched.accountState
            let probeState = await relaunchedProbe.account
            return engineState == .signedOut && probeState == .signedOut
        }
        let leaving = await relaunched.leavingTask
        await leaving?.value
        let signOutTask = await relaunched.signOutTask
        await signOutTask?.value

        let finalSignOuts = await phaseServer.exact("POST /v1/auth/sign-out")
        let finalObligation = await relaunched.sharedSignOutInvalidation
        let finalShared = try #require(MessagesSessionFile.read(shared.session))
        #expect(finalSignOuts == 1)
        #expect(finalObligation == nil)
        #expect(finalShared.signedIn == false)
        #expect(finalShared.generation == .max)
        #expect(!FileManager.default.fileExists(atPath: intentURL.path))
        #expect(!FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))
        #expect(!FileManager.default.fileExists(atPath: shared.trustSnapshot.path))
        #expect(!FileManager.default.fileExists(atPath: shared.signOutMark.path))

        try await relaunched.closeForTest()
        await relaunchedProbe.stop()
        try await ben.engine.closeForTest()
        await ben.probe.stop()
    }

    /// The Keychain refuses `.signOutToken`: Sign Out throws, erases nothing and remembers nothing.
    @Test(.timeLimit(.minutes(2)))
    func signOutFailsVisiblyWhenSignOutTokenWriteFails() async throws {
        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "plain-r17e-signout-token-write-fail-\(UUID().uuidString)")
        let secrets = InMemorySecretStore()
        defer {
            secrets.refusesWrite = nil
            try? FileManager.default.removeItem(at: directory)
        }

        let cloud = InMemorySecretStore()
        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await phone.signUp(name: "ana", handle: "ana")
        let accountIDString = await phone.accountID
        let accountA = try #require(ID16(uuidString: accountIDString))
        let tokenRaw = try #require(try secrets.read(.session))

        let pendingKey = AccountKey()
        try secrets.storePending(pendingKey, replacing: pendingKey.publicKey, account: accountA)

        let sessionURL = directory.appending(path: "session.json")
        let storeURL = directory.appending(path: "messages.sqlite")
        let intentURL = directory.appending(path: "pending-signout-intent")
        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(FileManager.default.fileExists(atPath: storeURL.path))
        try await eventually("account ready before Sign Out attempt") {
            let engineState = await phone.engine.accountState
            let probeState = await phone.probe.account
            return engineState.isReady && probeState.isReady
        }

        secrets.refusesWrite = { item in
            if case .signOutToken = item { return true }
            return false
        }

        await #expect(throws: MessagesError.server(code: "keychain")) {
            try await within("Sign Out fails visibly when Keychain signOutToken write fails") {
                try await phone.engine.signOut()
            }
        }

        let engineAfterFail = await phone.engine.accountState
        let probeAfterFail = await phone.probe.account
        let quarantinedAfterFail = await phone.engine.signOutQuarantined
        let intentAfterFail = await phone.engine.cachedPendingSignOutIntent
        let signOutsAfterFail = await phaseServer.exact("POST /v1/auth/sign-out")
        let signOutTokenIDsAfterFail = try secrets.signOutTokenIDs()
        #expect(engineAfterFail != .loading)
        #expect(engineAfterFail != .signedOut)
        #expect(engineAfterFail.isReady)
        #expect(probeAfterFail != .loading)
        #expect(probeAfterFail != .signedOut)
        #expect(probeAfterFail.isReady)
        #expect(quarantinedAfterFail == false)
        #expect(intentAfterFail == nil)
        #expect(!FileManager.default.fileExists(atPath: intentURL.path))
        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(FileManager.default.fileExists(atPath: storeURL.path))
        #expect(try secrets.read(.session) == tokenRaw)
        #expect(signOutTokenIDsAfterFail.isEmpty)
        #expect(try secrets.pendingAccountKey(accountA)?.key == pendingKey)
        #expect(signOutsAfterFail == 0)

        secrets.refusesWrite = nil
        try await within("Sign Out completes after signOutToken write refusal clears") {
            try await phone.engine.signOut()
        }
        try await eventually("Sign Out reaches signedOut after signOutToken write refusal clears") {
            let engineState = await phone.engine.accountState
            let probeState = await phone.probe.account
            return engineState == .signedOut && probeState == .signedOut
        }
        let leaving = await phone.engine.leavingTask
        await leaving?.value
        let signOutTask = await phone.engine.signOutTask
        await signOutTask?.value
        try await eventually("server receives exactly one sign-out after signOutToken write clears") {
            let signOuts = await phaseServer.exact("POST /v1/auth/sign-out")
            let pendingIDs: [ID16]
            do {
                pendingIDs = try await phone.engine.readPendingSignOutIDs()
            } catch {
                return false
            }
            return signOuts == 1 && pendingIDs.isEmpty
        }

        let finalSignOuts = await phaseServer.exact("POST /v1/auth/sign-out")
        let finalIntent = await phone.engine.cachedPendingSignOutIntent
        let finalQuarantined = await phone.engine.signOutQuarantined
        let finalSignOutTokenIDs = try secrets.signOutTokenIDs()
        #expect(finalSignOuts == 1)
        #expect(finalIntent == nil)
        #expect(finalQuarantined == false)
        #expect(!FileManager.default.fileExists(atPath: intentURL.path))
        #expect(!FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))
        #expect(try secrets.read(.session) == nil)
        #expect(finalSignOutTokenIDs.isEmpty)
        #expect(try secrets.pendingAccountKey(accountA)?.key == pendingKey)

        try await phone.engine.closeForTest()
        await phone.probe.stop()
    }

    /// The scheduled flag belongs to the old account's session, so it must not block the next
    /// account's uploads.
    @Test(.timeLimit(.minutes(2)))
    func aRefusedHistoryFlushDuringRememberedSignOutDoesNotBlockTheNextAccount() async throws {
        let phaseServer = FakeServer()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "plain-r17f-history-flush-quarantine-\(UUID().uuidString)")
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        defer {
            FileRead.FaultSeam.clearAll()
            SecretRead.FaultSeam.clearAll()
            try? FileManager.default.removeItem(at: directory)
        }

        let phone = await TestDevice.make(
            transport: phaseServer, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await phone.signUp(name: "ana", handle: "ana")
        let accountAString = await phone.accountID
        let accountA = try #require(ID16(uuidString: accountAString))
        let tokenRawA = try #require(try secrets.read(.session))
        let tokenIDA = try #require(AccountLifecycle.tokenID(of: tokenRawA))
        let expectedOwnerA = MessagesEngine.PendingSignOutIntent(
            accountID: accountA.uuidString,
            tokenID: tokenIDA.hex
        )
        let keysAOpt = await phone.engine.accountDataKeys()
        let keysA = try #require(keysAOpt)
        let storeAOpt = await phone.engine.store
        let storeA = try #require(storeAOpt)
        try await phone.engine.closeForTest()

        let recordA = HistoryRecord.snapshot(.init(
            conversation: ID16.random(),
            seq: 1,
            at: 1_750_000_000_000,
            author: accountA,
            client: ID16.random(),
            json: Data(#"{"text":"ANA_QUARANTINED_HISTORY"}"#.utf8)
        ))
        let recordAPlain = try recordA.plaintext()
        let recordAID = keysA.recordID(of: recordA)
        try await storeA.write { db in
            try db.execute(
                sql: "INSERT INTO history_out (record_id, record, created_at) VALUES (?, ?, 1)",
                arguments: [recordAID, recordAPlain]
            )
        }

        let signOutsURL = directory.appending(path: PendingSignOuts.fileName)
        let intentURL = directory.appending(path: "pending-signout-intent")
        FileRead.FaultSeam.fail(signOutsURL)
        try await within("Ana remembers Sign Out while signouts.json is unreadable") {
            try await phone.engine.signOut()
        }

        let stateWhileQuarantined = await phone.engine.accountState
        let quarantined = await phone.engine.signOutQuarantined
        let intentWhileQuarantined = await phone.engine.cachedPendingSignOutIntent
        #expect(stateWhileQuarantined == .loading)
        #expect(quarantined == true)
        #expect(intentWhileQuarantined == expectedOwnerA)
        #expect(FileManager.default.fileExists(atPath: intentURL.path))
        try await eventually("probe shows loading while quarantined") {
            let probeState = await phone.probe.account
            return probeState == .loading
        }

        let anaHistoryBefore = await phaseServer.historyCount("ana")
        let historyPostsBefore = await phaseServer.exact("POST /v1/history/records")
        #expect(anaHistoryBefore == 0)
        #expect(historyPostsBefore == 0)

        // The timer fires with Ana's session key and is refused, whether before or after Sign Out
        // completes.
        let scheduledBefore = await phone.engine.historyFlushScheduled
        #expect(scheduledBefore == false)
        await phone.engine.scheduleHistoryFlush()

        let anaHistoryWhileQuarantined = await phaseServer.historyCount("ana")
        let historyPostsWhileQuarantined = await phaseServer.exact("POST /v1/history/records")
        #expect(anaHistoryWhileQuarantined == anaHistoryBefore)
        #expect(historyPostsWhileQuarantined == historyPostsBefore)
        let keptRowsA = try await storeA.read { db in
            try Row.fetchAll(db, sql: "SELECT record_id FROM history_out")
                .map { $0["record_id"] as Data }
        }
        #expect(keptRowsA == [recordAID])

        FileRead.FaultSeam.clear(signOutsURL)
        await phone.engine.setActive(true)
        try await eventually("Ana Sign Out completes after signouts.json fault clears") {
            let engineState = await phone.engine.accountState
            let probeState = await phone.probe.account
            return engineState == .signedOut && probeState == .signedOut
        }
        let leaving = await phone.engine.leavingTask
        await leaving?.value
        let signOutTask = await phone.engine.signOutTask
        await signOutTask?.value
        try await eventually("server receives Ana's sign-out and pending list empties") {
            let signOuts = await phaseServer.exact("POST /v1/auth/sign-out")
            let pendingIDs: [ID16]
            do {
                pendingIDs = try await phone.engine.readPendingSignOutIDs()
            } catch {
                return false
            }
            return signOuts == 1 && pendingIDs.isEmpty
        }

        let quarantinedAfterSignOut = await phone.engine.signOutQuarantined
        let intentAfterSignOut = await phone.engine.cachedPendingSignOutIntent
        let signOutsAfterAna = await phaseServer.exact("POST /v1/auth/sign-out")
        #expect(quarantinedAfterSignOut == false)
        #expect(intentAfterSignOut == nil)
        #expect(signOutsAfterAna == 1)

        try await within("Ben signs up on the same engine") {
            try await phone.signUp(name: "ben", handle: "ben")
        }
        try await eventually("Ben is ready, connected, and initial sync has settled") {
            let ready = await phone.probe.account.isReady
            let conn = await phone.probe.connection
            let settled = await phone.engine.loopsWorkEnded
            return ready && conn == .connected && settled
        }

        let accountBString = await phone.accountID
        let accountB = try #require(ID16(uuidString: accountBString))
        #expect(accountB != accountA)
        let keysBOpt = await phone.engine.accountDataKeys()
        let keysB = try #require(keysBOpt)
        let storeBOpt = await phone.engine.store
        let storeB = try #require(storeBOpt)
        let benHistoryBefore = await phaseServer.historyCount("ben")
        let benScheduledBefore = await phone.engine.historyFlushScheduled
        #expect(benHistoryBefore == 0)
        #expect(benScheduledBefore == false)

        let recordB = HistoryRecord.snapshot(.init(
            conversation: ID16.random(),
            seq: 1,
            at: 1_750_000_000_001,
            author: accountB,
            client: ID16.random(),
            json: Data(#"{"text":"BEN_HISTORY_AFTER_ANA_QUARANTINE"}"#.utf8)
        ))
        let recordBPlain = try recordB.plaintext()
        let recordBID = keysB.recordID(of: recordB)
        try await storeB.write { db in
            try db.execute(
                sql: "INSERT INTO history_out (record_id, record, created_at) VALUES (?, ?, 1)",
                arguments: [recordBID, recordBPlain]
            )
        }
        await phone.engine.scheduleHistoryFlush()

        try await eventually("Ben's scheduled history flush reaches the server") {
            let count = await phaseServer.historyCount("ben")
            return count >= 1
        }
        let benHistoryAfter = await phaseServer.historyCount("ben")
        let benServerHistory = await phaseServer.history["ben"]
        #expect(benHistoryAfter == 1)
        let uploadedB = try #require(benServerHistory?.first)
        #expect(uploadedB.id == recordBID)
        #expect(keysB.openRecord(id: uploadedB.id, blob: uploadedB.blob) == .record(recordB))

        try await phone.engine.closeForTest()
        await phone.probe.stop()
    }
}
