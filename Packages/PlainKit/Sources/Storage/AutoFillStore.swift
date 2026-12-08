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

    /// What identifies the kind's items.
    func query(account: String? = nil) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain: true,
            kSecAttrService: service,
            kSecAttrSynchronizable: synchronizable,
        ]
        if let account { query[kSecAttrAccount] = account }
        return query
    }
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
///
/// Every call runs on the store's own queue: a card's read blocks while the system asks.
public final class KeychainAutoFillStore: AutoFillStoring {
    private let queue = DispatchQueue(label: "plain.autofill.keychain", qos: .userInitiated)
    /// False only for the hardware probe (`probe()`): a read then never asks, so it shows what
    /// the Keychain gives with nobody there to answer.
    private let asks: Bool

    public init() {
        asks = true
    }

    init(asks: Bool) {
        self.asks = asks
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

    private static func check(_ status: OSStatus) throws {
        switch status {
        case errSecSuccess: return
        case errSecItemNotFound: throw AutoFillStoreError.notFound
        case errSecUserCanceled: throw AutoFillStoreError.cancelled
        case errSecAuthFailed: throw AutoFillStoreError.notAuthenticated
        default: throw AutoFillStoreError.keychain(status)
        }
    }

    /// Every item of a kind without an access control: its account and data.
    private static func all(_ item: AutoFillKeychainItem) throws -> [(account: String, data: Data, created: Date)] {
        var query = item.query()
        query[kSecReturnData] = true
        query[kSecReturnAttributes] = true
        query[kSecMatchLimit] = kSecMatchLimitAll
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return [] }
        try check(status)
        let rows = out as? [[CFString: Any]] ?? []
        return rows.compactMap { row in
            guard let account = row[kSecAttrAccount] as? String, let data = row[kSecValueData] as? Data else { return nil }
            return (account, data, row[kSecAttrCreationDate] as? Date ?? .distantPast)
        }.sorted { $0.created < $1.created }
    }

    private static func write(_ item: AutoFillKeychainItem, account: String, data: Data) throws {
        var attributes: [CFString: Any] = [kSecValueData: data]
        if item.needsUserPresence {
            var error: Unmanaged<CFError>?
            guard let control = SecAccessControlCreateWithFlags(nil, item.accessible, .userPresence, &error) else {
                throw AutoFillStoreError.keychain(errSecParam)
            }
            attributes[kSecAttrAccessControl] = control
            // Replacing a guarded item by update would ask for Face ID; delete and add does not,
            // and a write tells nothing a thief could use.
            SecItemDelete(item.query(account: account) as CFDictionary)
        } else {
            attributes[kSecAttrAccessible] = item.accessible
            let status = SecItemUpdate(item.query(account: account) as CFDictionary, attributes as CFDictionary)
            if status != errSecItemNotFound { return try check(status) }
        }
        let add = item.query(account: account).merging(attributes) { _, new in new }
        try check(SecItemAdd(add as CFDictionary, nil))
    }

    private static func delete(_ item: AutoFillKeychainItem, account: String) throws {
        let status = SecItemDelete(item.query(account: account) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private static var hasPasscode: Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
    }

    // MARK: Addresses

    public func addresses() async throws -> [AutoFillAddress] {
        try await run("addresses") {
            try Self.all(.address).compactMap { try? JSONDecoder().decode(AutoFillAddress.self, from: $0.data) }
        }
    }

    public func save(_ address: AutoFillAddress) async throws {
        try await run("saveAddress") {
            let existing = try Self.all(.address)
            let isNew = !existing.contains { $0.account == address.id.uuidString }
            if isNew, existing.count >= FixedChoices.autoFillAddressLimit { throw AutoFillStoreError.full }
            try Self.write(.address, account: address.id.uuidString, data: JSONEncoder().encode(address))
        }
    }

    public func deleteAddress(_ id: UUID) async throws {
        try await run("deleteAddress") { try Self.delete(.address, account: id.uuidString) }
    }

    // MARK: Cards

    public func canKeepCards() async -> Bool {
        (try? await run("passcode") { Self.hasPasscode }) ?? false
    }

    public func cards() async throws -> [PaymentCardSummary] {
        try await run("cards") {
            let summaries = try Self.all(.cardSummary)
            // The passcode was removed: iOS deleted the cards with it, and their summaries go too.
            guard Self.hasPasscode else {
                for summary in summaries { try? Self.delete(.cardSummary, account: summary.account) }
                return []
            }
            return summaries.compactMap { try? JSONDecoder().decode(PaymentCardSummary.self, from: $0.data) }
        }
    }

    public func save(_ card: PaymentCard) async throws {
        try await run("saveCard") {
            guard Self.hasPasscode else { throw AutoFillStoreError.noPasscode }
            let existing = try Self.all(.cardSummary)
            let isNew = !existing.contains { $0.account == card.id.uuidString }
            if isNew, existing.count >= FixedChoices.autoFillCardLimit { throw AutoFillStoreError.full }
            // The card first: a summary with no card behind it would offer a fill that can't happen.
            try Self.write(.card, account: card.id.uuidString, data: JSONEncoder().encode(card))
            try Self.write(.cardSummary, account: card.id.uuidString, data: JSONEncoder().encode(card.summary))
        }
    }

    public func card(_ id: UUID, reason: String) async throws -> PaymentCard {
        let asks = asks
        return try await run("card") {
            guard Self.hasPasscode else { throw AutoFillStoreError.noPasscode }
            let context = LAContext()
            context.localizedReason = reason
            context.interactionNotAllowed = !asks
            var query = AutoFillKeychainItem.card.query(account: id.uuidString)
            query[kSecReturnData] = true
            query[kSecMatchLimit] = kSecMatchLimitOne
            // An unauthenticated context: the Keychain itself asks, and only it releases the data.
            query[kSecUseAuthenticationContext] = context
            var out: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &out)
            if status == errSecItemNotFound {
                // Its summary outlived it (the passcode was removed and set again).
                try? Self.delete(.cardSummary, account: id.uuidString)
            }
            try Self.check(status)
            guard let data = out as? Data, let card = try? JSONDecoder().decode(PaymentCard.self, from: data) else {
                throw AutoFillStoreError.notFound
            }
            return card
        }
    }

    public func deleteCard(_ id: UUID) async throws {
        try await run("deleteCard") {
            try Self.delete(.card, account: id.uuidString)
            try Self.delete(.cardSummary, account: id.uuidString)
        }
    }

    #if DEBUG
    /// The check of the real Keychain on a phone (the simulator's skips access control): saves a
    /// test card and a test address, shows that the card is listed but not readable with nobody
    /// answering the ask, and removes both. One line per step, for
    /// `AutoFillDeviceTests`. Test numbers only; nothing of the user's is read or changed.
    public static func probe() async -> String {
        let store = KeychainAutoFillStore(asks: false)
        var lines: [String] = []
        let hasPasscode = await store.canKeepCards()
        lines.append("passcode: \(hasPasscode ? "set" : "none")")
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
        }
        try? await store.deleteCard(card.id)
        let gone = !((try? await store.cards()) ?? []).contains { $0.id == card.id }
        lines.append("card removed: \(gone ? "yes" : "no")")
        let address = AutoFillAddress(givenName: "Plain", familyName: "Probe", line1: "1 Probe Street", city: "Testville", postalCode: "00000")
        do {
            try await store.save(address)
            let kept = try await store.addresses().contains { $0.id == address.id }
            try await store.deleteAddress(address.id)
            let removed = try await !store.addresses().contains { $0.id == address.id }
            lines.append("address: \(kept && removed ? "saved, listed, removed" : "kept \(kept) removed \(removed)")")
        } catch {
            lines.append("address: failed \(error)")
        }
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
