import Foundation
@testable import Messages
import MessagesCore
import Testing

/// Strict parsing of the pending-delete ledger (`pending-deletes.json`) and forget notes
/// (`forget-joined-key`, `forget-local-key`): any damaged or malformed entry makes the file
/// unreadable rather than being silently dropped, and the original bytes are never rewritten.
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

    // MARK: Q4 — Pending-delete ledger (`pending-deletes.json`)

    /// A current-form `pending-deletes.json` containing one valid account record alongside an
    /// entry with non-hex or wrong-length account bytes must throw from `readPendingDeletes()`
    /// rather than returning a partial map.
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
        await #expect(throws: (any Error).self) {
            _ = try await phone.engine.readPendingDeletes()
        }

        let shortHexBytes = try JSONEncoder().encode([
            RawPendingDeleteRecord(account: accountA.hex, wholeVault: true, localErased: false, secretsDeleted: false),
            RawPendingDeleteRecord(account: String(repeating: "ab", count: 15), wholeVault: true, localErased: false, secretsDeleted: false),
        ])
        try shortHexBytes.write(to: pendingDeletesURL, options: [.atomic])
        await #expect(throws: (any Error).self) {
            _ = try await phone.engine.readPendingDeletes()
        }

        try await phone.engine.closeForTest()
        await phone.probe.stop()
    }

    /// A legacy `[String]` `pending-deletes.json` containing one valid account hex alongside a
    /// non-hex or wrong-length entry must throw from `readPendingDeletes()`.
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
        await #expect(throws: (any Error).self) {
            _ = try await phone.engine.readPendingDeletes()
        }

        let shortHexBytes = try JSONEncoder().encode([accountA.hex, String(repeating: "cd", count: 15)])
        try shortHexBytes.write(to: pendingDeletesURL, options: [.atomic])
        await #expect(throws: (any Error).self) {
            _ = try await phone.engine.readPendingDeletes()
        }

        try await phone.engine.closeForTest()
        await phone.probe.stop()
    }

    /// With a damaged current-form `pending-deletes.json` on disk, boot marks
    /// `pendingDeletesUnreadable` (leaving `accountState == .loading`), sign-in/adoption is
    /// refused with `MessagesError.server(code: "keychain")` instead of running
    /// `.scopePendingDeletes`, start reconciliation leaves it alone, and the file bytes remain
    /// untouched throughout.
    @Test func aDamagedPendingDeleteLedgerIsNeverRewritten() async throws {
        let directory = try makeDirectory("pending-deletes-preserve")
        defer { try? FileManager.default.removeItem(at: directory) }

        let server = FakeServer()
        let accountA = ID16.random()
        let pendingDeletesURL = directory.appending(path: "pending-deletes.json")
        let damagedBytes = try JSONEncoder().encode([
            RawPendingDeleteRecord(account: accountA.hex, wholeVault: true, localErased: false, secretsDeleted: false),
            RawPendingDeleteRecord(account: "zz", wholeVault: true, localErased: false, secretsDeleted: false),
        ])
        try damagedBytes.write(to: pendingDeletesURL, options: [.atomic])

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

        await phone.engine.checkEndedAccount()
        let bytesAfterStart = try? Data(contentsOf: pendingDeletesURL)
        #expect(bytesAfterStart == damagedBytes)

        try await phone.engine.closeForTest()
        await phone.probe.stop()
    }

    // MARK: Q5 — Forget notes (`forget-joined-key`, `forget-local-key`)

    /// A `forget-joined-key` file containing one valid keyed note and one malformed non-empty line
    /// makes `forgetNotedJoinedKeys()` return `nil` (holding every account), leaves the file bytes
    /// untouched, and blocks sign-in to account A while the damaged file stands.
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
        let malformedBytes = Data("\(accountA.hex):\(joinedKey.publicKey.hex)\nnot-a-note\n".utf8)
        try malformedBytes.write(to: forgetJoinedURL, options: [.atomic])

        let phone = await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: secrets,
            directory: directory, cloud: InMemorySecretStore(), keyWait: 0.1
        )
        await phone.engine.boot()

        let held = await phone.engine.forgetNotedJoinedKeys()
        let bytesAfterForget = try? Data(contentsOf: forgetJoinedURL)
        #expect(held == nil)
        #expect(bytesAfterForget == malformedBytes)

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

    /// A `forget-local-key` file containing one valid account hex alongside a malformed or
    /// wrong-length line must throw from `readAccountsWaitingForSignOut()`.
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
        await #expect(throws: (any Error).self) {
            _ = try await phone.engine.readAccountsWaitingForSignOut()
        }

        try Data("\(accountA.hex)\n\(String(repeating: "ef", count: 15))\n".utf8).write(to: forgetLocalURL, options: [.atomic])
        await #expect(throws: (any Error).self) {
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
}
