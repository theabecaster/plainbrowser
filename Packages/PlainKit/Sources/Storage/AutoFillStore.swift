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
    /// A context for one Keychain call: unauthenticated, so the Keychain itself asks (`asks`), or
    /// with the ask switched off. A new one each time in the app: a context that once passed the
    /// ask would let later reads through without one.
    private let makeContext: @Sendable (_ asks: Bool, _ reason: String?) -> LAContext

    public convenience init() {
        self.init(asks: true)
    }

    init(
        asks: Bool, keychain: any AutoFillKeychain = SystemKeychain(), appGroup: String? = KeychainAutoFillStore.appGroup(),
        sharedGroup: String? = KeychainAutoFillStore.sharedGroup(),
        context: @escaping @Sendable (_ asks: Bool, _ reason: String?) -> LAContext = KeychainAutoFillStore.freshContext,
        hasPasscode: @escaping @Sendable () -> Bool = { LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) }
    ) {
        makeContext = context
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

    static func freshContext(asks: Bool, reason: String?) -> LAContext {
        let context = LAContext()
        context.interactionNotAllowed = !asks
        if let reason { context.localizedReason = reason }
        return context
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
        } else if item.needsUserPresence {
            query[kSecUseAuthenticationContext] = makeContext(false, nil)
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

    // MARK: Cards: the summary item is the journal
    //
    // A card is two items: its number (guarded by `.userPresence`) and its summary (plain, what
    // lists show). A phone refuses to list a guarded item without the ask, so nothing here ever
    // lists a number: every step is recorded in the summary (`AutoFillCardRecord`), and numbers
    // are only added, read with the ask, or deleted by their account. The card's own number is
    // `<id>`; an edit puts the new one under `<id>.replacing` first.
    //
    // What is shown is always what fills: a record is shown only once the number its state
    // points to holds the shown card (live: `<id>`; replacing: `<id>.replacing`, else `<id>`).

    public func cards() async throws -> [PaymentCardSummary] {
        try await run("cards") { [self] in
            let records = try cardRecords()
            // The passcode was removed: iOS deleted the cards with it, and their summaries go too.
            guard hasPasscode else {
                for record in records { try? delete(.cardSummary, account: record.account) }
                return []
            }
            var shown: [PaymentCardSummary] = []
            for (account, record, _) in records {
                switch record.journal {
                case .adding, .deleting:
                    // A save or a delete cut short: finished now, by account (deletes never ask).
                    finishRemoval(account)
                case .unknown:
                    // A later build's state: not shown, and left as it is.
                    continue
                case .replacing:
                    shown.append(record.summary)
                case nil:
                    if record.tidy, removeNumber(Self.replacing(account)) {
                        var tidied = record
                        tidied.tidy = false
                        do { try write(.cardSummary, account: account, data: tidied.data) } catch { Self.note("autofill.card.journal", Self.status(error)) }
                    }
                    shown.append(record.summary)
                }
            }
            return shown
        }
    }

    /// Every card record, one per account (the app's copy first), oldest first.
    private func cardRecords() throws -> [(account: String, record: AutoFillCardRecord, group: String?)] {
        AutoFillKeychainRow.current(try rows(.cardSummary, data: true), appGroup: appGroup).compactMap { row in
            guard let data = row.data, let record = AutoFillCardRecord(data: data) else { return nil }
            return (row.account, record, row.group)
        }
    }

    func cardRecord(_ account: String) throws -> (record: AutoFillCardRecord, group: String?)? {
        AutoFillKeychainRow.current(try rows(.cardSummary, account: account, data: true), appGroup: appGroup).first.flatMap { row in
            row.data.flatMap(AutoFillCardRecord.init(data:)).map { ($0, row.group) }
        }
    }

    private func writeRecord(_ account: String, _ record: AutoFillCardRecord) throws {
        try write(.cardSummary, account: account, data: record.data)
    }

    /// A number added under `account` in the app's group, with its access control (adding asks nothing).
    private func addNumber(_ account: String, _ data: Data) -> OSStatus {
        guard let control = try? Self.userPresence(.card) else { return errSecParam }
        var add = AutoFillKeychainItem.card.query(account: account, group: appGroup)
        add[kSecValueData] = data
        add[kSecAttrAccessControl] = control
        return keychain.add(add)
    }

    /// A number deleted under `account` in every group (a delete never asks). True when none is left.
    @discardableResult
    private func removeNumber(_ account: String) -> Bool {
        let status = keychain.delete(AutoFillKeychainItem.card.query(account: account))
        guard status == errSecSuccess || status == errSecItemNotFound else {
            Self.note("autofill.card.delete", status)
            return false
        }
        return true
    }

    /// Whether a number is under `account` in the app's group, without asking: a read with the ask
    /// switched off answers "not found", or "would ask" (or, where access control is skipped, the data).
    private func hasNumber(_ account: String) throws -> Bool {
        var query = AutoFillKeychainItem.card.query(account: account, group: appGroup)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        query[kSecUseAuthenticationContext] = makeContext(false, nil)
        let status = keychain.copyMatching(query).status
        switch status {
        case errSecItemNotFound: return false
        case errSecSuccess, errSecInteractionNotAllowed: return true
        default: throw AutoFillStoreError.keychain(status)
        }
    }

    /// A card's numbers and then its record, deleted by account. Anything left stays journaled
    /// (adding or deleting) and is finished at the next listing.
    private func finishRemoval(_ account: String) {
        guard removeNumber(Self.replacing(account)), removeNumber(account) else { return }
        let status = keychain.delete(AutoFillKeychainItem.cardSummary.query(account: account))
        if status != errSecSuccess, status != errSecItemNotFound { Self.note("autofill.card.delete", status) }
    }

    public func save(_ card: PaymentCard) async throws {
        try await run("saveCard") { [self] in
            guard hasPasscode else { throw AutoFillStoreError.noPasscode }
            let account = card.id.uuidString
            let data = try JSONEncoder().encode(card)
            let records = try cardRecords()
            if let existing = records.first(where: { $0.account == account }), existing.record.isShown {
                try editCard(account, data: data, summary: card.summary, current: existing.record)
                return
            }
            guard records.filter(\.record.isShown).count < FixedChoices.autoFillCardLimit else { throw AutoFillStoreError.full }
            try addCard(account, data: data, summary: card.summary, leftover: records.contains { $0.account == account })
        }
    }

    /// A new card: its record first (adding: hidden), then the number, then the record live. A
    /// failure undoes what it can; anything left is still journaled "adding" and goes at the next
    /// listing, so a failed save never leaves a card.
    private func addCard(_ account: String, data: Data, summary: PaymentCardSummary, leftover: Bool) throws {
        if leftover { finishRemoval(account) }
        try writeRecord(account, AutoFillCardRecord(summary, journal: .adding))
        // Hidden while adding, so a number left under the account (an earlier build's crash) goes.
        let added = removeNumber(Self.replacing(account)) && removeNumber(account) ? addNumber(account, data) : errSecIO
        guard added == errSecSuccess else {
            finishRemoval(account)
            throw AutoFillStoreError.keychain(added)
        }
        do {
            try writeRecord(account, AutoFillCardRecord(summary))
        } catch {
            finishRemoval(account)
            throw error
        }
    }

    /// An edit. Replacing a guarded item by update would ask, so the new number is added beside
    /// the old one and the record commits the switch:
    /// 1. The new number under `<id>.replacing`. 2. The record, replacing, with the new fields:
    /// the commit point. Before it, a failure removes the new number and the old card stays shown
    /// and filling; after it, the new card is shown and a fill reads `<id>.replacing`.
    /// 3. `<id>` deleted, 4. the new number added under it, 5. `<id>.replacing` deleted, 6. the
    /// record live. A failure after the commit leaves the record replacing; the next fill finishes.
    ///
    /// Before step 1 the record is written live and `tidy` (unless it already is), so nothing reads
    /// `<id>.replacing` before the commit, and a new number left there is deleted at the next listing.
    ///
    /// An edit of a card still replacing whose shown number is under `<id>.replacing` uses `<id>`
    /// for the new number instead (`<id>` is not read while replacing): `<id>` deleted, the new
    /// number added there, then the record live (the commit point) with `<id>.replacing` left to
    /// delete (`tidy`).
    private func editCard(_ account: String, data: Data, summary: PaymentCardSummary, current: AutoFillCardRecord) throws {
        let second = Self.replacing(account)
        if current.journal == .replacing, try hasNumber(second) {
            guard removeNumber(account) else { throw AutoFillStoreError.keychain(errSecIO) }
            try Self.check(addNumber(account, data))
            try writeRecord(account, AutoFillCardRecord(summary, tidy: true))
            if removeNumber(second) { try? writeRecord(account, AutoFillCardRecord(summary)) }
            return
        }
        // From here the card's number is under `<id>`: live, or replacing with the swap's number
        // already moved there. The record goes live first and marked `tidy`, so `<id>.replacing`
        // is not read until this edit commits, and a new number left there by an edit cut short
        // before its commit is deleted at the next listing.
        if current.journal != nil || !current.tidy {
            try writeRecord(account, AutoFillCardRecord(current.summary, tidy: true))
        }
        guard removeNumber(second) else { throw AutoFillStoreError.keychain(errSecIO) }
        try Self.check(addNumber(second, data))
        do {
            try writeRecord(account, AutoFillCardRecord(summary, journal: .replacing))
        } catch {
            removeNumber(second)
            throw error
        }
        // Committed: the rest is the swap, which a fill finishes if anything here fails.
        finishSwap(account, data: data, from: second, record: AutoFillCardRecord(summary))
    }

    /// Moves a replacing card's number from `source` to `<id>` and sets the record live. Stops at
    /// the first failure (logged); the record stays replacing and the next fill goes on from there.
    private func finishSwap(_ account: String, data: Data, from source: String, record: AutoFillCardRecord) {
        if source != account {
            guard removeNumber(account) else { return }
            let added = addNumber(account, data)
            guard added == errSecSuccess else { return Self.note("autofill.card.replace", added) }
        }
        guard removeNumber(Self.replacing(account)) else { return }
        do { try writeRecord(account, record) } catch { Self.note("autofill.card.journal", Self.status(error)) }
    }

    static let replacingSuffix = ".replacing"

    /// Where an edited card's new number waits (`editCard`).
    static func replacing(_ account: String) -> String { account + replacingSuffix }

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
            let second = Self.replacing(account)
            // The record says what is shown and where its number is; hidden or absent, nothing fills.
            guard let entry = try cardRecord(account), entry.record.isShown else { throw AutoFillStoreError.notFound }
            let record = entry.record, recordGroup = entry.group
            // Each try is a read that asks only if the item is there (a missing item answers "not
            // found" without an ask), so the person is asked once, for the number the record shows.
            // Replacing: only where an edit puts numbers (the app's group). Live: the app's group,
            // then any group (an earlier build's copy).
            let candidates: [(account: String, group: String?)] = record.journal == .replacing
                ? [(second, appGroup), (account, appGroup)]
                : appGroup.map { [(account, $0), (account, nil)] } ?? [(account, nil)]
            let context = makeContext(asks, reason)
            var found: (data: Data, account: String, group: String?)?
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
                found = (data, candidate.account, row?[kSecAttrAccessGroup] as? String ?? candidate.group)
                break
            }
            guard let found else {
                // Its record outlived it (the passcode was removed and set again).
                try? delete(.cardSummary, account: account)
                throw AutoFillStoreError.notFound
            }
            guard let card = try? JSONDecoder().decode(PaymentCard.self, from: found.data) else { throw AutoFillStoreError.notFound }
            // Read now that the user said yes: the rest is housekeeping that asks nothing.
            if record.journal == .replacing {
                var live = record
                live.journal = nil
                finishSwap(account, data: found.data, from: found.account, record: live)
            } else if let appGroup, found.group != appGroup {
                // An earlier build's number: added to the app's group, then the old one deleted by
                // its exact group.
                let added = addNumber(account, found.data)
                if added == errSecSuccess {
                    // Only by its exact group: with none known, a delete would take the new copy too.
                    if let group = found.group ?? sharedGroup, group != appGroup {
                        let deleted = keychain.delete(AutoFillKeychainItem.card.query(account: account, group: group))
                        if deleted != errSecSuccess, deleted != errSecItemNotFound { Self.note("autofill.card.move", deleted) }
                    }
                } else {
                    Self.note("autofill.card.move", added)
                }
            } else if let appGroup, let sharedGroup, sharedGroup != appGroup {
                // A copy an earlier build left beside the app's (a delete that failed): by name.
                let deleted = keychain.delete(AutoFillKeychainItem.card.query(account: account, group: sharedGroup))
                if deleted != errSecSuccess, deleted != errSecItemNotFound { Self.note("autofill.card.move", deleted) }
            }
            // An earlier build's record: moved to the app's group as it is; a copy of it left
            // beside the app's (a delete that failed) goes.
            if let appGroup, record.journal == nil {
                if recordGroup != appGroup {
                    do { try writeRecord(account, record) } catch { Self.note("autofill.card.journal", Self.status(error)) }
                } else {
                    dropOtherCopies(.cardSummary, account: account)
                }
            }
            return card
        }
    }

    /// The record first, as deleting (hidden): from then on the card is gone. Then its numbers and
    /// the record, by account; anything left is finished at the next listing.
    public func deleteCard(_ id: UUID) async throws {
        try await run("deleteCard") { [self] in
            let account = id.uuidString
            if let record = try cardRecord(account)?.record {
                var deleting = record
                deleting.journal = .deleting
                deleting.tidy = false
                try writeRecord(account, deleting)
            }
            finishRemoval(account)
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
            // fill never depends on it; it is reported for the record.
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
            let journal = (try? store.cardRecord(card.id.uuidString))??.record.journal
            lines.append("record after edit: \(journal.map(\.rawValue) ?? "live")")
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
