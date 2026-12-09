#if canImport(Security) && canImport(LocalAuthentication)
import CryptoKit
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

/// What a moved copy carries in `kSecAttrGeneric` (which iCloud Keychain syncs and earlier builds
/// never touch): a hash of the data it was given, the old copy's last change, and the item's
/// first-saved date. A copy whose data still hashes to its mark was never edited since the move,
/// and its edit time is the old copy's, not the move's. A save in this build drops the hash and
/// the edit time and keeps the date, which keeps the list's order (the Keychain's own dates are
/// whole seconds and restart at the move).
struct AutoFillMoveMark: Codable, Sendable, Equatable {
    var hash: Data?
    var modified: Double?
    var created: Double
    /// When the move wrote the copy. A copy changed later than this (by an earlier build, which
    /// never touches the mark) is an edited copy even when its data matches the hash again.
    var moved: Double?

    /// The Keychain's dates are whole seconds, and the move's write lands a moment after `moved`.
    static let movedSlack: TimeInterval = 2

    init(data: Data, modified: Date, created: Date, moved: Date) {
        hash = Data(SHA256.hash(data: data))
        self.modified = modified.timeIntervalSince1970
        self.created = created.timeIntervalSince1970
        self.moved = moved.timeIntervalSince1970
    }

    init?(_ generic: Data?) {
        guard let generic, let mark = try? JSONDecoder().decode(AutoFillMoveMark.self, from: generic) else { return nil }
        self = mark
    }

    var encoded: Data { (try? JSONEncoder().encode(self)) ?? Data() }

    /// The mark after a save in this build: the first-saved date only.
    var edited: AutoFillMoveMark {
        var mark = self
        mark.hash = nil
        mark.modified = nil
        mark.moved = nil
        return mark
    }

    func matches(_ data: Data?) -> Bool {
        guard let hash, let data else { return false }
        return Data(SHA256.hash(data: data)) == hash
    }

    /// Whether `row` is still the copy the move wrote: its data hashes to the mark and nothing
    /// changed it after the move.
    func untouched(_ row: AutoFillKeychainRow) -> Bool {
        guard matches(row.data), let moved else { return false }
        return row.modified.timeIntervalSince1970 <= moved + Self.movedSlack
    }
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
    /// `kSecAttrGeneric`: the move mark of a moved copy (`AutoFillMoveMark`).
    var generic: Data?

    init(account: String, group: String?, data: Data?, accessible: String?, created: Date, modified: Date, generic: Data? = nil) {
        self.account = account
        self.group = group
        self.data = data
        self.accessible = accessible
        self.created = created
        self.modified = modified
        self.generic = generic
    }

    init?(_ row: [CFString: Any]) {
        guard let account = row[kSecAttrAccount] as? String else { return nil }
        let created = row[kSecAttrCreationDate] as? Date ?? .distantPast
        self.init(
            account: account, group: row[kSecAttrAccessGroup] as? String, data: row[kSecValueData] as? Data,
            accessible: row[kSecAttrAccessible] as? String, created: created,
            modified: row[kSecAttrModificationDate] as? Date ?? created, generic: row[kSecAttrGeneric] as? Data
        )
    }

    var mark: AutoFillMoveMark? { AutoFillMoveMark(generic) }

    /// When the item was first saved, by any build: the mark's date for a moved copy.
    var firstSaved: Date { mark.map { Date(timeIntervalSince1970: $0.created) } ?? created }

    /// Which copy of one account holds what the user wants, the app's own copy (`mine`, if any)
    /// against the others:
    /// - Among the others, the one changed last.
    /// - Same data: the app's copy.
    /// - Otherwise the one changed last. A moved copy nobody edited since (its data matches its
    ///   mark and nothing changed it after the move) counts as changed when its source was, not at
    ///   the move: an edit an earlier build
    ///   made before the move that reaches this phone after it still wins, and an older copy
    ///   left behind never does. Dates are whole seconds; a tie with a moved copy goes to the
    ///   other copy (an edit in the same second as the copy that was moved), any other tie to
    ///   the app's copy.
    /// Copies with no data (cards, listed by attributes) leave the app's copy in place.
    static func winner(mine: AutoFillKeychainRow?, others: [AutoFillKeychainRow]) -> AutoFillKeychainRow? {
        let other = others.max { $0.modified < $1.modified }
        guard let mine else { return other }
        guard let other, let theirs = other.data, let ours = mine.data, theirs != ours else { return mine }
        if let mark = mine.mark, mark.untouched(mine) {
            let moved = mark.modified.map { Date(timeIntervalSince1970: $0) } ?? .distantPast
            return other.modified >= moved ? other : mine
        }
        return other.modified > mine.modified ? other : mine
    }

    /// One row per account, oldest first (by `firstSaved`, the oldest copy's). An account in two
    /// groups (a move cut short, or an earlier build on another device that edited the old copy)
    /// shows once: `winner`.
    static func current(_ rows: [AutoFillKeychainRow], appGroup: String?) -> [AutoFillKeychainRow] {
        let byAccount = Dictionary(grouping: rows, by: \.account)
        return byAccount.compactMap { _, copies -> (Date, AutoFillKeychainRow)? in
            let mine = appGroup == nil ? nil : copies.first { $0.group == appGroup }
            let others = copies.filter { mine == nil || $0 != mine }
            guard let chosen = winner(mine: mine, others: others) else { return nil }
            return (copies.map(\.firstSaved).min() ?? chosen.firstSaved, chosen)
        }
        .sorted { $0.0 == $1.0 ? $0.1.account < $1.1.account : $0.0 < $1.0 }
        .map(\.1)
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
