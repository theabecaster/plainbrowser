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

/// The Keychain store (protocol §4). Every item is a `kSecClassGenericPassword` in the data
/// protection keychain with the raw 32-byte value as its data.
public struct KeychainSecretStore: SecretStore {
    public let configuration: KeychainConfiguration
    public let process: SecretStoreProcess

    /// Internal: callers outside MessagesCore get a store through `make(...)`, which returns an
    /// in-memory store under `TestIsolation`, so no test run can reach the owner's Keychain.
    init(configuration: KeychainConfiguration, process: SecretStoreProcess) {
        self.configuration = configuration
        self.process = process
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

    public func read(_ item: SecretItem) throws -> Data? {
        var query = try attributes(item).query
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw SecretStoreError.keychain(status) }
        // A value of another length is not one of ours; treat it as absent rather than use it.
        guard let data = out as? Data, data.count == 32 else { return nil }
        return data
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
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw SecretStoreError.keychain(status) }
        let rows = out as? [[CFString: Any]] ?? []
        return rows.compactMap { row -> ID16? in
            guard let account = row[kSecAttrAccount] as? String, account.hasPrefix("prekey."),
                  let bytes = Hex.decode(String(account.dropFirst(7)))
            else { return nil }
            return ID16(bytes)
        }.sorted()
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
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw SecretStoreError.keychain(status) }
        let prefix = "local-account-key."
        let rows = out as? [[CFString: Any]] ?? []
        return rows.compactMap { row -> ID16? in
            guard let name = row[kSecAttrAccount] as? String, name.hasPrefix(prefix) else { return nil }
            return Hex.decode(String(name.dropFirst(prefix.count))).flatMap(ID16.init)
        }.sorted { $0.hex < $1.hex }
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
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw SecretStoreError.keychain(status) }
        let prefix = "sign-out-token."
        let rows = out as? [[CFString: Any]] ?? []
        return rows.compactMap { row -> ID16? in
            guard let name = row[kSecAttrAccount] as? String, name.hasPrefix(prefix) else { return nil }
            return Hex.decode(String(name.dropFirst(prefix.count))).flatMap(ID16.init)
        }.sorted { $0.hex < $1.hex }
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
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw SecretStoreError.keychain(status) }
        let prefix = "kept-account-key.\(account.hex)."
        let rows = out as? [[CFString: Any]] ?? []
        return rows.compactMap { row -> Bytes32? in
            guard let name = row[kSecAttrAccount] as? String, name.hasPrefix(prefix) else { return nil }
            return Hex.decode(String(name.dropFirst(prefix.count))).flatMap(Bytes32.init)
        }.sorted { $0.hex < $1.hex }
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
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw SecretStoreError.keychain(status) }
        let rows = out as? [[CFString: Any]] ?? []
        return rows.compactMap { row -> ResetProofName? in
            (row[kSecAttrAccount] as? String).flatMap(ResetProofName.init(itemName:))
        }.sorted { $0.itemName < $1.itemName }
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
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw SecretStoreError.keychain(status) }
        let prefix = "account-key.\(account.hex)."
        let rows = out as? [[CFString: Any]] ?? []
        return rows.compactMap { row -> Bytes32? in
            guard let name = row[kSecAttrAccount] as? String, name.hasPrefix(prefix) else { return nil }
            return Hex.decode(String(name.dropFirst(prefix.count))).flatMap(Bytes32.init)
        }.sorted { $0.hex < $1.hex }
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
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return false }
        guard status == errSecSuccess else { throw SecretStoreError.keychain(status) }
        let rows = out as? [[CFString: Any]] ?? []
        return rows.contains { ($0[kSecAttrAccount] as? String)?.hasPrefix("account-key.") == true }
    }

    public func deleteDeviceItems() throws {
        let status = SecItemDelete(deviceItemsQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw SecretStoreError.keychain(status) }
    }
}
#endif
