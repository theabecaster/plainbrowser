import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import Testing

/// The token of this phone's session that the first Start Fresh of a run ended is kept through
/// signing in again and sent with this phone's next Start Fresh, so the server can allow one more a
/// day to the phone that was the account's before the run (auth §7.8). `ResetProofModelTests`
/// checks the vault's rule across every path at once; these are the paths one by one.
@Suite(.serialized)
struct ResetProofTests {
    static let base = URL(string: "https://fake.invalid")!

    /// Ana's phone (its own iCloud Keychain), and a phone on another Apple Account at the choice:
    /// it lacks the key.
    static func phones(_ server: FakeServer, directory: URL? = nil, now: (@Sendable () -> UInt64)? = nil) async throws -> (old: TestDevice, new: TestDevice) {
        let old = await TestDevice.make(transport: server, baseURL: base, secret: "s", directory: directory, now: now, cloud: InMemorySecretStore())
        try await old.signUp(name: "ana", handle: "ana")
        let new = await TestDevice.make(transport: server, baseURL: base, secret: "s", cloud: InMemorySecretStore(), keyWait: 0.1)
        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("the ask") { await new.probe.setupStep == .keyMissing }
        return (old, new)
    }

    func phones(_ server: FakeServer) async throws -> (old: TestDevice, new: TestDevice) { try await Self.phones(server) }

    static func proofs(_ store: InMemorySecretStore, _ account: ID16) throws -> [Data] {
        try store.resetProofNames().filter { $0.kind == .proof && $0.account == account }.compactMap { try store.read(.resetProof($0)) }
    }

    func proofs(_ device: TestDevice, _ account: ID16) throws -> [Data] { try Self.proofs(device.secrets, account) }

    static func kinds(_ store: InMemorySecretStore, of token: Data) throws -> [ResetProofName.Kind] {
        try store.resetProofNames().filter { try store.read(.resetProof($0)) == token }.map(\.kind)
    }

    func signedOut(_ phone: TestDevice) async throws {
        _ = try? await phone.engine.banRule()
        try await eventually("sign in again") { await phone.probe.account == .signInAgain }
    }

    /// Waits until `phone`'s sign-up follow-ups have been answered before `closeForTest` stops the
    /// loops.
    static func waitForSignUpFollowUps(of phone: TestDevice, on server: FakeServer) async throws {
        try await eventually("the old phone's start-up calls") {
            let settings = await server.exact("GET /v1/account/settings") >= 1
            let history = await server.exact("GET /v1/history/records") >= 2
            let unread = await server.exact("GET /v1/unread") >= 1
            let joinCapable = await server.exact("PUT /v1/devices/me/joins") >= 1
            let liveJoins = await server.exact("GET /v1/account/joins/live") >= 2
            let connectedWork = await phone.engine.photoCheckAt != nil
            let historyPasses = await phone.engine.historyReadPasses >= 2
            let joinReported = await phone.engine.joins.reportedCapable
            return settings && history && unread && joinCapable && liveJoins && connectedWork && historyPasses && joinReported
        }
    }

    static func refusing(_ kinds: Set<String>) -> @Sendable (SecretItem) -> Bool {
        { item in
            switch item {
            case .resetProof: kinds.contains("vault")
            case .endedSession: kinds.contains("check")
            case .session: kinds.contains("session")
            case .signOutToken: kinds.contains("signOut")
            default: false
            }
        }
    }

    @Test func aProofIsKeptThroughSignInAgainAndSentWithStartFresh() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        let account = try #require(ID16(uuidString: await old.accountID))
        let oldToken = try #require(try old.secrets.read(.session))
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        #expect(await server.replaceEnded == [nil], "a phone with no proof sends no list")
        try await signedOut(old)
        #expect(try proofs(old, account) == [oldToken])
        // This device only, the app's own group, never synced. Readable after the first unlock, so
        // a locked phone that hears of the end keeps it.
        let name = try #require(try old.secrets.resetProofNames().first)
        let item = SecretItem.resetProof(name)
        #expect(item.group == .appOnly && item.accessibility == .afterFirstUnlockThisDeviceOnly && !item.synchronizable)
        #expect(try old.secrets.read(.session) == nil, "the vault has it: the session's item goes")

        await server.setProofOnReplace(false)
        try await old.engine.signInForDevelopment(name: "ana")
        try await eventually("the old phone's ask") { await old.probe.setupStep == .keyMissing }
        #expect(try proofs(old, account) == [oldToken], "signing in again keeps the proof")
        try await old.engine.replaceAccountKey()
        #expect(await server.replaceEnded.last == .some([Base64URL.encode(oldToken)]))
    }

    @Test func aSessionEndedWithoutProofKeepsNothing() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        try await new.engine.replaceAccountKey()
        try await signedOut(old)
        #expect(try old.secrets.resetProofNames().isEmpty)
    }

    /// The token stays in the session's item. The next start, or signing in again, gives it to the
    /// vault; the start after asks the server.
    @Test func aProofTheKeychainRefusedIsKeptLater() async throws {
        for retry in ["start", "sign-in"] {
            let server = FakeServer()
            let (old, new) = try await phones(server)
            let account = try #require(ID16(uuidString: await old.accountID))
            let oldToken = try #require(try old.secrets.read(.session))
            old.secrets.refusesWrite = Self.refusing(["vault", "check"])
            await server.setProofOnReplace(true)
            try await new.engine.replaceAccountKey()
            try await signedOut(old)
            #expect(try old.secrets.resetProofNames().isEmpty)
            #expect(try old.secrets.read(.session) == oldToken, "the only copy stays where it was")
            old.secrets.refusesWrite = nil
            if retry == "sign-in" {
                try await old.engine.signInForDevelopment(name: "ana")
                #expect(try old.secrets.read(.session) != oldToken)
            }
            await old.engine.checkEndedAccount()
            #expect(try proofs(old, account) == [oldToken], "kept after the \(retry)")
            #expect(try old.secrets.resetProofNames().count == 1, "nothing left to ask about")
        }
    }

    /// The sign-in changes nothing until the Keychain answers.
    @Test func aSignInThatCannotKeepTheEndedTokenFails() async throws {
        for refused in ["read", "write"] {
            let server = FakeServer()
            let (old, new) = try await phones(server)
            let account = try #require(ID16(uuidString: await old.accountID))
            let oldToken = try #require(try old.secrets.read(.session))
            old.secrets.refusesWrite = Self.refusing(["vault"])
            await server.setProofOnReplace(true)
            try await new.engine.replaceAccountKey()
            try await signedOut(old)
            old.secrets.refusesWrite = nil
            if refused == "read" { old.secrets.refusesRead = Self.refusing(["session"]) } else { old.secrets.refusesWrite = Self.refusing(["vault"]) }
            await #expect(throws: MessagesError.server(code: "keychain")) { try await old.engine.signInForDevelopment(name: "ana") }
            #expect(await old.probe.account == .signInAgain)
            old.secrets.refusesRead = nil
            old.secrets.refusesWrite = nil
            #expect(try old.secrets.read(.session) == oldToken, "refused to \(refused): nothing changed")
            try await old.engine.signInForDevelopment(name: "ana")
            await old.engine.checkEndedAccount()
            #expect(try proofs(old, account) == [oldToken])
        }
    }

    /// The token is still in the session's item: the vault takes it before the erase, or nothing is
    /// erased.
    @Test func signOutKeepsTheEndedToken() async throws {
        for keychainBack in [true, false] {
            let server = FakeServer()
            let (old, new) = try await phones(server)
            let account = try #require(ID16(uuidString: await old.accountID))
            let oldToken = try #require(try old.secrets.read(.session))
            old.secrets.refusesWrite = Self.refusing(["vault"])
            await server.setProofOnReplace(true)
            try await new.engine.replaceAccountKey()
            try await signedOut(old)
            if keychainBack { old.secrets.refusesWrite = nil }
            if !keychainBack {
                await #expect(throws: MessagesError.server(code: "keychain")) { try await old.engine.signOut() }
                #expect(await old.probe.account == .signInAgain, "Sign Out erased nothing")
                #expect(try old.secrets.read(.session) == oldToken)
                old.secrets.refusesWrite = nil
            }
            try await old.engine.signOut()
            await old.engine.leavingTask?.value
            // The probe hears the engine's events on its own task.
            try await eventually("signed out") { await old.probe.account == .signedOut }
            await old.engine.checkEndedAccount()
            #expect(try proofs(old, account) == [oldToken], "Keychain back: \(keychainBack)")
        }
    }

    /// It fails before it writes the pending sign-out, which would sign the phone out at the next
    /// start. The session stays live, so "Couldn't sign out." is true.
    @Test func aSignOutTheVaultRefusesChangesNothing() async throws {
        let server = FakeServer()
        let (old, _) = try await phones(server)
        let token = try #require(try old.secrets.read(.session))
        old.secrets.refusesWrite = Self.refusing(["vault"])
        await #expect(throws: MessagesError.server(code: "keychain")) { try await old.engine.signOut() }
        #expect(try old.secrets.signOutTokenIDs().isEmpty, "a pending sign-out was kept by a Sign Out that failed")
        #expect(try old.secrets.read(.session) == token)
        let session = await old.engine.session
        #expect(session != nil && session?.invalid != true, "the session went with a Sign Out that failed")
        old.secrets.refusesWrite = nil
        try await old.engine.signOut()
        await old.engine.leavingTask?.value
        try await eventually("signed out") { await old.probe.account == .signedOut }
    }

    private final class CommitBoundary: @unchecked Sendable {
        private let lock = NSLock()
        private var committed = false

        func markCommitted() {
            lock.withLock { committed = true }
        }

        var isCommitted: Bool {
            lock.withLock { committed }
        }
    }

    /// The read is refused only after the pending sign-out was durably written: Sign Out has
    /// committed, so it succeeds, and the next start erases the session.
    @Test func aSignOutThatRefusesSessionReadAfterCommitSucceedsAndErases() async throws {
        let server = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "reset-signout-boundary-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let (old, _) = try await Self.phones(server, directory: directory)
        let token = try #require(try old.secrets.read(.session))
        let id = try #require(PendingSignOuts.id(of: token))
        // Keep the server from draining the pending sign-out before we inspect the list.
        await server.fail("/v1/devices/me/push", times: 1000)

        let boundary = CommitBoundary()
        let writeHook: @Sendable (SecretItem) -> Bool = { item in
            if case .signOutToken = item {
                boundary.markCommitted()
            }
            return false
        }
        let readHook: @Sendable (SecretItem) -> Bool = { item in
            if case .session = item {
                return boundary.isCommitted
            }
            return false
        }
        old.secrets.refusesWrite = writeHook
        old.secrets.refusesRead = readHook

        try await old.engine.signOut()
        #expect(await old.engine.session == nil, "Sign Out returned without erasing the session locally")
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "session.json").path))
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "messages.sqlite").path))
        await old.engine.leavingTask?.value

        old.secrets.refusesWrite = nil
        old.secrets.refusesRead = nil

        #expect(boundary.isCommitted, "Sign Out did not reach the .keepPending commit boundary")
        let pendingIDs = try await old.engine.readPendingSignOutIDs()
        #expect(pendingIDs == [id], "the pending sign-out was not listed")
        #expect(try PendingSignOuts.readChecked(in: directory) == [id], "the pending sign-out was not written to disk")

        await server.fail("/v1/devices/me/push", times: 0)
        var config = MessagesEngineConfiguration(
            server: .dev, directory: directory, clientHeader: "ios/1/1", secrets: old.secrets, transport: server, devAuthSecret: "s"
        )
        config.baseURL = Self.base
        config.accountKeyWait = 0.1
        config.accountKeyPoll = 0.05
        config.enrollRetryDelay = nil
        let restarted = MessagesEngine(config)
        await restarted.boot()
        await restarted.checkEndedAccount()
        await restarted.retryPendingSignOut()
        #expect(await restarted.session == nil, "the session remained locally after the next start")
        #expect(try old.secrets.read(.session) == nil, "the session token remained after the next start")
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "session.json").path))
        let restartedPendingIDs = try await restarted.readPendingSignOutIDs()
        #expect(restartedPendingIDs.isEmpty, "the pending sign-out did not drain on the next start")
    }

    /// Every check is made before Sign Out writes anything.
    @Test func aSignOutWhosePendingTokenCannotBeReadFinishes() async throws {
        let server = FakeServer()
        let (old, _) = try await phones(server)
        let token = try #require(try old.secrets.read(.session))
        old.secrets.refusesRead = Self.refusing(["signOut"])
        try await old.engine.signOut()
        #expect(try ResetProofVault(old.secrets).holds(token), "the vault does not hold the signed-out token")
        old.secrets.refusesRead = nil
        await old.engine.leavingTask?.value
        try await eventually("signed out") { await old.probe.account == .signedOut }
    }

    /// The phone never heard its session end, and the Keychain refuses both a pending sign-out and
    /// the vault: the token in memory alone could be lost, so nothing is erased.
    @Test func aSignOutThatCannotKeepItsTokenFails() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        let account = try #require(ID16(uuidString: await old.accountID))
        let oldToken = try #require(try old.secrets.read(.session))
        // In the background, the old phone hears nothing of the end by itself.
        try await Self.waitForSignUpFollowUps(of: old, on: server)
        try await old.engine.closeForTest()
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        old.secrets.refusesWrite = Self.refusing(["vault", "signOut"])
        await #expect(throws: MessagesError.server(code: "keychain")) { try await old.engine.signOut() }
        #expect(await old.probe.account != .signedOut, "nothing was erased")
        old.secrets.refusesWrite = nil
        try await old.engine.signOut()
        await old.engine.leavingTask?.value
        await old.engine.checkEndedAccount()
        await old.engine.retryPendingSignOut()
        #expect(try proofs(old, account) == [oldToken])
    }

    /// A refused read is not a token that is gone, so it and its id stay for the next retry.
    @Test func aRefusedReadOfAPendingSignOutLosesNothing() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        let account = try #require(ID16(uuidString: await old.accountID))
        let oldToken = try #require(try old.secrets.read(.session))
        try await Self.waitForSignUpFollowUps(of: old, on: server)
        try await old.engine.closeForTest()
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        await server.fail("/v1/devices/me/push", times: 1000)
        try await old.engine.signOut()
        await old.engine.leavingTask?.value
        let pending = try await old.engine.readPendingSignOutIDs()
        #expect(pending.count == 1)
        await server.fail("/v1/devices/me/push", times: 0)
        old.secrets.refusesRead = Self.refusing(["signOut"])
        await old.engine.retryPendingSignOut()
        old.secrets.refusesRead = nil
        let remainingPending = try await old.engine.readPendingSignOutIDs()
        #expect(remainingPending == pending, "the refused read dropped the pending sign-out")
        #expect(try pending.allSatisfy { try old.secrets.read(.signOutToken($0)) != nil }, "the refused read deleted the token")
        await old.engine.retryPendingSignOut()
        #expect(try proofs(old, account) == [oldToken])
    }

    /// A bare `session_invalid` (a stream connect racing the Start Fresh) cannot say why: the token
    /// is kept to ask about, even when the person signed in again first.
    @Test func aBareAnswerIsAskedAboutAtTheNextStart() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        let account = try #require(ID16(uuidString: await old.accountID))
        let oldToken = try #require(try old.secrets.read(.session))
        // In the background, the old phone hears nothing of the end by itself.
        try await Self.waitForSignUpFollowUps(of: old, on: server)
        try await old.engine.closeForTest()
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        let bare = APIError.http(status: 401, code: "session_invalid", body: Data(#"{"error":"session_invalid","message":""}"#.utf8), retryAfter: nil)
        await old.engine.handleSessionError(bare)
        try await eventually("sign in again") { await old.probe.account == .signInAgain }
        #expect(try old.secrets.resetProofNames().map(\.kind) == [.toAsk])
        #expect(try old.secrets.read(.session) == nil)
        try await old.engine.signInForDevelopment(name: "ana")
        await old.engine.checkEndedAccount()
        #expect(try proofs(old, account) == [oldToken])
        #expect(try old.secrets.resetProofNames().map(\.kind) == [.proof])
    }

    @Test func aTokenAskedAboutThatIsNoProofGoes() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        // In the background, the old phone hears nothing of the end by itself.
        try await Self.waitForSignUpFollowUps(of: old, on: server)
        try await old.engine.closeForTest()
        try await new.engine.replaceAccountKey()
        let bare = APIError.http(status: 401, code: "session_invalid", body: Data(#"{"error":"session_invalid","message":""}"#.utf8), retryAfter: nil)
        await old.engine.handleSessionError(bare)
        #expect(try old.secrets.resetProofNames().count == 1)
        await old.engine.checkEndedAccount()
        #expect(try old.secrets.resetProofNames().isEmpty)
    }

    /// An engine on the same Keychain after Plain was deleted and installed again: its files are
    /// gone (a new folder).
    static func reinstalled(_ store: InMemorySecretStore, server: FakeServer) throws -> (MessagesEngine, URL, String) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "reset-reinstall-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "ResetProofTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        var config = MessagesEngineConfiguration(
            server: .dev, directory: directory, clientHeader: "ios/1/1",
            secrets: FreshInstallSecrets(store, defaults: defaults, directory: directory), transport: server, devAuthSecret: "s"
        )
        config.baseURL = Self.base
        config.accountKeyWait = 0.1
        config.accountKeyPoll = 0.05
        config.enrollRetryDelay = nil
        return (MessagesEngine(config), directory, suite)
    }

    /// The reinstall empties the list of pending sign-outs, so only the item still holds the token.
    @Test func anOfflineSignOutThenAReinstallKeepsTheProof() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        let account = try #require(ID16(uuidString: await old.accountID))
        let oldToken = try #require(try old.secrets.read(.session))
        await old.engine.setActive(false)
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        await server.fail("/v1/devices/me/push", times: 1000)
        try await old.engine.signOut()
        await old.engine.leavingTask?.value
        await server.fail("/v1/devices/me/push", times: 0)
        let (engine, directory, suite) = try Self.reinstalled(old.secrets, server: server)
        defer {
            try? FileManager.default.removeItem(at: directory)
            UserDefaults().removePersistentDomain(forName: suite)
        }
        await engine.boot()
        await engine.checkEndedAccount()
        await engine.retryPendingSignOut()
        #expect(try Self.proofs(old.secrets, account) == [oldToken], "the reinstall lost the offline Sign Out's proof")
    }

    /// It lands between Sign Out's push unregistration and its sign-out, which the server answers
    /// 204 for a session already gone.
    @Test func aSignOutRacingTheFirstStartFreshKeepsTheProof() async throws {
        let server = FakeServer()
        let (old, _) = try await phones(server)
        let account = try #require(ID16(uuidString: await old.accountID))
        let oldToken = try #require(try old.secrets.read(.session))
        await old.engine.setActive(false)
        await server.setProofOnReplace(true)
        await server.setEndsOnPushUnregister(true)
        try await old.engine.signOut()
        await old.engine.leavingTask?.value
        let pendingIDs = try await old.engine.readPendingSignOutIDs()
        #expect(pendingIDs.isEmpty, "the sign-out did not finish")
        await old.engine.checkEndedAccount()
        #expect(try proofs(old, account) == [oldToken], "the 204 dropped the proof")
    }

    /// The Keychain refuses the pending sign-out and the vault: no sign-in writes over the old
    /// token until it can be handed over.
    @Test func aReinstallThatCannotHandOverTheOldSessionNeverOverwritesIt() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        let account = try #require(ID16(uuidString: await old.accountID))
        let oldToken = try #require(try old.secrets.read(.session))
        try await Self.waitForSignUpFollowUps(of: old, on: server)
        try await old.engine.closeForTest()
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        let (engine, directory, suite) = try Self.reinstalled(old.secrets, server: server)
        defer {
            try? FileManager.default.removeItem(at: directory)
            UserDefaults().removePersistentDomain(forName: suite)
        }
        old.secrets.refusesWrite = Self.refusing(["vault", "signOut"])
        await #expect(throws: (any Error).self) { try await engine.signInForDevelopment(name: "ana") }
        #expect(try old.secrets.read(.session) == oldToken, "a sign-in wrote over the old session's token")
        old.secrets.refusesWrite = nil
        try await engine.signInForDevelopment(name: "ana")
        await engine.checkEndedAccount()
        await engine.retryPendingSignOut()
        await engine.checkEndedAccount()
        #expect(try Self.proofs(old.secrets, account) == [oldToken])
    }

    /// The newest is the newest by the server's time, never by the phone's clock.
    @Test func aProofKeptWithTheClockBackIsStillTheNewest() throws {
        let store = InMemorySecretStore()
        let vault = ResetProofVault(store)
        let account = ID16.random()
        let day: UInt64 = 86_400_000
        for i in 0..<8 { try vault.record(Crypto.random32(), .proof(account), nowMs: (100 + UInt64(i)) * day) }
        let newest = Crypto.random32()
        store.refusesDelete = { if case .resetProof = $0 { true } else { false } }
        try vault.record(newest, .answered(.proof(account, endedMs: 200 * day), .none), nowMs: 1 * day)
        store.refusesDelete = nil
        #expect(try vault.proofs(account, nowMs: 1 * day).first == newest, "the clock decided which proof is newest")
        #expect(try vault.proofs(account, nowMs: 1 * day).count == 8)
    }

    /// The token not asked about yet goes with the Start Fresh, and the server decides.
    @Test func aTokenSignedInAgainIsSentBeforeAnyStartAsks() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        let oldToken = try #require(try old.secrets.read(.session))
        await old.engine.setActive(false)
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        await server.setProofOnReplace(false)
        try await old.engine.signInForDevelopment(name: "ana")
        try await eventually("the old phone's ask") { await old.probe.setupStep == .keyMissing }
        try await old.engine.replaceAccountKey()
        #expect(await server.replaceEnded.last == .some([Base64URL.encode(oldToken)]), "the token went unsent")
    }

    /// The answer left before Delete Account emptied the vault.
    @Test func aLateAnswerNeverRefillsAnEmptiedVault() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        await old.engine.setActive(false)
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        await server.setProofOnReplace(false)
        try await old.engine.signInForDevelopment(name: "ana")
        #expect(try !old.secrets.resetProofNames().isEmpty)
        let status = "/v1/account/status"
        await server.holdAnswers(status)
        let asking = Task { await old.engine.checkEndedAccount() }
        try await eventually("the question on its way") { await server.answersWaiting(status) > 0 }
        try await old.engine.deleteAccount()
        #expect(try old.secrets.resetProofNames().isEmpty)
        await server.releaseAnswers(status)
        await asking.value
        #expect(try old.secrets.resetProofNames().isEmpty, "a late answer brought a deleted token back")
    }

    /// "Proof" without saying whose or when, or an unreadable answer: the token is kept to ask
    /// again.
    @Test func anIncompleteAnswerIsNoNo() {
        func word(_ body: String) -> ResetProofVault.Word {
            MessagesEngine.word(APIError.http(status: 401, code: "session_invalid", body: Data(body.utf8), retryAfter: nil), bare: .no)
        }
        #expect(word(#"{"error":"session_invalid","reason":"device_replaced","proof":true}"#) == .cannotSay)
        let account = ID16.random()
        let whose = #""account":"\#(account.uuidString)""#
        #expect(word(#"{"error":"session_invalid","reason":"device_replaced","proof":true,"# + whose + "}") == .cannotSay, "a proof without when")
        #expect(word(#"{"error":"session_invalid","reason":"device_replaced","proof":true,"# + whose + #","ended_ms":1234}"#) == .proof(account, endedMs: 1234))
        #expect(word(#"{"error":"session_invalid","reason":"device_replaced","proof":"yes"}"#) == .cannotSay)
        #expect(word(#"{"error":"session_invalid","reason":"device_removed"}"#) == .no)
        #expect(word(#"{"error":"session_invalid"}"#) == .no)
    }

    /// Its row went after 90 days. It goes at the next start, never on the phone's clock.
    @Test func aProofTheServerNoLongerKnowsGoesOnItsWord() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        let account = try #require(ID16(uuidString: await old.accountID))
        let oldToken = try #require(try old.secrets.read(.session))
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        try await signedOut(old)
        #expect(try proofs(old, account) == [oldToken])
        await old.engine.checkEndedAccount()
        #expect(try proofs(old, account) == [oldToken], "a proof the server still takes went")
        await server.forgetEnded(Base64URL.encode(oldToken))
        await old.engine.checkEndedAccount()
        #expect(try proofs(old, account).isEmpty, "a proof the server no longer takes stayed")
    }

    /// The older build kept a proof's only copy as the check, beside a live session: the next end
    /// keeps its own check only once the older one is in the vault.
    @Test func aNewCheckNeverOverwritesAnOlderBuildsCheck() async throws {
        for refusing in [false, true] {
            let server = FakeServer()
            let (old, new) = try await phones(server)
            let account = try #require(ID16(uuidString: await old.accountID))
            let legacy = Crypto.random32()
            await server.endAsProof(Base64URL.encode(legacy), of: "ana")
            try old.secrets.write(.endedSession, legacy)
            if refusing { old.secrets.refusesWrite = Self.refusing(["vault"]) }
            await server.setProofOnReplace(true)
            try await new.engine.replaceAccountKey()
            try await signedOut(old)
            if refusing {
                old.secrets.refusesWrite = nil
                #expect(try ResetProofVault(old.secrets).check() == legacy, "a refused vault lost the older check")
            } else {
                #expect(try ResetProofVault(old.secrets).holds(legacy), "the older build's check was overwritten")
                await old.engine.checkEndedAccount()
                #expect(try proofs(old, account).contains(legacy), "the older build's proof was not kept")
            }
        }
    }

    @Test func aKeptProofNamedForAnotherAccountStays() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        let account = try #require(ID16(uuidString: await old.accountID))
        let oldToken = try #require(try old.secrets.read(.session))
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        try await signedOut(old)
        try await old.engine.signInForDevelopment(name: "ana")
        #expect(try proofs(old, account) == [oldToken])
        let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore())
        try await ben.signUp(name: "ben", handle: "ben")
        await server.endAsProof(Base64URL.encode(oldToken), of: "ben")
        await old.engine.checkEndedAccount()
        #expect(try proofs(old, account) == [oldToken], "an answer naming another account dropped the proof")
    }

    /// The proof went to the vault, so only the check pass's own ask about kept proofs can drop it;
    /// the test above is answered through the check.
    @Test func aProofThatIsNotTheCheckGoesOnTheServersWord() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        let account = try #require(ID16(uuidString: await old.accountID))
        let oldToken = try #require(try old.secrets.read(.session))
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        try await signedOut(old)
        try await old.engine.signInForDevelopment(name: "ana")
        #expect(try ResetProofVault(old.secrets).check() == nil, "signing in again kept the check credential")
        #expect(try proofs(old, account) == [oldToken], "signing in again dropped the proof")
        await old.engine.checkEndedAccount()
        #expect(try proofs(old, account) == [oldToken], "a proof the server still takes went")
        await server.forgetEnded(Base64URL.encode(oldToken))
        await old.engine.checkEndedAccount()
        #expect(try proofs(old, account).isEmpty, "a proof the server no longer takes stayed")
    }

    /// The answer left before Delete Account emptied the vault. A sign-in waits for any sign-out
    /// pass under way, so no answer is held across it: the passes until then get none, and the pass
    /// that races Delete Account starts after the sign-in.
    @Test func aPendingSignOutsLateAnswerNeverRefillsAnEmptiedVault() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        await old.engine.setActive(false)
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        await server.setProofOnReplace(false)
        let push = "/v1/devices/me/push"
        await server.fail(push, times: 100_000)
        try await old.engine.signOut()
        await old.engine.leavingTask?.value
        try await old.engine.signInForDevelopment(name: "ana")
        let pendingIDs = try await old.engine.readPendingSignOutIDs()
        if pendingIDs.count != 1 {
            // For the failure message.
            let asked = await server.requests.filter { $0.contains("auth") || $0.contains("push") || $0.contains("session") || $0.contains("devices") }
            print("DUMP pending sign-outs \(pendingIDs.count): sign-out tokens \(await server.signOutTokens.count), requests \(asked.suffix(25))")
        }
        #expect(pendingIDs.count == 1, "the sign-out was meant to wait")
        // Held first, then answered: no pass gets its answer unheld.
        await server.holdAnswers(push)
        await server.fail(push, times: 0)
        let pass = Task { await old.engine.retryPendingSignOut() }
        try await eventually("the sign-out's answer on its way") { await server.answersWaiting(push) > 0 }
        try await old.engine.deleteAccount()
        #expect(try old.secrets.resetProofNames().isEmpty)
        await server.releaseAnswers(push)
        await pass.value
        #expect(try old.secrets.resetProofNames().isEmpty, "a late answer brought a deleted token back")
    }

    /// The device key and the enrollment's state included.
    @Test func aStartFreshThatCannotReadItsTokensWritesNothing() async throws {
        let server = FakeServer()
        let (_, new) = try await phones(server)
        let account = try #require(ID16(uuidString: await new.accountID))
        try ResetProofVault(new.secrets).record(Data(repeating: 7, count: 32), .proof(account), nowMs: 1)
        let key = try new.secrets.deviceKey()?.publicKey
        let enrollment = await new.engine.session?.enrollmentKey
        // Quiet (no key watcher asking meanwhile), so the server's count is this call's alone.
        await new.engine.setActive(false)
        let devices = "/v1/accounts/\(account.uuidString)/devices"
        let asked = await server.count(devices)
        new.secrets.refusesRead = Self.refusing(["vault"])
        await #expect(throws: (any Error).self) { try await new.engine.replaceAccountKey() }
        new.secrets.refusesRead = nil
        // Nothing asked of the server either: an earlier attempt left a device key and an
        // enrollment to reuse, so those alone would not show a Start Fresh that ran on without its
        // tokens.
        #expect(await server.count(devices) == asked, "the Start Fresh went on without its tokens")
        #expect(try new.secrets.deviceKey()?.publicKey == key, "a device key was written")
        let currentEnrollment = await new.engine.session?.enrollmentKey
        #expect(currentEnrollment == enrollment, "the enrollment's state changed")
        #expect(try new.secrets.pendingAccountKey(account) == nil)
    }

    /// The proofs fill at most half of what is sent, so the newest tokens to ask about go with
    /// them, the current one first.
    @Test func olderProofsNeverPushOutTheCurrentToken() throws {
        let store = InMemorySecretStore()
        let vault = ResetProofVault(store)
        let account = ID16.random()
        let proofs = (0..<8).map { _ in Crypto.random32() }
        for (i, t) in proofs.enumerated() { try vault.record(t, .proof(account), nowMs: 1_000 + UInt64(i)) }
        let asked = (0..<9).map { _ in Crypto.random32() }
        for (i, t) in asked.enumerated() { try vault.record(t, .unknown(account), nowMs: 2_000 + UInt64(i)) }
        let sent = try vault.startFreshTokens(account, nowMs: 3_000)
        #expect(sent.count == ResetProofName.sendLimit)
        #expect(sent == proofs.reversed() + asked.dropFirst().reversed(), "the current run's token was left out")
    }

    /// The vault has it before the new token is written over it.
    @Test func aTokenWithNoSessionFileIsKeptBeforeASignIn() async throws {
        let server = FakeServer()
        let store = InMemorySecretStore()
        let orphan = Crypto.random32()
        try store.write(.session, orphan)
        let phone = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", secrets: store, cloud: InMemorySecretStore())
        try await phone.signUp(name: "ana", handle: "ana")
        let kept = try store.resetProofNames().contains { try store.read(.resetProof($0)) == orphan }
        #expect(kept, "the sign-in wrote over a token nothing had kept")
    }

    /// The older build kept the ended token only there: a reinstall and a sign-in both hand it to
    /// the vault first.
    @Test func aCheckCredentialAloneIsHandedToTheVault() async throws {
        for path in ["reinstall", "sign-in"] {
            let store = InMemorySecretStore()
            let token = Crypto.random32()
            try store.write(.endedSession, token)
            if path == "reinstall" {
                let suite = "ResetProofTests.\(UUID().uuidString)"
                let defaults = try #require(UserDefaults(suiteName: suite))
                defer { defaults.removePersistentDomain(forName: suite) }
                _ = try FreshInstallSecrets(store, defaults: defaults).read(.session)
            } else {
                let phone = await TestDevice.make(transport: FakeServer(), baseURL: Self.base, secret: "s", secrets: store, cloud: InMemorySecretStore())
                try await phone.signUp(name: "ana", handle: "ana")
            }
            let kept = try store.resetProofNames().contains { try store.read(.resetProof($0)) == token }
            #expect(kept, "\(path): the check credential went without the vault keeping its token")
            #expect(try store.read(.endedSession) == nil)
        }
    }

    /// The new session is written before other accounts' proofs are forgotten. Meanwhile
    /// `startFreshTokens` never sends another account's proof.
    @Test func aSignInWhoseCleanupFailsFinishesAtTheNextStart() async throws {
        let server = FakeServer()
        let (old, _) = try await phones(server)
        let account = try #require(ID16(uuidString: await old.accountID))
        let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore())
        try await ben.signUp(name: "ben", handle: "ben")
        let other = try #require(ID16(uuidString: await ben.accountID))
        let otherProof = Crypto.random32()
        await server.endAsProof(Base64URL.encode(otherProof), of: "ben")
        try ResetProofVault(old.secrets).record(otherProof, .proof(other), nowMs: 1)
        let token = try old.secrets.read(.session)
        old.secrets.refusesDelete = Self.refusing(["vault"])
        try await old.engine.signInForDevelopment(name: "ana")
        #expect(try old.secrets.read(.session) != token, "the sign-in failed after writing the session")
        #expect(try !ResetProofVault(old.secrets).startFreshTokens(account, nowMs: 2).contains(otherProof), "another account's proof would be sent")
        old.secrets.refusesDelete = nil
        await old.engine.checkEndedAccount()
        #expect(try old.secrets.resetProofNames().allSatisfy { $0.account != other })
    }

    /// The heard answer is held until Sign Out has erased, then lands.
    @Test func aHeardEndRacingSignOutKeepsTheProof() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        let account = try #require(ID16(uuidString: await old.accountID))
        let oldToken = try #require(try old.secrets.read(.session))
        await old.engine.setActive(false)
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        let status = "/v1/account/status"
        await server.holdAnswers(status)
        let hearing = Task { _ = try? await old.engine.banRule() }
        try await eventually("the answer held") { await server.answersWaiting(status) > 0 }
        try await old.engine.signOut()
        await old.engine.leavingTask?.value
        await server.releaseAnswers(status)
        await hearing.value
        await old.engine.checkEndedAccount()
        #expect(try proofs(old, account) == [oldToken])
    }

    /// It is the only copy of a token: Sign Out erases nothing while the vault cannot take it.
    @Test func signOutHandsTheCheckCredentialToTheVaultFirst() async throws {
        let server = FakeServer()
        let (old, _) = try await phones(server)
        let legacy = Crypto.random32()
        try old.secrets.write(.endedSession, legacy)
        old.secrets.refusesWrite = Self.refusing(["vault"])
        await #expect(throws: (any Error).self) { try await old.engine.signOut() }
        #expect(try old.secrets.read(.endedSession) == legacy, "the check went without the vault keeping it")
        #expect(await old.probe.account != .signedOut, "Sign Out erased while the vault refused")
        old.secrets.refusesWrite = nil
        try await old.engine.signOut()
        await old.engine.leavingTask?.value
        let kept = try old.secrets.resetProofNames().contains { try old.secrets.read(.resetProof($0)) == legacy }
        #expect(kept)
    }

    /// A full room of older proofs and a full room of newer tokens, each a proof by the server's
    /// word: the start's check pass promotes the newer ones, which push the older out.
    @Test func aCheckPassKeepsTheNewestProofs() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        let account = try #require(ID16(uuidString: await old.accountID))
        let current = try #require(try old.secrets.read(.session))
        // Kept long before this run (the engine's clock is the real one).
        let vault = ResetProofVault(old.secrets)
        let older = (0..<ResetProofName.limit).map { _ in Crypto.random32() }
        let newer = (0..<ResetProofName.limit).map { _ in Crypto.random32() }
        for (i, t) in older.enumerated() { try vault.record(t, .proof(account), nowMs: 1_000 + UInt64(i)) }
        for (i, t) in newer.enumerated() { try vault.record(t, .unknown(account), nowMs: 2_000 + UInt64(i)) }
        for t in older + newer { await server.endAsProof(Base64URL.encode(t), of: "ana") }
        // The current token is the newest proof, and the oldest makes room for it.
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        await server.setProofOnReplace(false)
        try await signedOut(old)
        await old.engine.checkEndedAccount()
        try await old.engine.signInForDevelopment(name: "ana")
        try await eventually("the old phone's ask") { await old.probe.setupStep == .keyMissing }
        try await old.engine.replaceAccountKey()
        let sent = try #require(await server.replaceEnded.last ?? nil)
        #expect(sent.contains(Base64URL.encode(current)), "the current run's token went unsent")
        // The newest of the newer ones fill the room with it; the oldest of them went for it.
        let newest = Set(([current] + newer.dropFirst()).map(Base64URL.encode))
        #expect(Set(sent) == newest, "an older proof came back over a newer one")
    }

    /// Its place is when the server ended its session, not when it was answered.
    @Test func aPromotedTokenKeepsItsPlace() throws {
        let store = InMemorySecretStore()
        let vault = ResetProofVault(store)
        let account = ID16.random()
        let asked = Crypto.random32()
        try vault.record(asked, .unknown(account), nowMs: 1_000)
        let later = (0..<7).map { _ in Crypto.random32() }
        for (i, t) in later.enumerated() { try vault.record(t, .proof(account), nowMs: 2_000 + UInt64(i)) }
        try vault.record(asked, .answered(.proof(account, endedMs: 1_500), .none), nowMs: 3_000)
        #expect(try vault.proofs(account, nowMs: 3_000) == Array(later.reversed()) + [asked], "promoting made it the newest")
        let newest = Crypto.random32()
        try vault.record(newest, .proof(account), nowMs: 4_000)
        #expect(try vault.proofs(account, nowMs: 4_000) == [newest] + Array(later.reversed()), "a newer proof went in its place")
    }

    /// It stays under the first account, and its copies never push another proof out.
    @Test func aTokenNamedForManyAccountsKeepsOnePlace() throws {
        let store = InMemorySecretStore()
        let vault = ResetProofVault(store)
        let owner = ID16.random(), first = ID16.random()
        let kept = Crypto.random32(), named = Crypto.random32()
        try vault.record(kept, .proof(owner), nowMs: 1_000)
        try vault.record(named, .proof(first), nowMs: 2_000)
        for i in 0..<ResetProofName.limit { try vault.record(named, .proof(ID16.random()), nowMs: 3_000 + UInt64(i)) }
        #expect(try vault.proofs(owner, nowMs: 4_000) == [kept], "another account's answers pushed out the owner's proof")
        #expect(try vault.proofs(first, nowMs: 4_000) == [named])
        #expect(try store.resetProofNames().count == 2, "one token took more than one place")
    }

    @Test func aPromotedTokenOlderThanAFullRoomGoesItself() throws {
        let store = InMemorySecretStore()
        let vault = ResetProofVault(store)
        let account = ID16.random()
        let asked = Crypto.random32()
        try vault.record(asked, .unknown(account), nowMs: 1_000)
        let later = (0..<ResetProofName.limit).map { _ in Crypto.random32() }
        for (i, t) in later.enumerated() { try vault.record(t, .proof(account), nowMs: 2_000 + UInt64(i)) }
        try vault.record(asked, .answered(.proof(account, endedMs: 1_500), .none), nowMs: 3_000)
        #expect(try vault.proofs(account, nowMs: 3_000) == Array(later.reversed()), "a newer proof went for an older one")
        #expect(try store.resetProofNames().count == ResetProofName.limit, "the room holds more than its eight")
        #expect(try Self.kinds(store, of: asked).isEmpty, "the promoted token stayed past the room")
    }

    /// Tokens to ask about have no room limit.
    @Test func theNextReadFinishesAnInterruptedEviction() throws {
        let store = InMemorySecretStore()
        let vault = ResetProofVault(store)
        let account = ID16.random()
        let tokens = (0..<9).map { _ in Crypto.random32() }
        for (i, t) in tokens.prefix(8).enumerated() { try vault.record(t, .proof(account), nowMs: 1_000 + UInt64(i)) }
        store.refusesDelete = { if case .resetProof = $0 { true } else { false } }
        try vault.record(tokens[8], .proof(account), nowMs: 2_000)
        store.refusesDelete = nil
        #expect(try store.resetProofNames().count == 9, "the delete was meant to fail")
        _ = try vault.toCheck(nowMs: 3_000)
        #expect(try store.resetProofNames().count == ResetProofName.limit, "the read left the room over full")
        #expect(try !vault.holds(tokens[0]), "the oldest stayed")
        #expect(try tokens.dropFirst().allSatisfy { try vault.holds($0) }, "a newer one went")

        let asked = (0..<20).map { _ in Crypto.random32() }
        for (i, t) in asked.enumerated() { try vault.record(t, .unknown(account), nowMs: 4_000 + UInt64(i)) }
        #expect(try Set(vault.toAsk(nowMs: 5_000)) == Set(asked), "a token not asked about yet was let go")
    }

    /// The check is a token's only copy, and the server says "proof" without a reason.
    @Test func aCheckIsKeptWhenTheVaultCannotTakeItsAnswer() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        let oldToken = try #require(try old.secrets.read(.session))
        await server.setProofOnReplace(true)
        await server.setDropsReasonOnProof(true)
        try await new.engine.replaceAccountKey()
        // The old phone heard the end and kept the token as its check, as an older build did.
        try old.secrets.write(.endedSession, oldToken)
        for name in try old.secrets.resetProofNames() { try old.secrets.delete(.resetProof(name)) }
        old.secrets.refusesWrite = Self.refusing(["vault"])
        await old.engine.checkEndedAccount()
        old.secrets.refusesWrite = nil
        #expect(try old.secrets.read(.endedSession) == oldToken, "the check went though the vault never took its answer")
    }

    /// The answer left before another account signed in, which cleared Ana's token. The sign-in
    /// runs on its own task and the answer is released once the token went, as a sign-in can wait
    /// for the sign-out pass under way.
    @Test func anotherAccountsSignInStopsALateSignOutAnswer() async throws {
        let server = FakeServer()
        let phone = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore())
        try await phone.signUp(name: "ana", handle: "ana")
        // The server takes the sign-out, but its 204 is held: the vault has her token to ask about
        // meanwhile.
        let signOut = "/v1/auth/sign-out"
        await server.holdAnswers(signOut)
        try await phone.engine.signOut()
        try await eventually("the sign-out's answer on its way") { await server.answersWaiting(signOut) > 0 }
        #expect(try phone.secrets.resetProofNames().count == 1)
        let signingIn = Task { try await phone.engine.signInForDevelopment(name: "ben") }
        try await eventually("Ben's sign-in cleared Ana's token") { (try? phone.secrets.resetProofNames().isEmpty) == true }
        await server.releaseAnswers(signOut)
        try await signingIn.value
        await phone.engine.leavingTask?.value
        let pendingIDs = try await phone.engine.readPendingSignOutIDs()
        #expect(pendingIDs.isEmpty, "the sign-out's answer never landed")
        #expect(try phone.secrets.resetProofNames().isEmpty, "a late answer brought Ana's token back")
    }

    /// The 204 left before Delete Account emptied the vault. The pending sign-out is another live
    /// session of Ana's (a deleted install's, say): this phone's own token could be ended by the
    /// enrollment of the sign-in that Delete Account needs, and its answer would not be a 204.
    @Test func aConfirmedSignOutsLateAnswerNeverRefillsAnEmptiedVault() async throws {
        let server = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "reset-proof-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (old, new) = try await Self.phones(server, directory: directory)
        let account = try #require(ID16(uuidString: await old.accountID))
        let token = try #require(try new.secrets.read(.session))
        let id = try #require(PendingSignOuts.id(of: token))
        try old.secrets.write(.signOutToken(id), token)
        try PendingSignOuts.write([id], in: directory)
        try ResetProofVault(old.secrets).record(token, .unknown(account), nowMs: 1)
        let signOut = "/v1/auth/sign-out"
        await server.holdAnswers(signOut)
        let pass = Task { await old.engine.retryPendingSignOut() }
        // Held at the sign-out: the push before it was answered 2xx, so the outcome is a 204.
        try await eventually("the sign-out's answer on its way") { await server.answersWaiting(signOut) > 0 }
        try await old.engine.deleteAccount()
        #expect(try old.secrets.resetProofNames().isEmpty)
        await server.releaseAnswers(signOut)
        await pass.value
        #expect(try old.secrets.resetProofNames().isEmpty, "a late answer brought a deleted token back")
    }

    /// The sign-in lands while Sign Out's flush is held. Sign Out's own 3 s bound could end the
    /// wait first on a stalled Mac; then it erases the old session before the sign-in, and every
    /// check below still holds.
    @Test func aSignOutOvertakenByASignInKeepsTheNewSession() async throws {
        let server = FakeServer()
        let phone = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore())
        try await phone.signUp(name: "ana", handle: "ana")
        try await phone.engine.closeForTest()
        let oldToken = try #require(try phone.secrets.read(.session))
        // A saved name the account lacks (its write failed): Sign Out's flush sends it, and the
        // read it starts with waits.
        let profile = "/v1/account/profile"
        await server.fail(profile, times: 1)
        try await phone.engine.setProfile(MessagesProfile(name: "Ana"))
        await server.hold(profile)
        let leaving = Task { try await phone.engine.signOut() }
        try await eventually("the flush waits") { await server.waitingCount(profile) > 0 }
        let generation = await phone.engine.currentSessionKey.generation
        let signingIn = Task { try await phone.engine.signInForDevelopment(name: "ana") }
        try await eventually("signed in again") { await phone.engine.currentSessionKey.generation > generation }
        await server.release(profile)
        try await signingIn.value
        if case .failure(let error) = await leaving.result {
            #expect((error as? MessagesError) == MessagesError.server(code: "superseded"))
        }
        let newToken = try #require(await phone.engine.token, "Sign Out erased the new session")
        #expect(Base64URL.decode(newToken) != oldToken)
        #expect(try phone.secrets.read(.session) == Base64URL.decode(newToken), "Sign Out erased the new session's token")
        #expect(try ResetProofVault(phone.secrets).holds(oldToken), "the old token went unkept")
    }

    @Test func aReinstallKeepsTheEndedToken() async throws {
        let server = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "reset-proof-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (old, new) = try await Self.phones(server)
        let account = try #require(ID16(uuidString: await old.accountID))
        let oldToken = try #require(try old.secrets.read(.session))
        old.secrets.refusesWrite = Self.refusing(["vault", "check"])
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        try await signedOut(old)
        old.secrets.refusesWrite = nil
        let suite = "ResetProofTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let reinstalled = FreshInstallSecrets(old.secrets, defaults: defaults, directory: directory)
        var config = MessagesEngineConfiguration(
            server: .dev, directory: directory, clientHeader: "ios/1/1", secrets: reinstalled, transport: server, devAuthSecret: "s"
        )
        config.baseURL = Self.base
        let engine = MessagesEngine(config)
        // The vault's first read runs the new install's check, which keeps the old session as a
        // pending sign-out; the retry sends it.
        await engine.boot()
        await engine.checkEndedAccount()
        await engine.retryPendingSignOut()
        #expect(try Self.proofs(old.secrets, account) == [oldToken])
        #expect(try PendingSignOuts.readChecked(in: directory).isEmpty)
    }

    /// It never goes without them.
    @Test func aStartFreshThatCannotReadItsProofsSendsNothing() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        try await signedOut(old)
        await server.setProofOnReplace(false)
        try await old.engine.signInForDevelopment(name: "ana")
        try await eventually("the old phone's ask") { await old.probe.setupStep == .keyMissing }
        let sent = await server.replaceEnded.count
        old.secrets.refusesRead = Self.refusing(["vault"])
        await #expect(throws: MessagesError.server(code: "keychain")) { try await old.engine.replaceAccountKey() }
        #expect(await server.replaceEnded.count == sent)
        let account = try #require(ID16(uuidString: await old.accountID))
        #expect(try old.secrets.pendingAccountKey(account) == nil, "no key was made")
        old.secrets.refusesRead = nil
        try await old.engine.replaceAccountKey()
        #expect(await server.replaceEnded.count == sent + 1)
    }

    /// The answer carries the proof and the account, kept before the token goes. With the Keychain
    /// refusing, the sign-out stays pending.
    @Test func aPendingSignOutKeepsItsProof() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        let account = try #require(ID16(uuidString: await old.accountID))
        let oldToken = try #require(try old.secrets.read(.session))
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        let directory = FileManager.default.temporaryDirectory.appending(path: "reset-proof-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let other = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", directory: directory, cloud: InMemorySecretStore())
        let id = try #require(PendingSignOuts.id(of: oldToken))
        try other.secrets.write(.signOutToken(id), oldToken)
        try PendingSignOuts.write([id], in: directory)
        other.secrets.refusesWrite = Self.refusing(["vault"])
        await other.engine.retryPendingSignOut()
        #expect(try PendingSignOuts.readChecked(in: directory) == [id], "still pending")
        other.secrets.refusesWrite = nil
        await other.engine.retryPendingSignOut()
        #expect(try proofs(other, account) == [oldToken])
        #expect(try PendingSignOuts.readChecked(in: directory).isEmpty)
    }

    /// The token is only a pending sign-out, outside the vault. The updated app's first try,
    /// offline too, puts it in the vault, so a reinstall (which deletes the list) still finds the
    /// proof.
    @Test func anOlderBuildsPendingSignOutGoesToTheVaultBeforeTheNetwork() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        let account = try #require(ID16(uuidString: await old.accountID))
        let oldToken = try #require(try old.secrets.read(.session))
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        let directory = FileManager.default.temporaryDirectory.appending(path: "reset-proof-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let other = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", directory: directory, cloud: InMemorySecretStore())
        let id = try #require(PendingSignOuts.id(of: oldToken))
        try other.secrets.write(.signOutToken(id), oldToken)
        try PendingSignOuts.write([id], in: directory)
        // The first call of a sign-out, the push's removal, never reaches the server.
        let push = "/v1/devices/me/push"
        await server.fail(push, times: 1000)
        await other.engine.retryPendingSignOut()
        #expect(try PendingSignOuts.readChecked(in: directory) == [id], "an unanswered sign-out stays pending")
        #expect(try ResetProofVault(other.secrets).holds(oldToken), "the offline try left the token outside the vault")
        await server.fail(push, times: 0)
        let (engine, again, suite) = try Self.reinstalled(other.secrets, server: server)
        defer {
            try? FileManager.default.removeItem(at: again)
            UserDefaults().removePersistentDomain(forName: suite)
        }
        await engine.boot()
        await engine.checkEndedAccount()
        #expect(try Self.proofs(other.secrets, account) == [oldToken], "the reinstall lost the older build's proof")
    }

    /// Reinstalled before the updated app ever tried it.
    @Test func aReinstallFindsAnOlderBuildsPendingSignOutByItsItem() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        let account = try #require(ID16(uuidString: await old.accountID))
        let oldToken = try #require(try old.secrets.read(.session))
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        let store = InMemorySecretStore()
        let id = try #require(PendingSignOuts.id(of: oldToken))
        try store.write(.signOutToken(id), oldToken)
        let (engine, directory, suite) = try Self.reinstalled(store, server: server)
        defer {
            try? FileManager.default.removeItem(at: directory)
            UserDefaults().removePersistentDomain(forName: suite)
        }
        await engine.boot()
        #expect(try ResetProofVault(store).holds(oldToken), "the reinstall left the token outside the vault")
        await engine.checkEndedAccount()
        await engine.retryPendingSignOut()
        #expect(try Self.proofs(store, account) == [oldToken], "the reinstall lost the older build's proof")
        #expect(try PendingSignOuts.readChecked(in: directory).isEmpty, "the sign-out was never finished")
    }

    /// Proofs are the signed-in account's only.
    @Test func anotherAccountsPendingSignOutKeepsNoProof() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        let oldToken = try #require(try old.secrets.read(.session))
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        let directory = FileManager.default.temporaryDirectory.appending(path: "reset-proof-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", directory: directory, cloud: InMemorySecretStore())
        try await ben.signUp(name: "ben", handle: "ben")
        let id = try #require(PendingSignOuts.id(of: oldToken))
        try ben.secrets.write(.signOutToken(id), oldToken)
        try PendingSignOuts.write([id], in: directory)
        await ben.engine.retryPendingSignOut()
        #expect(try PendingSignOuts.readChecked(in: directory).isEmpty)
        #expect(try ben.secrets.resetProofNames().isEmpty)
    }

    @Test func anotherAccountsSignInForgetsTheProofs() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        try await signedOut(old)
        #expect(try old.secrets.resetProofNames().count == 1)
        // Someone else's account on this phone: kept while the person decides, gone once they
        // choose it.
        await #expect(throws: MessagesError.differentAccount) { try await old.engine.signInForDevelopment(name: "ben") }
        #expect(try old.secrets.resetProofNames().count == 1)
        try await old.engine.confirmAccountSwitch()
        #expect(try old.secrets.resetProofNames().isEmpty)
    }

    /// Once: a later answer naming yet another account changes nothing.
    @Test func aTokenUnderNoAccountTakesTheAccountTheServerNames() throws {
        let store = InMemorySecretStore()
        let vault = ResetProofVault(store)
        let token = Crypto.random32(), account = ID16.random(), other = ID16.random()
        try vault.record(token, .unknown(ResetProofVault.unknownAccount), nowMs: 1_000)
        let before = try #require(try store.resetProofNames().first)
        try vault.record(token, .unknown(account), nowMs: 5_000)
        let names = try store.resetProofNames()
        #expect(names.count == 1)
        #expect(names.first?.kind == .toAsk && names.first?.account == account && names.first?.keptAtMs == before.keptAtMs)
        try vault.record(token, .unknown(other), nowMs: 9_000)
        #expect(try store.resetProofNames().map(\.account) == [account])
        #expect(try vault.startFreshTokens(account, nowMs: 9_000) == [token])
    }

    /// Interrupted between its write and its delete, the move leaves two names of one token in a
    /// full room: they count as one.
    @Test func aMoveThatCouldNotFinishTakesNoOtherTokensPlace() throws {
        let store = InMemorySecretStore()
        let vault = ResetProofVault(store)
        let account = ID16.random()
        let tokens = (0..<ResetProofName.limit).map { _ in Crypto.random32() }
        for (i, token) in tokens.enumerated() {
            try vault.record(token, .unknown(ResetProofVault.unknownAccount), nowMs: UInt64(1_000 + i))
        }
        let moved = tokens[3]
        let old = try #require(try store.resetProofNames().first { (try? store.read(.resetProof($0))) == moved })
        try store.write(.resetProof(ResetProofName(.toAsk, account: account, keptAtMs: old.keptAtMs, id: old.id)), moved)
        #expect(try store.resetProofNames().count == ResetProofName.limit + 1)
        let asked = try vault.toAsk(nowMs: 9_000)
        #expect(Set(asked) == Set(tokens), "a token lost its place to a name of another")
        let names = try store.resetProofNames()
        #expect(names.count == ResetProofName.limit)
        #expect(names.first { $0.id == old.id }?.account == account)
    }

    /// The Keychain will not delete the hidden name, so the name the token is kept by must not go
    /// first, or the hidden one would come back as a token of its own.
    @Test func aHiddenNameNeverOutlivesItsToken() throws {
        let store = InMemorySecretStore()
        let vault = ResetProofVault(store)
        let tokens = (0..<ResetProofName.limit).map { _ in Crypto.random32() }
        for (i, token) in tokens.enumerated() {
            try vault.record(token, .unknown(ResetProofVault.unknownAccount), nowMs: UInt64(1_000 + i))
        }
        let oldest = tokens[0], moved = tokens[1]
        let asked = try #require(try store.resetProofNames().first { (try? store.read(.resetProof($0))) == moved })
        try store.write(.resetProof(ResetProofName(.proof, account: ID16.random(), keptAtMs: asked.keptAtMs, id: asked.id)), moved)
        store.refusesDelete = { item in
            if case .resetProof(let name) = item { return name == asked }
            return false
        }
        try vault.record(moved, .notProof, nowMs: 5_000)
        try vault.record(Crypto.random32(), .unknown(ResetProofVault.unknownAccount), nowMs: 6_000)
        store.refusesDelete = nil
        #expect(try vault.toAsk(nowMs: 7_000).contains(oldest), "the oldest token lost its place to a hidden name")
    }

    /// Nine proofs, left by an eviction that stopped, and the oldest token's answer coming in. A
    /// listing that works evicts the oldest and never renews it over a newer proof.
    @Test func aListingThatFailsEvictsNothing() throws {
        let store = InMemorySecretStore()
        let vault = ResetProofVault(store)
        let account = ID16.random()
        let tokens = (0...ResetProofName.limit).map { _ in Crypto.random32() }
        for (i, token) in tokens.enumerated() {
            // Its name as the vault writes it, from a vault of its own.
            let alone = InMemorySecretStore()
            try ResetProofVault(alone).record(token, .proof(account), nowMs: UInt64(1_000 + i))
            let name = try #require(try alone.resetProofNames().first)
            try store.write(.resetProof(name), token)
        }
        #expect(try store.resetProofNames().count == ResetProofName.limit + 1)
        store.refusesListing = { true }
        #expect(throws: (any Error).self) { try vault.record(tokens[0], .proof(account), nowMs: 9_000) }
        store.refusesListing = nil
        #expect(try store.resetProofNames().count == ResetProofName.limit + 1, "a failed listing changed something")
        try vault.record(tokens[0], .proof(account), nowMs: 9_000)
        let kept = try vault.proofs(account, nowMs: 9_500)
        #expect(Set(kept) == Set(tokens.dropFirst()), "the oldest was renewed over a newer proof")
        #expect(try store.resetProofNames().count == ResetProofName.limit)
        #expect(try Self.kinds(store, of: tokens[0]).isEmpty, "the oldest was not let go")
    }

    /// A proof let go past the room is found again (the check credential, a pending sign-out's
    /// item, a late answer, or an old name whose delete failed). The server's answer puts it back
    /// in its own place, the oldest, so it goes again and never pushes out a newer proof.
    @Test func aTokenPastTheRoomIsNeverKeptAgain() throws {
        let store = InMemorySecretStore()
        let vault = ResetProofVault(store)
        let account = ID16.random()
        let proofs = (0..<ResetProofName.limit).map { _ in Crypto.random32() }
        for (i, token) in proofs.enumerated() { try vault.record(token, .proof(account), nowMs: UInt64(1_000 + i)) }
        let oldest = proofs[0]
        let pending = try #require(PendingSignOuts.id(of: oldest))
        try store.write(.endedSession, oldest)
        try store.write(.signOutToken(pending), oldest)
        let newer = Crypto.random32()
        try vault.record(newer, .unknown(ResetProofVault.unknownAccount), nowMs: 2_000)
        try vault.record(newer, .proof(account), nowMs: 2_001)
        let room = Set(proofs.dropFirst() + [newer])
        #expect(Set(try vault.proofs(account, nowMs: 2_002)) == room)
        func answered() throws { try vault.record(oldest, .answered(.proof(account, endedMs: 1_000), .none), nowMs: 3_000) }
        // One to ask about, so the places that hold it may go.
        try vault.sweep(holder: { _ in .none }, liveSession: true, nowMs: 3_001)
        #expect(try vault.holds(oldest), "a sweep did not keep what it found")
        #expect(Set(try vault.proofs(account, nowMs: 3_002)) == room)
        try answered()
        #expect(Set(try vault.proofs(account, nowMs: 3_003)) == room, "a token past the room was kept again")
        #expect(try !vault.holds(oldest))
        try store.delete(.endedSession)
        try store.delete(.signOutToken(pending))
        try vault.sweep(holder: { _ in .none }, liveSession: true, nowMs: 4_000)
        try answered()
        #expect(Set(try vault.proofs(account, nowMs: 4_001)) == room, "a late answer pushed out a newer proof")
        #expect(try !vault.holds(oldest))
        // An eviction whose delete failed leaves the old proof's name.
        let newest = Crypto.random32()
        store.refusesDelete = { if case .resetProof = $0 { true } else { false } }
        try vault.record(newest, .proof(account), nowMs: 5_000)
        store.refusesDelete = nil
        let evicted = try #require(proofs.dropFirst().first)
        #expect(try vault.holds(evicted), "the delete was meant to fail")
        try vault.record(evicted, .answered(.proof(account, endedMs: 1_001), .none), nowMs: 5_001)
        try vault.record(evicted, .found(.none), nowMs: 5_002)
        #expect(Set(try vault.proofs(account, nowMs: 5_003)) == Set(proofs.dropFirst(2) + [newer, newest]), "an evicted proof came back")
        try vault.record(evicted, .answered(.proof(account, endedMs: 1_001), .none), nowMs: 5_004)
        #expect(Set(try vault.proofs(account, nowMs: 5_005)) == Set(proofs.dropFirst(2) + [newer, newest]), "an evicted proof came back")
    }

    @Test func deleteAccountForgetsTheProofs() async throws {
        let store = InMemorySecretStore()
        let vault = ResetProofVault(store)
        let account = ID16.random(), other = ID16.random()
        try vault.record(Crypto.random32(), .proof(account), nowMs: 1_000)
        try vault.record(Crypto.random32(), .unknown(other), nowMs: 2_000)
        try store.deleteEverything(account: account)
        #expect(try store.resetProofNames().isEmpty)
    }

    @Test func theVaultKeepsEightWhateverTheClockSays() async throws {
        let store = InMemorySecretStore()
        let vault = ResetProofVault(store)
        let account = ID16.random()
        let day: UInt64 = 86_400_000
        let oldest = Crypto.random32()
        try vault.record(oldest, .proof(account), nowMs: 1 * day)
        var tokens: [Data] = []
        for i in 0..<8 {
            let t = Crypto.random32()
            tokens.append(t)
            try vault.record(t, .proof(account), nowMs: (2 + UInt64(i)) * day)
        }
        #expect(try vault.proofs(account, nowMs: 10 * day) == tokens.reversed())
        try vault.record(tokens[7], .proof(account), nowMs: 20 * day)
        try vault.record(tokens[7], .unknown(account), nowMs: 20 * day)
        #expect(try store.resetProofNames().count == 8)
        // A clock far ahead (set wrong, or 90 days on): only the server's word or the room decides.
        #expect(try vault.proofs(account, nowMs: 400 * day) == tokens.reversed())
        #expect(try store.resetProofNames().count == 8)
        let late = Crypto.random32()
        try vault.record(late, .proof(account), nowMs: 400 * day)
        #expect(try vault.proofs(account, nowMs: 1 * day) == [late] + Array(tokens.dropFirst().reversed()))
        #expect(throws: SecretStoreError.appOnly) { try store.view(as: .appExtension).resetProofNames() }
    }

    /// A proof dated after now stays.
    @Test func aClockSetBackKeepsTheProofs() throws {
        let store = InMemorySecretStore()
        let vault = ResetProofVault(store)
        let account = ID16.random()
        let token = Crypto.random32()
        try vault.record(token, .proof(account), nowMs: 50_000_000)
        #expect(try vault.proofs(account, nowMs: 1_000) == [token])
        #expect(try vault.toAsk(nowMs: 1_000).isEmpty)
    }

    /// A refused read is never "no proof", and a full room whose oldest cannot go still takes the
    /// new token.
    @Test func theVaultsFailuresLoseNothing() throws {
        let store = InMemorySecretStore()
        let vault = ResetProofVault(store)
        let account = ID16.random()
        let kept = Crypto.random32()
        try vault.record(kept, .proof(account), nowMs: 1_000)
        store.refusesRead = { if case .resetProof = $0 { true } else { false } }
        #expect(throws: SecretStoreError.keychain(-25308)) { try vault.proofs(account, nowMs: 2_000) }
        store.refusesRead = nil
        store.refusesWrite = { if case .resetProof = $0 { true } else { false } }
        #expect(throws: SecretStoreError.keychain(-25308)) { try vault.record(Crypto.random32(), .proof(account), nowMs: 2_000) }
        #expect(throws: SecretStoreError.keychain(-25308)) { try vault.record(Crypto.random32(), .unknown(account), nowMs: 2_000) }
        store.refusesWrite = nil
        store.refusesDelete = { _ in true }
        var all = [kept]
        for i in 0..<8 {
            let t = Crypto.random32()
            all.append(t)
            try vault.record(t, .proof(account), nowMs: 3_000 + UInt64(i))
        }
        #expect(try store.resetProofNames().count == 9, "a delete that fails keeps one more, never one less")
        store.refusesDelete = nil
        #expect(try vault.proofs(account, nowMs: 4_000).count == 8)
    }

    @Test func aProofsNameReadsBack() throws {
        for kind in [ResetProofName.Kind.proof, .toAsk] {
            let name = ResetProofName(kind, account: ID16.random(), keptAtMs: 1_765_000_000_000, id: ID16.random())
            #expect(ResetProofName(itemName: SecretItem.resetProof(name).account) == name)
        }
        #expect(ResetProofName(itemName: "kept-account-key.00") == nil)
    }

    /// The candidates exceed `sendLimit`, and the oldest token to ask about is the current run's
    /// proof: Start Fresh asks about the unresolved ones first.
    @Test func theCurrentTokenIsSentWhenTheCandidatesOverflow() async throws {
        let server = FakeServer()
        let (_, new) = try await phones(server)
        let account = try #require(ID16(uuidString: await new.accountID))
        let vault = ResetProofVault(new.secrets)
        for i in 0..<ResetProofName.limit {
            try vault.record(Crypto.random32(), .proof(account), nowMs: 1_000 + UInt64(i))
        }
        let current = Crypto.random32()
        try vault.record(current, .unknown(account), nowMs: 2_000)
        for i in 0..<8 {
            try vault.record(Crypto.random32(), .unknown(account), nowMs: 2_001 + UInt64(i))
        }
        await server.endAsProof(Base64URL.encode(current), of: "ana")
        try await new.engine.replaceAccountKey()
        let sent = try #require(await server.replaceEnded.last ?? nil)
        #expect(sent.count <= ResetProofName.sendLimit)
        #expect(sent.contains(Base64URL.encode(current)), "the oldest to-ask token was omitted")
    }

    /// It is a sign-out that did not finish. A status check would extend its 90-day expiry, so it
    /// is signed out on the server instead, and stays in the vault until the next start hears
    /// `session_invalid`.
    @Test func aLiveTokenInTheVaultIsSignedOut() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        let account = try #require(ID16(uuidString: await new.accountID))
        let stale = try #require(try old.secrets.read(.session))
        let own = try #require(try new.secrets.read(.session))
        #expect(stale != own)
        try ResetProofVault(new.secrets).record(stale, .unknown(account), nowMs: 1_000)
        await new.engine.checkEndedAccount()
        func status(of raw: Data) async throws -> Int {
            var request = URLRequest(url: Self.base.appending(path: "v1/account/status"))
            request.setValue("Bearer " + Base64URL.encode(raw), forHTTPHeaderField: "Authorization")
            return try await server.data(for: request).1.statusCode
        }
        #expect(try await status(of: stale) == 401, "the stale live session was not signed out")
        #expect(try await status(of: own) == 200, "the phone's own session was signed out")
        #expect(try ResetProofVault(new.secrets).holds(stale), "the token left the vault before the next start")
        // The phone's own session token is never signed out, even when it sits in the vault.
        try ResetProofVault(new.secrets).record(own, .unknown(account), nowMs: 2_000)
        await new.engine.checkEndedAccount()
        #expect(try await status(of: own) == 200, "the phone's own session was signed out from the vault")
        #expect(try !ResetProofVault(new.secrets).holds(stale), "the signed-out token stayed after session_invalid")
    }

    /// The error is rethrown.
    @Test func deleteEverythingRemovesTheAccountKeyWhenTheVaultFails() throws {
        let store = InMemorySecretStore()
        let account = ID16.random()
        try store.write(.accountKey(account), AccountKey().signing.seed)
        try ResetProofVault(store).record(Crypto.random32(), .proof(account), nowMs: 1_000)
        store.refusesListing = { true }
        #expect(throws: SecretStoreError.keychain(-25308)) { try store.deleteEverything(account: account) }
        store.refusesListing = nil
        #expect(try store.read(.accountKey(account)) == nil, "the account key stayed behind after the vault failed")
    }

    @Test func aSignInThatFailsKeepsTheOtherAccountsProofs() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        let account = try #require(ID16(uuidString: await old.accountID))
        let oldToken = try #require(try old.secrets.read(.session))
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        try await signedOut(old)
        try await old.engine.signOut()
        await old.engine.leavingTask?.value
        #expect(try proofs(old, account) == [oldToken])
        old.secrets.refusesWrite = Self.refusing(["session"])
        await #expect(throws: MessagesError.server(code: "keychain")) { try await old.engine.signInForDevelopment(name: "ben") }
        old.secrets.refusesWrite = nil
        #expect(try proofs(old, account) == [oldToken], "a failed sign-in to another account dropped A's proof")
    }

    /// Past `sendLimit`, the owner's qualifying token could be dropped silently.
    @Test func anOverflowThatCannotBeAskedFailsBeforeAnyKey() async throws {
        let server = FakeServer()
        let (_, new) = try await phones(server)
        let account = try #require(ID16(uuidString: await new.accountID))
        let vault = ResetProofVault(new.secrets)
        for i in 0..<ResetProofName.limit {
            try vault.record(Crypto.random32(), .proof(account), nowMs: 1_000 + UInt64(i))
        }
        let current = Crypto.random32()
        try vault.record(current, .unknown(account), nowMs: 2_000)
        for i in 0..<8 {
            try vault.record(Crypto.random32(), .unknown(account), nowMs: 2_001 + UInt64(i))
        }
        await server.endAsProof(Base64URL.encode(current), of: "ana")
        let sent = await server.replaceEnded.count
        let key = try new.secrets.deviceKey()?.publicKey
        let enrollment = await new.engine.session?.enrollmentKey
        await server.fail("/v1/account/status", times: 1_000)
        await #expect(throws: MessagesError.offline) { try await new.engine.replaceAccountKey() }
        #expect(await server.replaceEnded.count == sent, "a Start Fresh reached the server despite unresolved overflow")
        #expect(try new.secrets.pendingAccountKey(account) == nil, "an account key was written")
        #expect(try new.secrets.localAccountKey(account) == nil, "a local account key was written")
        #expect(try new.secrets.accountKeys(account).isEmpty, "an iCloud account key was written")
        #expect(try new.secrets.deviceKey()?.publicKey == key, "a device key was written")
        let currentEnrollment = await new.engine.session?.enrollmentKey
        #expect(currentEnrollment == enrollment, "the enrollment's state changed")
    }

    /// A `.signOutToken(id)` item with no entry in the pending list: the pending retry never visits
    /// it, so `checkEndedAccount()` signs it out instead of renewing its 90-day expiry.
    @Test func anUnlistedPendingSignOutIsSignedOut() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        let account = try #require(ID16(uuidString: await new.accountID))
        let orphan = try #require(try old.secrets.read(.session))
        let id = try #require(PendingSignOuts.id(of: orphan))
        try new.secrets.write(.signOutToken(id), orphan)
        let pendingIDs = try await new.engine.readPendingSignOutIDs()
        #expect(pendingIDs.isEmpty)
        try ResetProofVault(new.secrets).record(orphan, .unknown(account), nowMs: 1_000)
        await new.engine.checkEndedAccount()
        var request = URLRequest(url: Self.base.appending(path: "v1/account/status"))
        request.setValue("Bearer " + Base64URL.encode(orphan), forHTTPHeaderField: "Authorization")
        let status = try await server.data(for: request).1.statusCode
        #expect(status == 401, "the unlisted pending sign-out stayed live on the server")
    }

    /// So a later `account_deleted` can still erase local data. Once a sign-in succeeds, a check
    /// release that fails is retried at the next start.
    @Test func aSignInWhoseSessionWriteFailsKeepsTheCheck() async throws {
        let server = FakeServer()
        let (old, new) = try await phones(server)
        let oldToken = try #require(try old.secrets.read(.session))
        await server.setProofOnReplace(true)
        try await new.engine.replaceAccountKey()
        try await signedOut(old)
        let vault = ResetProofVault(old.secrets)
        #expect(try vault.check() == oldToken, "the ended phone lacked its check credential")
        old.secrets.refusesWrite = Self.refusing(["session"])
        await #expect(throws: MessagesError.server(code: "keychain")) { try await old.engine.signInForDevelopment(name: "ana") }
        old.secrets.refusesWrite = nil
        #expect(try vault.check() == oldToken, "a failed sign-in dropped the check credential")
        old.secrets.refusesDelete = Self.refusing(["check"])
        try await old.engine.signInForDevelopment(name: "ana")
        #expect(try vault.check() == oldToken, "the check delete was meant to fail")
        old.secrets.refusesDelete = nil
        await old.engine.checkEndedAccount()
        #expect(try vault.check() == nil, "the leftover check credential was not released at the next start")
    }

    /// Account A's check stayed when the switch to B could not release it, and the process stopped
    /// before B's ended session replaced it. Deleting A must not touch B's local data, keys or
    /// proofs.
    @Test func aStaleCheckCredentialFromAnotherAccountNeverErasesCurrentAccount() async throws {
        let server = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "reset-stale-check-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let phone = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", secrets: secrets, directory: directory, cloud: cloud)
        try await phone.signUp(name: "ana", handle: "ana")
        let anaToken = try #require(try secrets.read(.session))

        // Another phone replaces Ana's key, so `phone` ends up at "Sign in again" with Ana's check
        // credential.
        await phone.engine.setActive(false)
        let anaOther = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore(), keyWait: 0.1)
        try await anaOther.engine.signInForDevelopment(name: "ana")
        try await eventually("anaOther ask") { await anaOther.probe.setupStep == .keyMissing }
        try await anaOther.engine.replaceAccountKey()
        try await signedOut(phone)
        #expect(try ResetProofVault(secrets).check() == anaToken)

        await #expect(throws: MessagesError.differentAccount) {
            try await phone.engine.signInForDevelopment(name: "ben")
        }
        let refuseCheckDelete: @Sendable (SecretItem) -> Bool = { item in
            if case .endedSession = item { return true }
            return false
        }
        secrets.refusesDelete = refuseCheckDelete
        try await phone.engine.confirmAccountSwitch()
        secrets.refusesDelete = nil
        #expect(try ResetProofVault(secrets).check() == anaToken, "Ana's check release was meant to fail")

        try await phone.engine.setHandle("ben")
        try await eventually("ben ready") { await phone.probe.account.isReady }
        let benAccount = try #require(ID16(uuidString: await phone.accountID))
        let benToken = try #require(try secrets.read(.session))
        let benDeviceKey = try #require(try secrets.deviceKey()?.publicKey)
        let benAccountKey = try #require(try cloud.accountKey(benAccount)?.publicKey)

        let benProof = Crypto.random32()
        try ResetProofVault(secrets).record(benProof, .proof(benAccount), nowMs: 100_000)
        await server.endAsProof(Base64URL.encode(benProof), of: "ben")
        #expect(try Self.proofs(secrets, benAccount) == [benProof])

        // End Ben's session elsewhere, then stop after saving it and before replacing Ana's stale
        // check.
        await phone.engine.setActive(false)
        let benOther = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", cloud: InMemorySecretStore(), keyWait: 0.1)
        try await benOther.engine.signInForDevelopment(name: "ben")
        try await eventually("benOther ask") { await benOther.probe.setupStep == .keyMissing }
        await server.setProofOnReplace(true)
        try await benOther.engine.replaceAccountKey()
        await server.setProofOnReplace(false)

        secrets.refusesWrite = Self.refusing(["vault", "check"])
        try await signedOut(phone)
        try await phone.engine.closeForTest()
        secrets.refusesWrite = nil

        #expect(try ResetProofVault(secrets).check() == anaToken, "Ana's stale check should remain before restart")
        #expect(try secrets.read(.session) == benToken, "Ben's ended session token should remain before restart")
        let sessionFile = directory.appending(path: "session.json")
        let storeFile = directory.appending(path: "messages.sqlite")
        #expect(FileManager.default.fileExists(atPath: sessionFile.path))
        #expect(FileManager.default.fileExists(atPath: storeFile.path))

        try await anaOther.engine.deleteAccount()
        try await anaOther.engine.closeForTest()
        try await benOther.engine.closeForTest()

        let restarted = await TestDevice.make(transport: server, baseURL: Self.base, secret: "s", secrets: secrets, directory: directory, cloud: cloud)
        await restarted.engine.boot()
        await restarted.engine.checkEndedAccount()
        await restarted.engine.retryPendingSignOut()

        // `owed` rebuilt Ben's check from Ben's leftover `.session` item before deleting it; Ana's
        // stale check went to the vault, where `account_deleted` dropped it.
        #expect(try ResetProofVault(secrets).check() == benToken, "Ben's check credential was not rebuilt from .session")
        #expect(try secrets.read(.session) == nil, "Ben's ended .session item was not deleted after rebuilding check")
        #expect(try !ResetProofVault(secrets).holds(anaToken), "Ana's deleted token remained in the vault")

        let session = await restarted.engine.session
        #expect(session?.accountID == benAccount.uuidString, "Ben's session was erased by Ana's stale check")
        #expect(session?.invalid == true)
        #expect(await restarted.engine.store != nil, "Ben's store was erased")
        #expect(FileManager.default.fileExists(atPath: sessionFile.path), "Ben's session.json was deleted")
        #expect(FileManager.default.fileExists(atPath: storeFile.path), "Ben's messages.sqlite was deleted")
        #expect(try secrets.deviceKey()?.publicKey == benDeviceKey, "Ben's device key was deleted")
        #expect(try cloud.accountKey(benAccount)?.publicKey == benAccountKey, "Ben's account key was deleted")
        let benProofs = Set(try Self.proofs(secrets, benAccount))
        #expect(benProofs.contains(benProof), "Ben's existing proof was deleted")
        #expect(benProofs.contains(benToken), "Ben's ended session proof was deleted")
        try await restarted.engine.closeForTest()
    }

    /// The activation waits on Start Fresh's reservation and retires with the old session. When the
    /// server refuses, the `.keyMissing` step is back under the new session.
    @Test func aStartFreshDuringItsStatusAskAndAnActivationRunsOneEnrollment() async throws {
        let overflowCount = max(1, ResetProofName.sendLimit - ResetProofName.limit + 1)

        do {
            let server = FakeServer()
            let (old, new) = try await phones(server)
            let account = try #require(ID16(uuidString: await new.accountID))
            let vault = ResetProofVault(new.secrets)
            for i in 0..<ResetProofName.limit {
                let proof = Crypto.random32()
                try vault.record(proof, .proof(account), nowMs: 1_000 + UInt64(i))
                await server.endAsProof(Base64URL.encode(proof), of: "ana")
            }
            for i in 0..<overflowCount {
                try vault.record(Crypto.random32(), .unknown(account), nowMs: 2_000 + UInt64(i))
            }

            await new.engine.setActive(false)
            await server.refuse("POST /v1/account/identity/replace", times: 1, status: 403, code: "reauth_required")
            await server.hold("GET /v1/account/status")
            let replaceBefore = await server.count("POST /v1/account/identity/replace")
            let devicesBefore = await server.exact("POST /v1/devices")
            let identityBefore = await server.exact("POST /v1/account/identity")

            let failingStartFresh = Task { try await new.engine.replaceAccountKey() }
            try await eventually("Start Fresh status ask held (failure path)") {
                let waiting = await server.waitingCount("GET /v1/account/status") >= 1
                let reserved = await new.engine.enrollTask != nil
                return waiting && reserved
            }
            let activation = Task { await new.engine.setActive(true) }
            try await eventually("activated while Start Fresh status ask held (failure path)") {
                await new.engine.active
            }

            await server.release("GET /v1/account/status")
            await #expect(throws: MessagesError.reauthRequired) {
                try await within("refused Start Fresh finishes") { try await failingStartFresh.value }
            }
            try await within("first activation finishes") { await activation.value }

            #expect(await server.count("POST /v1/account/identity/replace") == replaceBefore + 1)
            #expect(await server.exact("POST /v1/devices") == devicesBefore)
            #expect(await server.exact("POST /v1/account/identity") == identityBefore)
            try await eventually("setup step restored to keyMissing") { await new.probe.setupStep == .keyMissing }
            #expect(await new.engine.setupStep == .keyMissing)
            #expect(!(await new.probe.account.isReady))

            for device in [old, new] {
                await device.engine.setActive(false)
                await device.probe.stop()
            }
        }

        do {
            let server = FakeServer()
            let (old, new) = try await phones(server)
            let account = try #require(ID16(uuidString: await new.accountID))
            let vault = ResetProofVault(new.secrets)
            for i in 0..<ResetProofName.limit {
                let proof = Crypto.random32()
                try vault.record(proof, .proof(account), nowMs: 1_000 + UInt64(i))
                await server.endAsProof(Base64URL.encode(proof), of: "ana")
            }
            for i in 0..<overflowCount {
                try vault.record(Crypto.random32(), .unknown(account), nowMs: 2_000 + UInt64(i))
            }

            await new.engine.setActive(false)
            await server.hold("GET /v1/account/status")
            let replaceBefore = await server.count("POST /v1/account/identity/replace")
            let devicesBefore = await server.exact("POST /v1/devices")
            let identityBefore = await server.exact("POST /v1/account/identity")

            let succeedingStartFresh = Task { try await new.engine.replaceAccountKey() }
            try await eventually("Start Fresh status ask held (success path)") {
                let waiting = await server.waitingCount("GET /v1/account/status") >= 1
                let reserved = await new.engine.enrollTask != nil
                return waiting && reserved
            }
            let activation = Task { await new.engine.setActive(true) }
            try await eventually("activated while Start Fresh status ask held (success path)") {
                await new.engine.active
            }

            await server.release("GET /v1/account/status")
            try await within("succeeding Start Fresh finishes") { try await succeedingStartFresh.value }
            try await within("second activation finishes") { await activation.value }

            #expect(await server.count("POST /v1/account/identity/replace") == replaceBefore + 1)
            #expect(await server.exact("POST /v1/devices") == devicesBefore)
            #expect(await server.exact("POST /v1/account/identity") == identityBefore)
            try await eventually("new phone ready") { await new.probe.account.isReady }
            try await eventually("new phone connected") { await new.probe.connection == .connected }

            for device in [old, new] {
                await device.engine.setActive(false)
                await device.probe.stop()
            }
        }
    }
}
