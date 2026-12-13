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

    /// No-wedge pin for `pending-deletes.json`: Ana is signed in with an unsent `history_out` row
    /// and a damaged ledger on disk. Boots 1 and 2 stay unreadable with the file unchanged. Boot 3
    /// recovers in order: flushes `history_out` to the server BEFORE moving aside / erasing the
    /// local folder, keeps a byte-identical `pending-deletes.json.damaged`, erases the local
    /// Messages folder, rewrites `pending-deletes.json` with only readable entries, resets the
    /// damage count to 0, lets Sign Out complete with one server sign-out, and starts Messages for
    /// a new sign-in (`.ready`).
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
        let storeURL = directory.appending(path: "messages.sqlite")
        let sessionURL = directory.appending(path: "session.json")

        let damagedBytes = try JSONEncoder().encode([
            RawPendingDeleteRecord(account: readableAccount.hex, wholeVault: false, localErased: false, secretsDeleted: false),
            RawPendingDeleteRecord(account: "zz", wholeVault: true, localErased: false, secretsDeleted: false),
        ])
        try damagedBytes.write(to: pendingDeletesURL, options: [.atomic])

        // Boot 1: unreadable, file unchanged; Ana taps Sign Out, which is remembered.
        let boot1 = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await boot1.boot()
        let unreadable1 = await boot1.pendingDeletesUnreadable
        let state1 = await boot1.accountState
        #expect(unreadable1 == true)
        #expect(state1 == .loading)
        #expect((try? Data(contentsOf: pendingDeletesURL)) == damagedBytes)
        #expect(!FileManager.default.fileExists(atPath: damagedURL.path))
        try await boot1.signOut()
        let quarantined1 = await boot1.signOutQuarantined
        let signOutsAfterBoot1 = await server.exact("POST /v1/auth/sign-out")
        let historyPostsAfterBoot1 = await server.exact("POST /v1/history/records")
        #expect(quarantined1 == true)
        #expect(signOutsAfterBoot1 == 0)
        #expect(historyPostsAfterBoot1 == 0)
        #expect((try? Data(contentsOf: pendingDeletesURL)) == damagedBytes)
        try await boot1.closeForTest()

        // Boot 2: still unreadable and unchanged.
        let boot2 = makeEngine(transport: server, secrets: secrets, cloud: cloud, directory: directory)
        await boot2.boot()
        let unreadable2 = await boot2.pendingDeletesUnreadable
        let state2 = await boot2.accountState
        let quarantined2 = await boot2.signOutQuarantined
        let historyPostsAfterBoot2 = await server.exact("POST /v1/history/records")
        #expect(unreadable2 == true)
        #expect(state2 == .loading)
        #expect(quarantined2 == true)
        #expect(historyPostsAfterBoot2 == 0)
        #expect((try? Data(contentsOf: pendingDeletesURL)) == damagedBytes)
        #expect(!FileManager.default.fileExists(atPath: damagedURL.path))
        try await boot2.closeForTest()

        // Boot 3: recovers in exact order (flush -> move aside -> erase -> rewrite -> reset).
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
        #expect((try? Data(contentsOf: damagedURL)) == damagedBytes)
        #expect(!FileManager.default.fileExists(atPath: damageCountURL.path))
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

    /// A `/v1/history` flush failure on boot 3 must not block pending-delete ledger recovery.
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
        let state3 = await boot3.accountState
        let anaHistoryCount = await server.historyCount("ana")
        let rewrittenDeletes = try await boot3.readPendingDeletes()
        #expect(unreadable3 == false)
        #expect(state3 == .signedOut)
        #expect(anaHistoryCount == 0)
        #expect((try? Data(contentsOf: damagedURL)) == damagedBytes)
        #expect(!FileManager.default.fileExists(atPath: storeURL.path))
        #expect(!FileManager.default.fileExists(atPath: sessionURL.path))
        #expect(rewrittenDeletes == [
            readableAccount: AccountLifecycle.PendingDelete(scope: .accountOnly, localErased: false, secretsDeleted: false),
        ])

        let probe3 = Probe()
        await probe3.attach(boot3)
        await boot3.setActive(true)
        try await eventually("Sign Out completes after recovery despite failed history flush") {
            let signOuts = await server.exact("POST /v1/auth/sign-out")
            return signOuts == 1
        }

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
}
