import BrowserCore
import Foundation
#if canImport(Security)
import Security
#endif

/// One saved login as the Keychain lists it: its account and dates, never its value.
struct PasswordKeychainRow: Sendable, Equatable {
    let account: String
    let createdAt: Date
    let modifiedAt: Date
}

/// What the Keychain seam can fail with, before the store turns it into a `PasswordStoreError`.
enum PasswordKeychainError: Error, Equatable {
    case duplicate
    case notFound
    case status(Int32)
}

/// The Keychain as the password store uses it (docs/research/passwords-design.md, "Where a
/// password lives"): items named by an account, a value read one item at a time. A seam, so the
/// store's rules run in tests without a Keychain (a test process has no access group) and an
/// isolated run never calls `SecItem*`. Calls block; the store makes them on its own queue.
protocol PasswordKeychain: Sendable {
    /// Every item's account and dates. Never a value.
    func rows() throws(PasswordKeychainError) -> [PasswordKeychainRow]
    /// One item's value, or nil when there is no such item.
    func value(account: String) throws(PasswordKeychainError) -> Data?
    /// Adds an item; `.duplicate` when the account exists.
    func add(account: String, value: Data) throws(PasswordKeychainError)
    /// Replaces an item's value; `.notFound` when there is no such item.
    func replace(account: String, value: Data) throws(PasswordKeychainError)
    /// Gives an item another account in one write, its value and dates untouched: `.notFound`
    /// when there is no such item, `.duplicate` when the new account exists.
    func rename(account: String, to renamed: String) throws(PasswordKeychainError)
    /// Deletes an item. False when there was none.
    @discardableResult func delete(account: String) throws(PasswordKeychainError) -> Bool
}

/// The store for tests and isolated runs: nothing leaves memory. It keeps the Keychain's rules
/// the store leans on: one item per account, add fails on a duplicate, dates of its own.
final class InMemoryPasswordKeychain: PasswordKeychain, @unchecked Sendable {
    private struct Item {
        var value: Data
        let createdAt: Date
        var modifiedAt: Date
    }

    private let lock = NSLock()
    /// By the account's bytes, as the Keychain compares them: Swift's own string equality would
    /// call a composed and a decomposed "é" one account.
    private var items: [Data: Item] = [:]
    private let now: @Sendable () -> Date
    /// The next call fails with this status, once: a test's stand-in for a Keychain error.
    private var nextFailure: Int32?
    /// Every account whose value was read, in order: tests check that lists read none.
    private var readAccounts: [String] = []

    init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    var valueReads: [String] { lock.withLock { readAccounts } }
    var count: Int { lock.withLock { items.count } }

    func failNext(status: Int32) {
        lock.withLock { nextFailure = status }
    }

    /// Puts an item in as another device or another build would have: any account, any bytes.
    func plant(account: String, value: Data) {
        lock.withLock { items[Data(account.utf8)] = Item(value: value, createdAt: now(), modifiedAt: now()) }
    }

    func rawValue(account: String) -> Data? {
        lock.withLock { items[Data(account.utf8)]?.value }
    }

    private func checkFailure() throws(PasswordKeychainError) {
        if let status = nextFailure {
            nextFailure = nil
            throw .status(status)
        }
    }

    func rows() throws(PasswordKeychainError) -> [PasswordKeychainRow] {
        lock.lock()
        defer { lock.unlock() }
        try checkFailure()
        return items.map { PasswordKeychainRow(account: String(decoding: $0.key, as: UTF8.self), createdAt: $0.value.createdAt, modifiedAt: $0.value.modifiedAt) }
    }

    func value(account: String) throws(PasswordKeychainError) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        try checkFailure()
        readAccounts.append(account)
        return items[Data(account.utf8)]?.value
    }

    func add(account: String, value: Data) throws(PasswordKeychainError) {
        lock.lock()
        defer { lock.unlock() }
        try checkFailure()
        guard items[Data(account.utf8)] == nil else { throw .duplicate }
        let date = now()
        items[Data(account.utf8)] = Item(value: value, createdAt: date, modifiedAt: date)
    }

    func replace(account: String, value: Data) throws(PasswordKeychainError) {
        lock.lock()
        defer { lock.unlock() }
        try checkFailure()
        guard var item = items[Data(account.utf8)] else { throw .notFound }
        item.value = value
        item.modifiedAt = now()
        items[Data(account.utf8)] = item
    }

    func rename(account: String, to renamed: String) throws(PasswordKeychainError) {
        lock.lock()
        defer { lock.unlock() }
        try checkFailure()
        guard var item = items[Data(account.utf8)] else { throw .notFound }
        guard items[Data(renamed.utf8)] == nil else { throw .duplicate }
        item.modifiedAt = now()
        items[Data(account.utf8)] = nil
        items[Data(renamed.utf8)] = item
    }

    @discardableResult func delete(account: String) throws(PasswordKeychainError) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        try checkFailure()
        return items.removeValue(forKey: Data(account.utf8)) != nil
    }
}

#if canImport(Security)
/// The attributes of a saved login's Keychain item, as plain values, so the storage rules can
/// be tested without a Keychain.
public struct PasswordKeychainAttributes: Sendable, Equatable {
    /// One service for every login, so one query lists them. A new format is a new service.
    public static let service = "plain.passwords.v1"

    /// The app's own access group, named in every query. Never the default group: that is the
    /// first entry of `keychain-access-groups`, the one shared with the share and notification
    /// extensions, which read input from outside and have no business near a password.
    public let accessGroup: String

    public init(accessGroup: String) {
        self.accessGroup = accessGroup
    }

    /// Saved logins follow the user through iCloud Keychain.
    public var synchronizable: Bool { FixedChoices.passwordsSyncWithKeychain }

    /// Readable only while the phone is unlocked: the strictest class a synced item can have.
    public var accessible: CFString { kSecAttrAccessibleWhenUnlocked }

    /// What identifies the store's items, or one of them.
    func query(account: String? = nil) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain: true,
            kSecAttrService: Self.service,
            kSecAttrAccessGroup: accessGroup,
            kSecAttrSynchronizable: synchronizable,
        ]
        if let account { query[kSecAttrAccount] = account }
        return query
    }
}

/// The real Keychain (docs/research/passwords-design.md, "Where a password lives"): one
/// synchronizable generic-password item per login, in the app's own access group.
struct SystemPasswordKeychain: PasswordKeychain {
    let attributes: PasswordKeychainAttributes

    private static func check(_ status: OSStatus) throws(PasswordKeychainError) {
        switch status {
        case errSecSuccess: return
        case errSecItemNotFound: throw .notFound
        case errSecDuplicateItem: throw .duplicate
        default: throw .status(status)
        }
    }

    func rows() throws(PasswordKeychainError) -> [PasswordKeychainRow] {
        var query = attributes.query()
        query[kSecReturnAttributes] = true
        query[kSecMatchLimit] = kSecMatchLimitAll
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return [] }
        try Self.check(status)
        let found = out as? [[CFString: Any]] ?? []
        return found.compactMap { row in
            guard let account = row[kSecAttrAccount] as? String else { return nil }
            let created = row[kSecAttrCreationDate] as? Date ?? .distantPast
            return PasswordKeychainRow(account: account, createdAt: created, modifiedAt: row[kSecAttrModificationDate] as? Date ?? created)
        }
    }

    func value(account: String) throws(PasswordKeychainError) -> Data? {
        var query = attributes.query(account: account)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        try Self.check(status)
        return out as? Data
    }

    func add(account: String, value: Data) throws(PasswordKeychainError) {
        var item = attributes.query(account: account)
        item[kSecAttrAccessible] = attributes.accessible
        item[kSecValueData] = value
        try Self.check(SecItemAdd(item as CFDictionary, nil))
    }

    func replace(account: String, value: Data) throws(PasswordKeychainError) {
        let change: [CFString: Any] = [kSecValueData: value]
        try Self.check(SecItemUpdate(attributes.query(account: account) as CFDictionary, change as CFDictionary))
    }

    func rename(account: String, to renamed: String) throws(PasswordKeychainError) {
        // The account is part of the item's identity: the Keychain changes it in place, or
        // refuses with a duplicate. Never a delete and an add.
        let change: [CFString: Any] = [kSecAttrAccount: renamed]
        try Self.check(SecItemUpdate(attributes.query(account: account) as CFDictionary, change as CFDictionary))
    }

    @discardableResult func delete(account: String) throws(PasswordKeychainError) -> Bool {
        let status = SecItemDelete(attributes.query(account: account) as CFDictionary)
        if status == errSecItemNotFound { return false }
        try Self.check(status)
        return true
    }
}
#endif
