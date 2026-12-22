import BrowserCore
import Foundation
import Security

/// Where this phone keeps its sync device id outside the app, so deleting Plain and installing it
/// again takes over the same Device record in iCloud instead of adding another device.
public protocol SyncInstallIDStore: Sendable {
    func read() throws -> String?
    func write(_ id: String) throws
}

/// The Keychain, whose items outlive the app on iOS (Messages relies on the same,
/// `FreshInstallSecrets`). This device only and never synced: another device has its own id.
public struct KeychainSyncInstallID: SyncInstallIDStore {
    private let service = "plain.sync.device"
    private let account = "deviceID"

    /// Internal: the app gets one through `make(...)`, which keeps an isolated test run away
    /// from the owner's Keychain.
    init() {}

    /// The store the app uses: the Keychain, except in an isolated test run (UI and perf tests run
    /// on the owner's phone), which gets none and never calls `SecItem*`. `isolated` is a
    /// parameter so a test can ask for either; the app passes nothing.
    public static func make(isolated: Bool = TestIsolation.isActive) -> (any SyncInstallIDStore)? {
        isolated ? nil : KeychainSyncInstallID()
    }

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
    }

    /// A Keychain operation failed with a Security framework status code or unreadable data.
    public enum KeychainError: Error, Sendable, Equatable {
        case status(OSStatus)
        case invalidData
    }

    public func read() throws -> String? {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError.status(status) }
        guard let data = result as? Data, let id = String(data: data, encoding: .utf8) else {
            throw KeychainError.invalidData
        }
        return id
    }

    public func write(_ id: String) throws {
        let data = Data(id.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw KeychainError.status(status) }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let added = SecItemAdd(add as CFDictionary, nil)
        guard added == errSecSuccess else { throw KeychainError.status(added) }
    }
}
