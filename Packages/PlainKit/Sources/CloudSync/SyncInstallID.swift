import Foundation
import Security

/// Where this phone keeps its sync device id outside the app, so deleting Plain and installing it
/// again takes over the same Device record in iCloud instead of adding another device.
public protocol SyncInstallIDStore: Sendable {
    func read() -> String?
    func write(_ id: String)
}

/// The Keychain, whose items outlive the app on iOS (Messages relies on the same,
/// `FreshInstallSecrets`). This device only and never synced: another device has its own id.
public struct KeychainSyncInstallID: SyncInstallIDStore {
    private let service = "plain.sync.device"
    private let account = "deviceID"

    public init() {}

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
    }

    public func read() -> String? {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func write(_ id: String) {
        let data = Data(id.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        guard status == errSecItemNotFound else { return }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
}
