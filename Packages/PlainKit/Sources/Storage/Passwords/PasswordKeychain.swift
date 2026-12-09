import BrowserCore
import Foundation
#if canImport(Security)
import Security
#endif

/// One saved login as the Keychain lists it: its account, dates and format, never its value.
struct PasswordKeychainRow: Sendable, Equatable {
    let account: String
    let createdAt: Date
    let modifiedAt: Date
    /// The format its writer marked it with (`PasswordValue.format` for this build's), or nil
    /// for an item with no mark.
    let format: Int?
}

/// What the Keychain seam can fail with, before the store turns it into a `PasswordStoreError`.
enum PasswordKeychainError: Error, Equatable {
    case duplicate
    case notFound
    /// The item is there, in a format this build does not write: nothing was changed.
    case otherFormat
    case status(Int32)
}

/// The Keychain as the password store uses it (docs/research/passwords-design.md, "Where a
/// password lives"): items named by an account, a value read one item at a time. A seam, so the
/// store's rules run in tests without a Keychain (a test process has no access group) and an
/// isolated run never calls `SecItem*`. Calls block; the store makes them on its own queue.
///
/// `replace` and `rename` change an item only while it is still marked with this build's
/// format, in the same Keychain call that makes the change: an item that another device turned
/// into a newer format a moment ago, by sync, is refused, not written over.
protocol PasswordKeychain: Sendable {
    /// Every item's account, dates and format. Never a value.
    func rows() throws(PasswordKeychainError) -> [PasswordKeychainRow]
    /// One item's account, dates and format, or nil when there is no such item. Never a value.
    func row(account: String) throws(PasswordKeychainError) -> PasswordKeychainRow?
    /// One item's value, or nil when there is no such item.
    func value(account: String) throws(PasswordKeychainError) -> Data?
    /// Adds an item, marked with this build's format; `.duplicate` when the account exists.
    func add(account: String, value: Data) throws(PasswordKeychainError)
    /// Replaces the value of an item of this build's format; `.notFound`, `.otherFormat`.
    func replace(account: String, value: Data) throws(PasswordKeychainError)
    /// Gives an item of this build's format another account in one write, its value and dates
    /// untouched: `.notFound`, `.otherFormat`, or `.duplicate` when the new account exists.
    func rename(account: String, to renamed: String) throws(PasswordKeychainError)
    /// Deletes an item, whatever its format. False when there was none.
    @discardableResult func delete(account: String) throws(PasswordKeychainError) -> Bool
}

/// The store for tests and isolated runs: nothing leaves memory. It keeps the Keychain's rules
/// the store leans on: one item per account (by its bytes), add fails on a duplicate, a change
/// depends on the format mark, dates of its own.
final class InMemoryPasswordKeychain: PasswordKeychain, @unchecked Sendable {
    private struct Item {
        var value: Data
        var format: Int?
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
    /// Runs once, at the start of the next `replace` or `rename`: what sync does between the
    /// store's read and its write.
    private var beforeChange: (@Sendable (InMemoryPasswordKeychain) -> Void)?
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

    func beforeNextChange(_ work: @escaping @Sendable (InMemoryPasswordKeychain) -> Void) {
        lock.withLock { beforeChange = work }
    }

    /// Puts an item in as another device or another build would have: any account, any bytes,
    /// any format mark.
    func plant(account: String, value: Data, format: Int? = Int(PasswordValue.format)) {
        lock.withLock {
            let created = items[Data(account.utf8)]?.createdAt ?? now()
            items[Data(account.utf8)] = Item(value: value, format: format, createdAt: created, modifiedAt: now())
        }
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

    private func runBeforeChange() {
        let work = lock.withLock { () -> (@Sendable (InMemoryPasswordKeychain) -> Void)? in
            defer { beforeChange = nil }
            return beforeChange
        }
        work?(self)
    }

    func rows() throws(PasswordKeychainError) -> [PasswordKeychainRow] {
        lock.lock()
        defer { lock.unlock() }
        try checkFailure()
        return items.map {
            PasswordKeychainRow(
                account: String(decoding: $0.key, as: UTF8.self), createdAt: $0.value.createdAt, modifiedAt: $0.value.modifiedAt,
                format: $0.value.format
            )
        }
    }

    func row(account: String) throws(PasswordKeychainError) -> PasswordKeychainRow? {
        lock.lock()
        defer { lock.unlock() }
        try checkFailure()
        return items[Data(account.utf8)].map {
            PasswordKeychainRow(account: account, createdAt: $0.createdAt, modifiedAt: $0.modifiedAt, format: $0.format)
        }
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
        items[Data(account.utf8)] = Item(value: value, format: Int(PasswordValue.format), createdAt: date, modifiedAt: date)
    }

    func replace(account: String, value: Data) throws(PasswordKeychainError) {
        runBeforeChange()
        lock.lock()
        defer { lock.unlock() }
        try checkFailure()
        guard var item = items[Data(account.utf8)] else { throw .notFound }
        guard item.format == Int(PasswordValue.format) else { throw .otherFormat }
        item.value = value
        item.modifiedAt = now()
        items[Data(account.utf8)] = item
    }

    func rename(account: String, to renamed: String) throws(PasswordKeychainError) {
        runBeforeChange()
        lock.lock()
        defer { lock.unlock() }
        try checkFailure()
        guard var item = items[Data(account.utf8)] else { throw .notFound }
        guard item.format == Int(PasswordValue.format) else { throw .otherFormat }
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
    /// One service for every login, so one query lists them.
    public static let service = "plain.passwords.v1"

    /// The app's own access group, named in every query. Never the default group: that is the
    /// first entry of `keychain-access-groups`, the one shared with the share and notification
    /// extensions, which read input from outside and have no business near a password.
    public let accessGroup: String

    /// An empty group would mean "the default group": the one thing this type exists to prevent.
    public init(accessGroup: String) {
        precondition(!accessGroup.isEmpty, "the password store needs the app's own Keychain group")
        self.accessGroup = accessGroup
    }

    /// Saved logins follow the user through iCloud Keychain.
    public var synchronizable: Bool { FixedChoices.passwordsSyncWithKeychain }

    /// Readable only while the phone is unlocked: the strictest class a synced item can have.
    public var accessible: CFString { kSecAttrAccessibleWhenUnlocked }

    /// What identifies the store's items, or one of them; `thisFormatOnly` narrows it to items
    /// marked with this build's format (`kSecAttrType`), for a change that must not touch any
    /// other.
    func query(account: String? = nil, thisFormatOnly: Bool = false) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain: true,
            kSecAttrService: Self.service,
            kSecAttrAccessGroup: accessGroup,
            kSecAttrSynchronizable: synchronizable,
        ]
        if let account { query[kSecAttrAccount] = account }
        if thisFormatOnly { query[kSecAttrType] = Self.formatMark }
        return query
    }

    /// The format, as the item's `kSecAttrType`: an attribute, so a list sees it without
    /// reading a value and an update can be made to match on it.
    static var formatMark: NSNumber { NSNumber(value: UInt32(PasswordValue.format)) }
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
        // A success in a shape nobody expects is a failure, not "no logins".
        guard let found = out as? [[CFString: Any]] else { throw .status(errSecDecode) }
        return try found.map { attributes throws(PasswordKeychainError) in try Self.row(attributes) }
    }

    func row(account: String) throws(PasswordKeychainError) -> PasswordKeychainRow? {
        var query = attributes.query(account: account)
        query[kSecReturnAttributes] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        try Self.check(status)
        guard let found = out as? [CFString: Any] else { throw .status(errSecDecode) }
        return try Self.row(found)
    }

    private static func row(_ attributes: [CFString: Any]) throws(PasswordKeychainError) -> PasswordKeychainRow {
        guard let account = attributes[kSecAttrAccount] as? String else { throw .status(errSecDecode) }
        let created = attributes[kSecAttrCreationDate] as? Date ?? .distantPast
        return PasswordKeychainRow(
            account: account, createdAt: created, modifiedAt: attributes[kSecAttrModificationDate] as? Date ?? created,
            format: (attributes[kSecAttrType] as? NSNumber)?.intValue
        )
    }

    func value(account: String) throws(PasswordKeychainError) -> Data? {
        var query = attributes.query(account: account)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        try Self.check(status)
        guard let data = out as? Data else { throw .status(errSecDecode) }
        return data
    }

    func add(account: String, value: Data) throws(PasswordKeychainError) {
        var item = attributes.query(account: account, thisFormatOnly: true)
        item[kSecAttrAccessible] = attributes.accessible
        item[kSecValueData] = value
        // The pool drains here, so what the bridge to the Keychain held of `value` is let go
        // now (and `value`'s buffer wipes itself when its last holder goes), not whenever the
        // thread's own pool next drains.
        try Self.check(autoreleasepool { SecItemAdd(item as CFDictionary, nil) })
    }

    /// One update that matches only an item of this build's format. When it matches nothing,
    /// a second look says which it was: no item, or one in another format.
    private func change(account: String, to change: [CFString: Any]) throws(PasswordKeychainError) {
        let status = autoreleasepool {
            SecItemUpdate(attributes.query(account: account, thisFormatOnly: true) as CFDictionary, change as CFDictionary)
        }
        guard status == errSecItemNotFound else { return try Self.check(status) }
        var probe = attributes.query(account: account)
        probe[kSecMatchLimit] = kSecMatchLimitOne
        switch SecItemCopyMatching(probe as CFDictionary, nil) {
        case errSecSuccess: throw .otherFormat
        case errSecItemNotFound: throw .notFound
        case let other: throw .status(other)
        }
    }

    func replace(account: String, value: Data) throws(PasswordKeychainError) {
        try change(account: account, to: [kSecValueData: value])
    }

    func rename(account: String, to renamed: String) throws(PasswordKeychainError) {
        // The account is part of the item's identity: the Keychain changes it in place, or
        // refuses with a duplicate. Never a delete and an add.
        try change(account: account, to: [kSecAttrAccount: renamed])
    }

    @discardableResult func delete(account: String) throws(PasswordKeychainError) -> Bool {
        let status = SecItemDelete(attributes.query(account: account) as CFDictionary)
        if status == errSecItemNotFound { return false }
        try Self.check(status)
        return true
    }
}
#endif
