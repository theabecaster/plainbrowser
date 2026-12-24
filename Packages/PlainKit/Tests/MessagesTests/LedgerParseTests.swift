import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Synchronization
import Testing

/// Strict parsing of the pending-delete ledger (`pending-deletes.json`) and forget notes
/// (`forget-joined-key`, `forget-local-key`): deterministic parse failures throw
/// `LedgerParseError.damaged`, I/O errors never advance the damage count, and after
/// `FixedChoices.damagedLedgerRecoveryAttempts` (3) consecutive damaged boots, recovery runs for
/// `pending-deletes.json` and `forget-joined-key` (never `forget-local-key`).
@Suite(.serialized)
struct LedgerParseTests {
    static let base = URL(string: "https://fake.invalid")!

    private struct RawPendingDeleteRecord: Encodable, Sendable {
        var account: String
        var wholeVault: Bool
        var localErased: Bool
        var secretsDeleted: Bool
    }

    private func makeDirectory(_ tag: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "plain-ledger-parse-\(tag)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeEngine(
        transport: FakeServer,
        secrets: InMemorySecretStore,
        cloud: InMemorySecretStore,
        directory: URL
    ) -> MessagesEngine {
        let store: any SecretStore = SyncedSecretStore(local: secrets, cloud: cloud)
        var config = MessagesEngineConfiguration(
            server: .dev,
            directory: directory,
            clientHeader: "ios/1/1",
            secrets: store,
            transport: transport,
            devAuthSecret: "x"
        )
        config.baseURL = Self.base
        config.accountKeyWait = 0.1
        config.accountKeyPoll = 0.05
        config.enrollRetryDelay = nil
        config.historyUploadDelay = 0.02
        return MessagesEngine(config)
    }

    // MARK: Q4 — Pending-delete ledger (`pending-deletes.json`)

    /// A current-form `pending-deletes.json` containing one valid account record alongside an
    /// entry with non-hex or wrong-length account bytes, or invalid JSON, must throw
    /// `LedgerParseError.damaged` from `readPendingDeletes()` rather than returning a partial map.
    @Test func aDamagedAccountInThePendingDeleteLedgerMakesItUnreadable() async throws {
        let directory = try makeDirectory("pending-deletes-current")
        defer { try? FileManager.default.removeItem(at: directory) }

        let phone = await TestDevice.make(
            transport: FakeServer(), baseURL: Self.base, secret: "x", secrets: InMemorySecretStore(),
            directory: directory, cloud: InMemorySecretStore(), keyWait: 0.1
        )
        await phone.engine.boot()

        let accountA = ID16.random()
        let pendingDeletesURL = directory.appending(path: "pending-deletes.json")

        let nonHexBytes = try JSONEncoder().encode([
            RawPendingDeleteRecord(account: accountA.hex, wholeVault: true, localErased: false, secretsDeleted: false),
            RawPendingDeleteRecord(account: "zz", wholeVault: true, localErased: false, secretsDeleted: false),
        ])
        try nonHexBytes.write(to: pendingDeletesURL, options: [.atomic])
        await #expect(throws: LedgerParseError.damaged) {
            _ = try await phone.engine.readPendingDeletes()
        }

        let shortHexBytes = try JSONEncoder().encode([
            RawPendingDeleteRecord(account: accountA.hex, wholeVault: true, localErased: false, secretsDeleted: false),
            RawPendingDeleteRecord(account: String(repeating: "ab", count: 15), wholeVault: true, localErased: false, secretsDeleted: false),
        ])
        try shortHexBytes.write(to: pendingDeletesURL, options: [.atomic])
        await #expect(throws: LedgerParseError.damaged) {
            _ = try await phone.engine.readPendingDeletes()
        }

        try Data("not-valid-json".utf8).write(to: pendingDeletesURL, options: [.atomic])
        await #expect(throws: LedgerParseError.damaged) {
            _ = try await phone.engine.readPendingDeletes()
        }

        try await phone.engine.closeForTest()
        await phone.probe.stop()
    }

    /// A legacy `[String]` `pending-deletes.json` containing one valid account hex alongside a
    /// non-hex or wrong-length entry must throw `LedgerParseError.damaged` from `readPendingDeletes()`.
    @Test func aDamagedEntryInTheLegacyPendingDeleteLedgerMakesItUnreadable() async throws {
        let directory = try makeDirectory("pending-deletes-legacy")
        defer { try? FileManager.default.removeItem(at: directory) }

        let phone = await TestDevice.make(
            transport: FakeServer(), baseURL: Self.base, secret: "x", secrets: InMemorySecretStore(),
            directory: directory, cloud: InMemorySecretStore(), keyWait: 0.1
        )
        await phone.engine.boot()

        let accountA = ID16.random()
        let pendingDeletesURL = directory.appending(path: "pending-deletes.json")

        let nonHexBytes = try JSONEncoder().encode([accountA.hex, "zz"])
        try nonHexBytes.write(to: pendingDeletesURL, options: [.atomic])
        await #expect(throws: LedgerParseError.damaged) {
            _ = try await phone.engine.readPendingDeletes()
        }

        let shortHexBytes = try JSONEncoder().encode([accountA.hex, String(repeating: "cd", count: 15)])
        try shortHexBytes.write(to: pendingDeletesURL, options: [.atomic])
        await #expect(throws: LedgerParseError.damaged) {
            _ = try await phone.engine.readPendingDeletes()
        }

        try await phone.engine.closeForTest()
        await phone.probe.stop()
    }

    /// With a damaged current-form `pending-deletes.json` on disk, boots 1 and 2 (before the
    /// 3-boot recovery threshold) mark `pendingDeletesUnreadable` (leaving `accountState == .loading`),
    /// refuse sign-in/adoption with `MessagesError.server(code: "keychain")`, leave start
    /// reconciliation alone, never create `.damaged`, and leave the file bytes untouched throughout.
    @Test func aDamagedPendingDeleteLedgerIsNeverRewritten() async throws {
        let directory = try makeDirectory("pending-deletes-preserve")
        defer { try? FileManager.default.removeItem(at: directory) }

        let server = FakeServer()
        let accountA = ID16.random()
        let pendingDeletesURL = directory.appending(path: "pending-deletes.json")
        let damagedURL = directory.appending(path: "pending-deletes.json.damaged")
        let damagedBytes = try JSONEncoder().encode([
            RawPendingDeleteRecord(account: accountA.hex, wholeVault: true, localErased: false, secretsDeleted: false),
            RawPendingDeleteRecord(account: "zz", wholeVault: true, localErased: false, secretsDeleted: false),
        ])
        try damagedBytes.write(to: pendingDeletesURL, options: [.atomic])

        for _ in 1...2 {
            let phone = await TestDevice.make(
                transport: server, baseURL: Self.base, secret: "x", secrets: InMemorySecretStore(),
                directory: directory, cloud: InMemorySecretStore(), keyWait: 0.1
            )
            await phone.engine.boot()

            let unreadableAtBoot = await phone.engine.pendingDeletesUnreadable
            let stateAtBoot = await phone.engine.accountState
            let bytesAfterBoot = try? Data(contentsOf: pendingDeletesURL)
            #expect(unreadableAtBoot == true)
            #expect(stateAtBoot == .loading)
            #expect(bytesAfterBoot == damagedBytes)
            #expect(!FileManager.default.fileExists(atPath: damagedURL.path))

            await #expect(throws: MessagesError.server(code: "keychain")) {
                try await phone.engine.signInForDevelopment(name: "ben")
            }

            let unreadableAfterSignIn = await phone.engine.pendingDeletesUnreadable
            let stateAfterSignIn = await phone.engine.accountState
            let sessionAfterSignIn = await phone.engine.session
            let bytesAfterSignIn = try? Data(contentsOf: pendingDeletesURL)
            #expect(unreadableAfterSignIn == true)
            #expect(stateAfterSignIn == .loading)
            #expect(sessionAfterSignIn == nil)
            #expect(bytesAfterSignIn == damagedBytes)
            #expect(!FileManager.default.fileExists(atPath: damagedURL.path))

            await phone.engine.checkEndedAccount()
            let bytesAfterStart = try? Data(contentsOf: pendingDeletesURL)
            #expect(bytesAfterStart == damagedBytes)

            try await phone.engine.closeForTest()
            await phone.probe.stop()
        }
    }

    // MARK: Q5 — Forget notes (`forget-joined-key`, `forget-local-key`)

    /// A `forget-joined-key` file containing one valid keyed note and one malformed non-empty line
    /// makes `forgetNotedJoinedKeys()` return `nil` (holding every account), leaves the file bytes
    /// untouched, and blocks sign-in to account A across boots 1 and 2 before recovery.
    @Test func aMalformedJoinedForgetNoteHoldsEveryAccountAndKeepsTheFile() async throws {
        let directory = try makeDirectory("forget-joined-key")
        defer { try? FileManager.default.removeItem(at: directory) }

        let server = FakeServer()
        let owner = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", cloud: InMemorySecretStore())
        try await owner.signUp(name: "ana", handle: "ana")
        let accountAString = await owner.accountID
        let accountA = try #require(ID16(uuidString: accountAString))
        try await owner.engine.closeForTest()
        await owner.probe.stop()

        let joinedKey = AccountKey()
        let secrets = InMemorySecretStore()
        try secrets.storeJoined(joinedKey, account: accountA)

        let forgetJoinedURL = directory.appending(path: "forget-joined-key")
        let forgetJoinedDamagedURL = directory.appending(path: "forget-joined-key.damaged")
        let malformedBytes = Data("\(accountA.hex):\(joinedKey.publicKey.hex)\nnot-a-note\n".utf8)
        try malformedBytes.write(to: forgetJoinedURL, options: [.atomic])

        for _ in 1...2 {
            let phone = await TestDevice.make(
                transport: server, baseURL: Self.base, secret: "x", secrets: secrets,
                directory: directory, cloud: InMemorySecretStore(), keyWait: 0.1
            )
            await phone.engine.boot()

            let held = await phone.engine.forgetNotedJoinedKeys()
            let bytesAfterForget = try? Data(contentsOf: forgetJoinedURL)
            #expect(held == nil)
            #expect(bytesAfterForget == malformedBytes)
            #expect(!FileManager.default.fileExists(atPath: forgetJoinedDamagedURL.path))

            await #expect(throws: MessagesError.server(code: "keychain")) {
                try await phone.engine.signInForDevelopment(name: "ana")
            }

            let sessionAfterSignIn = await phone.engine.session
            let bytesAfterSignIn = try? Data(contentsOf: forgetJoinedURL)
            #expect(sessionAfterSignIn == nil)
            #expect(bytesAfterSignIn == malformedBytes)

            try await phone.engine.closeForTest()
            await phone.probe.stop()
        }
    }

    /// A `forget-local-key` file containing one valid account hex alongside a malformed or
    /// wrong-length line must throw `LedgerParseError.damaged` from `readAccountsWaitingForSignOut()`.
    @Test func aMalformedWaitingForSignOutEntryMakesTheListUnreadable() async throws {
        let directory = try makeDirectory("forget-local-key-read")
        defer { try? FileManager.default.removeItem(at: directory) }

        let phone = await TestDevice.make(
            transport: FakeServer(), baseURL: Self.base, secret: "x", secrets: InMemorySecretStore(),
            directory: directory, cloud: InMemorySecretStore(), keyWait: 0.1
        )
        await phone.engine.boot()

        let accountA = ID16.random()
        let forgetLocalURL = directory.appending(path: "forget-local-key")

        try Data("\(accountA.hex)\nnot-an-account\n".utf8).write(to: forgetLocalURL, options: [.atomic])
        await #expect(throws: LedgerParseError.damaged) {
            _ = try await phone.engine.readAccountsWaitingForSignOut()
        }

        try Data("\(accountA.hex)\n\(String(repeating: "ef", count: 15))\n".utf8).write(to: forgetLocalURL, options: [.atomic])
        await #expect(throws: LedgerParseError.damaged) {
            _ = try await phone.engine.readAccountsWaitingForSignOut()
        }

        try await phone.engine.closeForTest()
        await phone.probe.stop()
    }

    /// With a malformed `forget-local-key` file on disk and no pending sign-outs, neither
    /// `forgetLocalKeyAfterSignOut()` nor `keepLocalKeyUntilSignedOut(_:)` rewrites or removes the
    /// file, and the waiting account's settled local copy is not dropped.
    @Test func aMalformedWaitingForSignOutListIsNeverRewritten() async throws {
        let directory = try makeDirectory("forget-local-key-preserve")
        defer { try? FileManager.default.removeItem(at: directory) }

        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let accountA = ID16.random()
        let accountB = ID16.random()
        let keyA = AccountKey()
        try cloud.store(keyA, account: accountA)
        try secrets.storeMade(keyA, replacing: AccountKey().publicKey, account: accountA)

        let forgetLocalURL = directory.appending(path: "forget-local-key")
        let malformedBytes = Data("\(accountA.hex)\nnot-an-account\n".utf8)
        try malformedBytes.write(to: forgetLocalURL, options: [.atomic])

        let phone = await TestDevice.make(
            transport: FakeServer(), baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        await phone.engine.boot()

        let pending = try await phone.engine.readPendingSignOutIDs()
        #expect(pending.isEmpty)

        await phone.engine.forgetLocalKeyAfterSignOut()
        let bytesAfterForget = try? Data(contentsOf: forgetLocalURL)
        #expect(bytesAfterForget == malformedBytes)
        #expect(try secrets.localAccountKey(accountA) != nil)

        await phone.engine.keepLocalKeyUntilSignedOut(accountB)
        let bytesAfterKeep = try? Data(contentsOf: forgetLocalURL)
        #expect(bytesAfterKeep == malformedBytes)

        try await phone.engine.closeForTest()
        await phone.probe.stop()
    }

    // MARK: Recovery after N = 3 deterministic failures (option C)

    /// No-wedge pin for `pending-deletes.json` with a remembered Sign Out set up BEFORE the damaged
    /// boots: Ana is signed in with an unsent `history_out` row, taps Sign Out while deferred
    /// (persisting an owner-bound `pending-signout-intent`), and then hits a damaged ledger. Boots
    /// 1 and 2 stay unreadable with the file unchanged. Boot 3 recovers in order: flushes
    /// `history_out` to the server BEFORE moving aside / erasing local data, keeps a byte-identical
    /// `pending-deletes.json.damaged`, preserves the remembered Sign Out token and erases local
    /// data, rewrites `pending-deletes.json` with only readable entries, resets the damage count
    /// and removes the recovery marker, lets the remembered Sign Out complete with one server
    /// sign-out, and starts Messages for a new sign-in (`.ready`).
    @Test(.timeLimit(.minutes(2)))
    func threeDamagedBootsRecoverThePendingDeleteLedgerAndSignOutCompletes() async throws {
        struct PreEraseSnapshot: Sendable {
            var called = false
            var historyPosts = 0
            var anaHistoryCount = 0
            var damagedExists = false
            var damagedBytes: Data?
            var storeExists = false
            var sessionExists = false
        }

        let directory = try makeDirectory("pending-deletes-recover")
        defer { try? FileManager.default.removeItem(at: directory) }

        let server = FakeServer()
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()

        let ana = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await ana.signUp(name: "ana", handle: "ana")
        let anaIDString = await ana.accountID
        let anaAccount = try #require(ID16(uuidString: anaIDString))
        let keysAOpt = await ana.engine.accountDataKeys()
        let keysA = try #require(keysAOpt)
        let storeAOpt = await ana.engine.store
        let storeA = try #require(storeAOpt)
        try await ana.engine.closeForTest()

        // Seed an unsent `history_out` row while the engine is idle.
        let recordA = HistoryRecord.snapshot(.init(
            conversation: ID16.random(),
            seq: 1,
            at: 1_750_000_000_000,
            author: anaAccount,
            client: ID16.random(),
            json: Data(#"{"text":"ANA_RECOVERY_HISTORY"}"#.utf8)
        ))
        let recordAPlain = try recordA.plaintext()
        let recordAID = keysA.recordID(of: recordA)
        try await storeA.write { db in
            try db.execute(
                sql: "INSERT INTO history_out (record_id, record, created_at) VALUES (?, ?, 1)",
                arguments: [recordAID, recordAPlain]
            )
        }
        await ana.engine.closeStore()
        await ana.probe.stop()

        let preHistoryCount = await server.historyCount("ana")
        let preHistoryPosts = await server.exact("POST /v1/history/records")
        #expect(preHistoryCount == 0)
        #expect(preHistoryPosts == 0)

        let readableAccount = ID16.random()
        let pendingDeletesURL = directory.appending(path: "pending-deletes.json")
        let damagedURL = directory.appending(path: "pending-deletes.json.damaged")
        let damageCountURL = directory.appending(path: MessagesEngine.ledgerDamageCountFileName)
        let recoveryMarkerURL = directory.appending(path: RecoverableLedgerFile.pendingDeletes.recoveryMarkerFileName)
        let pendingSignOutIntentURL = directory.appending(path: "pending-signout-intent")
        let storeURL = directory.appending(path: "messages.sqlite")
        let sessionURL = directory.appending(path: "session.json")

        // Set up a remembered owner-bound Sign Out BEFORE the damaged boots (deferred because
        // `pending-folder-erase` is unreadable on that attempt).
        let rememberBoot = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await rememberBoot.setPendingFolderEraseReadFails(true)
        await rememberBoot.boot()
        try await rememberBoot.signOut()
        let rememberedQuarantined = await rememberBoot.signOutQuarantined
        let signOutsAfterRemember = await server.exact("POST /v1/auth/sign-out")
        let historyPostsAfterRemember = await server.exact("POST /v1/history/records")
        #expect(rememberedQuarantined == true)
        #expect(signOutsAfterRemember == 0)
        #expect(historyPostsAfterRemember == 0)
        #expect(FileManager.default.fileExists(atPath: pendingSignOutIntentURL.path))
        try await rememberBoot.closeForTest()

        let damagedBytes = try JSONEncoder().encode([
            RawPendingDeleteRecord(account: readableAccount.hex, wholeVault: false, localErased: false, secretsDeleted: false),
            RawPendingDeleteRecord(account: "zz", wholeVault: true, localErased: false, secretsDeleted: false),
        ])
        try damagedBytes.write(to: pendingDeletesURL, options: [.atomic])

        // Boots 1 and 2: unreadable, quarantined, and file unchanged.
        for _ in 1...2 {
            let boot = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
            await boot.boot()
            let unreadable = await boot.pendingDeletesUnreadable
            let state = await boot.accountState
            let quarantined = await boot.signOutQuarantined
            let signOuts = await server.exact("POST /v1/auth/sign-out")
            let historyPosts = await server.exact("POST /v1/history/records")
            #expect(unreadable == true)
            #expect(state == .loading)
            #expect(quarantined == true)
            #expect(signOuts == 0)
            #expect(historyPosts == 0)
            #expect((try? Data(contentsOf: pendingDeletesURL)) == damagedBytes)
            #expect(!FileManager.default.fileExists(atPath: damagedURL.path))
            #expect(!FileManager.default.fileExists(atPath: recoveryMarkerURL.path))
            try await boot.closeForTest()
        }

        // Boot 3: recovers in exact order (flush -> move aside -> worst case -> rewrite -> reset).
        let preEraseBox = Mutex(PreEraseSnapshot())
        let boot3 = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await boot3.setLedgerRecoveryBeforeEraseForTest {
            let posts = await server.exact("POST /v1/history/records")
            let historyCount = await server.historyCount("ana")
            let damagedExists = FileManager.default.fileExists(atPath: damagedURL.path)
            let damagedCopy = try? Data(contentsOf: damagedURL)
            let storeExists = FileManager.default.fileExists(atPath: storeURL.path)
            let sessionExists = FileManager.default.fileExists(atPath: sessionURL.path)
            preEraseBox.withLock {
                $0.called = true
                $0.historyPosts = posts
                $0.anaHistoryCount = historyCount
                $0.damagedExists = damagedExists
                $0.damagedBytes = damagedCopy
                $0.storeExists = storeExists
                $0.sessionExists = sessionExists
            }
        }
        await boot3.boot()

        let preErase = preEraseBox.withLock { $0 }
        #expect(preErase.called == true)
        #expect(preErase.historyPosts == 1)
        #expect(preErase.anaHistoryCount == 1)
        #expect(preErase.damagedExists == true)
        #expect(preErase.damagedBytes == damagedBytes)
        #expect(preErase.storeExists == true)
        #expect(preErase.sessionExists == true)

        let unreadable3 = await boot3.pendingDeletesUnreadable
        let state3 = await boot3.accountState
        let rewrittenDeletes = try await boot3.readPendingDeletes()
        #expect(unreadable3 == false)
        #expect(state3 == .signedOut)
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))
        #expect(!FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(!FileManager.default.fileExists(atPath: pendingSignOutIntentURL.path))
        #expect((try? Data(contentsOf: damagedURL)) == damagedBytes)
        #expect(!FileManager.default.fileExists(atPath: damageCountURL.path))
        #expect(!FileManager.default.fileExists(atPath: recoveryMarkerURL.path))
        #expect(rewrittenDeletes == [
            readableAccount: AccountLifecycle.PendingDelete(scope: .accountOnly, localErased: false, secretsDeleted: false),
        ])

        let anaServerHistory = await server.history["ana"]
        let uploaded = try #require(anaServerHistory?.first)
        #expect(uploaded.id == recordAID)
        #expect(keysA.openRecord(id: uploaded.id, blob: uploaded.blob) == .record(recordA))

        // Activate so the remembered Sign Out finishes on its retry (one server sign-out).
        let probe3 = Probe()
        await probe3.attach(boot3)
        await boot3.setActive(true)
        try await eventually("Sign Out completes with one server sign-out") {
            let signOuts = await server.exact("POST /v1/auth/sign-out")
            let pendingIDs: [ID16]
            do {
                pendingIDs = try await boot3.readPendingSignOutIDs()
            } catch {
                return false
            }
            let engineState = await boot3.accountState
            let probeState = await probe3.account
            return signOuts == 1 && pendingIDs.isEmpty && engineState == .signedOut && probeState == .signedOut
        }
        let signOutsFinal = await server.exact("POST /v1/auth/sign-out")
        #expect(signOutsFinal == 1)

        // Messages starts cleanly for a new sign-in and reaches `.ready`.
        try await boot3.signInForDevelopment(name: "ben")
        try await eventually("Ben needs handle") {
            let state = await probe3.account
            if case .needsHandle = state { return true }
            return false
        }
        try await boot3.setHandle("ben")
        try await eventually("Ben reaches ready") {
            let engineReady = await boot3.accountState.isReady
            let probeReady = await probe3.account.isReady
            return engineReady && probeReady
        }

        try await boot3.closeForTest()
        await probe3.stop()
    }

    /// A `/v1/history` flush failure on boot 3 must not block pending-delete ledger recovery;
    /// local Messages data is erased while the signed-in session stays intact and reaches `.ready`
    /// without sending a sign-out.
    @Test(.timeLimit(.minutes(2)))
    func aHistoryFlushFailureDoesNotBlockLedgerRecovery() async throws {
        let directory = try makeDirectory("pending-deletes-flush-fail")
        defer { try? FileManager.default.removeItem(at: directory) }

        let server = FakeServer()
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()

        let ana = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await ana.signUp(name: "ana", handle: "ana")
        let anaIDString = await ana.accountID
        let anaAccount = try #require(ID16(uuidString: anaIDString))
        let keysAOpt = await ana.engine.accountDataKeys()
        let keysA = try #require(keysAOpt)
        let storeAOpt = await ana.engine.store
        let storeA = try #require(storeAOpt)
        try await ana.engine.closeForTest()

        let recordA = HistoryRecord.snapshot(.init(
            conversation: ID16.random(),
            seq: 1,
            at: 1_750_000_000_001,
            author: anaAccount,
            client: ID16.random(),
            json: Data(#"{"text":"ANA_FAILED_FLUSH_HISTORY"}"#.utf8)
        ))
        let recordAPlain = try recordA.plaintext()
        let recordAID = keysA.recordID(of: recordA)
        try await storeA.write { db in
            try db.execute(
                sql: "INSERT INTO history_out (record_id, record, created_at) VALUES (?, ?, 1)",
                arguments: [recordAID, recordAPlain]
            )
        }
        await ana.engine.closeStore()
        await ana.probe.stop()

        await server.fail("/v1/history", times: 10)

        let readableAccount = ID16.random()
        let pendingDeletesURL = directory.appending(path: "pending-deletes.json")
        let damagedURL = directory.appending(path: "pending-deletes.json.damaged")
        let storeURL = directory.appending(path: "messages.sqlite")
        let sessionURL = directory.appending(path: "session.json")
        let damagedBytes = try JSONEncoder().encode([
            RawPendingDeleteRecord(account: readableAccount.hex, wholeVault: false, localErased: false, secretsDeleted: false),
            RawPendingDeleteRecord(account: "zz", wholeVault: true, localErased: false, secretsDeleted: false),
        ])
        try damagedBytes.write(to: pendingDeletesURL, options: [.atomic])

        for _ in 1...2 {
            let boot = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
            await boot.boot()
            let unreadable = await boot.pendingDeletesUnreadable
            #expect(unreadable == true)
            #expect((try? Data(contentsOf: pendingDeletesURL)) == damagedBytes)
            #expect(!FileManager.default.fileExists(atPath: damagedURL.path))
            try await boot.closeForTest()
        }

        let boot3 = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await boot3.boot()

        let unreadable3 = await boot3.pendingDeletesUnreadable
        let session3 = await boot3.session
        let anaHistoryCount = await server.historyCount("ana")
        let signOutsAfterBoot3 = await server.exact("POST /v1/auth/sign-out")
        let rewrittenDeletes = try await boot3.readPendingDeletes()
        #expect(unreadable3 == false)
        #expect(anaHistoryCount == 0)
        #expect(signOutsAfterBoot3 == 0)
        #expect((try? Data(contentsOf: damagedURL)) == damagedBytes)
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))
        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(try secrets.read(.session) != nil)
        #expect(session3?.accountID == anaIDString)
        #expect(rewrittenDeletes == [
            readableAccount: AccountLifecycle.PendingDelete(scope: .accountOnly, localErased: false, secretsDeleted: false),
        ])

        let probe3 = Probe()
        await probe3.attach(boot3)
        await boot3.setActive(true)
        try await eventually("Ana stays signed in and reaches ready after failed history flush") {
            let engineReady = await boot3.accountState.isReady
            let probeReady = await probe3.account.isReady
            let currentSession = await boot3.session
            return engineReady && probeReady && currentSession?.accountID == anaIDString
        }
        let signOutsFinal = await server.exact("POST /v1/auth/sign-out")
        #expect(signOutsFinal == 0)

        try await boot3.closeForTest()
        await probe3.stop()
    }

    /// I/O errors reading `pending-deletes.json` (via `pendingDeletesReadFailuresRemaining` and
    /// `FileRead.FaultSeam`) must never advance the persisted damage count or trigger recovery;
    /// once I/O succeeds on a damaged file, 3 more boots are still required to recover.
    @Test func ioFailuresNeverAdvanceTheDamageCount() async throws {
        let directory = try makeDirectory("pending-deletes-io-failures")
        defer {
            FileRead.FaultSeam.clearAll()
            try? FileManager.default.removeItem(at: directory)
        }

        let server = FakeServer()
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let pendingDeletesURL = directory.appending(path: "pending-deletes.json")
        let damagedURL = directory.appending(path: "pending-deletes.json.damaged")
        let damageCountURL = directory.appending(path: MessagesEngine.ledgerDamageCountFileName)
        let damagedBytes = try JSONEncoder().encode([
            RawPendingDeleteRecord(account: "zz", wholeVault: true, localErased: false, secretsDeleted: false),
        ])
        try damagedBytes.write(to: pendingDeletesURL, options: [.atomic])

        // Boot with `pendingDeletesReadFailuresRemaining`: I/O error, count stays 0.
        let ioBoot1 = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await ioBoot1.setPendingDeletesReadFailuresRemaining(1)
        await ioBoot1.boot()
        let ioUnreadable1 = await ioBoot1.pendingDeletesUnreadable
        let ioCounts1 = await ioBoot1.readLedgerDamageCounts()
        #expect(ioUnreadable1 == true)
        #expect(ioCounts1.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: damagedURL.path))
        #expect(!FileManager.default.fileExists(atPath: damageCountURL.path))
        #expect((try? Data(contentsOf: pendingDeletesURL)) == damagedBytes)
        try await ioBoot1.closeForTest()

        // Three more boots with `FileRead.FaultSeam`: I/O errors never advance the count.
        for _ in 1...3 {
            FileRead.FaultSeam.fail(pendingDeletesURL, count: 1)
            let ioBoot = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
            await ioBoot.boot()
            let unreadable = await ioBoot.pendingDeletesUnreadable
            let counts = await ioBoot.readLedgerDamageCounts()
            #expect(unreadable == true)
            #expect(counts.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: damagedURL.path))
            #expect(!FileManager.default.fileExists(atPath: damageCountURL.path))
            #expect((try? Data(contentsOf: pendingDeletesURL)) == damagedBytes)
            try await ioBoot.closeForTest()
        }
        FileRead.FaultSeam.clearAll()

        // Now deterministic parse failures still need 3 full boots to recover.
        for expectedCount in 1...2 {
            let boot = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
            await boot.boot()
            let unreadable = await boot.pendingDeletesUnreadable
            let counts = await boot.readLedgerDamageCounts()
            #expect(unreadable == true)
            #expect(counts["pending-deletes.json"] == expectedCount)
            #expect(!FileManager.default.fileExists(atPath: damagedURL.path))
            #expect((try? Data(contentsOf: pendingDeletesURL)) == damagedBytes)
            try await boot.closeForTest()
        }

        // 3rd deterministic boot recovers.
        let boot3 = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await boot3.boot()
        let unreadable3 = await boot3.pendingDeletesUnreadable
        let counts3 = await boot3.readLedgerDamageCounts()
        #expect(unreadable3 == false)
        #expect(counts3.isEmpty)
        #expect((try? Data(contentsOf: damagedURL)) == damagedBytes)
        #expect(!FileManager.default.fileExists(atPath: pendingDeletesURL.path))
        try await boot3.closeForTest()
    }

    /// Damaged `forget-joined-key` with one valid note for account A (whose `.joined` key is
    /// present) and one malformed line, alongside an unnoted `.joined` key for account B: boots 1
    /// and 2 hold every account and keep the file unchanged; boot 3 preserves
    /// `forget-joined-key.damaged`, deletes B's `.joined` key, leaves A to its valid note,
    /// rewrites the file with only valid notes (then clears it once A's note resolves), and stops
    /// refusing sign-in for an account without a note.
    @Test func threeDamagedBootsRecoverTheJoinedForgetNotes() async throws {
        let directory = try makeDirectory("forget-joined-key-recover")
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        defer {
            secrets.refusesDelete = nil
            try? FileManager.default.removeItem(at: directory)
        }

        let server = FakeServer()
        let owner = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", cloud: InMemorySecretStore())
        try await owner.signUp(name: "ana", handle: "ana")
        let accountAString = await owner.accountID
        let accountA = try #require(ID16(uuidString: accountAString))
        try await owner.engine.closeForTest()
        await owner.probe.stop()

        let joinedKeyA = AccountKey()
        try secrets.storeJoined(joinedKeyA, account: accountA)

        let accountB = ID16.random()
        let joinedKeyB = AccountKey()
        try secrets.storeJoined(joinedKeyB, account: accountB)

        // A `.made` local key must never be deleted by joined-key recovery.
        let accountMade = ID16.random()
        let madeKey = AccountKey()
        try secrets.storeMade(madeKey, replacing: AccountKey().publicKey, account: accountMade)

        let forgetJoinedURL = directory.appending(path: "forget-joined-key")
        let forgetJoinedDamagedURL = directory.appending(path: "forget-joined-key.damaged")
        let validLineA = "\(accountA.hex):\(joinedKeyA.publicKey.hex)"
        let malformedBytes = Data("\(validLineA)\nnot-a-note\n".utf8)
        try malformedBytes.write(to: forgetJoinedURL, options: [.atomic])

        // Boots 1 and 2: hold every account and keep the file untouched.
        for expectedCount in 1...2 {
            let boot = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
            await boot.boot()
            let held = await boot.forgetNotedJoinedKeys()
            let counts = await boot.readLedgerDamageCounts()
            #expect(held == nil)
            #expect(counts["forget-joined-key"] == expectedCount)
            #expect((try? Data(contentsOf: forgetJoinedURL)) == malformedBytes)
            #expect(!FileManager.default.fileExists(atPath: forgetJoinedDamagedURL.path))
            #expect(try secrets.localAccountKey(accountA)?.key == joinedKeyA)
            #expect(try secrets.localAccountKey(accountB)?.key == joinedKeyB)

            await #expect(throws: MessagesError.server(code: "keychain")) {
                try await boot.signInForDevelopment(name: "ben")
            }
            try await boot.closeForTest()
        }

        // Boot 3: hold A's delete briefly to verify step 3 leaves A to its valid note while
        // deleting unnoted `.joined` key B and rewriting the file with only valid notes.
        secrets.refusesDelete = { item in
            if case .localAccountKey(accountA) = item { return true }
            return false
        }
        let boot3 = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await boot3.boot()

        let countsAfterRecover = await boot3.readLedgerDamageCounts()
        #expect(countsAfterRecover.isEmpty)
        #expect((try? Data(contentsOf: forgetJoinedDamagedURL)) == malformedBytes)
        #expect(try secrets.localAccountKey(accountB) == nil)
        #expect(try secrets.localAccountKey(accountMade)?.key == madeKey)
        #expect(try secrets.localAccountKey(accountA)?.key == joinedKeyA)
        #expect((try? Data(contentsOf: forgetJoinedURL)) == Data(validLineA.utf8))

        // Account A is still held by its valid note, while an account without a note can sign in.
        let heldAfterRecover = await boot3.forgetNotedJoinedKeys()
        #expect(heldAfterRecover == [accountA])
        try await boot3.signInForDevelopment(name: "ben")
        let benSession = await boot3.session
        #expect(benSession != nil)

        // Once Keychain delete for A succeeds, normal note logic deletes A's key and removes the file.
        secrets.refusesDelete = nil
        let heldAfterUnlock = await boot3.forgetNotedJoinedKeys()
        #expect(heldAfterUnlock == [])
        #expect(try secrets.localAccountKey(accountA) == nil)
        #expect(!FileManager.default.fileExists(atPath: forgetJoinedURL.path))

        try await boot3.closeForTest()
    }

    /// `forget-local-key` has no automatic recovery: across 3+ boots and cleanup calls, the file
    /// stays byte-identical, no `.damaged` copy is made, no damage count is written, and no local
    /// account key is dropped.
    @Test func aDamagedWaitingListIsKeptAndSkipped() async throws {
        let directory = try makeDirectory("forget-local-key-no-recovery")
        defer { try? FileManager.default.removeItem(at: directory) }

        let server = FakeServer()
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let accountA = ID16.random()
        let accountB = ID16.random()
        let keyA = AccountKey()
        try cloud.store(keyA, account: accountA)
        try secrets.storeMade(keyA, replacing: AccountKey().publicKey, account: accountA)

        let forgetLocalURL = directory.appending(path: "forget-local-key")
        let forgetLocalDamagedURL = directory.appending(path: "forget-local-key.damaged")
        let damageCountURL = directory.appending(path: MessagesEngine.ledgerDamageCountFileName)
        let malformedBytes = Data("\(accountA.hex)\nnot-an-account\n".utf8)
        try malformedBytes.write(to: forgetLocalURL, options: [.atomic])

        for _ in 1...4 {
            let boot = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
            await boot.boot()
            await boot.forgetLocalKeyAfterSignOut()
            await boot.keepLocalKeyUntilSignedOut(accountB)

            #expect((try? Data(contentsOf: forgetLocalURL)) == malformedBytes)
            #expect(!FileManager.default.fileExists(atPath: forgetLocalDamagedURL.path))
            #expect(!FileManager.default.fileExists(atPath: damageCountURL.path))
            #expect(try secrets.localAccountKey(accountA)?.key == keyA)
            try await boot.closeForTest()
        }
    }

    /// Single `.damaged` slot: two recoveries of the same file leave one `.damaged` file holding
    /// the newer damaged bytes.
    @Test func aNewerDamagedCopyReplacesTheOlderOne() async throws {
        let directory = try makeDirectory("damaged-single-slot")
        defer { try? FileManager.default.removeItem(at: directory) }

        let server = FakeServer()
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let pendingDeletesURL = directory.appending(path: "pending-deletes.json")
        let damagedURL = directory.appending(path: "pending-deletes.json.damaged")

        // First recovery: creates `pending-deletes.json.damaged` with V1 bytes.
        let firstDamaged = try JSONEncoder().encode([
            RawPendingDeleteRecord(account: "zz", wholeVault: true, localErased: false, secretsDeleted: false),
        ])
        try firstDamaged.write(to: pendingDeletesURL, options: [.atomic])
        for _ in 1...3 {
            let boot = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
            await boot.boot()
            try await boot.closeForTest()
        }
        #expect((try? Data(contentsOf: damagedURL)) == firstDamaged)
        #expect(!FileManager.default.fileExists(atPath: pendingDeletesURL.path))

        // Second recovery: boots 1-2 keep V1 in `.damaged`, boot 3 replaces it with V2 bytes.
        let secondDamaged = Data("{corrupt-second-damaged-copy".utf8)
        try secondDamaged.write(to: pendingDeletesURL, options: [.atomic])
        for _ in 1...2 {
            let boot = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
            await boot.boot()
            let unreadable = await boot.pendingDeletesUnreadable
            #expect(unreadable == true)
            #expect((try? Data(contentsOf: damagedURL)) == firstDamaged)
            #expect((try? Data(contentsOf: pendingDeletesURL)) == secondDamaged)
            try await boot.closeForTest()
        }

        let boot6 = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await boot6.boot()
        let unreadable6 = await boot6.pendingDeletesUnreadable
        #expect(unreadable6 == false)
        #expect((try? Data(contentsOf: damagedURL)) == secondDamaged)
        #expect(!FileManager.default.fileExists(atPath: pendingDeletesURL.path))

        let entries = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let damagedEntries = entries.filter { $0.hasSuffix(".damaged") }
        #expect(damagedEntries == ["pending-deletes.json.damaged"])

        try await boot6.closeForTest()
    }

    // MARK: Pass-2 review fixes (items 1–8)

    /// Item 1: Crash simulated right after step 2's rename leaves the recovery-in-progress marker
    /// in place so ledger readers never treat the missing original as empty; the next boot resumes
    /// from `.damaged`, applies the worst case, rewrites readable entries, removes the marker, and
    /// keeps `.damaged` byte-identical.
    @Test(.timeLimit(.minutes(2)))
    func interruptedRecoveryResumesFromDamagedCopyOnNextBoot() async throws {
        let directory = try makeDirectory("interrupted-recovery")
        defer { try? FileManager.default.removeItem(at: directory) }

        let server = FakeServer()
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()

        let ana = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await ana.signUp(name: "ana", handle: "ana")
        let anaIDString = await ana.accountID
        try await ana.engine.closeForTest()
        await ana.probe.stop()

        let readableAccount = ID16.random()
        let pendingDeletesURL = directory.appending(path: "pending-deletes.json")
        let damagedURL = directory.appending(path: "pending-deletes.json.damaged")
        let damageCountURL = directory.appending(path: MessagesEngine.ledgerDamageCountFileName)
        let recoveryMarkerURL = directory.appending(path: RecoverableLedgerFile.pendingDeletes.recoveryMarkerFileName)
        let storeURL = directory.appending(path: "messages.sqlite")
        let sessionURL = directory.appending(path: "session.json")

        let damagedBytes = try JSONEncoder().encode([
            RawPendingDeleteRecord(account: readableAccount.hex, wholeVault: false, localErased: false, secretsDeleted: false),
            RawPendingDeleteRecord(account: "zz", wholeVault: true, localErased: false, secretsDeleted: false),
        ])
        try damagedBytes.write(to: pendingDeletesURL, options: [.atomic])

        // Boots 1 and 2 advance the damage count without recovering.
        for expectedCount in 1...2 {
            let boot = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
            await boot.boot()
            let counts = await boot.readLedgerDamageCounts()
            #expect(counts["pending-deletes.json"] == expectedCount)
            #expect(!FileManager.default.fileExists(atPath: recoveryMarkerURL.path))
            try await boot.closeForTest()
        }

        // Boot 3 simulates a crash right after step 2's rename.
        let boot3 = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        #if DEBUG
        await boot3.setLedgerRecoveryAbortAfterMoveForTest { true }
        #endif
        await boot3.boot()

        let unreadable3 = await boot3.pendingDeletesUnreadable
        let counts3 = await boot3.readLedgerDamageCounts()
        #expect(unreadable3 == true)
        #expect(counts3["pending-deletes.json"] == FixedChoices.damagedLedgerRecoveryAttempts)
        #expect(!FileManager.default.fileExists(atPath: pendingDeletesURL.path))
        #expect((try? Data(contentsOf: damagedURL)) == damagedBytes)
        #expect(FileManager.default.fileExists(atPath: recoveryMarkerURL.path))
        #expect(FileManager.default.fileExists(atPath: storeURL.path))
        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        // Reader must NOT treat the missing original as empty while the recovery marker stands.
        await #expect(throws: LedgerParseError.damaged) {
            _ = try await boot3.readPendingDeletes()
        }
        try await boot3.closeForTest()

        // Boot 4 resumes from `.damaged`, finishes steps 3–5, keeps readable entries, and clears marker.
        let boot4 = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await boot4.boot()

        let unreadable4 = await boot4.pendingDeletesUnreadable
        let session4 = await boot4.session
        let rewrittenDeletes = try await boot4.readPendingDeletes()
        let signOuts4 = await server.exact("POST /v1/auth/sign-out")
        #expect(unreadable4 == false)
        #expect((try? Data(contentsOf: damagedURL)) == damagedBytes)
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))
        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(session4?.accountID == anaIDString)
        #expect(!FileManager.default.fileExists(atPath: recoveryMarkerURL.path))
        #expect(!FileManager.default.fileExists(atPath: damageCountURL.path))
        #expect(signOuts4 == 0)
        #expect(rewrittenDeletes == [
            readableAccount: AccountLifecycle.PendingDelete(scope: .accountOnly, localErased: false, secretsDeleted: false),
        ])

        let probe4 = Probe()
        await probe4.attach(boot4)
        await boot4.setActive(true)
        try await eventually("Ana reaches ready after resumed recovery") {
            let engineReady = await boot4.accountState.isReady
            let probeReady = await probe4.account.isReady
            let currentSession = await boot4.session
            return engineReady && probeReady && currentSession?.accountID == anaIDString
        }
        let signOutsFinal = await server.exact("POST /v1/auth/sign-out")
        #expect(signOutsFinal == 0)

        try await boot4.closeForTest()
        await probe4.stop()
    }

    /// Item 2 pin (a): Signed-in Ana with messages on the server hits 3 damaged boots on
    /// `pending-deletes.json`. Recovery erases local Messages data while keeping the signed-in
    /// session (`session.json` and `.session`), reloads Ana's messages from the server, reaches
    /// `.ready` for the same account id, and never sends `POST /v1/auth/sign-out`.
    @Test(.timeLimit(.minutes(2)))
    func afterLedgerRecoveryTheSameAccountStaysSignedInAndMessagesReloads() async throws {
        let directory = try makeDirectory("recover-stay-signed-in-reload")
        defer { try? FileManager.default.removeItem(at: directory) }

        let server = FakeServer()
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()

        let ana = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        let ben = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: InMemorySecretStore(),
            directory: nil, cloud: InMemorySecretStore(), keyWait: 0.1
        )
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        try await eventually("ana and ben connected") {
            let anaConn = await ana.probe.connection
            let benConn = await ben.probe.connection
            return anaConn == .connected && benConn == .connected
        }

        let anaIDString = await ana.accountID
        let benProfile = try await ana.engine.lookUp(handle: "ben")
        let chat = try await ana.engine.openConversation(withAccount: benProfile.id)
        _ = await ana.send("hello from ana", in: chat)
        try await eventually("ben has ana's message") {
            let benTexts = await ben.texts(in: chat)
            return benTexts == ["hello from ana"]
        }
        _ = await ben.send("reply from ben", in: chat)
        try await eventually("ana has both messages") {
            let anaTexts = await ana.texts(in: chat)
            return anaTexts == ["hello from ana", "reply from ben"]
        }
        try await eventually("ana uploaded both messages to server history") {
            let historyCount = await server.historyCount("ana")
            let store = await ana.engine.store
            guard let store else { return false }
            let unsentCount: Int64
            do {
                unsentCount = try await store.read { db in
                    try Int64.fetchOne(db, sql: "SELECT count(*) FROM history_out") ?? 0
                }
            } catch {
                return false
            }
            return historyCount >= 2 && unsentCount == 0
        }

        try await ana.engine.closeForTest()
        await ana.probe.stop()
        try await ben.engine.closeForTest()
        await ben.probe.stop()

        let pendingDeletesURL = directory.appending(path: "pending-deletes.json")
        let damagedURL = directory.appending(path: "pending-deletes.json.damaged")
        let damageCountURL = directory.appending(path: MessagesEngine.ledgerDamageCountFileName)
        let recoveryMarkerURL = directory.appending(path: RecoverableLedgerFile.pendingDeletes.recoveryMarkerFileName)
        let storeURL = directory.appending(path: "messages.sqlite")
        let sessionURL = directory.appending(path: "session.json")

        let damagedBytes = try JSONEncoder().encode([
            RawPendingDeleteRecord(account: "zz", wholeVault: true, localErased: false, secretsDeleted: false),
        ])
        try damagedBytes.write(to: pendingDeletesURL, options: [.atomic])

        for _ in 1...2 {
            let boot = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
            await boot.boot()
            let unreadable = await boot.pendingDeletesUnreadable
            #expect(unreadable == true)
            #expect((try? Data(contentsOf: pendingDeletesURL)) == damagedBytes)
            #expect(!FileManager.default.fileExists(atPath: damagedURL.path))
            try await boot.closeForTest()
        }

        let boot3 = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await boot3.boot()

        let unreadable3 = await boot3.pendingDeletesUnreadable
        let sessionBeforeActivate = await boot3.session
        let signOutsBeforeActivate = await server.exact("POST /v1/auth/sign-out")
        #expect(unreadable3 == false)
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))
        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(try secrets.read(.session) != nil)
        #expect(sessionBeforeActivate?.accountID == anaIDString)
        #expect((try? Data(contentsOf: damagedURL)) == damagedBytes)
        #expect(!FileManager.default.fileExists(atPath: pendingDeletesURL.path))
        #expect(!FileManager.default.fileExists(atPath: damageCountURL.path))
        #expect(!FileManager.default.fileExists(atPath: recoveryMarkerURL.path))
        #expect(signOutsBeforeActivate == 0)

        let probe3 = Probe()
        await probe3.attach(boot3)
        await boot3.setActive(true)
        try await eventually("Ana stays signed in, reaches ready, and messages reload", seconds: 20) {
            let engineReady = await boot3.accountState.isReady
            let probeReady = await probe3.account.isReady
            let currentSession = await boot3.session
            let page = await boot3.messages(conversationID: chat, limit: 50)
            let texts = page.items.compactMap { item -> String? in
                if case .text(let t) = item.content { return t }
                return nil
            }
            return engineReady
                && probeReady
                && currentSession?.accountID == anaIDString
                && texts == ["hello from ana", "reply from ben"]
        }

        let sessionFinal = await boot3.session
        let signOutsFinal = await server.exact("POST /v1/auth/sign-out")
        #expect(sessionFinal?.accountID == anaIDString)
        #expect(signOutsFinal == 0)

        try await boot3.closeForTest()
        await probe3.stop()
    }

    /// Item 2 pin (b): After ledger recovery keeps the signed-in session, the server ends Ana's
    /// session via another phone's Delete Account (`account_deleted`); the next call signs out
    /// through the existing ended-session / deleted-account path.
    @Test(.timeLimit(.minutes(2)))
    func aServerRejectionAfterLedgerRecoveryEndsTheSessionThroughTheExistingPath() async throws {
        let directory = try makeDirectory("recover-server-rejection")
        defer { try? FileManager.default.removeItem(at: directory) }

        let server = FakeServer()
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()

        let ana = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await ana.signUp(name: "ana", handle: "ana")
        let anaIDString = await ana.accountID
        let anaAccount = try #require(ID16(uuidString: anaIDString))
        let anaKey = try #require(try cloud.accountKey(anaAccount))

        // Second phone with its own copy of Ana's account key so deleting on `other` ends Ana's
        // session on the server without mutating phone 1's local `secrets` or `cloud`.
        let otherCloud = InMemorySecretStore()
        try otherCloud.store(anaKey, account: anaAccount)
        let other = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: InMemorySecretStore(),
            directory: nil, cloud: otherCloud, keyWait: 0.1
        )
        try await other.engine.signInForDevelopment(name: "ana")
        try await eventually("second phone ready") {
            let ready = await other.probe.account.isReady
            return ready
        }

        try await ana.engine.closeForTest()
        await ana.probe.stop()

        let pendingDeletesURL = directory.appending(path: "pending-deletes.json")
        let storeURL = directory.appending(path: "messages.sqlite")
        let sessionURL = directory.appending(path: "session.json")
        let damagedBytes = try JSONEncoder().encode([
            RawPendingDeleteRecord(account: "zz", wholeVault: true, localErased: false, secretsDeleted: false),
        ])
        try damagedBytes.write(to: pendingDeletesURL, options: [.atomic])

        for _ in 1...2 {
            let boot = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
            await boot.boot()
            try await boot.closeForTest()
        }

        let boot3 = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await boot3.boot()
        let unreadable3 = await boot3.pendingDeletesUnreadable
        let sessionBeforeRejection = await boot3.session
        #expect(unreadable3 == false)
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))
        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(sessionBeforeRejection?.accountID == anaIDString)

        // End Ana's session on the server via the existing Delete Account fixture.
        try await other.engine.deleteAccount()
        try await other.engine.closeForTest()
        await other.probe.stop()

        let probe3 = Probe()
        await probe3.attach(boot3)
        await boot3.setActive(true)
        try await eventually("server rejection ends session through existing deleted-account path") {
            let probeState = await probe3.account
            let engineState = await boot3.accountState
            let endReason = await probe3.sessionEnd
            return probeState == .signedOut && engineState == .signedOut && endReason == .accountDeleted
        }

        let finalEnd = await probe3.sessionEnd
        let finalStore = await boot3.store
        let finalSession = await boot3.session
        let signOuts = await server.exact("POST /v1/auth/sign-out")
        #expect(finalEnd == .accountDeleted)
        #expect(finalStore == nil)
        #expect(finalSession == nil)
        #expect(!FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(try secrets.read(.session) == nil)
        #expect(try secrets.read(.deviceKey) == nil)
        #expect(try cloud.accountKey(anaAccount) == nil)
        #expect(signOuts == 0)

        try await boot3.closeForTest()
        await probe3.stop()
    }

    /// Item 3: A remembered owner-bound Sign Out must never be lost if `.signOutToken` cannot be
    /// written durably during step 3; recovery must not erase, keeps the intent and recovery
    /// marker, and retries on the next boot until Sign Out finishes.
    @Test(.timeLimit(.minutes(2)))
    func aRememberedSignOutIsNotLostWhenSignOutTokenWriteFails() async throws {
        let directory = try makeDirectory("remembered-signout-token-write-fail")
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        defer {
            secrets.refusesWrite = nil
            try? FileManager.default.removeItem(at: directory)
        }

        let server = FakeServer()
        let ana = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await ana.signUp(name: "ana", handle: "ana")
        try await ana.engine.closeForTest()
        await ana.probe.stop()

        let readableAccount = ID16.random()
        let pendingDeletesURL = directory.appending(path: "pending-deletes.json")
        let damagedURL = directory.appending(path: "pending-deletes.json.damaged")
        let damageCountURL = directory.appending(path: MessagesEngine.ledgerDamageCountFileName)
        let recoveryMarkerURL = directory.appending(path: RecoverableLedgerFile.pendingDeletes.recoveryMarkerFileName)
        let pendingSignOutIntentURL = directory.appending(path: "pending-signout-intent")
        let storeURL = directory.appending(path: "messages.sqlite")
        let sessionURL = directory.appending(path: "session.json")

        // Remember an owner-bound Sign Out before the damaged boots.
        let rememberBoot = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await rememberBoot.setPendingFolderEraseReadFails(true)
        await rememberBoot.boot()
        try await rememberBoot.signOut()
        let rememberedQuarantined = await rememberBoot.signOutQuarantined
        #expect(rememberedQuarantined == true)
        #expect(FileManager.default.fileExists(atPath: pendingSignOutIntentURL.path))
        try await rememberBoot.closeForTest()

        let damagedBytes = try JSONEncoder().encode([
            RawPendingDeleteRecord(account: readableAccount.hex, wholeVault: false, localErased: false, secretsDeleted: false),
            RawPendingDeleteRecord(account: "zz", wholeVault: true, localErased: false, secretsDeleted: false),
        ])
        try damagedBytes.write(to: pendingDeletesURL, options: [.atomic])

        for _ in 1...2 {
            let boot = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
            await boot.boot()
            try await boot.closeForTest()
        }

        // Boot 3 refuses writing `.signOutToken`: must NOT erase; keeps intent and recovery marker.
        secrets.refusesWrite = { item in
            if case .signOutToken = item { return true }
            return false
        }
        let boot3 = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await boot3.boot()

        let unreadable3 = await boot3.pendingDeletesUnreadable
        let quarantined3 = await boot3.signOutQuarantined
        let signOuts3 = await server.exact("POST /v1/auth/sign-out")
        #expect(unreadable3 == true)
        #expect(quarantined3 == true)
        #expect(signOuts3 == 0)
        #expect(FileManager.default.fileExists(atPath: storeURL.path))
        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(FileManager.default.fileExists(atPath: pendingSignOutIntentURL.path))
        #expect(FileManager.default.fileExists(atPath: recoveryMarkerURL.path))
        #expect((try? Data(contentsOf: damagedURL)) == damagedBytes)
        #expect(!FileManager.default.fileExists(atPath: pendingDeletesURL.path))
        try await boot3.closeForTest()

        // Boot 4 allows `.signOutToken` write: resumes from `.damaged` and Sign Out completes.
        secrets.refusesWrite = nil
        let boot4 = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await boot4.boot()

        let unreadable4 = await boot4.pendingDeletesUnreadable
        let state4 = await boot4.accountState
        let rewrittenDeletes = try await boot4.readPendingDeletes()
        #expect(unreadable4 == false)
        #expect(state4 == .signedOut)
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))
        #expect(!FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(!FileManager.default.fileExists(atPath: pendingSignOutIntentURL.path))
        #expect(!FileManager.default.fileExists(atPath: recoveryMarkerURL.path))
        #expect(!FileManager.default.fileExists(atPath: damageCountURL.path))
        #expect((try? Data(contentsOf: damagedURL)) == damagedBytes)
        #expect(rewrittenDeletes == [
            readableAccount: AccountLifecycle.PendingDelete(scope: .accountOnly, localErased: false, secretsDeleted: false),
        ])

        let probe4 = Probe()
        await probe4.attach(boot4)
        await boot4.setActive(true)
        try await eventually("remembered Sign Out completes after retry") {
            let signOuts = await server.exact("POST /v1/auth/sign-out")
            let pendingIDs: [ID16]
            do {
                pendingIDs = try await boot4.readPendingSignOutIDs()
            } catch {
                return false
            }
            let engineState = await boot4.accountState
            let probeState = await probe4.account
            return signOuts == 1 && pendingIDs.isEmpty && engineState == .signedOut && probeState == .signedOut
        }
        let signOutsFinal = await server.exact("POST /v1/auth/sign-out")
        #expect(signOutsFinal == 1)

        try await boot4.closeForTest()
        await probe4.stop()
    }

    /// Item 4: Step 3 must fully succeed before step 4 runs. A failing Keychain delete during
    /// `forget-joined-key` recovery or a failing store removal during `pending-deletes.json`
    /// recovery prevents rewriting the file or resetting the count, keeps the recovery marker, and
    /// retries on the next boot.
    @Test(.timeLimit(.minutes(2)))
    func failedWorstCaseCleanupKeepsRecoveryMarkerAndRetriesNextBoot() async throws {
        // Part A: `forget-joined-key` with a failing Keychain delete for unnoted `.joined` key B.
        let dirJoined = try makeDirectory("step3-fail-joined")
        let secretsJoined = InMemorySecretStore()
        let cloudJoined = InMemorySecretStore()
        defer {
            secretsJoined.refusesDelete = nil
            try? FileManager.default.removeItem(at: dirJoined)
        }

        let server = FakeServer()
        let accountA = ID16.random()
        let joinedKeyA = AccountKey()
        try secretsJoined.storeJoined(joinedKeyA, account: accountA)

        let accountB = ID16.random()
        let joinedKeyB = AccountKey()
        try secretsJoined.storeJoined(joinedKeyB, account: accountB)

        let forgetJoinedURL = dirJoined.appending(path: "forget-joined-key")
        let forgetJoinedDamagedURL = dirJoined.appending(path: "forget-joined-key.damaged")
        let forgetJoinedMarkerURL = dirJoined.appending(path: RecoverableLedgerFile.forgetJoinedKey.recoveryMarkerFileName)
        let joinedCountURL = dirJoined.appending(path: MessagesEngine.ledgerDamageCountFileName)
        let validLineA = "\(accountA.hex):\(joinedKeyA.publicKey.hex)"
        let malformedJoinedBytes = Data("\(validLineA)\nnot-a-note\n".utf8)
        try malformedJoinedBytes.write(to: forgetJoinedURL, options: [.atomic])

        for _ in 1...2 {
            let boot = makeEngine(transport: server, secrets: secretsJoined, cloud: cloudJoined, directory: dirJoined)
            await boot.boot()
            try await boot.closeForTest()
        }

        // Boot 3 fails deleting unnoted `.joined` key B: no rewrite, no count reset, marker kept.
        secretsJoined.refusesDelete = { item in
            if case .localAccountKey(accountB) = item { return true }
            return false
        }
        let joinedBoot3 = makeEngine(transport: server, secrets: secretsJoined, cloud: cloudJoined, directory: dirJoined)
        await joinedBoot3.boot()

        let joinedCounts3 = await joinedBoot3.readLedgerDamageCounts()
        let joinedHeld3 = await joinedBoot3.forgetNotedJoinedKeys()
        #expect(joinedCounts3["forget-joined-key"] == FixedChoices.damagedLedgerRecoveryAttempts)
        #expect(joinedHeld3 == nil)
        #expect(FileManager.default.fileExists(atPath: forgetJoinedMarkerURL.path))
        #expect(!FileManager.default.fileExists(atPath: forgetJoinedURL.path))
        #expect((try? Data(contentsOf: forgetJoinedDamagedURL)) == malformedJoinedBytes)
        #expect(try secretsJoined.localAccountKey(accountB)?.key == joinedKeyB)
        #expect(try secretsJoined.localAccountKey(accountA)?.key == joinedKeyA)
        try await joinedBoot3.closeForTest()

        // Boot 4 allows deleting B (holding A briefly so rewrite of A is observable).
        secretsJoined.refusesDelete = { item in
            if case .localAccountKey(accountA) = item { return true }
            return false
        }
        let joinedBoot4 = makeEngine(transport: server, secrets: secretsJoined, cloud: cloudJoined, directory: dirJoined)
        await joinedBoot4.boot()

        let joinedCounts4 = await joinedBoot4.readLedgerDamageCounts()
        let joinedHeld4 = await joinedBoot4.forgetNotedJoinedKeys()
        #expect(joinedCounts4.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: joinedCountURL.path))
        #expect(!FileManager.default.fileExists(atPath: forgetJoinedMarkerURL.path))
        #expect((try? Data(contentsOf: forgetJoinedDamagedURL)) == malformedJoinedBytes)
        #expect((try? Data(contentsOf: forgetJoinedURL)) == Data(validLineA.utf8))
        #expect(try secretsJoined.localAccountKey(accountB) == nil)
        #expect(try secretsJoined.localAccountKey(accountA)?.key == joinedKeyA)
        #expect(joinedHeld4 == [accountA])
        secretsJoined.refusesDelete = nil
        let joinedHeldDone = await joinedBoot4.forgetNotedJoinedKeys()
        #expect(joinedHeldDone == [])
        #expect(try secretsJoined.localAccountKey(accountA) == nil)
        #expect(!FileManager.default.fileExists(atPath: forgetJoinedURL.path))
        try await joinedBoot4.closeForTest()

        // Part B: `pending-deletes.json` with a failing store file removal on boot 3.
        let dirDeletes = try makeDirectory("step3-fail-deletes")
        defer { try? FileManager.default.removeItem(at: dirDeletes) }
        let secretsDeletes = InMemorySecretStore()
        let cloudDeletes = InMemorySecretStore()

        let ana = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: secretsDeletes,
            directory: dirDeletes, cloud: cloudDeletes, keyWait: 0.1
        )
        try await ana.signUp(name: "ana", handle: "ana")
        try await ana.engine.closeForTest()
        await ana.probe.stop()

        let readableAccount = ID16.random()
        let pendingDeletesURL = dirDeletes.appending(path: "pending-deletes.json")
        let pendingDeletesDamagedURL = dirDeletes.appending(path: "pending-deletes.json.damaged")
        let pendingDeletesMarkerURL = dirDeletes.appending(path: RecoverableLedgerFile.pendingDeletes.recoveryMarkerFileName)
        let deletesCountURL = dirDeletes.appending(path: MessagesEngine.ledgerDamageCountFileName)
        let storeURL = dirDeletes.appending(path: "messages.sqlite")
        let sessionURL = dirDeletes.appending(path: "session.json")
        let damagedDeletesBytes = try JSONEncoder().encode([
            RawPendingDeleteRecord(account: readableAccount.hex, wholeVault: false, localErased: false, secretsDeleted: false),
            RawPendingDeleteRecord(account: "zz", wholeVault: true, localErased: false, secretsDeleted: false),
        ])
        try damagedDeletesBytes.write(to: pendingDeletesURL, options: [.atomic])

        for _ in 1...2 {
            let boot = makeEngine(transport: server, secrets: secretsDeletes, cloud: cloudDeletes, directory: dirDeletes)
            await boot.boot()
            try await boot.closeForTest()
        }

        let deletesBoot3 = makeEngine(transport: server, secrets: secretsDeletes, cloud: cloudDeletes, directory: dirDeletes)
        await deletesBoot3.setStoreFileRemoveFails(true)
        await deletesBoot3.boot()

        let deletesUnreadable3 = await deletesBoot3.pendingDeletesUnreadable
        let deletesCounts3 = await deletesBoot3.readLedgerDamageCounts()
        #expect(deletesUnreadable3 == true)
        #expect(deletesCounts3["pending-deletes.json"] == FixedChoices.damagedLedgerRecoveryAttempts)
        #expect(FileManager.default.fileExists(atPath: pendingDeletesMarkerURL.path))
        #expect(!FileManager.default.fileExists(atPath: pendingDeletesURL.path))
        #expect((try? Data(contentsOf: pendingDeletesDamagedURL)) == damagedDeletesBytes)
        #expect(FileManager.default.fileExists(atPath: storeURL.path))
        try await deletesBoot3.closeForTest()

        // Boot 4 succeeds removing the store, rewrites readable entries, resets count, removes marker.
        let deletesBoot4 = makeEngine(transport: server, secrets: secretsDeletes, cloud: cloudDeletes, directory: dirDeletes)
        await deletesBoot4.boot()

        let deletesUnreadable4 = await deletesBoot4.pendingDeletesUnreadable
        let rewrittenDeletes = try await deletesBoot4.readPendingDeletes()
        #expect(deletesUnreadable4 == false)
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))
        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(!FileManager.default.fileExists(atPath: pendingDeletesMarkerURL.path))
        #expect(!FileManager.default.fileExists(atPath: deletesCountURL.path))
        #expect((try? Data(contentsOf: pendingDeletesDamagedURL)) == damagedDeletesBytes)
        #expect(rewrittenDeletes == [
            readableAccount: AccountLifecycle.PendingDelete(scope: .accountOnly, localErased: false, secretsDeleted: false),
        ])
        try await deletesBoot4.closeForTest()
    }

    /// Item 5: Joined-notes recovery splits raw bytes on LF and decodes each line independently as
    /// UTF-8 so a single invalid-UTF-8 line never discards valid notes on other lines.
    @Test func joinedNotesRecoveryKeepsValidNotesAlongsideInvalidUTF8Lines() async throws {
        let directory = try makeDirectory("forget-joined-invalid-utf8")
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        defer {
            secrets.refusesDelete = nil
            try? FileManager.default.removeItem(at: directory)
        }

        let server = FakeServer()
        let accountA = ID16.random()
        let joinedKeyA = AccountKey()
        try secrets.storeJoined(joinedKeyA, account: accountA)

        let accountB = ID16.random()
        let joinedKeyB = AccountKey()
        try secrets.storeJoined(joinedKeyB, account: accountB)

        let forgetJoinedURL = directory.appending(path: "forget-joined-key")
        let forgetJoinedDamagedURL = directory.appending(path: "forget-joined-key.damaged")
        let forgetJoinedMarkerURL = directory.appending(path: RecoverableLedgerFile.forgetJoinedKey.recoveryMarkerFileName)
        let validLineA = "\(accountA.hex):\(joinedKeyA.publicKey.hex)"
        let invalidUTF8Bytes = Data("\(validLineA)\n".utf8) + Data([0xFF, 0xFE, 0x80, 0x0A])
        try invalidUTF8Bytes.write(to: forgetJoinedURL, options: [.atomic])

        for expectedCount in 1...2 {
            let boot = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
            await boot.boot()
            let held = await boot.forgetNotedJoinedKeys()
            let counts = await boot.readLedgerDamageCounts()
            #expect(held == nil)
            #expect(counts["forget-joined-key"] == expectedCount)
            #expect((try? Data(contentsOf: forgetJoinedURL)) == invalidUTF8Bytes)
            #expect(!FileManager.default.fileExists(atPath: forgetJoinedDamagedURL.path))
            try await boot.closeForTest()
        }

        // Hold A's delete briefly to verify the valid note survives in the rewritten file and
        // handles A's key while unnoted `.joined` key B is deleted by step 3.
        secrets.refusesDelete = { item in
            if case .localAccountKey(accountA) = item { return true }
            return false
        }
        let boot3 = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await boot3.boot()

        let counts3 = await boot3.readLedgerDamageCounts()
        let held3 = await boot3.forgetNotedJoinedKeys()
        #expect(counts3.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: forgetJoinedMarkerURL.path))
        #expect((try? Data(contentsOf: forgetJoinedDamagedURL)) == invalidUTF8Bytes)
        #expect((try? Data(contentsOf: forgetJoinedURL)) == Data(validLineA.utf8))
        #expect(try secrets.localAccountKey(accountB) == nil)
        #expect(try secrets.localAccountKey(accountA)?.key == joinedKeyA)
        #expect(held3 == [accountA])

        secrets.refusesDelete = nil
        let heldAfterUnlock = await boot3.forgetNotedJoinedKeys()
        #expect(heldAfterUnlock == [])
        #expect(try secrets.localAccountKey(accountA) == nil)
        #expect(!FileManager.default.fileExists(atPath: forgetJoinedURL.path))
        try await boot3.closeForTest()
    }

    /// Item 6 pin: Joined-notes recovery never deletes the `.joined` key of the currently signed-in
    /// account (C), while deleting an unnoted `.joined` key of another account (B).
    @Test(.timeLimit(.minutes(2)))
    func joinedNotesRecoveryKeepsTheSignedInAccountsKey() async throws {
        let directory = try makeDirectory("forget-joined-keeps-live-account")
        defer { try? FileManager.default.removeItem(at: directory) }

        let server = FakeServer()
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()

        // Signed-in account C with a `.joined` key and no forget note.
        let cara = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await cara.signUp(name: "cara", handle: "cara")
        let accountCString = await cara.accountID
        let accountC = try #require(ID16(uuidString: accountCString))
        let keyC = try #require(try cloud.accountKey(accountC))
        try secrets.storeJoined(keyC, account: accountC)
        try await cara.engine.closeForTest()
        await cara.probe.stop()

        // Another account B with an unnoted `.joined` key.
        let accountB = ID16.random()
        let joinedKeyB = AccountKey()
        try secrets.storeJoined(joinedKeyB, account: accountB)

        let forgetJoinedURL = directory.appending(path: "forget-joined-key")
        let forgetJoinedDamagedURL = directory.appending(path: "forget-joined-key.damaged")
        let forgetJoinedMarkerURL = directory.appending(path: RecoverableLedgerFile.forgetJoinedKey.recoveryMarkerFileName)
        let damagedBytes = Data("not-a-note\n".utf8)
        try damagedBytes.write(to: forgetJoinedURL, options: [.atomic])

        for expectedCount in 1...2 {
            let boot = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
            await boot.boot()
            let counts = await boot.readLedgerDamageCounts()
            #expect(counts["forget-joined-key"] == expectedCount)
            #expect(try secrets.localAccountKey(accountC)?.key == keyC)
            #expect(try secrets.localAccountKey(accountB)?.key == joinedKeyB)
            try await boot.closeForTest()
        }

        let boot3 = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await boot3.boot()

        let counts3 = await boot3.readLedgerDamageCounts()
        let session3 = await boot3.session
        let state3 = await boot3.accountState
        #expect(counts3.isEmpty)
        #expect((try? Data(contentsOf: forgetJoinedDamagedURL)) == damagedBytes)
        #expect(!FileManager.default.fileExists(atPath: forgetJoinedURL.path))
        #expect(!FileManager.default.fileExists(atPath: forgetJoinedMarkerURL.path))
        // C's `.joined` key survives and C stays signed in; B's unnoted `.joined` key is deleted.
        let localC = try secrets.localAccountKey(accountC)
        #expect(localC?.key == keyC)
        #expect(localC?.provenance == .joined)
        #expect(try secrets.localAccountKey(accountB) == nil)
        #expect(session3?.accountID == accountCString)
        #expect(state3.isReady == true)

        let probe3 = Probe()
        await probe3.attach(boot3)
        await boot3.setActive(true)
        try await eventually("account C stays signed in and ready after joined-notes recovery") {
            let engineReady = await boot3.accountState.isReady
            let probeReady = await probe3.account.isReady
            let conn = await probe3.connection
            let currentSession = await boot3.session
            return engineReady && probeReady && conn == .connected && currentSession?.accountID == accountCString
        }
        #expect(try secrets.localAccountKey(accountC)?.key == keyC)

        try await boot3.closeForTest()
        await probe3.stop()
    }

    /// Item 7: `ledger-damage-count.json` is read three-way; when unreadable, the boot neither
    /// advances, resets, nor rewrites any count, so another file's persisted count survives intact.
    @Test func unreadableDamageCountFilePreservesOtherFilesCount() async throws {
        let directory = try makeDirectory("unreadable-damage-count")
        defer {
            FileRead.FaultSeam.clearAll()
            try? FileManager.default.removeItem(at: directory)
        }

        let server = FakeServer()
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let forgetJoinedURL = directory.appending(path: "forget-joined-key")
        let forgetJoinedDamagedURL = directory.appending(path: "forget-joined-key.damaged")
        let pendingDeletesURL = directory.appending(path: "pending-deletes.json")
        let pendingDeletesDamagedURL = directory.appending(path: "pending-deletes.json.damaged")
        let damageCountURL = directory.appending(path: MessagesEngine.ledgerDamageCountFileName)

        // Advance `forget-joined-key` to count 2.
        try Data("not-a-note\n".utf8).write(to: forgetJoinedURL, options: [.atomic])
        for expectedCount in 1...2 {
            let boot = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
            await boot.boot()
            let counts = await boot.readLedgerDamageCounts()
            #expect(counts["forget-joined-key"] == expectedCount)
            try await boot.closeForTest()
        }
        let savedCountBytes = try Data(contentsOf: damageCountURL)

        // Case 1: damaged `pending-deletes.json` while count file is unreadable — must not rewrite
        // `ledger-damage-count.json` or wipe `forget-joined-key`'s count.
        let damagedDeletesBytes = try JSONEncoder().encode([
            RawPendingDeleteRecord(account: "zz", wholeVault: true, localErased: false, secretsDeleted: false),
        ])
        try damagedDeletesBytes.write(to: pendingDeletesURL, options: [.atomic])

        FileRead.FaultSeam.fail(damageCountURL, count: nil)
        let faultBoot1 = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await faultBoot1.boot()
        FileRead.FaultSeam.clear(damageCountURL)

        let unreadable1 = await faultBoot1.pendingDeletesUnreadable
        let countsAfterFault1 = await faultBoot1.readLedgerDamageCounts()
        #expect(unreadable1 == true)
        #expect(countsAfterFault1 == ["forget-joined-key": 2])
        #expect((try? Data(contentsOf: damageCountURL)) == savedCountBytes)
        #expect(!FileManager.default.fileExists(atPath: pendingDeletesDamagedURL.path))
        #expect(!FileManager.default.fileExists(atPath: forgetJoinedDamagedURL.path))
        try await faultBoot1.closeForTest()

        // Case 2: absent `pending-deletes.json` (which calls `resetLedgerDamageCount`) while count
        // file is unreadable — still must not rewrite or drop `forget-joined-key`'s count.
        try FileManager.default.removeItem(at: pendingDeletesURL)

        FileRead.FaultSeam.fail(damageCountURL, count: nil)
        let faultBoot2 = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await faultBoot2.boot()
        FileRead.FaultSeam.clear(damageCountURL)

        let countsAfterFault2 = await faultBoot2.readLedgerDamageCounts()
        #expect(countsAfterFault2 == ["forget-joined-key": 2])
        #expect((try? Data(contentsOf: damageCountURL)) == savedCountBytes)
        #expect(!FileManager.default.fileExists(atPath: forgetJoinedDamagedURL.path))
        try await faultBoot2.closeForTest()

        // Once the count file is readable again, `forget-joined-key` advances from 2 to 3 and recovers.
        let recoverBoot = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await recoverBoot.boot()
        let countsAfterRecover = await recoverBoot.readLedgerDamageCounts()
        #expect(countsAfterRecover.isEmpty)
        #expect(FileManager.default.fileExists(atPath: forgetJoinedDamagedURL.path))
        #expect(!FileManager.default.fileExists(atPath: forgetJoinedURL.path))
        try await recoverBoot.closeForTest()
    }

    /// Item 8: A deterministically damaged `forget-local-key` waiting list must skip only
    /// waiting-list key cleanup and never block pending server sign-outs from completing; the
    /// server receives exactly one sign-out and `forget-local-key` stays byte-identical.
    @Test(.timeLimit(.minutes(2)))
    func aDamagedWaitingListDoesNotBlockPendingServerSignOuts() async throws {
        let directory = try makeDirectory("damaged-waiting-list-pending-signout")
        defer { try? FileManager.default.removeItem(at: directory) }

        let server = FakeServer()
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()

        let ana = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await ana.signUp(name: "ana", handle: "ana")
        let anaIDString = await ana.accountID
        let anaAccount = try #require(ID16(uuidString: anaIDString))
        let keyA = try #require(try cloud.accountKey(anaAccount))
        try secrets.storeMade(keyA, replacing: AccountKey().publicKey, account: anaAccount)

        // Sign out offline so one pending sign-out waits for the server.
        await server.fail("/v1/devices/me/push", times: 1)
        try await ana.engine.signOut()
        let leaving = await ana.engine.leavingTask
        await leaving?.value

        let pendingIDsBefore = try await ana.engine.readPendingSignOutIDs()
        let signOutsBefore = await server.exact("POST /v1/auth/sign-out")
        #expect(pendingIDsBefore.count == 1)
        let pendingID = try #require(pendingIDsBefore.first)
        #expect(try secrets.read(.signOutToken(pendingID)) != nil)
        #expect(signOutsBefore == 0)

        try await ana.engine.closeForTest()
        await ana.probe.stop()

        // Corrupt `forget-local-key` with a malformed line.
        let forgetLocalURL = directory.appending(path: "forget-local-key")
        let forgetLocalDamagedURL = directory.appending(path: "forget-local-key.damaged")
        let malformedBytes = Data("\(anaAccount.hex)\nnot-an-account\n".utf8)
        try malformedBytes.write(to: forgetLocalURL, options: [.atomic])

        // Next boot + activation completes the pending server sign-out despite the damaged file.
        let boot = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await boot.boot()
        await boot.setActive(true)
        try await eventually("pending server sign-out completes with damaged waiting list") {
            let signOuts = await server.exact("POST /v1/auth/sign-out")
            let remaining: [ID16]
            do {
                remaining = try await boot.readPendingSignOutIDs()
            } catch {
                return false
            }
            return signOuts == 1 && remaining.isEmpty
        }

        let signOutsAfter = await server.exact("POST /v1/auth/sign-out")
        #expect(signOutsAfter == 1)
        #expect(try secrets.read(.signOutToken(pendingID)) == nil)
        #expect((try? Data(contentsOf: forgetLocalURL)) == malformedBytes)
        #expect(!FileManager.default.fileExists(atPath: forgetLocalDamagedURL.path))
        #expect(try secrets.localAccountKey(anaAccount)?.key == keyA)

        // A second retry pass sends no duplicate sign-out and leaves the damaged file untouched.
        await boot.retryPendingSignOut()
        let signOutsRepeated = await server.exact("POST /v1/auth/sign-out")
        #expect(signOutsRepeated == 1)
        #expect((try? Data(contentsOf: forgetLocalURL)) == malformedBytes)

        try await boot.closeForTest()
    }

    // MARK: Pass-3 review fix (corrupt damage-count file)

    /// Deterministic corruption in `ledger-damage-count.json` must not wedge recovery: boot 1
    /// moves the corrupt count file aside to `ledger-damage-count.json.damaged` (single slot) and
    /// restarts counts at 0, boots 1–2 keep the damaged `pending-deletes.json`, and boot 3
    /// recovers it while keeping the garbage bytes preserved in `ledger-damage-count.json.damaged`.
    @Test func aCorruptDamageCountFileRestartsAtZeroAndRecoveryStillHappens() async throws {
        let directory = try makeDirectory("corrupt-damage-count-recovers")
        defer { try? FileManager.default.removeItem(at: directory) }

        let server = FakeServer()
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()

        let readableAccount = ID16.random()
        let pendingDeletesURL = directory.appending(path: "pending-deletes.json")
        let pendingDeletesDamagedURL = directory.appending(path: "pending-deletes.json.damaged")
        let damageCountURL = directory.appending(path: MessagesEngine.ledgerDamageCountFileName)
        let damageCountDamagedURL = directory.appending(path: MessagesEngine.ledgerDamageCountDamagedFileName)
        let recoveryMarkerURL = directory.appending(path: RecoverableLedgerFile.pendingDeletes.recoveryMarkerFileName)

        let damagedLedgerBytes = try JSONEncoder().encode([
            RawPendingDeleteRecord(account: readableAccount.hex, wholeVault: false, localErased: false, secretsDeleted: false),
            RawPendingDeleteRecord(account: "zz", wholeVault: true, localErased: false, secretsDeleted: false),
        ])
        try damagedLedgerBytes.write(to: pendingDeletesURL, options: [.atomic])

        let garbageCountBytes = Data("{not-valid-count-json\u{00}".utf8) + Data([0xFF, 0xFE])
        try garbageCountBytes.write(to: damageCountURL, options: [.atomic])

        // Boots 1 and 2: boot 1 moves the corrupt count file aside and restarts at 1; boot 2
        // advances to 2; both keep the damaged pending-deletes ledger untouched.
        for expectedCount in 1...2 {
            let boot = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
            await boot.boot()
            let unreadable = await boot.pendingDeletesUnreadable
            let counts = await boot.readLedgerDamageCounts()
            #expect(unreadable == true)
            #expect(counts == ["pending-deletes.json": expectedCount])
            #expect((try? Data(contentsOf: pendingDeletesURL)) == damagedLedgerBytes)
            #expect(!FileManager.default.fileExists(atPath: pendingDeletesDamagedURL.path))
            #expect(!FileManager.default.fileExists(atPath: recoveryMarkerURL.path))
            #expect((try? Data(contentsOf: damageCountDamagedURL)) == garbageCountBytes)
            try await boot.closeForTest()
        }

        // Boot 3: reaches threshold, recovers the ledger, rewrites readable entries, resets count,
        // and still preserves `ledger-damage-count.json.damaged`.
        let boot3 = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await boot3.boot()

        let unreadable3 = await boot3.pendingDeletesUnreadable
        let counts3 = await boot3.readLedgerDamageCounts()
        let rewrittenDeletes = try await boot3.readPendingDeletes()
        #expect(unreadable3 == false)
        #expect(counts3.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: damageCountURL.path))
        #expect(!FileManager.default.fileExists(atPath: recoveryMarkerURL.path))
        #expect((try? Data(contentsOf: pendingDeletesDamagedURL)) == damagedLedgerBytes)
        #expect((try? Data(contentsOf: damageCountDamagedURL)) == garbageCountBytes)
        #expect(rewrittenDeletes == [
            readableAccount: AccountLifecycle.PendingDelete(scope: .accountOnly, localErased: false, secretsDeleted: false),
        ])

        try await boot3.closeForTest()
    }

    /// Deterministic corruption in `ledger-damage-count.json` must not block an interrupted
    /// recovery from completing step 5: after recovery aborts right after step 2's rename and the
    /// count file is replaced with garbage bytes, the next boot resumes from `.damaged`, moves the
    /// corrupt count file aside as `ledger-damage-count.json.damaged`, rewrites the ledger with
    /// readable entries, and removes the recovery marker.
    @Test(.timeLimit(.minutes(2)))
    func aCorruptDamageCountFileDoesNotBlockAnInterruptedRecovery() async throws {
        let directory = try makeDirectory("corrupt-damage-count-interrupted")
        defer { try? FileManager.default.removeItem(at: directory) }

        let server = FakeServer()
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()

        let ana = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await ana.signUp(name: "ana", handle: "ana")
        let anaIDString = await ana.accountID
        try await ana.engine.closeForTest()
        await ana.probe.stop()

        let readableAccount = ID16.random()
        let pendingDeletesURL = directory.appending(path: "pending-deletes.json")
        let pendingDeletesDamagedURL = directory.appending(path: "pending-deletes.json.damaged")
        let damageCountURL = directory.appending(path: MessagesEngine.ledgerDamageCountFileName)
        let damageCountDamagedURL = directory.appending(path: MessagesEngine.ledgerDamageCountDamagedFileName)
        let recoveryMarkerURL = directory.appending(path: RecoverableLedgerFile.pendingDeletes.recoveryMarkerFileName)
        let storeURL = directory.appending(path: "messages.sqlite")
        let sessionURL = directory.appending(path: "session.json")

        let damagedLedgerBytes = try JSONEncoder().encode([
            RawPendingDeleteRecord(account: readableAccount.hex, wholeVault: false, localErased: false, secretsDeleted: false),
            RawPendingDeleteRecord(account: "zz", wholeVault: true, localErased: false, secretsDeleted: false),
        ])
        try damagedLedgerBytes.write(to: pendingDeletesURL, options: [.atomic])

        // Boots 1 and 2 advance the damage count without recovering.
        for expectedCount in 1...2 {
            let boot = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
            await boot.boot()
            let counts = await boot.readLedgerDamageCounts()
            #expect(counts["pending-deletes.json"] == expectedCount)
            #expect(!FileManager.default.fileExists(atPath: recoveryMarkerURL.path))
            try await boot.closeForTest()
        }

        // Boot 3 simulates a crash right after step 2's rename.
        let boot3 = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        #if DEBUG
        await boot3.setLedgerRecoveryAbortAfterMoveForTest { true }
        #endif
        await boot3.boot()

        let unreadable3 = await boot3.pendingDeletesUnreadable
        #expect(unreadable3 == true)
        #expect(!FileManager.default.fileExists(atPath: pendingDeletesURL.path))
        #expect((try? Data(contentsOf: pendingDeletesDamagedURL)) == damagedLedgerBytes)
        #expect(FileManager.default.fileExists(atPath: recoveryMarkerURL.path))
        #expect(FileManager.default.fileExists(atPath: storeURL.path))
        try await boot3.closeForTest()

        // Corrupt the count file with garbage bytes before the resume boot.
        let garbageCountBytes = Data("not-valid-json-count".utf8)
        try garbageCountBytes.write(to: damageCountURL, options: [.atomic])

        // Boot 4 resumes from `.damaged`, moves the corrupt count file aside, finishes steps 3–5,
        // removes the recovery marker, and rewrites the ledger with readable entries.
        let boot4 = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await boot4.boot()

        let unreadable4 = await boot4.pendingDeletesUnreadable
        let session4 = await boot4.session
        let counts4 = await boot4.readLedgerDamageCounts()
        let rewrittenDeletes = try await boot4.readPendingDeletes()
        #expect(unreadable4 == false)
        #expect(session4?.accountID == anaIDString)
        #expect(counts4.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))
        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(!FileManager.default.fileExists(atPath: recoveryMarkerURL.path))
        #expect(!FileManager.default.fileExists(atPath: damageCountURL.path))
        #expect((try? Data(contentsOf: pendingDeletesDamagedURL)) == damagedLedgerBytes)
        #expect((try? Data(contentsOf: damageCountDamagedURL)) == garbageCountBytes)
        #expect(rewrittenDeletes == [
            readableAccount: AccountLifecycle.PendingDelete(scope: .accountOnly, localErased: false, secretsDeleted: false),
        ])

        try await boot4.closeForTest()
    }

    // MARK: Damaged-ledger recovery leftovers

    /// Damaged-ledger recovery on a live session whose `history_out` and settings uploads are
    /// refused by the server must not lose the unsent row or pending setting change when it erases
    /// `messages.sqlite`: once uploads work again and the live session activates, reaches `.ready`,
    /// and flushes, the record reaches the account's log uploaded with the live session's own token
    /// (never another token) and the pending setting change reaches the server's settings record.
    @Test(.timeLimit(.minutes(2)))
    func aDamagedLedgerNeverErasesALiveSessionsUnsentHistory() async throws {
        let directory = try makeDirectory("pending-deletes-live-leftovers")
        defer { try? FileManager.default.removeItem(at: directory) }

        let server = FakeServer()
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()

        let ana = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await ana.signUp(name: "ana", handle: "ana")
        let anaIDString = await ana.accountID
        let anaAccount = try #require(ID16(uuidString: anaIDString))
        let keysA = try #require(await ana.engine.accountDataKeys())
        let storeA = try #require(await ana.engine.store)
        let rawSession = try #require(try secrets.read(.session))
        let liveTokenID = try #require(AccountLifecycle.tokenID(of: rawSession))
        let liveSessionToken = Base64URL.encode(rawSession)
        try await ana.engine.closeForTest()

        let recordA = HistoryRecord.snapshot(.init(
            conversation: ID16.random(),
            seq: 1,
            at: 1_750_000_000_002,
            author: anaAccount,
            client: ID16.random(),
            json: Data(#"{"text":"ANA_LIVE_RECOVERY_HISTORY"}"#.utf8)
        ))
        let recordAPlain = try recordA.plaintext()
        let recordAID = keysA.recordID(of: recordA)
        let pinnedChat = ID16.random().uuidString
        try await storeA.write { db in
            try db.execute(
                sql: "INSERT INTO history_out (record_id, record, created_at) VALUES (?, ?, 1)",
                arguments: [recordAID, recordAPlain]
            )
            try MessagesEngine.keepSettings([.pin(pinnedChat, true)], in: db)
        }
        await ana.engine.closeStore()
        await ana.probe.stop()

        #expect(await server.historyCount("ana") == 0)
        #expect(await server.settings["ana"] == nil)
        await server.refuse("POST /v1/history/records", times: 1_000_000, status: 503, code: "unavailable")
        await server.refuse("PUT /v1/account/settings", times: 1_000_000, status: 503, code: "unavailable")

        let readableAccount = ID16.random()
        let pendingDeletesURL = directory.appending(path: "pending-deletes.json")
        let damagedURL = directory.appending(path: "pending-deletes.json.damaged")
        let storeURL = directory.appending(path: "messages.sqlite")
        let sessionURL = directory.appending(path: "session.json")
        let damagedBytes = try JSONEncoder().encode([
            RawPendingDeleteRecord(account: readableAccount.hex, wholeVault: false, localErased: false, secretsDeleted: false),
            RawPendingDeleteRecord(account: "zz", wholeVault: true, localErased: false, secretsDeleted: false),
        ])
        try damagedBytes.write(to: pendingDeletesURL, options: [.atomic])

        for _ in 1...2 {
            let boot = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
            await boot.boot()
            #expect(await boot.pendingDeletesUnreadable == true)
            #expect((try? Data(contentsOf: pendingDeletesURL)) == damagedBytes)
            #expect(!FileManager.default.fileExists(atPath: damagedURL.path))
            try await boot.closeForTest()
        }

        let boot3 = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await boot3.boot()

        #expect(await boot3.pendingDeletesUnreadable == false)
        #expect(await server.historyCount("ana") == 0)
        #expect(await server.settings["ana"] == nil)
        #expect(await server.exact("POST /v1/auth/sign-out") == 0)
        #expect((try? Data(contentsOf: damagedURL)) == damagedBytes)
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))
        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(try secrets.read(.session) == rawSession)
        #expect(await boot3.session?.accountID == anaIDString)
        #expect(try await boot3.readPendingSignOutIDs().isEmpty)
        let savedLeftovers = try #require(try await boot3.readLeftovers(liveTokenID))
        #expect(savedLeftovers.liveOwned == true)
        #expect(savedLeftovers.settings == [.pin(pinnedChat, true)])

        await server.refuse("POST /v1/history/records", times: 0, status: 503, code: "unavailable")
        await server.refuse("PUT /v1/account/settings", times: 0, status: 503, code: "unavailable")

        let probe3 = Probe()
        await probe3.attach(boot3)
        await boot3.setActive(true)
        try await eventually("Ana stays signed in and reaches ready after recovery", seconds: 30) {
            let engineReady = await boot3.accountState.isReady
            let probeReady = await probe3.account.isReady
            let currentSession = await boot3.session
            return engineReady && probeReady && currentSession?.accountID == anaIDString
        }
        await boot3.flushHistory()

        try await eventually("unsent history record and pending setting reach ana's server state after recovery", seconds: 30) {
            let records = await server.history["ana"] ?? []
            guard records.contains(where: { $0.id == recordAID }),
                  let blob = await server.settings["ana"]?.blob,
                  case .plaintext(let json) = keysA.openSettings(blob)
            else { return false }
            let pins = (MessagesEngine.settingsJSON(json)["pins"] as? [String]) ?? []
            return pins.contains(pinnedChat)
        }

        let anaServerHistory = await server.history["ana"] ?? []
        let uploaded = try #require(anaServerHistory.first { $0.id == recordAID })
        #expect(keysA.openRecord(id: uploaded.id, blob: uploaded.blob) == .record(recordA))
        let uploaders = await server.historyUploader
        #expect(uploaders[recordAID] == liveSessionToken)
        let settingsBlob = try #require(await server.settings["ana"]?.blob)
        guard case .plaintext(let settingsJSONData) = keysA.openSettings(settingsBlob) else {
            Issue.record("ana's settings blob on the server could not be opened after recovery")
            try await boot3.closeForTest()
            await probe3.stop()
            return
        }
        let pins = (MessagesEngine.settingsJSON(settingsJSONData)["pins"] as? [String]) ?? []
        #expect(pins.contains(pinnedChat))
        #expect(await server.exact("POST /v1/auth/sign-out") == 0)

        try await boot3.closeForTest()
        await probe3.stop()
    }

    /// Deliberate behaviour pin: when damaged-ledger recovery finds a `messages.sqlite` store that
    /// does not belong to the signed-in account and device (`skipped_store_mismatch`), recovery
    /// erases the store without capturing `signout-*.json` leftovers and uploads nothing.
    ///
    /// This is deliberate: those rows cannot be sent with any token this phone holds, so do not
    /// "fix" recovery into capturing or sending them (docs/decisions.md, "Damaged-ledger recovery
    /// erases a store it cannot attribute").
    @Test(.timeLimit(.minutes(2)))
    func aStoreOfAnotherAccountIsErasedWithoutLeftovers() async throws {
        let directory = try makeDirectory("pending-deletes-mismatched-store")
        defer { try? FileManager.default.removeItem(at: directory) }

        let server = FakeServer()
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()

        let ana = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await ana.signUp(name: "ana", handle: "ana")
        let anaIDString = await ana.accountID
        let keysA = try #require(await ana.engine.accountDataKeys())
        let storeA = try #require(await ana.engine.store)
        try await ana.engine.closeForTest()

        // Attribute the store on disk to another account and device key so
        // `flushHistoryBestEffortForLedgerRecovery` logs `skipped_store_mismatch`, and seed a
        // `history_out` row in it.
        let otherAccount = ID16.random()
        let otherDeviceKeyHash = Crypto.sha256(Data("other-device-key".utf8)).raw
        let foreignRecord = HistoryRecord.snapshot(.init(
            conversation: ID16.random(),
            seq: 1,
            at: 1_750_000_000_003,
            author: otherAccount,
            client: ID16.random(),
            json: Data(#"{"text":"OTHER_ACCOUNT_HISTORY"}"#.utf8)
        ))
        let foreignRecordPlain = try foreignRecord.plaintext()
        let foreignRecordID = keysA.recordID(of: foreignRecord)
        try await storeA.write { db in
            try db.execute(
                sql: "UPDATE account SET account_id = ?, device_key_hash = ? WHERE id = 1",
                arguments: [otherAccount.uuidString, otherDeviceKeyHash]
            )
            try db.execute(
                sql: "INSERT INTO history_out (record_id, record, created_at) VALUES (?, ?, 1)",
                arguments: [foreignRecordID, foreignRecordPlain]
            )
        }
        await ana.engine.closeStore()
        await ana.probe.stop()

        let readableAccount = ID16.random()
        let pendingDeletesURL = directory.appending(path: "pending-deletes.json")
        let damagedURL = directory.appending(path: "pending-deletes.json.damaged")
        let storeURL = directory.appending(path: "messages.sqlite")
        let sessionURL = directory.appending(path: "session.json")
        let damagedBytes = try JSONEncoder().encode([
            RawPendingDeleteRecord(account: readableAccount.hex, wholeVault: false, localErased: false, secretsDeleted: false),
            RawPendingDeleteRecord(account: "zz", wholeVault: true, localErased: false, secretsDeleted: false),
        ])
        try damagedBytes.write(to: pendingDeletesURL, options: [.atomic])

        for _ in 1...2 {
            let boot = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
            await boot.boot()
            #expect(await boot.pendingDeletesUnreadable == true)
            #expect(FileManager.default.fileExists(atPath: storeURL.path))
            #expect(!FileManager.default.fileExists(atPath: damagedURL.path))
            try await boot.closeForTest()
        }

        let boot3 = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await boot3.boot()

        #expect(await boot3.pendingDeletesUnreadable == false)
        #expect((try? Data(contentsOf: damagedURL)) == damagedBytes)
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))
        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(await boot3.session?.accountID == anaIDString)

        let entriesAfterRecovery = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(!entriesAfterRecovery.contains { $0.hasPrefix("signout-") && $0.hasSuffix(".json") })
        #expect(await server.history.values.allSatisfy(\.isEmpty))
        #expect(await server.exact("POST /v1/history/records") == 0)

        let probe3 = Probe()
        await probe3.attach(boot3)
        await boot3.setActive(true)
        try await eventually("Ana stays signed in and reaches ready after mismatched-store erase", seconds: 30) {
            let engineReady = await boot3.accountState.isReady
            let probeReady = await probe3.account.isReady
            let currentSession = await boot3.session
            return engineReady && probeReady && currentSession?.accountID == anaIDString
        }
        await boot3.flushHistory()

        let entriesAfterReady = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(!entriesAfterReady.contains { $0.hasPrefix("signout-") && $0.hasSuffix(".json") })
        #expect(await server.history.values.allSatisfy(\.isEmpty))
        #expect(await server.exact("POST /v1/history/records") == 0)

        try await boot3.closeForTest()
        await probe3.stop()
    }

    /// When damaged-ledger recovery finds that Keychain `.session` holds a token whose id differs
    /// from `session.json`'s `tokenID` (unproven token), recovery must go on rather than defer at
    /// every boot: it skips capturing leftovers, erases `messages.sqlite`, keeps `session.json`,
    /// rewrites the readable pending-delete entries, clears the recovery marker, keeps any
    /// pre-existing `signout-<session.json tokenID>.json` file untouched without writing another
    /// `signout-*.json`, logs one unproven-token line, and uploads nothing to any account's log.
    @Test(.timeLimit(.minutes(2)))
    func aRecoveryNeverSendsRowsWithAnotherAccountsToken() async throws {
        let directory = try makeDirectory("pending-deletes-token-mismatch")
        defer { try? FileManager.default.removeItem(at: directory) }

        let server = FakeServer()
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()

        let ana = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await ana.signUp(name: "ana", handle: "ana")
        let anaIDString = await ana.accountID
        let anaAccount = try #require(ID16(uuidString: anaIDString))
        let keysA = try #require(await ana.engine.accountDataKeys())
        let storeA = try #require(await ana.engine.store)
        let anaRawSession = try #require(try secrets.read(.session))
        let anaTokenID = try #require(AccountLifecycle.tokenID(of: anaRawSession))
        try await ana.engine.closeForTest()

        let recordA = HistoryRecord.snapshot(.init(
            conversation: ID16.random(),
            seq: 1,
            at: 1_750_000_000_004,
            author: anaAccount,
            client: ID16.random(),
            json: Data(#"{"text":"ANA_MISMATCH_TOKEN_HISTORY"}"#.utf8)
        ))
        let recordAPlain = try recordA.plaintext()
        let recordAID = keysA.recordID(of: recordA)
        try await storeA.write { db in
            try db.execute(
                sql: "INSERT INTO history_out (record_id, record, created_at) VALUES (?, ?, 1)",
                arguments: [recordAID, recordAPlain]
            )
        }
        await ana.engine.closeStore()
        await ana.probe.stop()

        // Write a pre-existing leftovers file under Ana's token id (`session.json`'s `tokenID`)
        // before the damaged boots: recovery and the boot sweep must preserve its exact bytes and
        // never upload it.
        let anaAccountKey = try #require(try cloud.accountKey(anaAccount))
        let existingLeftoversRecord = HistoryRecord.snapshot(.init(
            conversation: ID16.random(),
            seq: 2,
            at: 1_750_000_000_005,
            author: anaAccount,
            client: ID16.random(),
            json: Data(#"{"text":"ANA_EXISTING_LEFTOVERS"}"#.utf8)
        ))
        let existingLeftoversSealed = try keysA.sealRecord(existingLeftoversRecord)
        var existingLeftovers = MessagesEngine.SignOutLeftovers(account: anaIDString)
        existingLeftovers.accountKey = anaAccountKey.publicKey.raw
        existingLeftovers.records = [.init(id: existingLeftoversSealed.id, blob: existingLeftoversSealed.blob)]
        let existingLeftoversURL = directory.appending(path: "signout-\(anaTokenID.hex).json")
        let existingLeftoversBytes = try JSONEncoder().encode(existingLeftovers)
        try existingLeftoversBytes.write(to: existingLeftoversURL, options: [.atomic])

        // Replace Keychain `.session` with another account's real session token while `session.json`
        // still names Ana's `tokenID`.
        let benSecrets = InMemorySecretStore()
        let ben = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: benSecrets,
            cloud: InMemorySecretStore(), keyWait: 0.1
        )
        try await ben.signUp(name: "ben", handle: "ben")
        let benRawSession = try #require(try benSecrets.read(.session))
        let benTokenID = try #require(AccountLifecycle.tokenID(of: benRawSession))
        #expect(benTokenID != anaTokenID)
        try await ben.engine.closeForTest()
        await ben.probe.stop()

        try secrets.write(.session, benRawSession)

        let readableAccount = ID16.random()
        let pendingDeletesURL = directory.appending(path: "pending-deletes.json")
        let damagedURL = directory.appending(path: "pending-deletes.json.damaged")
        let recoveryMarkerURL = directory.appending(path: RecoverableLedgerFile.pendingDeletes.recoveryMarkerFileName)
        let storeURL = directory.appending(path: "messages.sqlite")
        let sessionURL = directory.appending(path: "session.json")
        let damagedBytes = try JSONEncoder().encode([
            RawPendingDeleteRecord(account: readableAccount.hex, wholeVault: false, localErased: false, secretsDeleted: false),
            RawPendingDeleteRecord(account: "zz", wholeVault: true, localErased: false, secretsDeleted: false),
        ])
        try damagedBytes.write(to: pendingDeletesURL, options: [.atomic])

        for _ in 1...2 {
            let boot = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
            await boot.boot()
            #expect(await boot.pendingDeletesUnreadable == true)
            #expect(FileManager.default.fileExists(atPath: storeURL.path))
            #expect(!FileManager.default.fileExists(atPath: damagedURL.path))
            #expect(await server.exact("POST /v1/history/records") == 0)
            try await boot.closeForTest()
        }

        final class LogCapture: Sendable {
            private let lines = Mutex<[String]>([])
            func append(_ line: String) { lines.withLock { $0.append(line) } }
            func snapshot() -> [String] { lines.withLock { $0 } }
            func clear() { lines.withLock { $0.removeAll() } }
        }
        let capturedLogs = LogCapture()
        MessagesEngine.ledgerRecoveryLog = { line in capturedLogs.append(line) }
        defer { MessagesEngine.ledgerRecoveryLog = nil }

        let boot3 = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await boot3.boot()

        #expect(capturedLogs.snapshot().filter { $0.contains("unproven") || $0.contains("token_mismatch") }.count == 1)
        #expect(await boot3.pendingDeletesUnreadable == false)
        #expect(!FileManager.default.fileExists(atPath: recoveryMarkerURL.path))
        #expect(await boot3.readLedgerDamageCounts().isEmpty)
        #expect((try? Data(contentsOf: damagedURL)) == damagedBytes)
        #expect(try await boot3.readPendingDeletes() == [
            readableAccount: AccountLifecycle.PendingDelete(scope: .accountOnly, localErased: false, secretsDeleted: false),
        ])
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))
        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(await boot3.session?.accountID == anaIDString)
        #expect(await server.exact("POST /v1/history/records") == 0)
        #expect(await server.historyCount("ana") == 0)
        #expect(await server.historyCount("ben") == 0)
        #expect(FileManager.default.fileExists(atPath: existingLeftoversURL.path))
        #expect((try? Data(contentsOf: existingLeftoversURL)) == existingLeftoversBytes)
        let entries = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(entries.filter { $0.hasPrefix("signout-") && $0.hasSuffix(".json") } == ["signout-\(anaTokenID.hex).json"])

        try await boot3.closeForTest()

        // A subsequent boot on the same directory must not run recovery again and must still
        // upload nothing.
        capturedLogs.clear()
        let recoveryRanAgain = Mutex(false)
        let boot4 = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await boot4.setLedgerRecoveryBeforeEraseForTest {
            recoveryRanAgain.withLock { $0 = true }
        }
        await boot4.boot()

        #expect(capturedLogs.snapshot().filter { $0.contains("unproven") || $0.contains("token_mismatch") }.isEmpty)

        #expect(recoveryRanAgain.withLock { $0 } == false)
        #expect(await boot4.pendingDeletesUnreadable == false)
        #expect(!FileManager.default.fileExists(atPath: recoveryMarkerURL.path))
        #expect(await boot4.readLedgerDamageCounts().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))
        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(await server.exact("POST /v1/history/records") == 0)
        #expect(await server.historyCount("ana") == 0)
        #expect(await server.historyCount("ben") == 0)
        #expect(FileManager.default.fileExists(atPath: existingLeftoversURL.path))
        #expect((try? Data(contentsOf: existingLeftoversURL)) == existingLeftoversBytes)
        let entriesAfterBoot4 = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(entriesAfterBoot4.filter { $0.hasPrefix("signout-") && $0.hasSuffix(".json") } == ["signout-\(anaTokenID.hex).json"])

        try await boot4.closeForTest()
    }

    /// Damaged-ledger recovery defers when reading the account key throws (the key can still
    /// arrive, e.g. Keychain locked before first unlock): `messages.sqlite` and the `history_out`
    /// row stay intact until the Keychain read succeeds, after which the next boot finishes
    /// recovery and uploads the row to Ana's log with the live session token.
    @Test(.timeLimit(.minutes(2)))
    func aKeyThatCanStillArriveDefersRecovery() async throws {
        final class LogCapture: Sendable {
            private let lines = Mutex<[String]>([])
            func append(_ line: String) { lines.withLock { $0.append(line) } }
            func snapshot() -> [String] { lines.withLock { $0 } }
        }
        let capturedLogs = LogCapture()
        MessagesEngine.unsendableLeftoversLog = { line in capturedLogs.append(line) }

        let directory = try makeDirectory("pending-deletes-key-read-fails")
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        defer {
            MessagesEngine.unsendableLeftoversLog = nil
            secrets.refusesRead = nil
            cloud.refusesRead = nil
            try? FileManager.default.removeItem(at: directory)
        }

        let server = FakeServer()
        let ana = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await ana.signUp(name: "ana", handle: "ana")
        let anaIDString = await ana.accountID
        let anaAccount = try #require(ID16(uuidString: anaIDString))
        let keysA = try #require(await ana.engine.accountDataKeys())
        let storeA = try #require(await ana.engine.store)
        let rawSession = try #require(try secrets.read(.session))
        let liveSessionToken = Base64URL.encode(rawSession)
        try await ana.engine.closeForTest()

        let recordA = HistoryRecord.snapshot(.init(
            conversation: ID16.random(),
            seq: 1,
            at: 1_750_000_000_005,
            author: anaAccount,
            client: ID16.random(),
            json: Data(#"{"text":"ANA_LOCKED_KEY_HISTORY"}"#.utf8)
        ))
        let recordAPlain = try recordA.plaintext()
        let recordAID = keysA.recordID(of: recordA)
        try await storeA.write { db in
            try db.execute(
                sql: "INSERT INTO history_out (record_id, record, created_at) VALUES (?, ?, 1)",
                arguments: [recordAID, recordAPlain]
            )
        }
        await ana.engine.closeStore()
        await ana.probe.stop()

        let refuseAccountKeyRead: @Sendable (SecretItem) -> Bool = { item in
            switch item {
            case .accountKey(anaAccount), .syncedAccountKey(anaAccount, _), .localAccountKey(anaAccount):
                true
            default:
                false
            }
        }
        secrets.refusesRead = refuseAccountKeyRead
        cloud.refusesRead = refuseAccountKeyRead

        let readableAccount = ID16.random()
        let pendingDeletesURL = directory.appending(path: "pending-deletes.json")
        let damagedURL = directory.appending(path: "pending-deletes.json.damaged")
        let recoveryMarkerURL = directory.appending(path: RecoverableLedgerFile.pendingDeletes.recoveryMarkerFileName)
        let storeURL = directory.appending(path: "messages.sqlite")
        let sessionURL = directory.appending(path: "session.json")
        let damagedBytes = try JSONEncoder().encode([
            RawPendingDeleteRecord(account: readableAccount.hex, wholeVault: false, localErased: false, secretsDeleted: false),
            RawPendingDeleteRecord(account: "zz", wholeVault: true, localErased: false, secretsDeleted: false),
        ])
        try damagedBytes.write(to: pendingDeletesURL, options: [.atomic])

        for _ in 1...2 {
            let boot = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
            await boot.boot()
            #expect(await boot.pendingDeletesUnreadable == true)
            #expect(FileManager.default.fileExists(atPath: storeURL.path))
            #expect(!FileManager.default.fileExists(atPath: damagedURL.path))
            try await boot.closeForTest()
        }

        let boot3 = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await boot3.boot()

        #expect(await boot3.pendingDeletesUnreadable == true)
        #expect(FileManager.default.fileExists(atPath: storeURL.path))
        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        #expect((try? Data(contentsOf: damagedURL)) == damagedBytes)
        #expect(FileManager.default.fileExists(atPath: recoveryMarkerURL.path))
        #expect(await server.historyCount("ana") == 0)
        #expect(await server.exact("POST /v1/history/records") == 0)
        #expect(capturedLogs.snapshot().isEmpty)

        let checkStore = try MessagesStore.open(directory: directory)
        let remainingRows = try await checkStore.read { db in
            try db.int("SELECT count(*) FROM history_out WHERE record_id = ?", [recordAID]) ?? 0
        }
        checkStore.close()
        #expect(remainingRows == 1)
        try await boot3.closeForTest()

        // Once the Keychain read succeeds, the next boot resumes from `.damaged`, uploads the row
        // with the live session token, and finishes recovery.
        secrets.refusesRead = nil
        cloud.refusesRead = nil
        let boot4 = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await boot4.boot()

        #expect(await boot4.pendingDeletesUnreadable == false)
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))
        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(!FileManager.default.fileExists(atPath: recoveryMarkerURL.path))
        try await eventually("unsent history record reaches ana's log after recovery", seconds: 30) {
            let records = await server.history["ana"] ?? []
            return records.contains { $0.id == recordAID }
        }
        let anaServerHistory = await server.history["ana"] ?? []
        let uploaded = try #require(anaServerHistory.first { $0.id == recordAID })
        #expect(keysA.openRecord(id: uploaded.id, blob: uploaded.blob) == .record(recordA))
        let uploaders = await server.historyUploader
        #expect(uploaders[recordAID] == liveSessionToken)
        #expect(capturedLogs.snapshot().isEmpty)
        try await boot4.closeForTest()
    }

    /// Damaged-ledger recovery proceeds when the account key is absent from local and cloud secret
    /// stores (the key cannot arrive): recovery erases `messages.sqlite`, keeps the session, logs
    /// one public line with `reason=key_absent` and `rows=1`, and uploads nothing.
    @Test(.timeLimit(.minutes(2)))
    func aKeyThatIsGoneLetsRecoveryFinish() async throws {
        final class LogCapture: Sendable {
            private let lines = Mutex<[String]>([])
            func append(_ line: String) { lines.withLock { $0.append(line) } }
            func snapshot() -> [String] { lines.withLock { $0 } }
        }
        let capturedLogs = LogCapture()
        MessagesEngine.unsendableLeftoversLog = { line in capturedLogs.append(line) }

        let directory = try makeDirectory("pending-deletes-missing-key")
        defer {
            MessagesEngine.unsendableLeftoversLog = nil
            try? FileManager.default.removeItem(at: directory)
        }

        let server = FakeServer()
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()

        let ana = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: cloud, keyWait: 0.1
        )
        try await ana.signUp(name: "ana", handle: "ana")
        let anaIDString = await ana.accountID
        let anaAccount = try #require(ID16(uuidString: anaIDString))
        let keysA = try #require(await ana.engine.accountDataKeys())
        let storeA = try #require(await ana.engine.store)
        let rawSession = try #require(try secrets.read(.session))
        try await ana.engine.closeForTest()

        let recordA = HistoryRecord.snapshot(.init(
            conversation: ID16.random(),
            seq: 1,
            at: 1_750_000_000_005,
            author: anaAccount,
            client: ID16.random(),
            json: Data(#"{"text":"ANA_MISSING_KEY_HISTORY"}"#.utf8)
        ))
        let recordAPlain = try recordA.plaintext()
        let recordAID = keysA.recordID(of: recordA)
        try await storeA.write { db in
            try db.execute(
                sql: "INSERT INTO history_out (record_id, record, created_at) VALUES (?, ?, 1)",
                arguments: [recordAID, recordAPlain]
            )
        }
        await ana.engine.closeStore()
        await ana.probe.stop()

        // Remove Ana's account key from both local and cloud secret stores before the damaged boots.
        _ = try #require(try cloud.accountKey(anaAccount))
        try cloud.delete(.accountKey(anaAccount))
        for pub in try cloud.syncedAccountKeyIDs(anaAccount) {
            try cloud.delete(.syncedAccountKey(anaAccount, pub))
        }
        try secrets.delete(.accountKey(anaAccount))
        for pub in try secrets.syncedAccountKeyIDs(anaAccount) {
            try secrets.delete(.syncedAccountKey(anaAccount, pub))
        }
        try secrets.deleteLocalAccountKey(anaAccount)
        for pub in try secrets.keptAccountKeyIDs(anaAccount) {
            try secrets.delete(.keptAccountKey(anaAccount, pub))
        }
        try secrets.deletePendingAccountKey(anaAccount)
        #expect(try cloud.accountKeys(anaAccount).isEmpty)
        #expect(try secrets.accountKeys(anaAccount).isEmpty)
        #expect(try secrets.localAccountKey(anaAccount) == nil)

        let readableAccount = ID16.random()
        let pendingDeletesURL = directory.appending(path: "pending-deletes.json")
        let damagedURL = directory.appending(path: "pending-deletes.json.damaged")
        let recoveryMarkerURL = directory.appending(path: RecoverableLedgerFile.pendingDeletes.recoveryMarkerFileName)
        let storeURL = directory.appending(path: "messages.sqlite")
        let sessionURL = directory.appending(path: "session.json")
        let damagedBytes = try JSONEncoder().encode([
            RawPendingDeleteRecord(account: readableAccount.hex, wholeVault: false, localErased: false, secretsDeleted: false),
            RawPendingDeleteRecord(account: "zz", wholeVault: true, localErased: false, secretsDeleted: false),
        ])
        try damagedBytes.write(to: pendingDeletesURL, options: [.atomic])

        for _ in 1...2 {
            let boot = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
            await boot.boot()
            #expect(await boot.pendingDeletesUnreadable == true)
            #expect(FileManager.default.fileExists(atPath: storeURL.path))
            #expect(!FileManager.default.fileExists(atPath: damagedURL.path))
            #expect(capturedLogs.snapshot().isEmpty)
            try await boot.closeForTest()
        }

        let boot3 = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await boot3.boot()

        #expect(await boot3.pendingDeletesUnreadable == false)
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))
        #expect(FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(try secrets.read(.session) == rawSession)
        #expect(await boot3.session?.accountID == anaIDString)
        #expect((try? Data(contentsOf: damagedURL)) == damagedBytes)
        #expect(!FileManager.default.fileExists(atPath: recoveryMarkerURL.path))
        #expect(await server.exact("POST /v1/history/records") == 0)
        #expect(await server.historyCount("ana") == 0)
        #expect(await server.exact("POST /v1/auth/sign-out") == 0)

        let logs = capturedLogs.snapshot()
        #expect(logs.count == 1)
        let line = try #require(logs.first)
        #expect(line.contains("reason=key_absent"))
        #expect(line.contains("rows=1"))
        #expect(!line.contains(anaIDString))
        #expect(!line.contains("ANA_MISSING_KEY_HISTORY"))

        try await boot3.closeForTest()
    }
}
