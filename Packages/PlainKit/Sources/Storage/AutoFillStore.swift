import BrowserCore
import Foundation
import os
import PerfSignposts
import Synchronization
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
/// - **Every item is in the app's own access group** (`appGroup`), never the group the app shares
///   with its extensions (`FixedChoices.autoFillKeychainAppOnly`). Builds before 2026-12-09 wrote
///   with no group, which puts an item in the default group, the first of the app's
///   `keychain-access-groups`: the shared one. `moveItems()` brings those over (docs/decisions.md,
///   "AutoFill: the app's own Keychain group").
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
    /// The accounts the move may touch; nil for all. The probe's store moves only its own items.
    private let moveScope: Set<String>?
    private let passcode: @Sendable () -> Bool
    /// The time a move writes into its mark (the Keychain's own clock, for tests).
    private let clock: @Sendable () -> Date
    private let moves = Mutex(MoveState())

    /// Where this launch's move stands.
    struct MoveState {
        /// Nothing is left outside the app's group, as far as the last pass saw.
        var done = false
        /// Passes this launch that could not finish (a failed add or delete); after
        /// `FixedChoices.autoFillMoveTries` the next launch tries again.
        var failed = 0
        /// A pass is waiting on the queue.
        var scheduled = false
        /// Passes this launch that found the phone locked.
        var lockedWaits = 0
    }

    enum MoveResult { case done, locked, failed }

    public convenience init() {
        self.init(asks: true)
    }

    init(
        asks: Bool, keychain: any AutoFillKeychain = SystemKeychain(), appGroup: String? = KeychainAutoFillStore.appGroup(),
        moveScope: Set<String>? = nil, clock: @escaping @Sendable () -> Date = { Date() },
        hasPasscode: @escaping @Sendable () -> Bool = { LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) }
    ) {
        self.clock = clock
        self.asks = asks
        self.keychain = keychain
        self.appGroup = appGroup
        self.moveScope = moveScope
        passcode = hasPasscode
    }

    /// The store the app uses: the Keychain, except in an isolated test run (UI and perf tests
    /// run on the owner's phone), which gets `isolated()` and never calls `SecItem*`. The real
    /// store moves earlier builds' items into the app's own group a little after launch.
    public static func make(isolated: Bool = TestIsolation.isActive, arguments: [String] = ProcessInfo.processInfo.arguments) -> any AutoFillStoring {
        if isolated { return InMemoryAutoFillStore.isolated(arguments: arguments) }
        let store = KeychainAutoFillStore()
        store.moveLater(after: FixedChoices.autoFillMoveDelay)
        return store
    }

    /// `moves`: false for calls that touch no item (the passcode check), so they never start a move.
    private func run<T: Sendable>(_ name: StaticString, moves: Bool = true, _ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                if moves { moveIfNeeded() }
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

    /// Every copy of a kind's items (of one account, or all; in one group, or every group the
    /// process holds). `data` only for kinds without an access control; the rest are listed by
    /// attributes alone, with the system's ask switched off, so listing never asks for Face ID.
    func rows(_ item: AutoFillKeychainItem, account: String? = nil, group: String? = nil, data: Bool) throws -> [AutoFillKeychainRow] {
        var query = item.query(account: account, group: group)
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

    /// Every item of a kind without an access control: one per account (`AutoFillKeychainRow.current`).
    /// A copy outside the app's group (one that iCloud Keychain brought from an earlier build
    /// since launch) starts a move right after this call.
    private func all(_ item: AutoFillKeychainItem) throws -> [(account: String, data: Data)] {
        let rows = try rows(item, data: true)
        if let appGroup, moves.withLock({ $0.done }),
           rows.contains(where: { $0.group != nil && $0.group != appGroup && inScope($0.account) }) {
            moveSoon()
        }
        return AutoFillKeychainRow.current(rows, appGroup: appGroup).compactMap { row in
            row.data.map { (row.account, $0) }
        }
    }

    private func write(_ item: AutoFillKeychainItem, account: String, data: Data) throws {
        var attributes: [CFString: Any] = [kSecValueData: data]
        if item.needsUserPresence {
            attributes[kSecAttrAccessControl] = try Self.userPresence(item)
            // Replacing a guarded item by update would ask for Face ID; delete and add does not,
            // and a write tells nothing a thief could use. Only the app's own copy goes before the
            // add; a copy elsewhere (an earlier build's) goes after it, so a failed add keeps it.
            if let appGroup {
                if try rows(item, account: account, group: appGroup, data: false).isEmpty == false {
                    let status = keychain.delete(item.query(account: account, group: appGroup))
                    if status != errSecItemNotFound { try Self.check(status) }
                }
            } else {
                _ = keychain.delete(item.query(account: account))
            }
            let add = item.query(account: account, group: appGroup).merging(attributes) { _, new in new }
            try Self.check(keychain.add(add))
            dropOtherCopies(item, account: account)
            return
        }
        attributes[kSecAttrAccessible] = item.accessible
        // The copies outside the app's group as they are now: each goes after the write only if
        // it still holds this, so an edit iCloud Keychain brings meanwhile is compared, not lost.
        var outside: [AutoFillKeychainRow] = []
        if let appGroup {
            // Unlisted, the save fails: it could neither clear the move mark nor know what to delete.
            let copies = try rows(item, account: account, data: true)
            outside = copies.filter { $0.group != nil && $0.group != appGroup }
            // A save here is an edit: the move mark keeps only the first-saved date.
            if let mark = copies.first(where: { $0.group == appGroup })?.mark { attributes[kSecAttrGeneric] = mark.edited.encoded }
        }
        var status = keychain.update(item.query(account: account, group: appGroup), attributes)
        if status == errSecItemNotFound {
            attributes.removeValue(forKey: kSecAttrGeneric)
            status = keychain.add(item.query(account: account, group: appGroup).merging(attributes) { _, new in new })
        }
        try Self.check(status)
        for old in outside {
            let deleted = deleteIfUnchanged(item, old)
            guard deleted != errSecSuccess, deleted != errSecItemNotFound else { continue }
            if deleted != errSecDuplicateItem { Self.note("autofill.dropOldCopy", deleted) }
            moveSoon()
        }
    }

    static func userPresence(_ item: AutoFillKeychainItem) throws -> SecAccessControl {
        var error: Unmanaged<CFError>?
        guard let control = SecAccessControlCreateWithFlags(nil, item.accessible, .userPresence, &error) else {
            throw AutoFillStoreError.keychain(errSecParam)
        }
        return control
    }

    /// Deletes a card's copies outside the app's own group, after the app's group got one (by
    /// attributes: never asks). Cards never sync, so nothing can change them meanwhile.
    private func dropOtherCopies(_ item: AutoFillKeychainItem, account: String) {
        guard let appGroup else { return }
        let copies: [AutoFillKeychainRow]
        do {
            copies = try rows(item, account: account, data: false)
        } catch {
            if case AutoFillStoreError.keychain(let status) = error { Self.note("autofill.dropOldCopy.list", status) }
            moveSoon()
            return
        }
        for group in Set(copies.compactMap(\.group)) where group != appGroup {
            let status = keychain.delete(item.query(account: account, group: group))
            if status != errSecSuccess, status != errSecItemNotFound {
                Self.note("autofill.dropOldCopy", status)
                moveSoon()
            }
        }
    }

    private func delete(_ item: AutoFillKeychainItem, account: String) throws {
        // No group: every copy, in every group.
        let status = keychain.delete(item.query(account: account))
        if status != errSecItemNotFound { try Self.check(status) }
    }

    private var hasPasscode: Bool { passcode() }

    /// A Keychain failure for the diagnostics log: the site and the status, nothing of the item.
    /// A locked phone is not a failure.
    static func note(_ site: StaticString, _ status: OSStatus) {
        guard status != errSecInteractionNotAllowed else { return }
        WriteFailures.note(site, NSError(domain: NSOSStatusErrorDomain, code: Int(status)))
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
        (try? await run("passcode", moves: false) { [self] in hasPasscode }) ?? false
    }

    public func cards() async throws -> [PaymentCardSummary] {
        try await run("cards") { [self] in
            let summaries = try all(.cardSummary)
            // The passcode was removed: iOS deleted the cards with it, and their summaries go too.
            guard hasPasscode else {
                for summary in summaries { try? delete(.cardSummary, account: summary.account) }
                return []
            }
            return summaries.compactMap { try? JSONDecoder().decode(PaymentCardSummary.self, from: $0.data) }
        }
    }

    public func save(_ card: PaymentCard) async throws {
        try await run("saveCard") { [self] in
            guard hasPasscode else { throw AutoFillStoreError.noPasscode }
            let existing = try all(.cardSummary)
            let isNew = !existing.contains { $0.account == card.id.uuidString }
            if isNew, existing.count >= FixedChoices.autoFillCardLimit { throw AutoFillStoreError.full }
            // The card first: a summary with no card behind it would offer a fill that can't happen.
            try write(.card, account: card.id.uuidString, data: JSONEncoder().encode(card))
            try write(.cardSummary, account: card.id.uuidString, data: JSONEncoder().encode(card.summary))
        }
    }

    public func card(_ id: UUID, reason: String) async throws -> PaymentCard {
        let asks = asks
        return try await run("card") { [self] in
            guard hasPasscode else { throw AutoFillStoreError.noPasscode }
            let account = id.uuidString
            // Which groups hold it, from its attributes alone (no ask): the app's own copy is read
            // if there is one, so the user is asked once, for the copy that stays.
            let groups = appGroup == nil ? [] : try rows(.card, account: account, data: false).compactMap(\.group)
            let context = LAContext()
            context.localizedReason = reason
            context.interactionNotAllowed = !asks
            var query = AutoFillKeychainItem.card.query(account: account, group: groups.first { $0 == appGroup })
            query[kSecReturnData] = true
            query[kSecReturnAttributes] = true
            query[kSecMatchLimit] = kSecMatchLimitOne
            // An unauthenticated context: the Keychain itself asks, and only it releases the data.
            query[kSecUseAuthenticationContext] = context
            let (status, out) = keychain.copyMatching(query)
            if status == errSecItemNotFound {
                // Its summary outlived it (the passcode was removed and set again).
                try? delete(.cardSummary, account: account)
            }
            try Self.check(status)
            let row = out as? [CFString: Any]
            guard let data = row?[kSecValueData] as? Data, let card = try? JSONDecoder().decode(PaymentCard.self, from: data) else {
                throw AutoFillStoreError.notFound
            }
            // The copy that was read says where it is. An earlier build's card, read now that the
            // user said yes, moves to the app's group; one already there loses any other copy.
            if let appGroup, inScope(account), let source = row?[kSecAttrAccessGroup] as? String {
                if source != appGroup {
                    moveCard(account: account, data: data, from: source)
                } else if groups.contains(where: { $0 != appGroup }) {
                    dropOtherCopies(.card, account: account)
                }
            }
            return card
        }
    }

    public func deleteCard(_ id: UUID) async throws {
        try await run("deleteCard") { [self] in
            try delete(.card, account: id.uuidString)
            try delete(.cardSummary, account: id.uuidString)
        }
    }

    // MARK: The move to the app's own group

    /// Runs a move on the store's queue after `delay`, unless one ran first.
    func moveLater(after delay: Duration) {
        guard appGroup != nil, moves.withLock({ state in
            defer { state.scheduled = true }
            return !state.scheduled
        }) else { return }
        let seconds = Double(delay.components.seconds) + Double(delay.components.attoseconds) / 1e18
        queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
            self?.moves.withLock { $0.scheduled = false }
            self?.moveIfNeeded()
        }
    }

    /// A copy was seen outside the app's group, or a write could not remove one: move again right
    /// after the current call.
    /// Not deduplicated against a later pass already scheduled (a locked phone's wait can be
    /// minutes); a pass with nothing to do costs one listing per kind.
    private func moveSoon() {
        let tries = moves.withLock { state in
            state.done = false
            return state.failed
        }
        guard appGroup != nil, tries < FixedChoices.autoFillMoveTries else { return }
        queue.async { [weak self] in self?.moveIfNeeded() }
    }

    /// On the store's queue, before an AutoFill call and when one is scheduled, until a pass
    /// finds nothing left to move. A locked phone tries again later; a failing pass at most
    /// `FixedChoices.autoFillMoveTries` times a launch.
    private func moveIfNeeded() {
        guard appGroup != nil, moves.withLock({ !$0.done && $0.failed < FixedChoices.autoFillMoveTries }) else { return }
        let interval = Signposts.signposter.beginInterval(Signposts.autoFillStore, "move")
        defer { Signposts.signposter.endInterval(Signposts.autoFillStore, interval) }
        switch moveItems() {
        case .done: moves.withLock { $0.done = true; $0.lockedWaits = 0 }
        case .failed: moves.withLock { $0.failed += 1 }
        case .locked:
            // Waits twice as long each time (10 s, 20 s, … up to about 10 minutes); an AutoFill
            // call tries at once anyway.
            let waits = moves.withLock { state in
                defer { state.lockedWaits += 1 }
                return state.lockedWaits
            }
            moveLater(after: FixedChoices.autoFillMoveDelay * (1 << min(waits, 6)))
        }
    }

    /// Runs a pass now, whatever this launch's passes did (tests, the probe).
    func move() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                moves.withLock { $0.done = false; $0.failed = 0 }
                moveIfNeeded()
                continuation.resume()
            }
        }
    }

    /// Where this launch's move stands (tests).
    var moveState: MoveState { moves.withLock { $0 } }

    private func inScope(_ account: String) -> Bool { moveScope?.contains(account) ?? true }

    /// Brings every item an earlier build wrote outside the app's own group into it.
    ///
    /// - Addresses and card summaries: for each account with a copy outside, the copy the user
    ///   wants (`AutoFillKeychainRow.winner`) is added to the app's group (or replaces the app's
    ///   copy) with the same data, accessibility and sync flag, and a move mark
    ///   (`AutoFillMoveMark`). Each other copy is deleted only after that went through, and only
    ///   if it still holds what was listed: one that iCloud Keychain changed meanwhile waits for
    ///   the next pass. A cut-short pass leaves two copies, which reads show once.
    /// - Cards are never read here (their read asks for Face ID): one moves at its next fill
    ///   (`card(_:reason:)`). A card already in the app's group loses its other copies here, by
    ///   attributes alone.
    func moveItems() -> MoveResult {
        guard let appGroup else { return .done }
        var result = MoveResult.done
        func fail(_ site: StaticString, _ status: OSStatus) {
            // errSecDuplicateItem here means "changed since the listing", not a fault.
            if status != errSecDuplicateItem { Self.note(site, status) }
            if status == errSecInteractionNotAllowed {
                result = .locked
            } else if result == .done {
                result = .failed
            }
        }
        for item in [AutoFillKeychainItem.address, .cardSummary] {
            let listed: [AutoFillKeychainRow]
            do {
                listed = try rows(item, data: true)
            } catch {
                fail("autofill.move.list", Self.status(error))
                continue
            }
            let byAccount = Dictionary(grouping: listed.filter { inScope($0.account) }, by: \.account)
            let order = byAccount.sorted { ($0.value.map(\.firstSaved).min() ?? .distantPast) < ($1.value.map(\.firstSaved).min() ?? .distantPast) }
            for (_, copies) in order {
                let others = copies.filter { $0.group != nil && $0.group != appGroup }
                guard !others.isEmpty else { continue }
                let mine = copies.first { $0.group == appGroup }
                guard let winner = AutoFillKeychainRow.winner(mine: mine, others: others), let data = winner.data else { continue }
                if winner != mine {
                    let status = place(item, winner, data: data, over: mine, firstSaved: copies.map(\.firstSaved).min() ?? winner.firstSaved)
                    guard status == errSecSuccess else {
                        fail("autofill.move.add", status)
                        continue
                    }
                }
                for old in others {
                    let status = deleteIfUnchanged(item, old)
                    if status != errSecSuccess, status != errSecItemNotFound { fail("autofill.move.delete", status) }
                }
            }
        }
        do {
            let cards = try rows(.card, data: false).filter { inScope($0.account) }
            let moved = Set(cards.filter { $0.group == appGroup }.map(\.account))
            for old in cards where old.group != nil && old.group != appGroup && moved.contains(old.account) {
                let status = keychain.delete(AutoFillKeychainItem.card.query(account: old.account, group: old.group))
                if status != errSecSuccess, status != errSecItemNotFound { fail("autofill.move.delete", status) }
            }
        } catch {
            fail("autofill.move.list", Self.status(error))
        }
        return result
    }

    private static func status(_ error: any Error) -> OSStatus {
        if case AutoFillStoreError.keychain(let status) = error { return status }
        return errSecInternalError
    }

    /// Writes the winning copy's data into the app's group: an add, or an update of the app's copy
    /// when that copy still holds what was listed (one changed meanwhile waits for the next pass).
    private func place(
        _ item: AutoFillKeychainItem, _ winner: AutoFillKeychainRow, data: Data, over mine: AutoFillKeychainRow?, firstSaved: Date
    ) -> OSStatus {
        guard let appGroup else { return errSecSuccess }
        let accessible = winner.accessible ?? item.accessible as String
        let mark = AutoFillMoveMark(data: data, modified: winner.modified, created: firstSaved, moved: clock()).encoded
        if let mine {
            let now: AutoFillKeychainRow?
            do {
                now = try rows(item, account: mine.account, group: appGroup, data: true).first
            } catch {
                return Self.status(error)
            }
            // Changed since the listing (new data, or a save of the same data): the next pass.
            guard let now, now.data == mine.data, now.modified == mine.modified, now.generic == mine.generic else {
                return errSecDuplicateItem
            }
            return keychain.update(
                item.query(account: mine.account, group: appGroup),
                [kSecValueData: data, kSecAttrAccessible: accessible, kSecAttrGeneric: mark]
            )
        }
        var add = item.query(account: winner.account, group: appGroup)
        add[kSecValueData] = data
        add[kSecAttrAccessible] = accessible
        add[kSecAttrGeneric] = mark
        return keychain.add(add)
    }

    /// Deletes an old copy if it still holds the data it was listed with. The check and the delete
    /// are two calls, so a sync landing between them could still be lost; the window is one
    /// Keychain call, not a whole pass.
    private func deleteIfUnchanged(_ item: AutoFillKeychainItem, _ old: AutoFillKeychainRow) -> OSStatus {
        guard let group = old.group else { return errSecSuccess }
        let now: [AutoFillKeychainRow]
        do {
            now = try rows(item, account: old.account, group: group, data: true)
        } catch {
            return Self.status(error)
        }
        guard let current = now.first else { return errSecItemNotFound }
        // Changed since the listing: the next pass compares it again.
        guard current.data == old.data, current.modified == old.modified else { return errSecDuplicateItem }
        return keychain.delete(item.query(account: old.account, group: group))
    }

    /// A card an earlier build wrote outside the app's group, just read after the user's yes: the
    /// same data is added to the app's group with the same access control (adding asks nothing),
    /// then the old copy is deleted. A copy already in the app's group counts as added. Any other
    /// failure leaves the old copy, which still fills.
    private func moveCard(account: String, data: Data, from group: String) {
        guard let appGroup, let control = try? Self.userPresence(.card) else { return }
        var add = AutoFillKeychainItem.card.query(account: account, group: appGroup)
        add[kSecValueData] = data
        add[kSecAttrAccessControl] = control
        let status = keychain.add(add)
        guard status == errSecSuccess || status == errSecDuplicateItem else {
            Self.note("autofill.move.card", status)
            return
        }
        let deleted = keychain.delete(AutoFillKeychainItem.card.query(account: account, group: group))
        if deleted != errSecSuccess, deleted != errSecItemNotFound {
            Self.note("autofill.move.delete", deleted)
            moveSoon()
        }
    }

    #if DEBUG
    /// The check of the real Keychain on a phone (the simulator's skips access control): saves a
    /// test card and a test address, shows that the card is listed but not readable with nobody
    /// answering the ask, and removes both. One line per step, for
    /// `AutoFillDeviceTests`. Test numbers only; nothing of the user's is read or changed: its
    /// store moves only the probe's own items (`moveScope`).
    public static func probe() async -> String {
        let card = PaymentCard(number: "4242424242424242", expiryMonth: 3, expiryYear: 2099, holderName: "Plain Probe")
        let oldCard = PaymentCard(number: "4242424242424242", expiryMonth: 4, expiryYear: 2099, holderName: "Plain Probe")
        let address = AutoFillAddress(givenName: "Plain", familyName: "Probe", line1: "1 Probe Street", city: "Testville", postalCode: "00000")
        let oldAddress = AutoFillAddress(givenName: "Plain", familyName: "Probe", line1: "2 Probe Street", city: "Testville", postalCode: "00000")
        let mine = Set([card.id, oldCard.id, address.id, oldAddress.id].map(\.uuidString))
        let store = KeychainAutoFillStore(asks: false, moveScope: mine)
        var lines: [String] = []
        let hasPasscode = await store.canKeepCards()
        lines.append("passcode: \(hasPasscode ? "set" : "none")")
        // Which groups hold an item: "app" (the app's own), "shared" (the extensions' too), or none.
        let shared = Bundle.main.object(forInfoDictionaryKey: "PlainKeychainGroup") as? String
        func groups(_ item: AutoFillKeychainItem, _ account: String) -> String {
            let found = ((try? store.rows(item, account: account, data: false)) ?? []).map { row in
                row.group == nil ? "none" : row.group == store.appGroup ? "app" : row.group == shared ? "shared" : "other"
            }
            return found.isEmpty ? "gone" : found.sorted().joined(separator: "+")
        }
        lines.append("app group: \(store.appGroup == nil ? "none" : "set")")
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
            // A card as builds before 2026-12-09 wrote it: no group, so the default (shared) one.
            // The move leaves it (reading it would ask) until a copy is in the app's group; its
            // summary moves at once.
            let old = oldCard
            if let control = try? userPresence(.card) {
                var add = AutoFillKeychainItem.card.query(account: old.id.uuidString)
                add[kSecValueData] = (try? JSONEncoder().encode(old)) ?? Data()
                add[kSecAttrAccessControl] = control
                _ = SecItemAdd(add as CFDictionary, nil)
                var summary = AutoFillKeychainItem.cardSummary.query(account: old.id.uuidString)
                summary[kSecValueData] = (try? JSONEncoder().encode(old.summary)) ?? Data()
                summary[kSecAttrAccessible] = AutoFillKeychainItem.cardSummary.accessible
                _ = SecItemAdd(summary as CFDictionary, nil)
                await store.move()
                let before = groups(.card, old.id.uuidString)
                lines.append("old summary: \(groups(.cardSummary, old.id.uuidString))")
                add[kSecAttrAccessGroup] = store.appGroup
                _ = SecItemAdd(add as CFDictionary, nil)
                await store.move()
                lines.append("old card: \(before), after its copy: \(groups(.card, old.id.uuidString))")
                try? await store.deleteCard(old.id)
            }
        }
        try? await store.deleteCard(card.id)
        let gone = !((try? await store.cards()) ?? []).contains { $0.id == card.id }
        lines.append("card removed: \(gone ? "yes" : "no")")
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
        // An address as builds before 2026-12-09 wrote it, then the move.
        let old = oldAddress
        var add = AutoFillKeychainItem.address.query(account: old.id.uuidString)
        add[kSecValueData] = (try? JSONEncoder().encode(old)) ?? Data()
        add[kSecAttrAccessible] = AutoFillKeychainItem.address.accessible
        let added = SecItemAdd(add as CFDictionary, nil)
        let before = groups(.address, old.id.uuidString)
        await store.move()
        let listed = ((try? await store.addresses()) ?? []).filter { $0.id == old.id }.count
        lines.append("old address: \(added == errSecSuccess ? before : "status \(added)") moved to \(groups(.address, old.id.uuidString)), listed \(listed)")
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
