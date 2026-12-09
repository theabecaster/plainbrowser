import BrowserCore
import Foundation
import os
import PerfSignposts
#if canImport(Security) && canImport(LocalAuthentication)
import LocalAuthentication
import Security
#endif

/// Why the AutoFill store could not do what was asked.
public enum AutoFillStoreError: Error, Equatable, Sendable {
    /// The user said no to Face ID, Touch ID or the passcode, or it was taken away (a call, the
    /// app leaving).
    case cancelled
    /// Face ID, Touch ID and the passcode all failed.
    case notAuthenticated
    /// The device has no passcode: cards can't be kept (`FixedChoices.autoFillCardsNeedUserPresence`).
    case noPasscode
    case notFound
    /// As many as Plain keeps (`FixedChoices.autoFillAddressLimit`, `autoFillCardLimit`).
    case full
    case keychain(Int32)
}

/// Where saved addresses and cards live (docs/decisions.md, "AutoFill").
///
/// Async and off the main thread throughout: the Keychain is a database behind a system service.
public protocol AutoFillStoring: Sendable {
    /// Saved addresses, oldest first.
    func addresses() async throws -> [AutoFillAddress]
    /// Adds the address, or replaces the one with its id.
    func save(_ address: AutoFillAddress) async throws
    func deleteAddress(_ id: UUID) async throws

    /// Whether cards can be kept and filled here: the device has a passcode.
    func canKeepCards() async -> Bool
    /// What shows of each card without asking who holds the phone: brand, last four, expiry.
    func cards() async throws -> [PaymentCardSummary]
    /// Adds the card, or replaces the one with its id. Needs no Face ID: writing is not reading.
    func save(_ card: PaymentCard) async throws
    /// The card itself. The Keychain asks for Face ID, Touch ID or the passcode first, every
    /// time, showing `reason`; nothing in Plain can skip the ask.
    func card(_ id: UUID, reason: String) async throws -> PaymentCard
    func deleteCard(_ id: UUID) async throws
}

/// The store for tests and isolated runs: nothing leaves memory, and `authenticate` stands in for
/// Face ID (the simulator has no passcode, and its Keychain skips access control).
public actor InMemoryAutoFillStore: AutoFillStoring {
    private var savedAddresses: [AutoFillAddress]
    private var savedCards: [PaymentCard]
    private let hasPasscode: Bool
    private let authenticate: @Sendable (String) async -> Result<Void, AutoFillStoreError>
    /// How many times a card was asked for, and with what words, for tests.
    public private(set) var asks: [String] = []

    public init(
        addresses: [AutoFillAddress] = [], cards: [PaymentCard] = [], hasPasscode: Bool = true,
        authenticate: @escaping @Sendable (String) async -> Result<Void, AutoFillStoreError> = { _ in .success(()) }
    ) {
        savedAddresses = addresses
        savedCards = cards
        self.hasPasscode = hasPasscode
        self.authenticate = authenticate
    }

    public func addresses() -> [AutoFillAddress] { savedAddresses }

    public func save(_ address: AutoFillAddress) throws {
        if let at = savedAddresses.firstIndex(where: { $0.id == address.id }) {
            savedAddresses[at] = address
        } else {
            guard savedAddresses.count < FixedChoices.autoFillAddressLimit else { throw AutoFillStoreError.full }
            savedAddresses.append(address)
        }
    }

    public func deleteAddress(_ id: UUID) { savedAddresses.removeAll { $0.id == id } }

    public func canKeepCards() -> Bool { hasPasscode }

    public func cards() -> [PaymentCardSummary] { hasPasscode ? savedCards.map(\.summary) : [] }

    public func save(_ card: PaymentCard) throws {
        guard hasPasscode else { throw AutoFillStoreError.noPasscode }
        if let at = savedCards.firstIndex(where: { $0.id == card.id }) {
            savedCards[at] = card
        } else {
            guard savedCards.count < FixedChoices.autoFillCardLimit else { throw AutoFillStoreError.full }
            savedCards.append(card)
        }
    }

    public func card(_ id: UUID, reason: String) async throws -> PaymentCard {
        guard hasPasscode else { throw AutoFillStoreError.noPasscode }
        guard savedCards.contains(where: { $0.id == id }) else { throw AutoFillStoreError.notFound }
        asks.append(reason)
        try await authenticate(reason).get()
        guard let card = savedCards.first(where: { $0.id == id }) else { throw AutoFillStoreError.notFound }
        return card
    }

    public func deleteCard(_ id: UUID) { savedCards.removeAll { $0.id == id } }
}

#if canImport(Security) && canImport(LocalAuthentication)
/// The attributes of AutoFill's Keychain items, as plain values, so the storage rules can be
/// tested without a Keychain (a test process has no access group).
public enum AutoFillKeychainItem: Sendable, Equatable {
    case address
    /// A card's number, expiry and name: behind user presence, on this device only.
    case card
    /// A card's brand, last four and expiry: what lists and the suggestion bar show. Readable
    /// while the phone is unlocked, on this device only.
    case cardSummary

    public var service: String {
        switch self {
        case .address: "plain.autofill.address"
        case .card: "plain.autofill.card"
        case .cardSummary: "plain.autofill.card-summary"
        }
    }

    /// Addresses follow the user through iCloud Keychain; nothing of a card leaves the device.
    public var synchronizable: Bool { self == .address }

    /// Only the card itself asks who is holding the phone.
    public var needsUserPresence: Bool { self == .card }

    public var accessible: CFString {
        switch self {
        // A synced item can't be device-only; unlocked is the strictest it can be.
        case .address: kSecAttrAccessibleWhenUnlocked
        // Gone if the passcode is removed, never in a backup, never on another device.
        case .card: kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly
        case .cardSummary: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        }
    }

    /// What identifies the kind's items. With `group`, only the copy in that access group; without,
    /// every copy in every group the process holds.
    func query(account: String? = nil, group: String? = nil) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain: true,
            kSecAttrService: service,
            kSecAttrSynchronizable: synchronizable,
        ]
        if let account { query[kSecAttrAccount] = account }
        if let group { query[kSecAttrAccessGroup] = group }
        return query
    }
}

/// `SecItem*`, as is.
struct SystemKeychain: AutoFillKeychain {
    func copyMatching(_ query: [CFString: Any]) -> (status: OSStatus, result: CFTypeRef?) {
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        return (status, out)
    }

    func add(_ attributes: [CFString: Any]) -> OSStatus { SecItemAdd(attributes as CFDictionary, nil) }

    func update(_ query: [CFString: Any], _ changes: [CFString: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, changes as CFDictionary)
    }

    func delete(_ query: [CFString: Any]) -> OSStatus { SecItemDelete(query as CFDictionary) }
}

/// The real store: the Keychain (docs/decisions.md, "AutoFill").
///
/// - **Addresses** are synchronizable generic-password items: iCloud Keychain carries them to the
///   user's other devices and back after a reinstall, end-to-end encrypted, with no server of
///   Plain's.
/// - **Cards** are two items each. The card itself (number, expiry, name; never a security code)
///   has an access control of `.userPresence` and `WhenPasscodeSetThisDeviceOnly`: the Secure
///   Enclave releases it only after Face ID, Touch ID or the passcode, each time, and it never
///   syncs or backs up. Its summary (brand, last four, expiry) is a plain device-only item, so
///   the suggestion bar and Settings list cards without an ask.
/// - **Every write goes to the app's own access group** (`appGroup`), never the group the app
///   shares with its extensions (`FixedChoices.autoFillKeychainAppOnly`). Builds before
///   2026-12-09 wrote with no group, which puts an item in the default group, the first of the
///   app's `keychain-access-groups`: the shared one. Reads look in both; an old item moves only
///   when the user saves it (or, for a card, fills it), never in the background
///   (docs/decisions.md, "AutoFill: the app's own Keychain group").
///
/// Every call runs on the store's own queue: a card's read blocks while the system asks.
public final class KeychainAutoFillStore: AutoFillStoring {
    private let queue = DispatchQueue(label: "plain.autofill.keychain", qos: .userInitiated)
    /// False only for the hardware probe (`probe()`): a read then never asks, so it shows what
    /// the Keychain gives with nobody there to answer.
    private let asks: Bool
    let keychain: any AutoFillKeychain
    /// `<team>.<bundle id>`: where every item is written. Nil in a build signed with no team.
    let appGroup: String?
    /// The group the app shares with its extensions (`PlainKeychainGroup`), where earlier builds'
    /// items are: cards there are found and deleted by naming it, never by listing (below).
    let sharedGroup: String?
    private let passcode: @Sendable () -> Bool

    public convenience init() {
        self.init(asks: true)
    }

    init(
        asks: Bool, keychain: any AutoFillKeychain = SystemKeychain(), appGroup: String? = KeychainAutoFillStore.appGroup(),
        sharedGroup: String? = KeychainAutoFillStore.sharedGroup(),
        hasPasscode: @escaping @Sendable () -> Bool = { LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) }
    ) {
        self.asks = asks
        self.keychain = keychain
        self.appGroup = appGroup
        self.sharedGroup = sharedGroup
        passcode = hasPasscode
    }

    /// The store the app uses: the Keychain, except in an isolated test run (UI and perf tests
    /// run on the owner's phone), which gets `isolated()` and never calls `SecItem*`.
    public static func make(isolated: Bool = TestIsolation.isActive, arguments: [String] = ProcessInfo.processInfo.arguments) -> any AutoFillStoring {
        isolated ? InMemoryAutoFillStore.isolated(arguments: arguments) : KeychainAutoFillStore()
    }

    private func run<T: Sendable>(_ name: StaticString, _ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                let interval = Signposts.signposter.beginInterval(Signposts.autoFillStore, "\(name)")
                defer { Signposts.signposter.endInterval(Signposts.autoFillStore, interval) }
                continuation.resume(with: Result { try work() })
            }
        }
    }

    static func check(_ status: OSStatus) throws {
        switch status {
        case errSecSuccess: return
        case errSecItemNotFound: throw AutoFillStoreError.notFound
        case errSecUserCanceled: throw AutoFillStoreError.cancelled
        case errSecAuthFailed: throw AutoFillStoreError.notAuthenticated
        default: throw AutoFillStoreError.keychain(status)
        }
    }

    /// Every copy of a kind's items (of one account, or all), in every group the process holds.
    /// `data` only for kinds without an access control; the rest are listed by attributes alone,
    /// with the system's ask switched off, so listing never asks for Face ID.
    func rows(_ item: AutoFillKeychainItem, account: String? = nil, data: Bool) throws -> [AutoFillKeychainRow] {
        var query = item.query(account: account)
        query[kSecReturnAttributes] = true
        query[kSecMatchLimit] = kSecMatchLimitAll
        if data, !item.needsUserPresence {
            query[kSecReturnData] = true
        } else {
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext] = context
        }
        let (status, out) = keychain.copyMatching(query)
        if status == errSecItemNotFound { return [] }
        try Self.check(status)
        return (out as? [[CFString: Any]] ?? []).compactMap(AutoFillKeychainRow.init)
    }

    /// Every item of a kind without an access control, one per account (`AutoFillKeychainRow.current`).
    private func all(_ item: AutoFillKeychainItem) throws -> [(account: String, data: Data)] {
        AutoFillKeychainRow.current(try rows(item, data: true), appGroup: appGroup).compactMap { row in
            row.data.map { (row.account, $0) }
        }
    }

    /// An address or a card summary: the app's copy is updated or added first; only after that
    /// went through is the account's copy in any other group deleted (`dropOtherCopies`).
    private func write(_ item: AutoFillKeychainItem, account: String, data: Data) throws {
        var attributes: [CFString: Any] = [kSecValueData: data, kSecAttrAccessible: item.accessible]
        var status = keychain.update(item.query(account: account, group: appGroup), attributes)
        if status == errSecItemNotFound {
            // Taking an earlier build's place: its first-saved date keeps the item where it was.
            if appGroup != nil, let old = try? rows(item, account: account, data: false).map(\.created).min() {
                attributes[kSecAttrGeneric] = AutoFillKeychainRow.firstSaved(old)
            }
            status = keychain.add(item.query(account: account, group: appGroup).merging(attributes) { _, new in new })
        }
        try Self.check(status)
        dropOtherCopies(item, account: account)
    }

    /// The account's copies outside the app's own group, deleted (by attributes: never asks). A
    /// failure is logged and never fails the save that called it; the next save of the same item
    /// tries again.
    private func dropOtherCopies(_ item: AutoFillKeychainItem, account: String) {
        guard let appGroup else { return }
        let groups: [String]
        do {
            groups = try rows(item, account: account, data: false).compactMap(\.group)
        } catch {
            Self.note("autofill.dropOldCopy", Self.status(error))
            return
        }
        for group in Set(groups) where group != appGroup {
            let status = keychain.delete(item.query(account: account, group: group))
            if status != errSecSuccess, status != errSecItemNotFound { Self.note("autofill.dropOldCopy", status) }
        }
    }

    private func delete(_ item: AutoFillKeychainItem, account: String) throws {
        // No group: every copy, in every group.
        let status = keychain.delete(item.query(account: account))
        if status != errSecItemNotFound { try Self.check(status) }
    }

    private var hasPasscode: Bool { passcode() }

    /// A Keychain failure for the diagnostics log: the site and the status, nothing of the item.
    static func note(_ site: StaticString, _ status: OSStatus) {
        WriteFailures.note(site, NSError(domain: NSOSStatusErrorDomain, code: Int(status)))
    }

    private static func status(_ error: any Error) -> OSStatus {
        if case AutoFillStoreError.keychain(let status) = error { return status }
        return errSecInternalError
    }

    // MARK: Addresses

    public func addresses() async throws -> [AutoFillAddress] {
        try await run("addresses") { [self] in
            try all(.address).compactMap { try? JSONDecoder().decode(AutoFillAddress.self, from: $0.data) }
        }
    }

    public func save(_ address: AutoFillAddress) async throws {
        try await run("saveAddress") { [self] in
            let existing = try all(.address)
            let isNew = !existing.contains { $0.account == address.id.uuidString }
            if isNew, existing.count >= FixedChoices.autoFillAddressLimit { throw AutoFillStoreError.full }
            try write(.address, account: address.id.uuidString, data: JSONEncoder().encode(address))
        }
    }

    public func deleteAddress(_ id: UUID) async throws {
        try await run("deleteAddress") { [self] in try delete(.address, account: id.uuidString) }
    }

    // MARK: Cards

    public func canKeepCards() async -> Bool {
        (try? await run("passcode") { [self] in hasPasscode }) ?? false
    }

    public func cards() async throws -> [PaymentCardSummary] {
        try await run("cards") { [self] in
            let summaries = try all(.cardSummary)
            // The passcode was removed: iOS deleted the cards with it, and their summaries go too.
            guard hasPasscode else {
                for summary in summaries { try? delete(.cardSummary, account: summary.account) }
                return []
            }
            sweepNumbers(keeping: Set(summaries.map(\.account)))
            return summaries.compactMap { try? JSONDecoder().decode(PaymentCardSummary.self, from: $0.data) }
        }
    }

    /// The summary is the card's existence: a number (under the card's account or its second
    /// account) whose card has no summary in any group was left by a save or a delete that was cut
    /// short, and goes, in whichever group it is (cards never sync, so no other device's edit can
    /// be behind it). Listed by attributes alone, with the system's ask switched off (`rows`), so
    /// the sweep never shows Face ID or Touch ID. A phone may refuse that listing for guarded
    /// items (the probe's "guarded listing" line says which); then nothing is deleted, and a number
    /// without a summary still never fills (`card(_:reason:)` needs the summary first).
    private func sweepNumbers(keeping cards: Set<String>) {
        guard let numbers = try? rows(.card, data: false) else { return }
        for number in numbers {
            let card = number.account.hasSuffix(Self.replacingSuffix) ? String(number.account.dropLast(Self.replacingSuffix.count)) : number.account
            guard !cards.contains(card) else { continue }
            var query = AutoFillKeychainItem.card.query(account: number.account)
            if let group = number.group { query[kSecAttrAccessGroup] = group }
            let status = keychain.delete(query)
            if status != errSecSuccess, status != errSecItemNotFound { Self.note("autofill.card.sweep", status) }
        }
    }

    /// Saving a card: the number first, then the summary (the summary is the card's existence, so
    /// a cut-short save leaves at most a number with no summary, which the next listing sweeps).
    /// A new card whose summary could not be written loses its number again and the save fails.
    /// An edit writes the summary only after the number swap ended (`writeCard`); if the swap
    /// failed, the save fails and the old summary stays, in front of a number that still fills.
    public func save(_ card: PaymentCard) async throws {
        try await run("saveCard") { [self] in
            guard hasPasscode else { throw AutoFillStoreError.noPasscode }
            let account = card.id.uuidString
            let existing = try all(.cardSummary)
            let isNew = !existing.contains { $0.account == account }
            if isNew, existing.count >= FixedChoices.autoFillCardLimit { throw AutoFillStoreError.full }
            try writeCard(account: account, data: JSONEncoder().encode(card))
            do {
                try write(.cardSummary, account: account, data: JSONEncoder().encode(card.summary))
            } catch {
                if isNew {
                    for number in [account, Self.replacing(account)] {
                        let status = keychain.delete(AutoFillKeychainItem.card.query(account: number, group: appGroup))
                        if status != errSecSuccess, status != errSecItemNotFound { Self.note("autofill.card.undo", status) }
                    }
                }
                // An edit: the new number is in place behind the old summary, which the card's
                // next fill rewrites (`card(_:reason:)`).
                throw error
            }
        }
    }

    static let replacingSuffix = ".replacing"

    /// Where a card's new data waits while it replaces the old (`writeCard`).
    static func replacing(_ account: String) -> String { account + replacingSuffix }

    /// A card's number, expiry and name, under its access control. Replacing a guarded item by
    /// update would ask for Face ID, and adding asks nothing, so no copy of the card is deleted
    /// before another copy with the new data is safely in the Keychain:
    /// - The card has its own item in the app's group: the new data is added under a second
    ///   account (`replacing`; if that fails, nothing changed), the old item deleted, the new data
    ///   added under the card's account, and the second account deleted. If that last add fails
    ///   the save fails; the new data stays under the second account, which a fill reads and puts
    ///   back (`card(_:reason:)`).
    /// - It has not (a new card, an earlier build's, or a replacement cut short): the new data is
    ///   added under the card's account; only after that are the second account and any copy
    ///   outside the app's group deleted.
    ///
    /// Whether the card has its own item is learned from the add itself (a duplicate), never by
    /// listing: on a phone, listing a guarded item, even by attributes, needs the ask.
    private func writeCard(account: String, data: Data) throws {
        let item = AutoFillKeychainItem.card
        let temporary = Self.replacing(account)
        func add(_ account: String) throws -> OSStatus {
            let attributes: [CFString: Any] = [kSecValueData: data, kSecAttrAccessControl: try Self.userPresence(item)]
            return keychain.add(item.query(account: account, group: appGroup).merging(attributes) { _, new in new })
        }
        let first = try add(account)
        if first == errSecDuplicateItem {
            // The card's own item is safe where it is, so a second account left by an earlier
            // save that was cut short can go first.
            let stale = keychain.delete(item.query(account: temporary))
            if stale != errSecSuccess, stale != errSecItemNotFound { try Self.check(stale) }
            try Self.check(add(temporary))
            let deleted = keychain.delete(item.query(account: account, group: appGroup))
            guard deleted == errSecSuccess || deleted == errSecItemNotFound else {
                let undone = keychain.delete(item.query(account: temporary, group: appGroup))
                if undone != errSecSuccess, undone != errSecItemNotFound { Self.note("autofill.card.replace", undone) }
                throw AutoFillStoreError.keychain(deleted)
            }
            try Self.check(add(account))
        } else {
            try Self.check(first)
        }
        let leftover = keychain.delete(item.query(account: temporary))
        if leftover != errSecSuccess, leftover != errSecItemNotFound { Self.note("autofill.card.replace", leftover) }
        dropOldCard(account)
    }

    /// An earlier build's copy of a card in the shared group, deleted by naming the group (a delete
    /// never asks). Logged if it fails; the next save or fill tries again.
    private func dropOldCard(_ account: String) {
        guard let appGroup, let sharedGroup, sharedGroup != appGroup else { return }
        let status = keychain.delete(AutoFillKeychainItem.card.query(account: account, group: sharedGroup))
        if status != errSecSuccess, status != errSecItemNotFound { Self.note("autofill.dropOldCopy", status) }
    }

    static func userPresence(_ item: AutoFillKeychainItem) throws -> SecAccessControl {
        var error: Unmanaged<CFError>?
        guard let control = SecAccessControlCreateWithFlags(nil, item.accessible, .userPresence, &error) else {
            throw AutoFillStoreError.keychain(errSecParam)
        }
        return control
    }

    public func card(_ id: UUID, reason: String) async throws -> PaymentCard {
        let asks = asks
        return try await run("card") { [self] in
            guard hasPasscode else { throw AutoFillStoreError.noPasscode }
            let account = id.uuidString
            let temporary = Self.replacing(account)
            // No summary, no card: a number left by a cut-short save or delete never fills.
            let summaries = try rows(.cardSummary, account: account, data: true)
            guard let stored = AutoFillKeychainRow.current(summaries, appGroup: appGroup).first else { throw AutoFillStoreError.notFound }
            // Where the card is: tried in order, each a read that asks only if the item is there
            // (a missing item answers "not found" without an ask), so the person is asked once,
            // for the copy found first: the card's own item in the app's group, a replacement cut
            // short, then an earlier build's copy wherever it is. Nothing guarded is listed first:
            // on a phone even an attribute listing of a guarded item needs the ask, and with the
            // ask switched off it is refused.
            let candidates: [(account: String, group: String?)] = appGroup.map { [(account, $0), (temporary, $0), (account, nil)] }
                ?? [(account, nil), (temporary, nil)]
            let context = LAContext()
            context.localizedReason = reason
            context.interactionNotAllowed = !asks
            var found: (data: Data, source: (account: String, group: String?))?
            for candidate in candidates {
                var query = AutoFillKeychainItem.card.query(account: candidate.account, group: candidate.group)
                query[kSecReturnData] = true
                query[kSecReturnAttributes] = true
                query[kSecMatchLimit] = kSecMatchLimitOne
                // An unauthenticated context: the Keychain itself asks, and only it releases the data.
                query[kSecUseAuthenticationContext] = context
                let (status, out) = keychain.copyMatching(query)
                if status == errSecItemNotFound { continue }
                try Self.check(status)
                let row = out as? [CFString: Any]
                guard let data = row?[kSecValueData] as? Data else { throw AutoFillStoreError.notFound }
                found = (data, (candidate.account, row?[kSecAttrAccessGroup] as? String ?? candidate.group))
                break
            }
            guard let found else {
                // Its summary outlived it (the passcode was removed and set again).
                try? delete(.cardSummary, account: account)
                throw AutoFillStoreError.notFound
            }
            guard let card = try? JSONDecoder().decode(PaymentCard.self, from: found.data) else { throw AutoFillStoreError.notFound }
            let source = found.source
            // Read now that the user said yes: the card goes to its place.
            let inPlace = source.account == account && (appGroup == nil || source.group == appGroup)
            if !inPlace {
                settleCard(account: account, data: found.data, from: source)
            } else {
                // Leftovers beside the card's own item, deleted by name (a delete never asks): a
                // second account from a replacement, an earlier build's copy.
                let status = keychain.delete(AutoFillKeychainItem.card.query(account: temporary, group: appGroup))
                if status != errSecSuccess, status != errSecItemNotFound { Self.note("autofill.card.replace", status) }
                dropOldCard(account)
            }
            // The summary follows the number: rewritten when it says something else (an edit cut
            // short after the number), or when it is still outside the app's group. If a summary
            // that says something else can't be rewritten, the fill fails too, so the list never
            // shows one card and fills another; the number stays, and the next fill tries again.
            // A summary that only could not move stays correct where it is: the fill goes on.
            let shown = stored.data.flatMap { try? JSONDecoder().decode(PaymentCardSummary.self, from: $0) }
            let stale = shown != card.summary
            if stale || (appGroup != nil && summaries.contains { $0.group != appGroup }) {
                do {
                    try write(.cardSummary, account: account, data: JSONEncoder().encode(card.summary))
                } catch {
                    Self.note("autofill.card.summary", Self.status(error))
                    if stale { throw error }
                }
            }
            return card
        }
    }

    /// The card's data, just read from `source` (an earlier build's copy, or a replacement cut
    /// short): added under the card's own account in its place with the same access control
    /// (adding asks nothing); only then is `source` deleted, by its exact account and group, and
    /// any other copy outside the app's group. Any failure leaves `source`, which still fills.
    private func settleCard(account: String, data: Data, from source: (account: String, group: String?)) {
        guard let control = try? Self.userPresence(.card) else { return }
        var add = AutoFillKeychainItem.card.query(account: account, group: appGroup)
        add[kSecValueData] = data
        add[kSecAttrAccessControl] = control
        let status = keychain.add(add)
        guard status == errSecSuccess else {
            Self.note("autofill.card.move", status)
            return
        }
        // The copy that was read, by its exact account and group (no group: a build with no team,
        // where only the second account can be the source).
        if source.account != account || (source.group != nil && source.group != appGroup) {
            var query = AutoFillKeychainItem.card.query(account: source.account)
            if let group = source.group { query[kSecAttrAccessGroup] = group }
            let deleted = keychain.delete(query)
            if deleted != errSecSuccess, deleted != errSecItemNotFound { Self.note("autofill.card.move", deleted) }
        }
        dropOldCard(account)
    }

    /// The summary first: once it is gone the card is gone, whatever else fails (a number left
    /// behind is swept at the next listing, and never fills without a summary). If the summary
    /// can't be deleted the numbers stay too, so a listed card always fills. After it, every step
    /// runs even if one before it failed; the first failure is reported once at the end.
    public func deleteCard(_ id: UUID) async throws {
        try await run("deleteCard") { [self] in
            let account = id.uuidString
            let summary = keychain.delete(AutoFillKeychainItem.cardSummary.query(account: account))
            if summary != errSecSuccess, summary != errSecItemNotFound {
                Self.note("autofill.card.delete", summary)
                throw AutoFillStoreError.keychain(summary)
            }
            var failure: OSStatus?
            for name in [Self.replacing(account), account] {
                let status = keychain.delete(AutoFillKeychainItem.card.query(account: name))
                guard status != errSecSuccess, status != errSecItemNotFound else { continue }
                Self.note("autofill.card.delete", status)
                failure = failure ?? status
            }
            if let failure { throw AutoFillStoreError.keychain(failure) }
        }
    }

    #if DEBUG
    /// Whether a guarded card item is in `group`, without asking: a read with the ask switched
    /// off answers "not found", or "would ask" (or, where access control is skipped, the data).
    static func cardIsIn(account: String, group: String) -> Bool {
        var query = AutoFillKeychainItem.card.query(account: account, group: group)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext] = context
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }

    /// The person-driven half of the probe (a button under the probe's report): a test card is
    /// written the way builds before 2026-12-09 wrote it (no group), then filled through the real
    /// store, which asks (Face ID, Touch ID or the passcode). One line: whether the ask came and
    /// released it, and where the card is afterwards. The test card is removed either way.
    public static func probeFillOldCard() async -> String {
        let store = KeychainAutoFillStore()
        let old = PaymentCard(number: "4242424242424242", expiryMonth: 5, expiryYear: 2099, holderName: "Plain Probe")
        let account = old.id.uuidString
        var add = AutoFillKeychainItem.card.query(account: account)
        add[kSecValueData] = (try? JSONEncoder().encode(old)) ?? Data()
        guard let control = try? userPresence(.card) else { return "old card: no access control" }
        add[kSecAttrAccessControl] = control
        var summary = AutoFillKeychainItem.cardSummary.query(account: account)
        summary[kSecValueData] = (try? JSONEncoder().encode(old.summary)) ?? Data()
        summary[kSecAttrAccessible] = AutoFillKeychainItem.cardSummary.accessible
        let added = SecItemAdd(add as CFDictionary, nil), listed = SecItemAdd(summary as CFDictionary, nil)
        let line: String
        if added != errSecSuccess || listed != errSecSuccess {
            line = "old card: not written \(added) \(listed)"
        } else {
            do {
                let card = try await store.card(old.id, reason: "Fill test card")
                let place = [("app", store.appGroup), ("shared", store.sharedGroup)].compactMap { name, group in
                    group.flatMap { cardIsIn(account: account, group: $0) ? name : nil }
                }.joined(separator: "+")
                line = "old card: read with ask \(card == old ? "ok" : "wrong card"), now in \(place.isEmpty ? "gone" : place)"
            } catch {
                line = "old card: read with ask failed \(error)"
            }
        }
        try? await store.deleteCard(old.id)
        return line
    }

    /// The check of the real Keychain on a phone (the simulator's skips access control): saves a
    /// test card and a test address, shows that the card is listed but not readable with nobody
    /// answering the ask, that both are in the app's own group, and that an item written the way
    /// builds before 2026-12-09 wrote it stays where it is until it is saved again. Removes them
    /// all. One line per step, for `AutoFillDeviceTests`. Test numbers only; nothing of the
    /// user's is read or changed.
    public static func probe() async -> String {
        let store = KeychainAutoFillStore(asks: false)
        var lines: [String] = []
        let hasPasscode = await store.canKeepCards()
        lines.append("passcode: \(hasPasscode ? "set" : "none")")
        lines.append("app group: \(store.appGroup == nil ? "none" : "set")")
        // Which groups hold an item: "app" (the app's own), "shared" (the extensions' too).
        let shared = Bundle.main.object(forInfoDictionaryKey: "PlainKeychainGroup") as? String
        func groups(_ item: AutoFillKeychainItem, _ account: String) -> String {
            // A guarded item is not listed (that can need the ask): each group is tried by a read
            // with the ask switched off, which says "not found" or "would ask".
            if item.needsUserPresence {
                let found = [("app", store.appGroup), ("shared", shared)].compactMap { name, group -> String? in
                    guard let group else { return nil }
                    return cardIsIn(account: account, group: group) ? name : nil
                }
                return found.isEmpty ? "gone" : found.joined(separator: "+")
            }
            let found = ((try? store.rows(item, account: account, data: false)) ?? []).map { row in
                row.group == nil ? "none" : row.group == store.appGroup ? "app" : row.group == shared ? "shared" : "other"
            }
            return found.isEmpty ? "gone" : found.sorted().joined(separator: "+")
        }
        // As builds before 2026-12-09 wrote: no group, so the default (shared) one.
        func addOldStyle(_ item: AutoFillKeychainItem, _ account: String, _ data: Data) -> OSStatus {
            var add = item.query(account: account)
            add[kSecValueData] = data
            if item.needsUserPresence {
                guard let control = try? userPresence(item) else { return errSecParam }
                add[kSecAttrAccessControl] = control
            } else {
                add[kSecAttrAccessible] = item.accessible
            }
            return SecItemAdd(add as CFDictionary, nil)
        }
        let card = PaymentCard(number: "4242424242424242", expiryMonth: 3, expiryYear: 2099, holderName: "Plain Probe")
        do {
            try await store.save(card)
            lines.append("save card: ok")
        } catch AutoFillStoreError.noPasscode {
            lines.append("save card: refused, no passcode")
        } catch {
            lines.append("save card: failed \(error)")
        }
        if hasPasscode {
            let listed = ((try? await store.cards()) ?? []).contains { $0.id == card.id && $0.lastFour == "4242" }
            lines.append("listed without ask: \(listed ? "yes" : "no")")
            do {
                _ = try await store.card(card.id, reason: "Plain probe")
                lines.append("read without ask: READ")
            } catch AutoFillStoreError.keychain(let status) where status == errSecInteractionNotAllowed {
                lines.append("read without ask: refused")
            } catch {
                lines.append("read without ask: other \(error)")
            }
            // The raw item, asked for with no context at all and the system's ask switched off.
            var query = AutoFillKeychainItem.card.query(account: card.id.uuidString)
            query[kSecReturnData] = true
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext] = context
            var out: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &out)
            lines.append("raw read: \(status == errSecInteractionNotAllowed ? "refused" : "status \(status)")")
            lines.append("card in: \(groups(.card, card.id.uuidString)), summary in: \(groups(.cardSummary, card.id.uuidString))")
            // Whether this phone lists guarded items by attributes with the ask switched off: the
            // number sweep depends on it, the fill does not.
            do {
                _ = try store.rows(.card, account: card.id.uuidString, data: false)
                lines.append("guarded listing: ok")
            } catch AutoFillStoreError.keychain(let status) {
                lines.append("guarded listing: refused \(status)")
            } catch {
                lines.append("guarded listing: \(error)")
            }
            // Saved again: the replacement keeps one item, in the app's group.
            var renamed = card
            renamed.holderName = "Plain Probe Two"
            let resaved = (try? await store.save(renamed)) != nil
            lines.append("card saved again: \(resaved ? groups(.card, card.id.uuidString) : "failed"), second \(groups(.card, replacing(card.id.uuidString)))")
            // An earlier build's card: listed, left where it is, and moved by a save.
            let old = PaymentCard(number: "4242424242424242", expiryMonth: 4, expiryYear: 2099, holderName: "Plain Probe")
            let account = old.id.uuidString
            _ = addOldStyle(.card, account, (try? JSONEncoder().encode(old)) ?? Data())
            _ = addOldStyle(.cardSummary, account, (try? JSONEncoder().encode(old.summary)) ?? Data())
            let oldListed = ((try? await store.cards()) ?? []).contains { $0.id == old.id }
            lines.append("old card: \(groups(.card, account)), summary \(groups(.cardSummary, account)), listed \(oldListed ? "yes" : "no")")
            _ = try? await store.save(old)
            lines.append("old card saved: \(groups(.card, account)), summary \(groups(.cardSummary, account))")
            try? await store.deleteCard(old.id)
        }
        try? await store.deleteCard(card.id)
        let gone = !((try? await store.cards()) ?? []).contains { $0.id == card.id }
        lines.append("card removed: \(gone ? "yes" : "no")")
        let address = AutoFillAddress(givenName: "Plain", familyName: "Probe", line1: "1 Probe Street", city: "Testville", postalCode: "00000")
        do {
            try await store.save(address)
            let kept = try await store.addresses().contains { $0.id == address.id }
            lines.append("address in: \(groups(.address, address.id.uuidString))")
            try await store.deleteAddress(address.id)
            let removed = try await !store.addresses().contains { $0.id == address.id }
            lines.append("address: \(kept && removed ? "saved, listed, removed" : "kept \(kept) removed \(removed)")")
        } catch {
            lines.append("address: failed \(error)")
        }
        // An earlier build's address: listed once, left where it is, moved by a save.
        let old = AutoFillAddress(givenName: "Plain", familyName: "Probe", line1: "2 Probe Street", city: "Testville", postalCode: "00000")
        let added = addOldStyle(.address, old.id.uuidString, (try? JSONEncoder().encode(old)) ?? Data())
        let listed = ((try? await store.addresses()) ?? []).filter { $0.id == old.id }.count
        lines.append("old address: \(added == errSecSuccess ? groups(.address, old.id.uuidString) : "status \(added)"), listed \(listed)")
        var edited = old
        edited.city = "Probeville"
        _ = try? await store.save(edited)
        let after = ((try? await store.addresses()) ?? []).filter { $0.id == old.id }
        lines.append("old address saved: \(groups(.address, old.id.uuidString)), listed \(after.count)\(after.first?.city == "Probeville" ? ", edited" : "")")
        try? await store.deleteAddress(old.id)
        lines.append("old address removed: \(groups(.address, old.id.uuidString) == "gone" ? "yes" : "no")")
        return lines.joined(separator: "\n")
    }
    #endif
}
#endif

extension InMemoryAutoFillStore {
    /// `-PlainAutoFillSeed address,card,cards` (isolated runs): the store starts with a test
    /// address, one test card or two. Test numbers only (4242…, 5555…4444).
    public static let seedArgument = "-PlainAutoFillSeed"
    /// `-PlainAutoFillAuth cancel|fail|none` (isolated runs): what the stand-in for Face ID
    /// answers (default: yes), or `none` for a device with no passcode.
    public static let authArgument = "-PlainAutoFillAuth"

    public static let testAddress = AutoFillAddress(
        id: UUID(uuidString: "00000000-0000-4000-8000-0000000000A1")!, givenName: "Ada", familyName: "Lovelace",
        line1: "1 Infinite Loop", line2: "Suite 4", city: "Cupertino", state: "CA", postalCode: "95014", country: "US",
        phone: "(408) 555-0100", email: "ada@example.com"
    )
    public static let testCards = [
        PaymentCard(
            id: UUID(uuidString: "00000000-0000-4000-8000-0000000000C1")!, number: "4242424242424242", expiryMonth: 3,
            expiryYear: 2029, holderName: "Ada Lovelace"
        ),
        PaymentCard(
            id: UUID(uuidString: "00000000-0000-4000-8000-0000000000C2")!, number: "5555555555554444", expiryMonth: 11,
            expiryYear: 2030, holderName: "Ada Lovelace"
        ),
    ]

    static func isolated(arguments: [String]) -> InMemoryAutoFillStore {
        func value(after flag: String) -> String {
            arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil } ?? ""
        }
        let seed = Set(value(after: seedArgument).split(separator: ",").map(String.init))
        let auth = value(after: authArgument)
        let cards = seed.contains("cards") ? testCards : seed.contains("card") ? [testCards[0]] : []
        return InMemoryAutoFillStore(
            addresses: seed.contains("address") ? [testAddress] : [], cards: cards, hasPasscode: auth != "none"
        ) { _ in
            // The system's sheet takes a moment; so does its stand-in, so a capture can see the wait.
            try? await Task.sleep(for: .milliseconds(150))
            switch auth {
            case "cancel": return .failure(.cancelled)
            case "fail": return .failure(.notAuthenticated)
            default: return .success(())
            }
        }
    }
}
