#if canImport(Security) && canImport(LocalAuthentication)
import Foundation
import LocalAuthentication
import Security

/// The four Keychain calls the AutoFill store makes, behind a seam so tests can stand in a
/// Keychain with access groups (a test process has none). The real one is `SystemKeychain`, in
/// AutoFillStore.swift (the one Storage file allowed to call `SecItem*`, scripts/lib/check-isolation.zsh).
protocol AutoFillKeychain: Sendable {
    func copyMatching(_ query: [CFString: Any]) -> (status: OSStatus, result: CFTypeRef?)
    func add(_ attributes: [CFString: Any]) -> OSStatus
    func update(_ query: [CFString: Any], _ changes: [CFString: Any]) -> OSStatus
    func delete(_ query: [CFString: Any]) -> OSStatus
}

/// One AutoFill item as the Keychain lists it: which group it is in, and (for items without an
/// access control) its data.
struct AutoFillKeychainRow: Sendable, Equatable {
    var account: String
    var group: String?
    var data: Data?
    /// `kSecAttrAccessible`'s value, kept when the item moves.
    var accessible: String?
    var created: Date
    var modified: Date

    init(account: String, group: String?, data: Data?, accessible: String?, created: Date, modified: Date) {
        self.account = account
        self.group = group
        self.data = data
        self.accessible = accessible
        self.created = created
        self.modified = modified
    }

    init?(_ row: [CFString: Any]) {
        guard let account = row[kSecAttrAccount] as? String else { return nil }
        let created = row[kSecAttrCreationDate] as? Date ?? .distantPast
        self.init(
            account: account, group: row[kSecAttrAccessGroup] as? String, data: row[kSecValueData] as? Data,
            accessible: row[kSecAttrAccessible] as? String, created: created,
            modified: row[kSecAttrModificationDate] as? Date ?? created
        )
    }

    /// One row per account, oldest first. An account in two groups (a move cut short, or an
    /// earlier build on another device that edited the old copy) shows once: the copy changed
    /// last, and on a tie the one in the app's own group. It sorts by the older copy's date, so
    /// the list keeps its order while an item moves.
    static func current(_ rows: [AutoFillKeychainRow], appGroup: String?) -> [AutoFillKeychainRow] {
        var chosen: [String: AutoFillKeychainRow] = [:]
        var first: [String: Date] = [:]
        for row in rows {
            first[row.account] = min(first[row.account] ?? row.created, row.created)
            guard let other = chosen[row.account] else {
                chosen[row.account] = row
                continue
            }
            if row.modified > other.modified || (row.modified == other.modified && row.group == appGroup) {
                chosen[row.account] = row
            }
        }
        return chosen.values.sorted {
            let a = first[$0.account] ?? $0.created, b = first[$1.account] ?? $1.created
            return a == b ? $0.account < $1.account : a < b
        }
    }
}

extension KeychainAutoFillStore {
    /// The app's own Keychain group, `<team>.<bundle id>`: the application identifier, which every
    /// app holds without listing it and no extension shares (each has its own id). Messages keeps
    /// the account key there for the same reason (`MessagesSharedEnvironment.appKeychainGroup`).
    /// The team prefix comes from the shared group in the Info.plist (`PlainKeychainGroup`,
    /// `$(AppIdentifierPrefix)…`). Nil in a build signed with no team: items then go where they
    /// always went.
    static func appGroup(bundle: Bundle = .main) -> String? {
        guard let shared = bundle.object(forInfoDictionaryKey: "PlainKeychainGroup") as? String,
              let bundleID = bundle.bundleIdentifier
        else { return nil }
        return appGroup(shared: shared, bundleID: bundleID)
    }

    /// A team prefix is ten capital letters and digits; anything else is a build without one.
    static func appGroup(shared: String, bundleID: String) -> String? {
        let team = shared.prefix { $0 != "." }
        guard team.count == 10, shared.count > team.count + 1, !bundleID.isEmpty,
              team.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) })
        else { return nil }
        return "\(team).\(bundleID)"
    }
}
#endif
