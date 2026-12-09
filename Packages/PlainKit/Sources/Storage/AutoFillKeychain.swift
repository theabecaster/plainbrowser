#if canImport(Security) && canImport(LocalAuthentication)
import BrowserCore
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
    /// When the item was first saved: `kSecAttrGeneric` when a save moved it into the app's group
    /// (`firstSaved(_:)`), else the Keychain's own creation date.
    var created: Date

    init(account: String, group: String?, data: Data?, created: Date) {
        self.account = account
        self.group = group
        self.data = data
        self.created = created
    }

    /// `kSecAttrGeneric` of a copy a save wrote into the app's group in place of an earlier
    /// build's: the old copy's creation date, so the item keeps its place in the list.
    static func firstSaved(_ date: Date) -> Data {
        withUnsafeBytes(of: date.timeIntervalSince1970.bitPattern.bigEndian) { Data($0) }
    }

    static func firstSaved(from generic: Data?) -> Date? {
        guard let generic, generic.count == 8 else { return nil }
        let seconds = Double(bitPattern: generic.reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
        return seconds.isFinite ? Date(timeIntervalSince1970: seconds) : nil
    }

    init?(_ row: [CFString: Any]) {
        guard let account = row[kSecAttrAccount] as? String else { return nil }
        self.init(
            account: account, group: row[kSecAttrAccessGroup] as? String, data: row[kSecValueData] as? Data,
            created: Self.firstSaved(from: row[kSecAttrGeneric] as? Data) ?? row[kSecAttrCreationDate] as? Date ?? .distantPast
        )
    }

    /// One row per account: the copy in the app's own group when there is one (every save writes
    /// there), else the other. Oldest first, by the account's oldest copy.
    static func current(_ rows: [AutoFillKeychainRow], appGroup: String?) -> [AutoFillKeychainRow] {
        Dictionary(grouping: rows, by: \.account).compactMap { _, copies -> (Date, AutoFillKeychainRow)? in
            guard let chosen = copies.first(where: { appGroup != nil && $0.group == appGroup }) ?? copies.first else { return nil }
            return (copies.map(\.created).min() ?? chosen.created, chosen)
        }
        .sorted { $0.0 == $1.0 ? $0.1.account < $1.1.account : $0.0 < $1.0 }
        .map(\.1)
    }
}

/// A card's summary item, which is also the card's journal: the only card item that can be
/// listed without an ask, so every step of a save, an edit or a delete is recorded here before or
/// after the guarded number changes, and nothing ever lists a number (docs/decisions.md,
/// "AutoFill: the app's own Keychain group").
///
/// Stored as the summary's own JSON plus `journal` (absent: live) and `tidy`; an earlier build
/// reads it as a plain summary, and its summaries, which have neither, read as live.
struct AutoFillCardRecord: Equatable, Sendable {
    enum Journal: String, Codable, Sendable {
        /// A new card being saved: not shown. Left at a listing, its number and record go.
        case adding
        /// A card being deleted: not shown. Left at a listing, the delete is finished.
        case deleting
        /// An edit after its commit: shown with the new fields, whose number is under the second
        /// account (or, once the swap moved it, under the card's own). A fill finishes the swap.
        case replacing
        /// A state a later build wrote (after a downgrade): not shown, never acted on.
        case unknown
    }

    var summary: PaymentCardSummary
    var journal: Journal?
    /// Live, with a second account left to delete at the next listing.
    var tidy = false

    init(_ summary: PaymentCardSummary, journal: Journal? = nil, tidy: Bool = false) {
        self.summary = summary
        self.journal = journal
        self.tidy = tidy
    }

    private struct Extra: Decodable {
        var journal: String?
        var tidy: Bool?
    }

    /// Nil for data that is no summary. A journal this build doesn't know reads as hidden.
    init?(data: Data) {
        guard let summary = try? JSONDecoder().decode(PaymentCardSummary.self, from: data) else { return nil }
        let extra = try? JSONDecoder().decode(Extra.self, from: data)
        self.summary = summary
        if let raw = extra?.journal {
            journal = Journal(rawValue: raw) ?? .unknown
        }
        tidy = extra?.tidy ?? false
    }

    var data: Data {
        guard let encoded = try? JSONEncoder().encode(summary),
              var object = try? JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        else { return Data() }
        if let journal { object["journal"] = journal.rawValue }
        if tidy { object["tidy"] = true }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }

    /// What lists and the suggestion bar show, and what may fill.
    var isShown: Bool { journal == nil || journal == .replacing }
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

    /// The group the app shares with its extensions, as the Info.plist names it: the default
    /// group, where an item written with no group (every earlier build's) is. Nil without a team.
    static func sharedGroup(bundle: Bundle = .main) -> String? {
        guard let shared = bundle.object(forInfoDictionaryKey: "PlainKeychainGroup") as? String, let bundleID = bundle.bundleIdentifier,
              appGroup(shared: shared, bundleID: bundleID) != nil
        else { return nil }
        return shared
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
