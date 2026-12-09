import BrowserCore
import Foundation
import LocalAuthentication
import PerfSignposts
import Security
import Synchronization
import Testing
@testable import Storage

/// A Keychain in memory with access groups, as iOS keeps them: an item without a group goes to the
/// process's first group, a query without a group sees every group the process holds, and a
/// guarded item's data needs the ask (counted in `asks`; refused when the query's context says no
/// interaction). Several processes share one store, each with its own groups (`process(_:)`).
final class FakeKeychain: Sendable {
    struct Item: Equatable {
        var service: String
        var account: String
        var group: String
        var synchronizable: Bool
        var accessible: String
        var guarded: Bool
        var data: Data
        var created: Date
        var generic: Data?
    }

    struct State {
        var items: [Item] = []
        var clock = Date(timeIntervalSince1970: 1_000_000)
        var asks = 0
        /// Fails every add, or only adds to this account.
        var failAdd: OSStatus?
        var failAddAccount: String?
        /// Fails deletes in this group (every group when nil).
        var failDelete: OSStatus?
        var failDeleteGroup: String?
        /// Fails updates (the summary's rewrite in place).
        var failUpdate: OSStatus?
        var calls: [String] = []
        /// The person says no to Face ID.
        var denyAsk = false
        /// As a phone does (the owner's Touch ID phone, 2026-12-09): listing a guarded item, even
        /// by attributes, needs the ask, so with the ask switched off it is refused. False models a
        /// Keychain that lists guarded items by attributes freely (the simulator; maybe some phones).
        var guardedListingNeedsAsk = true
        /// Writes (add, update, delete) since `arm()`; the one at `faultAt` fails, and every one
        /// from `crashAt` on fails (the process died there; what follows never reaches the Keychain).
        var writes = 0
        var faultAt: Int?
        var crashAt: Int?

        mutating func write() -> OSStatus? {
            defer { writes += 1 }
            if writes == faultAt { return errSecIO }
            if let crashAt, writes >= crashAt { return errSecIO }
            return nil
        }
    }

    let state = Mutex(State())

    func process(_ groups: [String]) -> Process { Process(keychain: self, groups: groups) }

    var items: [Item] { state.withLock { $0.items } }
    var asks: Int { state.withLock { $0.asks } }
    var calls: [String] { state.withLock { $0.calls } }

    func set(_ change: (inout State) -> Void) { state.withLock { change(&$0) } }

    struct Process: AutoFillKeychain {
        let keychain: FakeKeychain
        let groups: [String]

        private func matches(_ item: Item, _ query: [CFString: Any]) -> Bool {
            guard groups.contains(item.group) else { return false }
            if let service = query[kSecAttrService] as? String, service != item.service { return false }
            if let account = query[kSecAttrAccount] as? String, account != item.account { return false }
            if let group = query[kSecAttrAccessGroup] as? String, group != item.group { return false }
            if let sync = query[kSecAttrSynchronizable] as? Bool, sync != item.synchronizable { return false }
            return true
        }

        func copyMatching(_ query: [CFString: Any]) -> (status: OSStatus, result: CFTypeRef?) {
            keychain.state.withLock { state in
                state.calls.append("copy")
                let found = state.items.filter { matches($0, query) }
                guard !found.isEmpty else { return (errSecItemNotFound, nil) }
                let wantsData = query[kSecReturnData] as? Bool == true
                let all = (query[kSecMatchLimit] as? String) == (kSecMatchLimitAll as String)
                let picked = all ? found : [found[0]]
                if picked.contains(where: \.guarded), wantsData || state.guardedListingNeedsAsk {
                    if (query[kSecUseAuthenticationContext] as? LAContext)?.interactionNotAllowed == true {
                        return (errSecInteractionNotAllowed, nil)
                    }
                    state.asks += 1
                    if state.denyAsk { return (errSecUserCanceled, nil) }
                }
                guard query[kSecReturnAttributes] as? Bool == true else { return (errSecSuccess, picked[0].data as CFData) }
                let rows: [[CFString: Any]] = picked.map { item in
                    var row: [CFString: Any] = [
                        kSecAttrService: item.service, kSecAttrAccount: item.account, kSecAttrAccessGroup: item.group,
                        kSecAttrSynchronizable: item.synchronizable, kSecAttrAccessible: item.accessible,
                        kSecAttrCreationDate: item.created,
                    ]
                    if wantsData { row[kSecValueData] = item.data }
                    if let generic = item.generic { row[kSecAttrGeneric] = generic }
                    return row
                }
                return (errSecSuccess, (all ? rows as NSArray : rows[0] as NSDictionary) as CFTypeRef)
            }
        }

        func add(_ attributes: [CFString: Any]) -> OSStatus {
            keychain.state.withLock { state in
                state.calls.append("add")
                if let fault = state.write() { return fault }
                guard let service = attributes[kSecAttrService] as? String, let account = attributes[kSecAttrAccount] as? String,
                      let data = attributes[kSecValueData] as? Data
                else { return errSecParam }
                let group = attributes[kSecAttrAccessGroup] as? String ?? groups[0]
                guard groups.contains(group) else { return errSecMissingEntitlement }
                let sync = attributes[kSecAttrSynchronizable] as? Bool ?? false
                // An add that finds the item answers "duplicate" whatever else is wrong.
                if state.items.contains(where: { $0.service == service && $0.account == account && $0.group == group && $0.synchronizable == sync }) {
                    return errSecDuplicateItem
                }
                if let fail = state.failAdd, state.failAddAccount == nil || state.failAddAccount == account { return fail }
                let guarded = attributes[kSecAttrAccessControl] != nil
                if guarded, attributes[kSecAttrAccessible] != nil { return errSecParam }
                state.clock += 1
                state.items.append(Item(
                    service: service, account: account, group: group, synchronizable: sync,
                    accessible: attributes[kSecAttrAccessible] as? String ?? "guarded", guarded: guarded, data: data, created: state.clock,
                    generic: attributes[kSecAttrGeneric] as? Data
                ))
                return errSecSuccess
            }
        }

        func update(_ query: [CFString: Any], _ changes: [CFString: Any]) -> OSStatus {
            keychain.state.withLock { state in
                state.calls.append("update")
                if let fault = state.write() { return fault }
                if let fail = state.failUpdate { return fail }
                let found = state.items.indices.filter { matches(state.items[$0], query) }
                guard !found.isEmpty else { return errSecItemNotFound }
                for index in found {
                    // Updating a guarded item asks; the store never does.
                    if state.items[index].guarded { state.asks += 1 }
                    if let data = changes[kSecValueData] as? Data { state.items[index].data = data }
                    if let accessible = changes[kSecAttrAccessible] as? String { state.items[index].accessible = accessible }
                }
                return errSecSuccess
            }
        }

        func delete(_ query: [CFString: Any]) -> OSStatus {
            keychain.state.withLock { state in
                state.calls.append("delete")
                if let fault = state.write() { return fault }
                if let fail = state.failDelete, state.failDeleteGroup == nil || state.failDeleteGroup == query[kSecAttrAccessGroup] as? String {
                    return fail
                }
                let before = state.items.count
                state.items.removeAll { matches($0, query) }
                return state.items.count == before ? errSecItemNotFound : errSecSuccess
            }
        }
    }
}

/// AutoFill writes only to the app's own Keychain group; an item an earlier build left in the
/// group the app shares with its extensions is read where it is and moves only when the user saves
/// it (a card: fills it). docs/decisions.md, "AutoFill: the app's own Keychain group". Real access
/// groups exist only on a signed build on a phone (`AutoFillDeviceTests`).
struct AutoFillKeychainGroupTests {
    static let shared = "TEAM123456.com.example.plain.shared"
    static let app = "TEAM123456.com.example.plain"
    /// The app: `keychain-access-groups` first (so the shared group is the default), then its id.
    static let appGroups = [shared, app]
    /// The Share and notification extensions: the shared group and their own ids.
    static let shareGroups = [shared, "TEAM123456.com.example.plain.share"]

    let keychain = FakeKeychain()
    let address = AutoFillAddress(givenName: "Ada", line1: "1 Infinite Loop", city: "Cupertino")
    let card = PaymentCard(number: "4242424242424242", expiryMonth: 3, expiryYear: 2029, holderName: "Ada Lovelace")
    /// The same card after an edit: another number and expiry, so its summary differs too.
    var renamed: PaymentCard {
        PaymentCard(id: card.id, number: "5555555555554444", expiryMonth: 11, expiryYear: 2030, holderName: "A. Lovelace")
    }

    /// The store as this build makes it.
    func store(appGroup: String? = Self.app) -> KeychainAutoFillStore {
        KeychainAutoFillStore(
            asks: true, keychain: keychain.process(Self.appGroups), appGroup: appGroup, sharedGroup: appGroup == nil ? nil : Self.shared,
            hasPasscode: { true }
        )
    }

    /// Writes as builds before 2026-12-09 did: no group, so the default (shared) one.
    var oldBuild: KeychainAutoFillStore { store(appGroup: nil) }

    func groups(_ item: AutoFillKeychainItem, _ account: String? = nil) -> [String] {
        keychain.items.filter { $0.service == item.service && (account == nil || $0.account == account) }.map(\.group).sorted()
    }

    func extensionSees() -> [FakeKeychain.Item] {
        keychain.items.filter { Self.shareGroups.contains($0.group) && $0.service.hasPrefix("plain.autofill.") }
    }

    @Test func theAppGroupIsTheTeamPrefixAndTheAppsIdOrNoneWithoutATeam() {
        #expect(KeychainAutoFillStore.appGroup(shared: Self.shared, bundleID: "com.example.plain") == Self.app)
        #expect(KeychainAutoFillStore.appGroup(shared: "ABCDE12345.x.shared", bundleID: "com.example.plain.dev") == "ABCDE12345.com.example.plain.dev")
        // Signed with no team: $(AppIdentifierPrefix) is empty.
        #expect(KeychainAutoFillStore.appGroup(shared: "dev.abrahamgonzalez.plainbrowser.shared", bundleID: "dev.abrahamgonzalez.plainbrowser") == nil)
        #expect(KeychainAutoFillStore.appGroup(shared: "", bundleID: "com.example.plain") == nil)
        #expect(KeychainAutoFillStore.appGroup(shared: "TEAM123456.", bundleID: "com.example.plain") == nil)
        #expect(KeychainAutoFillStore.appGroup(shared: Self.shared, bundleID: "") == nil)
        #expect(KeychainAutoFillStore.appGroup(bundle: Bundle(for: BundleMarker.self)) == nil)
    }

    @Test func theFindingAnEarlierBuildsItemsAreInTheSharedGroup() async throws {
        try await oldBuild.save(address)
        try await oldBuild.save(card)
        #expect(Set(keychain.items.map(\.group)) == [Self.shared])
        #expect(extensionSees().count == 3)
    }

    @Test func newItemsGoToTheAppsOwnGroupOnly() async throws {
        let store = store()
        try await store.save(address)
        try await store.save(card)
        #expect(Set(keychain.items.map(\.group)) == [Self.app])
        #expect(extensionSees().isEmpty)
        #expect(keychain.asks == 0)
        #expect(try await store.addresses() == [address])
        #expect(try await store.cards() == [card.summary])
        #expect(try await store.card(card.id, reason: "Fill") == card)
        #expect(keychain.asks == 1)
    }

    @Test func readsListBothGroupsOnceEachPreferringTheAppsCopyInTheirOrder() async throws {
        let grace = AutoFillAddress(givenName: "Grace", line1: "2 Navy Way")
        let hedy = AutoFillAddress(givenName: "Hedy", line1: "3 Film Row")
        try await oldBuild.save(address)
        try await oldBuild.save(grace)
        try await store().save(hedy)
        // Ada in both groups: the app's copy is newer.
        var edited = address
        edited.city = "London"
        let encoded = try JSONEncoder().encode(edited)
        keychain.set { state in
            var mine = state.items.first { $0.account == address.id.uuidString }!
            mine.group = Self.app
            mine.data = encoded
            state.items.append(mine)
        }
        let store = store()
        let before = keychain.calls.count
        #expect(try await store.addresses() == [edited, grace, hedy])
        // Reading only reads.
        #expect(keychain.calls.dropFirst(before).allSatisfy { $0 == "copy" })
        #expect(groups(.address, grace.id.uuidString) == [Self.shared])
    }

    @Test func nothingMovesUntilTheUserSavesAndThenOnlyThatItem() async throws {
        let grace = AutoFillAddress(givenName: "Grace", line1: "2 Navy Way")
        try await oldBuild.save(address)
        try await oldBuild.save(grace)
        let store = store()
        let before = keychain.calls.count
        _ = try await store.addresses()
        _ = try await store.cards()
        #expect(keychain.calls.dropFirst(before).allSatisfy { $0 == "copy" })
        var edited = address
        edited.city = "London"
        try await store.save(edited)
        #expect(groups(.address, address.id.uuidString) == [Self.app])
        #expect(groups(.address, grace.id.uuidString) == [Self.shared])
        let saved = try #require(keychain.items.first { $0.account == address.id.uuidString })
        #expect(saved.synchronizable && saved.accessible == (kSecAttrAccessibleWhenUnlocked as String))
        #expect(try await store.addresses() == [edited, grace])
    }

    @Test func aFailedAddLeavesTheSharedCopyUntouched() async throws {
        try await oldBuild.save(address)
        let old = keychain.items
        keychain.set { $0.failAdd = errSecIO }
        var edited = address
        edited.city = "London"
        await #expect(throws: AutoFillStoreError.keychain(errSecIO)) { try await store().save(edited) }
        #expect(keychain.items == old)
        #expect(try await store().addresses() == [address])
    }

    @Test func aFailedSharedDeleteIsLoggedNeverFailsTheSaveAndIsRetriedAtTheNextSave() async throws {
        try await oldBuild.save(address)
        keychain.set { state in
            state.failDelete = errSecIO
            state.failDeleteGroup = Self.shared
        }
        let failures = WriteFailures.count
        let store = store()
        var edited = address
        edited.city = "London"
        try await store.save(edited)
        #expect(WriteFailures.count > failures)
        #expect(groups(.address) == [Self.app, Self.shared])
        #expect(try await store.addresses() == [edited])
        keychain.set { $0.failDelete = nil }
        edited.city = "Paris"
        try await store.save(edited)
        #expect(groups(.address) == [Self.app])
        #expect(try await store.addresses() == [edited])
    }

    @Test func deletingRemovesBothCopies() async throws {
        try await oldBuild.save(address)
        try await oldBuild.save(card)
        keychain.set { state in
            for item in state.items {
                var mine = item
                mine.group = Self.app
                state.items.append(mine)
            }
        }
        let store = store()
        try await store.deleteAddress(address.id)
        try await store.deleteCard(card.id)
        #expect(keychain.items.isEmpty)
    }

    @Test func theLimitCountsAnItemInBothGroupsOnce() async throws {
        keychain.set { state in
            state.failDelete = errSecIO
            state.failDeleteGroup = Self.shared
        }
        var saved: [AutoFillAddress] = []
        for number in 0..<FixedChoices.autoFillAddressLimit { saved.append(AutoFillAddress(givenName: "P\(number)")) }
        for item in saved { try await oldBuild.save(item) }
        let store = store()
        for item in saved { try await store.save(item) }
        #expect(keychain.items.count == 2 * FixedChoices.autoFillAddressLimit)
        #expect(try await store.addresses().count == FixedChoices.autoFillAddressLimit)
        await #expect(throws: AutoFillStoreError.full) { try await store.save(AutoFillAddress(givenName: "One more")) }
    }

    @Test func anOldCardMovesAtItsFillWithOneAskAndItsAccessControl() async throws {
        try await oldBuild.save(card)
        let store = store()
        #expect(try await store.cards() == [card.summary])
        #expect(keychain.asks == 0)
        #expect(groups(.card) == [Self.shared])
        #expect(try await store.card(card.id, reason: "Fill") == card)
        #expect(keychain.asks == 1)
        #expect(groups(.card) == [Self.app])
        #expect(keychain.items.first { $0.service == AutoFillKeychainItem.card.service }?.guarded == true)
        // Its summary goes with it (device-only, so nothing syncs over it).
        #expect(groups(.cardSummary) == [Self.app])
        #expect(extensionSees().isEmpty)
        #expect(try await store.card(card.id, reason: "Fill") == card)
        #expect(keychain.asks == 2)
    }

    @Test func aFailedAddAtTheFillKeepsTheOldCardWhichStillFills() async throws {
        try await oldBuild.save(card)
        keychain.set { $0.failAdd = errSecIO }
        let store = store()
        #expect(try await store.card(card.id, reason: "Fill") == card)
        #expect(groups(.card) == [Self.shared])
        keychain.set { $0.failAdd = nil }
        #expect(try await store.card(card.id, reason: "Fill") == card)
        #expect(groups(.card) == [Self.app])
    }

    @Test func aCardInBothGroupsFillsFromTheAppsCopy() async throws {
        try await oldBuild.save(card)
        var other = card
        other.holderName = "Old Copy"
        let old = try JSONEncoder().encode(other)
        keychain.set { state in
            var mine = state.items.first { $0.service == AutoFillKeychainItem.card.service }!
            state.items[state.items.firstIndex(of: mine)!].data = old
            mine.group = Self.app
            state.items.append(mine)
        }
        #expect(try await store().card(card.id, reason: "Fill") == card)
        #expect(keychain.asks == 1)
    }

    @Test func savingAnOldCardMovesItAndItsSummaryWithoutAnAsk() async throws {
        try await oldBuild.save(card)
        let store = store()
        try await store.save(renamed)
        #expect(groups(.card) == [Self.app])
        #expect(groups(.cardSummary) == [Self.app])
        #expect(keychain.asks == 0)
        #expect(try await store.card(card.id, reason: "Fill") == renamed)
    }

    @Test func aFailedAddWhileSavingAnOldCardKeepsTheOldCard() async throws {
        try await oldBuild.save(card)
        keychain.set { $0.failAdd = errSecIO }
        await #expect(throws: AutoFillStoreError.keychain(errSecIO)) { try await store().save(renamed) }
        keychain.set { $0.failAdd = nil }
        #expect(groups(.card) == [Self.shared])
        #expect(try await store().card(card.id, reason: "Fill") == card)
    }

    @Test func replacingACardKeepsOneItemAndNeverAsks() async throws {
        let store = store()
        try await store.save(card)
        try await store.save(renamed)
        #expect(groups(.card) == [Self.app])
        #expect(keychain.items.filter { $0.service == AutoFillKeychainItem.card.service }.map(\.account) == [card.id.uuidString])
        #expect(keychain.asks == 0)
        #expect(try await store.card(card.id, reason: "Fill") == renamed)
    }

    @Test func aReplacementWhoseFirstAddFailsLeavesTheOldCard() async throws {
        let store = store()
        try await store.save(card)
        keychain.set { $0.failAdd = errSecIO }
        await #expect(throws: AutoFillStoreError.keychain(errSecIO)) { try await store.save(renamed) }
        keychain.set { $0.failAdd = nil }
        #expect(try await store.card(card.id, reason: "Fill") == card)
        #expect(try await store.cards() == [card.summary])
    }

    @Test func aReplacementCutShortBeforeItsLastAddStillFillsTheNewCardAndSettles() async throws {
        let store = store()
        try await store.save(card)
        // The add under the card's own account fails after the old item went: the new data is
        // under the second account, and the summary still lists the card.
        keychain.set { state in
            state.failAdd = errSecIO
            state.failAddAccount = card.id.uuidString
        }
        // The save fails; the old summary stays in front of the new number.
        await #expect(throws: AutoFillStoreError.keychain(errSecIO)) { try await store.save(renamed) }
        keychain.set { $0.failAdd = nil }
        #expect(try await store.cards() == [card.summary])
        #expect(keychain.items.contains { $0.account == KeychainAutoFillStore.replacing(card.id.uuidString) })
        // The fill reads it with one ask and puts it back under the card's account.
        #expect(try await store.card(card.id, reason: "Fill") == renamed)
        #expect(keychain.asks == 1)
        #expect(keychain.items.filter { $0.service == AutoFillKeychainItem.card.service }.map(\.account) == [card.id.uuidString])
        #expect(try await store.card(card.id, reason: "Fill") == renamed)
        // The fill rewrote the summary to match the number.
        #expect(try await store.cards() == [renamed.summary])
        // Deleting removes every item of the card.
        try await store.deleteCard(card.id)
        #expect(keychain.items.isEmpty)
    }

    /// A replacement whose last add failed: the card is only under its second account.
    func cutShort(_ store: KeychainAutoFillStore) async throws -> PaymentCard {
        try await store.save(card)
        keychain.set { state in
            state.failAdd = errSecIO
            state.failAddAccount = card.id.uuidString
        }
        await #expect(throws: AutoFillStoreError.keychain(errSecIO)) { try await store.save(renamed) }
        keychain.set { $0.failAdd = nil }
        #expect(keychain.items.filter { $0.service == AutoFillKeychainItem.card.service }.map(\.account) == [KeychainAutoFillStore.replacing(card.id.uuidString)])
        return renamed
    }

    @Test func savingAgainAfterACutShortReplacementNeverLosesTheCard() async throws {
        let store = store()
        let renamed = try await cutShort(store)
        var third = card
        third.holderName = "Countess"
        // This save fails too: the card from the last save must survive it.
        keychain.set { $0.failAdd = errSecIO }
        await #expect(throws: AutoFillStoreError.keychain(errSecIO)) { try await store.save(third) }
        keychain.set { $0.failAdd = nil }
        #expect(try await store.card(card.id, reason: "Fill") == renamed)
        // And when it goes through: one item, under the card's account.
        try await store.save(third)
        #expect(keychain.items.filter { $0.service == AutoFillKeychainItem.card.service }.map(\.account) == [card.id.uuidString])
        #expect(try await store.card(card.id, reason: "Fill") == third)
    }

    @Test func aCutShortReplacementWithoutATeamStillFillsAndSettles() async throws {
        let store = store(appGroup: nil)
        let renamed = try await cutShort(store)
        #expect(try await store.card(card.id, reason: "Fill") == renamed)
        #expect(keychain.items.filter { $0.service == AutoFillKeychainItem.card.service }.map(\.account) == [card.id.uuidString])
        #expect(try await store.cards() == [renamed.summary])
    }

    @Test func anOldCopyLeftByAFillIsDroppedAtTheNextFill() async throws {
        try await oldBuild.save(card)
        keychain.set { state in
            state.failDelete = errSecIO
            state.failDeleteGroup = Self.shared
        }
        let store = store()
        #expect(try await store.card(card.id, reason: "Fill") == card)
        #expect(groups(.card) == [Self.app, Self.shared])
        keychain.set { $0.failDelete = nil }
        #expect(try await store.card(card.id, reason: "Fill") == card)
        #expect(groups(.card) == [Self.app])
        #expect(groups(.cardSummary) == [Self.app])
        #expect(keychain.asks == 2)
    }

    @Test func aRefusedAskMovesNothing() async throws {
        try await oldBuild.save(card)
        let before = keychain.items
        keychain.set { $0.denyAsk = true }
        await #expect(throws: AutoFillStoreError.cancelled) { try await store().card(card.id, reason: "Fill") }
        #expect(keychain.items == before)
    }

    // MARK: The summary is the card's existence: every write cut short at every step

    enum Fault: CaseIterable { case one, crash }

    /// Runs `operation` once clean to count its writes, then once per write index and fault kind
    /// on a fresh Keychain set up by `setup`, and hands `check` the store after a relaunch (a new
    /// store, no faults) with whether the operation reported success.
    func everyCutShort(
        setup: (KeychainAutoFillStore, KeychainAutoFillStore) async throws -> Void,
        operation: (KeychainAutoFillStore) async throws -> Void,
        asks allowed: Int = 0,
        check: (KeychainAutoFillStore, FakeKeychain, Bool, String) async throws -> Void
    ) async throws {
        #expect(renamed.summary != card.summary)
        func make(_ keychain: FakeKeychain, appGroup: String?) -> KeychainAutoFillStore {
            KeychainAutoFillStore(
                asks: true, keychain: keychain.process(Self.appGroups), appGroup: appGroup, sharedGroup: appGroup == nil ? nil : Self.shared,
                hasPasscode: { true }
            )
        }
        let clean = FakeKeychain()
        try await setup(make(clean, appGroup: Self.app), make(clean, appGroup: nil))
        clean.set { $0.writes = 0 }
        try await operation(make(clean, appGroup: Self.app))
        let count = clean.state.withLock { $0.writes }
        #expect(count > 0)
        for index in 0..<count {
            for fault in Fault.allCases {
                let keychain = FakeKeychain()
                try await setup(make(keychain, appGroup: Self.app), make(keychain, appGroup: nil))
                keychain.set { state in
                    state.writes = 0
                    if fault == .one { state.faultAt = index } else { state.crashAt = index }
                }
                let asked = keychain.asks
                let succeeded = (try? await operation(make(keychain, appGroup: Self.app))) != nil
                #expect(keychain.asks - asked <= allowed, "Face ID asked: \(fault) at write \(index)")
                keychain.set { state in
                    state.faultAt = nil
                    state.crashAt = nil
                }
                try await check(make(keychain, appGroup: Self.app), keychain, succeeded, "\(fault) at write \(index)")
            }
        }
    }

    /// After the relaunch and one listing: every listed card fills, and its summary then matches
    /// its number, with one ask each; a number without a summary is swept (where guarded items can
    /// be listed) or never fills. Returns what each
    /// listed card filled with.
    func invariant(_ store: KeychainAutoFillStore, _ keychain: FakeKeychain, _ step: String) async throws -> [PaymentCard] {
        let listed = try await store.cards()
        let suffix = KeychainAutoFillStore.replacingSuffix
        let numbers = Set(keychain.items.filter { $0.service == AutoFillKeychainItem.card.service }.map {
            $0.account.hasSuffix(suffix) ? String($0.account.dropLast(suffix.count)) : $0.account
        })
        let orphans = numbers.subtracting(listed.map(\.id.uuidString))
        if keychain.state.withLock({ $0.guardedListingNeedsAsk }) {
            // The sweep can't list guarded items here: a number without a summary stays, and never
            // fills, without an ask.
            for orphan in orphans {
                let asked = keychain.asks
                await #expect(throws: AutoFillStoreError.notFound, "a number without a summary filled: \(step)") {
                    try await store.card(UUID(uuidString: orphan)!, reason: "Fill")
                }
                #expect(keychain.asks == asked, "\(step)")
            }
        } else {
            #expect(orphans.isEmpty, "a number without a summary: \(step)")
        }
        var filled: [PaymentCard] = []
        for summary in listed {
            let asked = keychain.asks
            let card = try await store.card(summary.id, reason: "Fill")
            #expect(keychain.asks == asked + 1, "one ask per fill: \(step)")
            #expect(try await store.cards().first { $0.id == summary.id } == card.summary, "summary differs from number: \(step)")
            filled.append(card)
        }
        return filled
    }

    /// Before any listing can sweep: a card with a summary fills (with `expected`), and a number
    /// with no summary never does, without asking.
    func fillBeforeListing(_ store: KeychainAutoFillStore, _ keychain: FakeKeychain, expecting expected: PaymentCard, _ step: String) async throws {
        let account = card.id.uuidString
        let hasSummary = keychain.items.contains { $0.service == AutoFillKeychainItem.cardSummary.service && $0.account == account }
        let asked = keychain.asks
        if hasSummary {
            #expect(try await store.card(card.id, reason: "Fill") == expected, "\(step)")
        } else {
            await #expect(throws: AutoFillStoreError.notFound, "a number without a summary filled: \(step)") { try await store.card(card.id, reason: "Fill") }
            #expect(keychain.asks == asked, "asked for a card with no summary: \(step)")
        }
    }

    @Test func aFillOfAnEarlierBuildsCardCutShortAtAnyStep() async throws {
        try await everyCutShort(
            setup: { _, old in try await old.save(card) }, operation: { _ = try await $0.card(card.id, reason: "Fill") }, asks: 1
        ) { store, keychain, _, step in
            let filled = try await invariant(store, keychain, step)
            #expect(filled == [card], "\(step)")
            #expect(keychain.items.allSatisfy { $0.group == Self.app }, "left in the shared group: \(step)")
        }
    }

    @Test func aFillAfterACutShortEditCutShortAtAnyStep() async throws {
        // The edit's last add failed: the new number is under the second account, the old summary
        // in front of it. The recovery fill is cut short at every step.
        try await everyCutShort(setup: { store, _ in
            try await store.save(card)
            (store.keychain as! FakeKeychain.Process).keychain.set { state in
                state.failAdd = errSecIO
                state.failAddAccount = card.id.uuidString
            }
            _ = try? await store.save(renamed)
            (store.keychain as! FakeKeychain.Process).keychain.set { $0.failAdd = nil }
        }, operation: { _ = try await $0.card(card.id, reason: "Fill") }, asks: 1) { store, keychain, _, step in
            let filled = try await invariant(store, keychain, step)
            let listed = try await store.cards()
            #expect(filled == [renamed], "\(step)")
            #expect(listed == [renamed.summary], "\(step)")
            #expect(keychain.items.filter { $0.service == AutoFillKeychainItem.card.service }.map(\.account) == [card.id.uuidString], "\(step)")
        }
    }

    @Test func aFillFailsWhenItsSummaryCannotBeRewrittenAndTheNextOneDoesIt() async throws {
        let store = store()
        try await store.save(card)
        keychain.set { state in
            state.failAdd = errSecIO
            state.failAddAccount = card.id.uuidString
        }
        await #expect(throws: AutoFillStoreError.keychain(errSecIO)) { try await store.save(renamed) }
        keychain.set { state in
            state.failAddAccount = nil
            state.failAdd = nil
        }
        #expect(try await store.cards() == [card.summary])
        // The summary is rewritten in place: that update fails.
        keychain.set { $0.failUpdate = errSecIO }
        await #expect(throws: AutoFillStoreError.keychain(errSecIO)) { try await store.card(card.id, reason: "Fill") }
        keychain.set { $0.failUpdate = nil }
        #expect(try await store.cards() == [card.summary])
        #expect(try await store.card(card.id, reason: "Fill") == renamed)
        #expect(try await store.cards() == [renamed.summary])
    }

    @Test func aNewCardSaveCutShortAtAnyStep() async throws {
        try await everyCutShort(setup: { _, _ in }, operation: { try await $0.save(card) }) { store, keychain, succeeded, step in
            let filled = try await invariant(store, keychain, step)
            if succeeded { #expect(filled == [card], "\(step)") } else { #expect(filled.isEmpty, "a failed save left the card: \(step)") }
        }
    }

    @Test func anEditCutShortAtAnyStep() async throws {
        try await everyCutShort(setup: { store, _ in try await store.save(card) }, operation: { try await $0.save(renamed) }) { store, keychain, succeeded, step in
            let filled = try await invariant(store, keychain, step)
            #expect(filled.count == 1, "the card is gone: \(step)")
            if succeeded { #expect(filled == [renamed], "\(step)") } else { #expect(filled == [card] || filled == [renamed], "\(step)") }
        }
    }

    @Test func anEditOfAnEarlierBuildsCardCutShortAtAnyStep() async throws {
        try await everyCutShort(setup: { _, old in try await old.save(card) }, operation: { try await $0.save(renamed) }) { store, keychain, succeeded, step in
            let filled = try await invariant(store, keychain, step)
            #expect(filled.count == 1, "the card is gone: \(step)")
            if succeeded { #expect(filled == [renamed], "\(step)") } else { #expect(filled == [card] || filled == [renamed], "\(step)") }
        }
    }

    @Test func aDeleteCutShortAtAnyStep() async throws {
        try await everyCutShort(setup: { store, _ in try await store.save(card) }, operation: { try await $0.deleteCard(card.id) }) { store, keychain, succeeded, step in
            try await fillBeforeListing(store, keychain, expecting: card, step)
            let filled = try await invariant(store, keychain, step)
            if succeeded || filled.isEmpty {
                // Gone: not listed, and its number can't fill.
                #expect(filled.isEmpty, "\(step)")
                await #expect(throws: AutoFillStoreError.notFound, "\(step)") { try await store.card(card.id, reason: "Fill") }
            } else {
                #expect(filled == [card], "\(step)")
            }
        }
    }

    @Test func aDeleteOfACardMidReplacementCutShortAtAnyStep() async throws {
        // A replacement cut short left the new number under the second account.
        try await everyCutShort(setup: { store, _ in
            try await store.save(card)
            (store.keychain as! FakeKeychain.Process).keychain.set { state in
                state.failAdd = errSecIO
                state.failAddAccount = card.id.uuidString
            }
            _ = try? await store.save(renamed)
            (store.keychain as! FakeKeychain.Process).keychain.set { $0.failAdd = nil }
        }, operation: { try await $0.deleteCard(card.id) }) { store, keychain, succeeded, step in
            try await fillBeforeListing(store, keychain, expecting: renamed, step)
            let filled = try await invariant(store, keychain, step)
            if succeeded || filled.isEmpty {
                #expect(filled.isEmpty, "\(step)")
                await #expect(throws: AutoFillStoreError.notFound, "\(step)") { try await store.card(card.id, reason: "Fill") }
            } else {
                #expect(filled == [renamed], "\(step)")
            }
        }
    }

    // MARK: A phone that won't list guarded items (the owner's Touch ID phone, cfaf9dd34)

    @Test func anEarlierBuildsCardFillsWithOneAskWhereGuardedItemsCantBeListed() async throws {
        try await oldBuild.save(card)
        let store = store()
        #expect(try await store.cards() == [card.summary])
        #expect(keychain.asks == 0)
        #expect(try await store.card(card.id, reason: "Fill") == card)
        #expect(keychain.asks == 1)
        #expect(groups(.card) == [Self.app])
        #expect(groups(.cardSummary) == [Self.app])
        #expect(try await store.card(card.id, reason: "Fill") == card)
        #expect(keychain.asks == 2)
    }

    @Test func savingAndEditingACardNeverListsGuardedItems() async throws {
        let store = store()
        try await store.save(card)
        try await store.save(renamed)
        try await oldBuild.save(PaymentCard(number: "4242424242424242", expiryMonth: 1, expiryYear: 2031, holderName: "Old"))
        try await store.deleteCard(card.id)
        #expect(keychain.asks == 0)
        #expect(groups(.card) == [Self.shared])
    }

    @Test func aSweepThatCantListGuardedItemsDeletesNothingAndNeverAsks() async throws {
        try await store().save(card)
        keychain.set { state in state.items.removeAll { $0.service == AutoFillKeychainItem.cardSummary.service } }
        #expect(try await store().cards().isEmpty)
        #expect(keychain.asks == 0)
        #expect(groups(.card) == [Self.app])
        // The number left without a summary never fills.
        await #expect(throws: AutoFillStoreError.notFound) { try await store().card(card.id, reason: "Fill") }
        #expect(keychain.asks == 0)
    }

    @Test func theSharedGroupIsTheInfoPlistGroupOnlyWithATeam() {
        #expect(KeychainAutoFillStore.sharedGroup(bundle: Bundle(for: BundleMarker.self)) == nil)
    }

    @Test func theSweepNeverAsksAndRemovesNumbersWithoutASummaryInEveryGroup() async throws {
        keychain.set { $0.guardedListingNeedsAsk = false }
        // A live earlier-build card (number and summary in the shared group), and two numbers left
        // with no summary: one in the shared group, one in the app's.
        let live = PaymentCard(number: "5555555555554444", expiryMonth: 11, expiryYear: 2030, holderName: "Grace Hopper")
        try await oldBuild.save(live)
        try await oldBuild.save(card)
        keychain.set { state in
            state.items.removeAll { $0.service == AutoFillKeychainItem.cardSummary.service && $0.account == card.id.uuidString }
            var mine = state.items.first { $0.service == AutoFillKeychainItem.card.service && $0.account == card.id.uuidString }!
            mine.group = Self.app
            mine.account = KeychainAutoFillStore.replacing("00000000-0000-4000-8000-00000000000F")
            state.items.append(mine)
        }
        #expect(try await store().cards() == [live.summary])
        #expect(keychain.asks == 0)
        let numbers = keychain.items.filter { $0.service == AutoFillKeychainItem.card.service }
        #expect(numbers.map(\.account) == [live.id.uuidString])
        #expect(numbers.map(\.group) == [Self.shared])
    }

    @Test func theSweepWorksWithoutATeam() async throws {
        keychain.set { $0.guardedListingNeedsAsk = false }
        try await oldBuild.save(card)
        keychain.set { state in state.items.removeAll { $0.service == AutoFillKeychainItem.cardSummary.service } }
        #expect(try await store(appGroup: nil).cards().isEmpty)
        #expect(keychain.items.isEmpty)
    }

    @Test func withoutATeamItemsGoWhereTheyAlwaysWent() async throws {
        let store = store(appGroup: nil)
        try await store.save(address)
        try await store.save(card)
        try await store.save(renamed)
        #expect(Set(keychain.items.map(\.group)) == [Self.shared])
        #expect(try await store.addresses() == [address])
        #expect(try await store.card(card.id, reason: "Fill") == renamed)
    }
}

private final class BundleMarker {}
