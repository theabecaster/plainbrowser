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
        /// Keychain calls (reads, adds, updates, deletes) counted from 0; the one at `faultAt`
        /// fails, and every one from `crashAt` on fails (the process died there).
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
                if let fault = state.write() { return (fault, nil) }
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
            context: Contexts.shared.make, hasPasscode: { true }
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

    // MARK: Cards: the summary item is the journal

    func numbers() -> [FakeKeychain.Item] { keychain.items.filter { $0.service == AutoFillKeychainItem.card.service } }

    func records() -> [AutoFillCardRecord] {
        keychain.items.filter { $0.service == AutoFillKeychainItem.cardSummary.service }.compactMap { AutoFillCardRecord(data: $0.data) }
    }

    @Test func aRecordReadsAnEarlierBuildsSummaryAsLiveAndKeepsItsJournal() throws {
        let plain = try JSONEncoder().encode(card.summary)
        #expect(AutoFillCardRecord(data: plain) == AutoFillCardRecord(card.summary))
        for journal in [AutoFillCardRecord.Journal.adding, .deleting, .replacing] {
            let record = AutoFillCardRecord(renamed.summary, journal: journal)
            #expect(AutoFillCardRecord(data: record.data) == record)
            // An earlier build reads it as a plain summary.
            #expect(try JSONDecoder().decode(PaymentCardSummary.self, from: record.data) == renamed.summary)
        }
        #expect(AutoFillCardRecord(card.summary, journal: .adding).isShown == false)
        #expect(AutoFillCardRecord(card.summary, journal: .replacing).isShown)
        #expect(AutoFillCardRecord(card.summary, tidy: true).isShown)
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
        #expect(numbers().first?.guarded == true)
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

    @Test func aCopyLeftInTheSharedGroupGoesAtTheNextFill() async throws {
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

    @Test func savingAnOldCardMovesItAndItsSummaryWithoutAnAsk() async throws {
        try await oldBuild.save(card)
        let store = store()
        try await store.save(renamed)
        #expect(groups(.card) == [Self.app])
        #expect(groups(.cardSummary) == [Self.app])
        #expect(numbers().map(\.account) == [card.id.uuidString])
        #expect(records() == [AutoFillCardRecord(renamed.summary)])
        #expect(keychain.asks == 0)
        #expect(try await store.card(card.id, reason: "Fill") == renamed)
    }

    @Test func editingACardKeepsOneNumberAndNeverAsks() async throws {
        let store = store()
        try await store.save(card)
        #expect(records() == [AutoFillCardRecord(card.summary)])
        try await store.save(renamed)
        #expect(numbers().map(\.account) == [card.id.uuidString])
        #expect(records() == [AutoFillCardRecord(renamed.summary)])
        #expect(keychain.asks == 0)
        #expect(try await store.cards() == [renamed.summary])
        #expect(try await store.card(card.id, reason: "Fill") == renamed)
    }

    @Test func anEditThatFailsBeforeItsCommitLeavesTheOldCardShownAndFilling() async throws {
        let store = store()
        try await store.save(card)
        keychain.set { $0.failAdd = errSecIO }
        await #expect(throws: AutoFillStoreError.keychain(errSecIO)) { try await store.save(renamed) }
        keychain.set { $0.failAdd = nil }
        #expect(try await store.cards() == [card.summary])
        #expect(try await store.card(card.id, reason: "Fill") == card)
    }

    /// An edit whose swap stopped after the commit: the record replacing, the new number only
    /// under the second account.
    func replacingState(_ store: KeychainAutoFillStore) async throws {
        try await store.save(card)
        keychain.set { state in
            state.failAdd = errSecIO
            state.failAddAccount = card.id.uuidString
        }
        try await store.save(renamed)
        keychain.set { $0.failAdd = nil }
        #expect(records() == [AutoFillCardRecord(renamed.summary, journal: .replacing)])
        #expect(numbers().map(\.account) == [KeychainAutoFillStore.replacing(card.id.uuidString)])
    }

    @Test func aReplacingCardShowsAndFillsTheNewCardAndTheFillFinishesTheSwap() async throws {
        let store = store()
        try await replacingState(store)
        // Shown: the new card, so the ask names it.
        #expect(try await store.cards() == [renamed.summary])
        #expect(try await store.card(card.id, reason: AutoFillRules.fillReason(renamed.summary)) == renamed)
        #expect(keychain.asks == 1)
        #expect(numbers().map(\.account) == [card.id.uuidString])
        #expect(records() == [AutoFillCardRecord(renamed.summary)])
        #expect(try await store.card(card.id, reason: "Fill") == renamed)
    }

    @Test func editingACardThatIsStillReplacingNeverLosesTheShownOne() async throws {
        let store = store()
        try await replacingState(store)
        let third = PaymentCard(id: card.id, number: "378282246310005", expiryMonth: 7, expiryYear: 2031, holderName: "Third")
        try await store.save(third)
        #expect(try await store.cards() == [third.summary])
        #expect(try await store.card(card.id, reason: "Fill") == third)
        #expect(numbers().map(\.account) == [card.id.uuidString])
        #expect(records() == [AutoFillCardRecord(third.summary)])
        #expect(keychain.asks == 1)
    }

    @Test func aSaveCutShortLeavesAHiddenRecordThatTheNextListingClears() async throws {
        let store = store()
        try await store.save(card)
        // As if the process died after the number went in, before the record went live.
        let adding = AutoFillCardRecord(card.summary, journal: .adding).data
        keychain.set { state in
            let at = state.items.firstIndex { $0.service == AutoFillKeychainItem.cardSummary.service }!
            state.items[at].data = adding
        }
        await #expect(throws: AutoFillStoreError.notFound) { try await store.card(card.id, reason: "Fill") }
        #expect(try await store.cards().isEmpty)
        #expect(keychain.items.isEmpty)
        #expect(keychain.asks == 0)
    }

    @Test func aDeleteIsCommittedByItsRecordAndFinishedAtTheNextListing() async throws {
        let store = store()
        try await store.save(card)
        keychain.set { state in
            state.failDelete = errSecIO
            state.failDeleteGroup = nil
        }
        // The record went "deleting"; the numbers could not go.
        try await store.deleteCard(card.id)
        #expect(records() == [AutoFillCardRecord(card.summary, journal: .deleting)])
        await #expect(throws: AutoFillStoreError.notFound) { try await store.card(card.id, reason: "Fill") }
        #expect(keychain.asks == 0)
        keychain.set { $0.failDelete = nil }
        #expect(try await store.cards().isEmpty)
        #expect(keychain.items.isEmpty)
    }

    @Test func aNumberWithoutARecordNeverFillsAndNeverAsks() async throws {
        try await store().save(card)
        keychain.set { state in state.items.removeAll { $0.service == AutoFillKeychainItem.cardSummary.service } }
        await #expect(throws: AutoFillStoreError.notFound) { try await store().card(card.id, reason: "Fill") }
        #expect(keychain.asks == 0)
    }

    @Test func savingAndEditingACardNeverListsGuardedItems() async throws {
        let store = store()
        try await store.save(card)
        try await store.save(renamed)
        try await oldBuild.save(PaymentCard(number: "4242424242424242", expiryMonth: 1, expiryYear: 2031, holderName: "Old"))
        _ = try await store.cards()
        try await store.deleteCard(card.id)
        #expect(keychain.asks == 0)
        #expect(groups(.card) == [Self.shared])
    }

    @Test func theSharedGroupIsTheInfoPlistGroupOnlyWithATeam() {
        #expect(KeychainAutoFillStore.sharedGroup(bundle: Bundle(for: BundleMarker.self)) == nil)
    }

    // MARK: Every Keychain call cut short

    enum Fault: CaseIterable { case one, crash }

    /// Runs `operation` once clean to count its Keychain calls, then once per call and fault kind
    /// (that call fails, or every call from it on fails: the process died there) on a fresh
    /// Keychain set up by `setup`, and hands `check` the store after a relaunch (a new store, no
    /// faults), the Keychain, whether the operation reported success, and the step's name.
    func everyCutShort(
        setup: (KeychainAutoFillStore, KeychainAutoFillStore, FakeKeychain) async throws -> Void,
        operation: (KeychainAutoFillStore) async throws -> Void,
        asks allowed: Int = 0,
        check: (KeychainAutoFillStore, FakeKeychain, Bool, String) async throws -> Void
    ) async throws {
        #expect(renamed.summary != card.summary)
        func make(_ keychain: FakeKeychain, appGroup: String?) -> KeychainAutoFillStore {
            KeychainAutoFillStore(
                asks: true, keychain: keychain.process(Self.appGroups), appGroup: appGroup, sharedGroup: appGroup == nil ? nil : Self.shared,
                context: Contexts.shared.make, hasPasscode: { true }
            )
        }
        let clean = FakeKeychain()
        try await setup(make(clean, appGroup: Self.app), make(clean, appGroup: nil), clean)
        clean.set { $0.writes = 0 }
        try await operation(make(clean, appGroup: Self.app))
        let count = clean.state.withLock { $0.writes }
        #expect(count > 0)
        for index in 0..<count {
            for fault in Fault.allCases {
                let keychain = FakeKeychain()
                try await setup(make(keychain, appGroup: Self.app), make(keychain, appGroup: nil), keychain)
                keychain.set { state in
                    state.writes = 0
                    if fault == .one { state.faultAt = index } else { state.crashAt = index }
                }
                let asked = keychain.asks
                let succeeded = (try? await operation(make(keychain, appGroup: Self.app))) != nil
                #expect(keychain.asks - asked <= allowed, "Face ID asked: \(fault) at call \(index)")
                keychain.set { state in
                    state.faultAt = nil
                    state.crashAt = nil
                }
                try await check(make(keychain, appGroup: Self.app), keychain, succeeded, "\(fault) at call \(index)")
            }
        }
    }

    /// After the relaunch: listing asks nothing; after it no number is left for a card that is not
    /// shown; every shown card fills with one ask, naming it, and fills exactly what was shown.
    func invariant(_ store: KeychainAutoFillStore, _ keychain: FakeKeychain, _ step: String) async throws -> [PaymentCard] {
        let asked = keychain.asks
        let listed = try await store.cards()
        #expect(keychain.asks == asked, "listing asked: \(step)")
        let suffix = KeychainAutoFillStore.replacingSuffix
        let numbers = Set(keychain.items.filter { $0.service == AutoFillKeychainItem.card.service }.map {
            $0.account.hasSuffix(suffix) ? String($0.account.dropLast(suffix.count)) : $0.account
        })
        #expect(numbers.isSubset(of: Set(listed.map(\.id.uuidString))), "a number for a card not shown: \(step)")
        var filled: [PaymentCard] = []
        for summary in listed {
            let before = keychain.asks
            let card = try await store.card(summary.id, reason: AutoFillRules.fillReason(summary))
            #expect(keychain.asks == before + 1, "one ask per fill: \(step)")
            #expect(card.summary == summary, "shown is not what filled: \(step)")
            filled.append(card)
        }
        #expect(try await store.cards() == filled.map(\.summary), "the list changed after the fill: \(step)")
        // After a listing, a fill of every shown card and another listing, no second account is left.
        #expect(!keychain.items.contains { $0.account.hasSuffix(suffix) }, "a second account left: \(step)")
        return filled
    }

    /// Before any listing: a card that isn't shown never fills, and never asks.
    func neverFillsBeforeListing(_ store: KeychainAutoFillStore, _ keychain: FakeKeychain, _ step: String) async {
        let asked = keychain.asks
        await #expect(throws: AutoFillStoreError.notFound, "a deleted card filled: \(step)") { try await store.card(card.id, reason: "Fill") }
        #expect(keychain.asks == asked, "\(step)")
    }

    @Test func aNewCardSaveCutShortAtAnyCall() async throws {
        try await everyCutShort(setup: { _, _, _ in }, operation: { try await $0.save(card) }) { store, keychain, succeeded, step in
            if !succeeded { await neverFillsBeforeListing(store, keychain, step) }
            let filled = try await invariant(store, keychain, step)
            #expect(filled == (succeeded ? [card] : []), "\(step)")
        }
    }

    @Test func anEditCutShortAtAnyCall() async throws {
        try await everyCutShort(setup: { store, _, _ in try await store.save(card) }, operation: { try await $0.save(renamed) }) { store, keychain, succeeded, step in
            let filled = try await invariant(store, keychain, step)
            // An edit fails only before its commit.
            #expect(filled == (succeeded ? [renamed] : [card]), "\(step)")
        }
    }

    @Test func anEditOfAnEarlierBuildsCardCutShortAtAnyCall() async throws {
        try await everyCutShort(setup: { _, old, _ in try await old.save(card) }, operation: { try await $0.save(renamed) }) { store, keychain, succeeded, step in
            let filled = try await invariant(store, keychain, step)
            #expect(filled == (succeeded ? [renamed] : [card]), "\(step)")
            #expect(keychain.items.allSatisfy { $0.group == Self.app }, "left in the shared group: \(step)")
        }
    }

    @Test func aDeleteCutShortAtAnyCall() async throws {
        try await everyCutShort(setup: { store, _, _ in try await store.save(card) }, operation: { try await $0.deleteCard(card.id) }) { store, keychain, succeeded, step in
            if succeeded { await neverFillsBeforeListing(store, keychain, step) }
            let filled = try await invariant(store, keychain, step)
            // A delete fails only before its commit.
            #expect(filled == (succeeded ? [] : [card]), "\(step)")
        }
    }

    /// The setup for the replacing matrices: an edit whose swap stopped after its commit.
    func setUpReplacing(_ store: KeychainAutoFillStore, _ keychain: FakeKeychain) async throws {
        try await store.save(card)
        keychain.set { state in
            state.failAdd = errSecIO
            state.failAddAccount = card.id.uuidString
        }
        try await store.save(renamed)
        keychain.set { $0.failAdd = nil }
    }

    @Test func aFillFinishingASwapCutShortAtAnyCall() async throws {
        try await everyCutShort(
            setup: { store, _, keychain in try await setUpReplacing(store, keychain) },
            operation: { _ = try await $0.card(card.id, reason: "Fill") }, asks: 1
        ) { store, keychain, _, step in
            let filled = try await invariant(store, keychain, step)
            #expect(filled == [renamed], "\(step)")
        }
    }

    @Test func anEditOfACardStillReplacingCutShortAtAnyCall() async throws {
        let third = PaymentCard(id: card.id, number: "378282246310005", expiryMonth: 7, expiryYear: 2031, holderName: "Third")
        try await everyCutShort(
            setup: { store, _, keychain in try await setUpReplacing(store, keychain) }, operation: { try await $0.save(third) }
        ) { store, keychain, succeeded, step in
            let filled = try await invariant(store, keychain, step)
            #expect(filled == (succeeded ? [third] : [renamed]), "\(step)")
        }
    }

    @Test func aDeleteOfACardStillReplacingCutShortAtAnyCall() async throws {
        try await everyCutShort(
            setup: { store, _, keychain in try await setUpReplacing(store, keychain) }, operation: { try await $0.deleteCard(card.id) }
        ) { store, keychain, succeeded, step in
            if succeeded { await neverFillsBeforeListing(store, keychain, step) }
            let filled = try await invariant(store, keychain, step)
            #expect(filled == (succeeded ? [] : [renamed]), "\(step)")
        }
    }

    // Every state an edit's swap can stop in after its commit, built directly.

    enum Stop: CaseIterable {
        /// `<id>` deleted, the new number only under the second account.
        case secondOnly
        /// `<id>` couldn't be deleted: the old number there, the new one under the second account.
        case both
        /// The new number under both accounts (the second couldn't be deleted).
        case newUnderBoth
        /// The new number under `<id>`, the second account gone, the record still replacing.
        case primaryOnly
        /// Live and tidy, with the second account still there (an edit of a card still replacing).
        case tidy
    }

    /// Puts the Keychain in `stop`, with `card` as the old card and `renamed` as the new one.
    func setUp(_ stop: Stop, _ keychain: FakeKeychain) async throws {
        let store = KeychainAutoFillStore(
            asks: true, keychain: keychain.process(Self.appGroups), appGroup: Self.app, sharedGroup: Self.shared, context: Contexts.shared.make, hasPasscode: { true }
        )
        try await store.save(card)
        let account = card.id.uuidString, second = KeychainAutoFillStore.replacing(account)
        let old = try JSONEncoder().encode(card), new = try JSONEncoder().encode(renamed)
        keychain.set { state in
            let template = state.items.first { $0.service == AutoFillKeychainItem.card.service }!
            func number(_ name: String, _ data: Data) -> FakeKeychain.Item {
                var item = template
                item.account = name
                item.data = data
                return item
            }
            state.items.removeAll { $0.service == AutoFillKeychainItem.card.service }
            let numbers: [FakeKeychain.Item] = switch stop {
            case .secondOnly: [number(second, new)]
            case .both: [number(account, old), number(second, new)]
            case .newUnderBoth: [number(account, new), number(second, new)]
            case .primaryOnly: [number(account, new)]
            case .tidy: [number(account, new), number(second, old)]
            }
            state.items += numbers
            let record = stop == .tidy ? AutoFillCardRecord(renamed.summary, tidy: true) : AutoFillCardRecord(renamed.summary, journal: .replacing)
            let at = state.items.firstIndex { $0.service == AutoFillKeychainItem.cardSummary.service }!
            state.items[at].data = record.data
        }
    }

    @Test func everyStopAfterACommitFillsTheShownCardAndSettles() async throws {
        for stop in Stop.allCases {
            let keychain = FakeKeychain()
            try await setUp(stop, keychain)
            let store = KeychainAutoFillStore(
                asks: true, keychain: keychain.process(Self.appGroups), appGroup: Self.app, sharedGroup: Self.shared, context: Contexts.shared.make, hasPasscode: { true }
            )
            let filled = try await invariant(store, keychain, "\(stop)")
            #expect(filled == [renamed], "\(stop)")
            #expect(keychain.items.filter { $0.service == AutoFillKeychainItem.card.service }.map(\.account) == [card.id.uuidString], "\(stop)")
        }
    }

    @Test func anEditFromEveryStopCutShortAtAnyCall() async throws {
        let third = PaymentCard(id: card.id, number: "378282246310005", expiryMonth: 7, expiryYear: 2031, holderName: "Third")
        for stop in Stop.allCases {
            try await everyCutShort(setup: { _, _, keychain in try await setUp(stop, keychain) }, operation: { try await $0.save(third) }) { store, keychain, succeeded, step in
                let filled = try await invariant(store, keychain, "\(stop), \(step)")
                #expect(filled == (succeeded ? [third] : [renamed]), "\(stop), \(step)")
            }
        }
    }

    @Test func aFillFromEveryStopCutShortAtAnyCall() async throws {
        for stop in Stop.allCases {
            try await everyCutShort(
                setup: { _, _, keychain in try await setUp(stop, keychain) }, operation: { _ = try await $0.card(card.id, reason: "Fill") }, asks: 1
            ) { store, keychain, _, step in
                let filled = try await invariant(store, keychain, "\(stop), \(step)")
                #expect(filled == [renamed], "\(stop), \(step)")
            }
        }
    }

    @Test func aDeleteFromEveryStopCutShortAtAnyCall() async throws {
        for stop in Stop.allCases {
            try await everyCutShort(setup: { _, _, keychain in try await setUp(stop, keychain) }, operation: { try await $0.deleteCard(card.id) }) { store, keychain, succeeded, step in
                if succeeded { await neverFillsBeforeListing(store, keychain, "\(stop), \(step)") }
                let filled = try await invariant(store, keychain, "\(stop), \(step)")
                #expect(filled == (succeeded ? [] : [renamed]), "\(stop), \(step)")
            }
        }
    }

    @Test func aListingFinishingLeftoversCutShortAtAnyCall() async throws {
        // A delete and a save that both stopped after their commit, and a tidy record.
        try await everyCutShort(setup: { store, _, keychain in
            try await setUp(.tidy, keychain)
            let other = PaymentCard(number: "4242424242424242", expiryMonth: 2, expiryYear: 2032, holderName: "Other")
            try await store.save(other)
            let adding = AutoFillCardRecord(other.summary, journal: .adding).data
            keychain.set { state in
                let at = state.items.firstIndex { $0.service == AutoFillKeychainItem.cardSummary.service && $0.account == other.id.uuidString }!
                state.items[at].data = adding
            }
        }, operation: { _ = try await $0.cards() }) { store, keychain, _, step in
            let filled = try await invariant(store, keychain, step)
            #expect(filled == [renamed], "\(step)")
        }
    }

    @Test func aDeleteOfAnEarlierBuildsCardCutShortAtAnyCall() async throws {
        try await everyCutShort(setup: { _, old, _ in try await old.save(card) }, operation: { try await $0.deleteCard(card.id) }) { store, keychain, succeeded, step in
            if succeeded { await neverFillsBeforeListing(store, keychain, step) }
            let filled = try await invariant(store, keychain, step)
            #expect(filled == (succeeded ? [] : [card]), "\(step)")
            if succeeded { #expect(keychain.items.isEmpty, "\(step)") }
        }
    }

    @Test func aLaterBuildsJournalIsHiddenAndLeftAlone() async throws {
        try await store().save(card)
        var object = try #require(JSONSerialization.jsonObject(with: AutoFillCardRecord(card.summary).data) as? [String: Any])
        object["journal"] = "archived"
        let later = try JSONSerialization.data(withJSONObject: object)
        keychain.set { state in
            let at = state.items.firstIndex { $0.service == AutoFillKeychainItem.cardSummary.service }!
            state.items[at].data = later
        }
        let before = keychain.items
        #expect(try await store().cards().isEmpty)
        await #expect(throws: AutoFillStoreError.notFound) { try await store().card(card.id, reason: "Fill") }
        #expect(keychain.items == before)
    }

    @Test func aFillOfAnEarlierBuildsCardCutShortAtAnyCall() async throws {
        try await everyCutShort(
            setup: { _, old, _ in try await old.save(card) }, operation: { _ = try await $0.card(card.id, reason: "Fill") }, asks: 1
        ) { store, keychain, _, step in
            let filled = try await invariant(store, keychain, step)
            #expect(filled == [card], "\(step)")
            #expect(keychain.items.allSatisfy { $0.group == Self.app }, "left in the shared group: \(step)")
        }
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

/// Two contexts made once: the in-memory Keychain reads only whether the ask is switched off,
/// and making an `LAContext` talks to the system each time (the matrices make thousands).
final class Contexts: @unchecked Sendable {
    static let shared = Contexts()
    private let asking = LAContext()
    private let silent: LAContext = {
        let context = LAContext()
        context.interactionNotAllowed = true
        return context
    }()

    func make(_ asks: Bool, _ reason: String?) -> LAContext { asks ? asking : silent }
}
