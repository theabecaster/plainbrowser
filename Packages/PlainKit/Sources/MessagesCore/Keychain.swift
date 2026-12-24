import Foundation
#if canImport(Security)
import Security
import BrowserCore

/// The names that differ between Plain and Plain Dev (protocol §4 rule 1): the service prefix and
/// the two access groups. The app target supplies them; nothing here knows a bundle id.
public struct KeychainConfiguration: Sendable, Equatable {
    /// `<bundle-prefix>`; the service is `<bundle-prefix>.messages`.
    public let bundlePrefix: String
    /// The app's own (default) access group: the account key only.
    public let appGroup: String
    /// The group the app shares with `PlainShare` and `PlainNotifications`.
    public let sharedGroup: String

    public init(bundlePrefix: String, appGroup: String, sharedGroup: String) {
        self.bundlePrefix = bundlePrefix
        self.appGroup = appGroup
        self.sharedGroup = sharedGroup
    }

    public var service: String { bundlePrefix + ".messages" }
}

/// The attributes of one Keychain item, as plain values, so the storage classes of protocol §4 can
/// be tested without a Keychain (a test process has no access group).
public struct KeychainAttributes: Equatable, Sendable {
    public let service: String
    public let account: String
    public let accessGroup: String
    public let accessible: SecretItem.Accessibility
    public let synchronizable: Bool

    public init(_ item: SecretItem, _ configuration: KeychainConfiguration) {
        service = configuration.service
        account = item.account
        accessGroup = item.group == .appOnly ? configuration.appGroup : configuration.sharedGroup
        accessible = item.accessibility
        synchronizable = item.synchronizable
    }

    /// What identifies the item: class, service, account, group and whether it syncs.
    var query: [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain: true,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecAttrAccessGroup: accessGroup,
            kSecAttrSynchronizable: synchronizable,
        ]
    }

    var accessibleValue: CFString {
        switch accessible {
        case .whenUnlocked: kSecAttrAccessibleWhenUnlocked
        case .whenUnlockedThisDeviceOnly: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        case .afterFirstUnlockThisDeviceOnly: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }
    }
}

/// Errors thrown when `SecItemCopyMatching` succeeds (`errSecSuccess`) but returns an unexpected
/// result type, a value of the wrong length, or a malformed matching item name. Never treated as
/// confirmed absence (`errSecItemNotFound`).
public enum KeychainDecodeError: Error, Equatable, Sendable {
    case unexpectedResultType
    case badLength(Int)
    case malformedItemName(String)
}

/// Test seam: `Sendable` representation of a raw `SecItemCopyMatching` answer so unit tests can
/// exercise `KeychainSecretStore`'s decode paths without touching the system Keychain. // test seam
enum KeychainRawResult: Sendable {
    enum AttributeValue: Sendable {
        case string(String)
        case int(Int)
    }

    case none
    case data(Data)
    case string(String)
    case rows([[String: AttributeValue]])

    var cfObject: Any? {
        switch self {
        case .none:
            return nil
        case .data(let data):
            return data
        case .string(let string):
            return string
        case .rows(let rows):
            return rows.map { row -> [CFString: Any] in
                var out: [CFString: Any] = [:]
                for (key, value) in row {
                    let cfKey = key as CFString
                    switch value {
                    case .string(let string):
                        out[cfKey] = string
                    case .int(let int):
                        out[cfKey] = int
                    }
                }
                return out
            }
        }
    }
}

/// The Keychain store (protocol §4). Every item is a `kSecClassGenericPassword` in the data
/// protection keychain with the raw 32-byte value as its data.
public struct KeychainSecretStore: SecretStore {
    public let configuration: KeychainConfiguration
    public let process: SecretStoreProcess
    /// Test seam: when non-nil, supplies `(OSStatus, KeychainRawResult)` in place of
    /// `SecItemCopyMatching` for decode-path unit tests. // test seam
    private let copyMatching: (@Sendable (String?) -> (OSStatus, KeychainRawResult))?

    /// Internal: callers outside MessagesCore get a store through `make(...)`, which returns an
    /// in-memory store under `TestIsolation`, so no test run can reach the owner's Keychain.
    init(configuration: KeychainConfiguration, process: SecretStoreProcess) {
        self.configuration = configuration
        self.process = process
        self.copyMatching = nil
    }

    /// Test-only initializer with injectable `SecItemCopyMatching` answers. // test seam
    init(
        configuration: KeychainConfiguration,
        process: SecretStoreProcess,
        copyMatching: @escaping @Sendable (String?) -> (OSStatus, KeychainRawResult)
    ) {
        self.configuration = configuration
        self.process = process
        self.copyMatching = copyMatching
    }

    /// The store the app uses: the Keychain, except in an isolated test run (UI and perf tests run
    /// on the owner's phone), which gets an in-memory store and never calls `SecItem*`.
    /// `isolated` is a parameter so a test can ask for either; the app passes nothing.
    public static func make(
        configuration: KeychainConfiguration,
        process: SecretStoreProcess,
        isolated: Bool = TestIsolation.isActive
    ) -> any SecretStore {
        if isolated { return InMemorySecretStore(process: process) }
        return KeychainSecretStore(configuration: configuration, process: process)
    }

    private func attributes(_ item: SecretItem) throws -> KeychainAttributes {
        if item.group == .appOnly, process == .appExtension { throw SecretStoreError.appOnly }
        return KeychainAttributes(item, configuration)
    }

    private func queryMatching(_ query: [CFString: Any]) -> (OSStatus, Any?) {
        if let copyMatching {
            let account = query[kSecAttrAccount] as? String
            let (status, raw) = copyMatching(account)
            return (status, raw.cfObject)
        }
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        return (status, out)
    }

    static func decodeReadResult(status: OSStatus, result: Any?) throws -> Data? {
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw SecretStoreError.keychain(status) }
        // Only `errSecItemNotFound` proves absence; an unexpected type or wrong length on a
        // successful Keychain read throws so three-way readers treat it as unreadable.
        guard let data = result as? Data else { throw KeychainDecodeError.unexpectedResultType }
        guard data.count == 32 else { throw KeychainDecodeError.badLength(data.count) }
        return data
    }

    static func decodeAttributeRows(status: OSStatus, result: Any?) throws -> [[CFString: Any]] {
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw SecretStoreError.keychain(status) }
        guard let rows = result as? [[CFString: Any]] else { throw KeychainDecodeError.unexpectedResultType }
        return rows
    }

    private static func accountName(in row: [CFString: Any]) throws -> String {
        guard let name = row[kSecAttrAccount] as? String else {
            throw KeychainDecodeError.unexpectedResultType
        }
        return name
    }

    public func read(_ item: SecretItem) throws -> Data? {
        var query = try attributes(item).query
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        let (status, out) = queryMatching(query)
        return try Self.decodeReadResult(status: status, result: out)
    }

    public func write(_ item: SecretItem, _ value: Data) throws {
        guard value.count == 32 else { throw SecretStoreError.badLength }
        let attributes = try attributes(item)
        let update: [CFString: Any] = [kSecValueData: value, kSecAttrAccessible: attributes.accessibleValue]
        var status = SecItemUpdate(attributes.query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = attributes.query
            add[kSecValueData] = value
            add[kSecAttrAccessible] = attributes.accessibleValue
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw SecretStoreError.keychain(status) }
    }

    public func delete(_ item: SecretItem) throws {
        let status = SecItemDelete(try attributes(item).query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw SecretStoreError.keychain(status) }
    }

    /// Every item of the shared group: none of them syncs, all are `ThisDeviceOnly`.
    private var deviceItemsQuery: [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain: true,
            kSecAttrService: configuration.service,
            kSecAttrAccessGroup: configuration.sharedGroup,
            kSecAttrSynchronizable: false,
        ]
    }

    public func prekeyIDs() throws -> [ID16] {
        var query = deviceItemsQuery
        query[kSecReturnAttributes] = true
        query[kSecMatchLimit] = kSecMatchLimitAll
        let (status, out) = queryMatching(query)
        let rows = try Self.decodeAttributeRows(status: status, result: out)
        let prefix = "prekey."
        var ids: [ID16] = []
        for row in rows {
            let name = try Self.accountName(in: row)
            guard name.hasPrefix(prefix) else { continue }
            guard let id = Hex.decode(String(name.dropFirst(prefix.count))).flatMap(ID16.init) else {
                throw KeychainDecodeError.malformedItemName(name)
            }
            ids.append(id)
        }
        return ids.sorted()
    }

    public func localAccountKeyAccounts() throws -> [ID16] {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain: true,
            kSecAttrService: configuration.service,
            kSecAttrAccessGroup: configuration.appGroup,
            kSecAttrSynchronizable: false,
            kSecReturnAttributes: true,
            kSecMatchLimit: kSecMatchLimitAll,
        ]
        guard process == .app else { throw SecretStoreError.appOnly }
        let (status, out) = queryMatching(query)
        let rows = try Self.decodeAttributeRows(status: status, result: out)
        let prefix = "local-account-key."
        var ids: [ID16] = []
        for row in rows {
            let name = try Self.accountName(in: row)
            guard name.hasPrefix(prefix) else { continue }
            guard let id = Hex.decode(String(name.dropFirst(prefix.count))).flatMap(ID16.init) else {
                throw KeychainDecodeError.malformedItemName(name)
            }
            ids.append(id)
        }
        return ids.sorted { $0.hex < $1.hex }
    }

    public func signOutTokenIDs() throws -> [ID16] {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain: true,
            kSecAttrService: configuration.service,
            kSecAttrAccessGroup: configuration.appGroup,
            kSecAttrSynchronizable: false,
            kSecReturnAttributes: true,
            kSecMatchLimit: kSecMatchLimitAll,
        ]
        guard process == .app else { throw SecretStoreError.appOnly }
        let (status, out) = queryMatching(query)
        let rows = try Self.decodeAttributeRows(status: status, result: out)
        let prefix = "sign-out-token."
        var ids: [ID16] = []
        for row in rows {
            let name = try Self.accountName(in: row)
            guard name.hasPrefix(prefix) else { continue }
            guard let id = Hex.decode(String(name.dropFirst(prefix.count))).flatMap(ID16.init) else {
                throw KeychainDecodeError.malformedItemName(name)
            }
            ids.append(id)
        }
        return ids.sorted { $0.hex < $1.hex }
    }

    public func keptAccountKeyIDs(_ account: ID16) throws -> [Bytes32] {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain: true,
            kSecAttrService: configuration.service,
            kSecAttrAccessGroup: configuration.appGroup,
            kSecAttrSynchronizable: false,
            kSecReturnAttributes: true,
            kSecMatchLimit: kSecMatchLimitAll,
        ]
        guard process == .app else { throw SecretStoreError.appOnly }
        let (status, out) = queryMatching(query)
        let rows = try Self.decodeAttributeRows(status: status, result: out)
        let prefix = "kept-account-key.\(account.hex)."
        var ids: [Bytes32] = []
        for row in rows {
            let name = try Self.accountName(in: row)
            guard name.hasPrefix(prefix) else { continue }
            guard let id = Hex.decode(String(name.dropFirst(prefix.count))).flatMap(Bytes32.init) else {
                throw KeychainDecodeError.malformedItemName(name)
            }
            ids.append(id)
        }
        return ids.sorted { $0.hex < $1.hex }
    }

    public func resetProofNames() throws -> [ResetProofName] {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain: true,
            kSecAttrService: configuration.service,
            kSecAttrAccessGroup: configuration.appGroup,
            kSecAttrSynchronizable: false,
            kSecReturnAttributes: true,
            kSecMatchLimit: kSecMatchLimitAll,
        ]
        guard process == .app else { throw SecretStoreError.appOnly }
        let (status, out) = queryMatching(query)
        let rows = try Self.decodeAttributeRows(status: status, result: out)
        var names: [ResetProofName] = []
        for row in rows {
            let name = try Self.accountName(in: row)
            guard name.hasPrefix(ResetProofName.Kind.proof.rawValue)
                || name.hasPrefix(ResetProofName.Kind.toAsk.rawValue)
            else { continue }
            guard let parsed = ResetProofName(itemName: name) else {
                throw KeychainDecodeError.malformedItemName(name)
            }
            names.append(parsed)
        }
        return names.sorted { $0.itemName < $1.itemName }
    }

    public func syncedAccountKeyIDs(_ account: ID16) throws -> [Bytes32] {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain: true,
            kSecAttrService: configuration.service,
            kSecAttrAccessGroup: configuration.appGroup,
            kSecAttrSynchronizable: true,
            kSecReturnAttributes: true,
            kSecMatchLimit: kSecMatchLimitAll,
        ]
        guard process == .app else { throw SecretStoreError.appOnly }
        let (status, out) = queryMatching(query)
        let rows = try Self.decodeAttributeRows(status: status, result: out)
        let prefix = "account-key.\(account.hex)."
        var ids: [Bytes32] = []
        for row in rows {
            let name = try Self.accountName(in: row)
            guard name.hasPrefix(prefix) else { continue }
            guard let id = Hex.decode(String(name.dropFirst(prefix.count))).flatMap(Bytes32.init) else {
                throw KeychainDecodeError.malformedItemName(name)
            }
            ids.append(id)
        }
        return ids.sorted { $0.hex < $1.hex }
    }

    /// Whether any account key is here (this device's, or one iCloud Keychain synced from another
    /// device), without knowing its account: the update intro's check (messages-update-intro.md
    /// §1.2). Reads attributes only, never the key.
    public func hasAccountKey() throws -> Bool {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain: true,
            kSecAttrService: configuration.service,
            kSecAttrAccessGroup: configuration.appGroup,
            kSecAttrSynchronizable: kSecAttrSynchronizableAny,
            kSecReturnAttributes: true,
            kSecMatchLimit: kSecMatchLimitAll,
        ]
        let (status, out) = queryMatching(query)
        let rows = try Self.decodeAttributeRows(status: status, result: out)
        for row in rows {
            let name = try Self.accountName(in: row)
            if name.hasPrefix("account-key.") { return true }
        }
        return false
    }

    public func deleteDeviceItems() throws {
        let status = SecItemDelete(deviceItemsQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw SecretStoreError.keychain(status) }
    }
}
#endif
