import Foundation
@testable import MessagesCore
#if canImport(Security)
import Security
#endif
import Testing

/// Unit tests for the single file (`FileRead`) and Keychain (`SecretRead`) three-way read
/// primitives and their test-only fault seams.
@Suite(.serialized) struct ThreeWayReadTests {
    private struct SamplePayload: Codable, Equatable, Sendable {
        let name: String
        let count: Int
    }

    private struct SampleDecodeError: Error {}

    /// Minimal store that throws a configured error on `read(_:)` to verify `errSecItemNotFound`
    /// vs other Keychain errors directly.
    private struct ThrowingSecretStore: SecretStore {
        let error: any Error
        func read(_ item: SecretItem) throws -> Data? { throw error }
        func write(_ item: SecretItem, _ value: Data) throws { throw error }
        func delete(_ item: SecretItem) throws { throw error }
        func prekeyIDs() throws -> [ID16] { throw error }
        func syncedAccountKeyIDs(_ account: ID16) throws -> [Bytes32] { throw error }
        func localAccountKeyAccounts() throws -> [ID16] { throw error }
        func keptAccountKeyIDs(_ account: ID16) throws -> [Bytes32] { throw error }
        func resetProofNames() throws -> [ResetProofName] { throw error }
        func signOutTokenIDs() throws -> [ID16] { throw error }
        func deleteDeviceItems() throws { throw error }
    }

    @Test(.timeLimit(.minutes(2)))
    func fileReadPresentAbsentUnreadableAndDecodeFailure() throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "plain-r12-fileread-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            FileRead.FaultSeam.clearAll()
            try? FileManager.default.removeItem(at: dir)
        }

        let fileURL = dir.appending(path: "payload.json")
        let missingURL = dir.appending(path: "missing.json")
        let missingParentURL = dir.appending(path: "no-such-dir/child.json")
        let subDir = dir.appending(path: "Subfolder")
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

        // 1. Confirmed absent (missing file and missing parent directory).
        if case .absent = FileRead.stat(at: missingURL) {} else { Issue.record("expected .absent for stat") }
        #expect(try FileRead.exists(at: missingURL) == false)
        if case .absent = FileRead.bytes(at: missingURL) {} else { Issue.record("expected .absent for bytes") }
        if case .absent = FileRead.decode(SamplePayload.self, at: missingURL) {} else {
            Issue.record("expected .absent for decode")
        }
        #expect(try FileRead.decode(SamplePayload.self, at: missingURL).valueOrAbsent() == nil)
        if case .absent = FileRead.stat(at: missingParentURL) {} else {
            Issue.record("expected .absent for missing parent stat")
        }
        if case .absent = FileRead.bytes(at: missingParentURL) {} else {
            Issue.record("expected .absent for missing parent bytes")
        }

        // Error classification: only ENOENT / NSFileReadNoSuchFileError / NSFileNoSuchFileError.
        #expect(FileRead.isNoSuchFile(CocoaError(.fileReadNoSuchFile)))
        #expect(FileRead.isNoSuchFile(CocoaError(.fileNoSuchFile)))
        #expect(FileRead.isNoSuchFile(POSIXError(.ENOENT)))
        let wrapped = NSError(
            domain: NSCocoaErrorDomain,
            code: NSFileReadUnknownError,
            userInfo: [NSUnderlyingErrorKey: POSIXError(.ENOENT) as NSError]
        )
        #expect(FileRead.isNoSuchFile(wrapped))
        #expect(!FileRead.isNoSuchFile(CocoaError(.fileReadNoPermission)))
        #expect(!FileRead.isNoSuchFile(POSIXError(.EACCES)))
        #expect(!FileRead.isNoSuchFile(SampleDecodeError()))

        // 2. Confirmed present (file and directory).
        let payload = SamplePayload(name: "ana", count: 7)
        let encoded = try JSONEncoder().encode(payload)
        try encoded.write(to: fileURL, options: [.atomic])

        if case .present(let stat) = FileRead.stat(at: fileURL) {
            #expect(!stat.isDirectory)
            #expect(stat.size == Int64(encoded.count))
        } else {
            Issue.record("expected .present for file stat")
        }
        #expect(try FileRead.exists(at: fileURL) == true)

        if case .present(let dirStat) = FileRead.stat(at: subDir) {
            #expect(dirStat.isDirectory)
        } else {
            Issue.record("expected .present for directory stat")
        }

        if case .present(let data) = FileRead.bytes(at: fileURL) {
            #expect(data == encoded)
        } else {
            Issue.record("expected .present for bytes")
        }
        if case .present(let decoded) = FileRead.decode(SamplePayload.self, at: fileURL) {
            #expect(decoded == payload)
        } else {
            Issue.record("expected .present for decode")
        }
        #expect(try FileRead.decode(SamplePayload.self, at: fileURL).valueOrAbsent() == payload)

        // Reading a directory as raw bytes is .unreadable, never .absent.
        if case .unreadable = FileRead.bytes(at: subDir) {} else {
            Issue.record("expected .unreadable when reading a directory as bytes")
        }

        // 3. Unreadable via the test-only fault seam (counted + unbounded).
        FileRead.FaultSeam.fail(fileURL, count: 2)
        if case .unreadable(let err) = FileRead.stat(at: fileURL) {
            #expect(err is FileRead.InjectedFaultError)
        } else {
            Issue.record("expected .unreadable on 1st faulted stat")
        }
        if case .unreadable = FileRead.decode(SamplePayload.self, at: fileURL) {} else {
            Issue.record("expected .unreadable on 2nd faulted decode")
        }
        // 3rd access succeeds once the 2-read fault count drains.
        #expect(try FileRead.decode(SamplePayload.self, at: fileURL).valueOrAbsent() == payload)

        // Unbounded fault holds until cleared, and blocks `removeIfPresent` without deleting the file.
        FileRead.FaultSeam.fail(fileURL)
        #expect(throws: FileRead.InjectedFaultError.self) {
            _ = try FileRead.exists(at: fileURL)
        }
        #expect(throws: FileRead.InjectedFaultError.self) {
            try FileRead.removeIfPresent(at: fileURL)
        }
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        FileRead.FaultSeam.clear(fileURL)
        #expect(try FileRead.exists(at: fileURL) == true)

        // 4. Decode failure of an existing file = .unreadable (NEVER .absent).
        let corruptURL = dir.appending(path: "corrupt.json")
        try Data("{not valid json".utf8).write(to: corruptURL, options: [.atomic])
        if case .unreadable = FileRead.decode(SamplePayload.self, at: corruptURL) {} else {
            Issue.record("expected .unreadable for corrupt JSON file")
        }
        #expect(throws: (any Error).self) {
            _ = try FileRead.decode(SamplePayload.self, at: corruptURL).valueOrAbsent()
        }
        if case .unreadable(let err) = FileRead.read(at: fileURL, decode: { _ -> String in throw SampleDecodeError() }) {
            #expect(err is SampleDecodeError)
        } else {
            Issue.record("expected .unreadable for custom decoder failure")
        }

        // 5. Direct removal: removes existing file and treats already-missing file as removed.
        try FileRead.removeIfPresent(at: fileURL)
        if case .absent = FileRead.stat(at: fileURL) {} else { Issue.record("expected .absent after removal") }
        try FileRead.removeIfPresent(at: fileURL)
        try FileRead.removeIfPresent(at: missingURL)
    }

    @Test(.timeLimit(.minutes(2)))
    func secretReadPresentAbsentUnreadableAndDecodeFailure() throws {
        defer { SecretRead.FaultSeam.clearAll() }

        #if canImport(Security)
        #expect(SecretRead.errSecItemNotFoundCode == errSecItemNotFound)
        #endif

        let store = InMemorySecretStore()
        let account = ID16(Data(repeating: 0x11, count: 16))!
        let item = SecretItem.localAccountKey(account)
        let seed = AccountKey().signing.seed

        // 1. Confirmed absent (store returns nil, or throws errSecItemNotFound).
        if case .absent = SecretRead.read(item, from: store) {} else {
            Issue.record("expected .absent for missing Keychain item")
        }
        #expect(try store.readThreeWay(item).valueOrAbsent() == nil)

        let notFoundStore = ThrowingSecretStore(error: SecretStoreError.keychain(SecretRead.errSecItemNotFoundCode))
        if case .absent = SecretRead.read(item, from: notFoundStore) {} else {
            Issue.record("expected .absent for errSecItemNotFound")
        }
        #expect(SecretRead.isItemNotFound(SecretStoreError.keychain(SecretRead.errSecItemNotFoundCode)))
        #expect(!SecretRead.isItemNotFound(SecretStoreError.keychain(-25308)))
        #expect(!SecretRead.isItemNotFound(SecretStoreError.appOnly))

        // 2. Confirmed present.
        try store.write(item, seed)
        if case .present(let readData) = SecretRead.read(item, from: store) {
            #expect(readData == seed)
        } else {
            Issue.record("expected .present for existing Keychain item")
        }
        if case .present(let decodedKey) = store.readThreeWay(item, decode: { try AccountKey(seed: $0) }) {
            #expect(decodedKey.signing.seed == seed)
        } else {
            Issue.record("expected .present for decoded AccountKey")
        }

        // 3. Unreadable via the test-only fault seam (counted + unbounded).
        SecretRead.FaultSeam.fail(item, count: 2)
        if case .unreadable(let err) = SecretRead.read(item, from: store) {
            #expect(err is SecretRead.InjectedFaultError)
        } else {
            Issue.record("expected .unreadable on 1st faulted secret read")
        }
        if case .unreadable = store.readThreeWay(item) {} else {
            Issue.record("expected .unreadable on 2nd faulted secret read")
        }
        // 3rd read succeeds once count drains.
        #expect(try store.readThreeWay(item).valueOrAbsent() == seed)

        SecretRead.FaultSeam.fail(item)
        #expect(throws: SecretRead.InjectedFaultError.self) {
            _ = try SecretRead.read(item, from: store).valueOrAbsent()
        }
        SecretRead.FaultSeam.clear(item)
        #expect(try SecretRead.read(item, from: store).valueOrAbsent() == seed)

        // 4. Underlying Keychain / permission errors = .unreadable (NEVER .absent).
        let lockedStore = ThrowingSecretStore(error: SecretStoreError.keychain(-25308))
        if case .unreadable(let err) = SecretRead.read(item, from: lockedStore) {
            #expect(err as? SecretStoreError == .keychain(-25308))
        } else {
            Issue.record("expected .unreadable for errSecInteractionNotAllowed")
        }

        let extView = store.view(as: .appExtension)
        if case .unreadable(let err) = SecretRead.read(item, from: extView) {
            #expect(err as? SecretStoreError == .appOnly)
        } else {
            Issue.record("expected .unreadable for appOnly error from extension")
        }

        // 5. Decode failure of an existing secret item = .unreadable (NEVER .absent).
        if case .unreadable(let err) = SecretRead.read(item, from: store, decode: { _ -> String in
            throw SampleDecodeError()
        }) {
            #expect(err is SampleDecodeError)
        } else {
            Issue.record("expected .unreadable for secret decode failure")
        }
        #expect(throws: SampleDecodeError.self) {
            _ = try SecretRead.read(item, from: store, decode: { _ -> String in
                throw SampleDecodeError()
            }).valueOrAbsent()
        }
    }

    #if canImport(Security)
    /// Round 6 Q1 (i): `KeychainSecretStore` decode paths must throw (becoming `.unreadable` in
    /// `SecretRead`, never `.absent`) on unexpected successful result types, wrong byte lengths,
    /// or malformed matching item names; only `errSecItemNotFound` becomes `.absent`.
    @Test(.timeLimit(.minutes(2)))
    func keychainAdapterDecodeFailuresReturnUnreadableNotAbsent() throws {
        let config = KeychainConfiguration(
            bundlePrefix: "com.example.plain",
            appGroup: "T.app",
            sharedGroup: "T.shared"
        )
        let accountAttr = kSecAttrAccount as String

        // 1. `read(_:)` returning errSecSuccess with unexpected result type (non-Data or nil).
        let stringStore = KeychainSecretStore(configuration: config, process: .app) { _ in
            (errSecSuccess, .string("not-data"))
        }
        if case .unreadable(let err) = SecretRead.read(.deviceKey, from: stringStore) {
            #expect(err as? KeychainDecodeError == .unexpectedResultType)
        } else {
            Issue.record("expected .unreadable(.unexpectedResultType) for string Keychain result")
        }
        #expect(throws: KeychainDecodeError.unexpectedResultType) {
            _ = try stringStore.deviceKey()
        }

        let nilStore = KeychainSecretStore(configuration: config, process: .app) { _ in
            (errSecSuccess, .none)
        }
        if case .unreadable(let err) = SecretRead.read(.deviceKey, from: nilStore) {
            #expect(err as? KeychainDecodeError == .unexpectedResultType)
        } else {
            Issue.record("expected .unreadable(.unexpectedResultType) for nil errSecSuccess result")
        }

        // 2. `read(_:)` returning errSecSuccess with wrong byte lengths (0, 16, 33).
        for badLength in [0, 16, 33] {
            let badLengthStore = KeychainSecretStore(configuration: config, process: .app) { _ in
                (errSecSuccess, .data(Data(repeating: 0xAA, count: badLength)))
            }
            if case .unreadable(let err) = SecretRead.read(.deviceKey, from: badLengthStore) {
                #expect(err as? KeychainDecodeError == .badLength(badLength))
            } else {
                Issue.record("expected .unreadable(.badLength(\(badLength))) for wrong-length Keychain item")
            }
            #expect(throws: KeychainDecodeError.badLength(badLength)) {
                _ = try badLengthStore.deviceKey()
            }
        }

        // 3. `signOutTokenIDs()` returning errSecSuccess with unexpected result type or non-string account attr.
        let badListTypeStore = KeychainSecretStore(configuration: config, process: .app) { _ in
            (errSecSuccess, .string("not-rows"))
        }
        if case .unreadable(let err) = SecretRead.signOutTokenIDs(from: badListTypeStore) {
            #expect(err as? KeychainDecodeError == .unexpectedResultType)
        } else {
            Issue.record("expected .unreadable(.unexpectedResultType) for non-array signOutTokenIDs result")
        }

        let badAttrTypeStore = KeychainSecretStore(configuration: config, process: .app) { _ in
            (errSecSuccess, .rows([[accountAttr: .int(42)]]))
        }
        if case .unreadable(let err) = SecretRead.signOutTokenIDs(from: badAttrTypeStore) {
            #expect(err as? KeychainDecodeError == .unexpectedResultType)
        } else {
            Issue.record("expected .unreadable(.unexpectedResultType) for non-string kSecAttrAccount")
        }

        // 4. `signOutTokenIDs()` returning a malformed matching item name.
        for badName in ["sign-out-token.not-hex", "sign-out-token.abcd"] {
            let malformedNameStore = KeychainSecretStore(configuration: config, process: .app) { _ in
                (errSecSuccess, .rows([[accountAttr: .string(badName)]]))
            }
            if case .unreadable(let err) = SecretRead.signOutTokenIDs(from: malformedNameStore) {
                #expect(err as? KeychainDecodeError == .malformedItemName(badName))
            } else {
                Issue.record("expected .unreadable(.malformedItemName) for \(badName)")
            }
        }

        // 5. Unrelated app-group items are skipped cleanly, and ONLY `errSecItemNotFound` becomes `.absent`.
        let unrelatedOnlyStore = KeychainSecretStore(configuration: config, process: .app) { _ in
            (errSecSuccess, .rows([[accountAttr: .string("ended-session")]]))
        }
        if case .absent = SecretRead.signOutTokenIDs(from: unrelatedOnlyStore) {} else {
            Issue.record("expected .absent when app-group contains only unrelated valid items")
        }

        let notFoundStore = KeychainSecretStore(configuration: config, process: .app) { _ in
            (errSecItemNotFound, .none)
        }
        if case .absent = SecretRead.read(.deviceKey, from: notFoundStore) {} else {
            Issue.record("expected .absent for errSecItemNotFound read")
        }
        if case .absent = SecretRead.signOutTokenIDs(from: notFoundStore) {} else {
            Issue.record("expected .absent for errSecItemNotFound listing")
        }
    }
    #endif
}
