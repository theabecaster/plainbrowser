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
        var modified: Date
    }

    struct State {
        var items: [Item] = []
        var clock = Date(timeIntervalSince1970: 1_000_000)
        var asks = 0
        var failAdd: OSStatus?
        var failDelete: OSStatus?
        var failUpdate: OSStatus?
        var calls: [String] = []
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

        private func noInteraction(_ query: [CFString: Any]) -> Bool {
            (query[kSecUseAuthenticationContext] as? LAContext)?.interactionNotAllowed == true
        }

        func copyMatching(_ query: [CFString: Any]) -> (status: OSStatus, result: CFTypeRef?) {
            keychain.state.withLock { state in
                state.calls.append("copy")
                let found = state.items.filter { matches($0, query) }
                guard !found.isEmpty else { return (errSecItemNotFound, nil) }
                let wantsData = query[kSecReturnData] as? Bool == true
                let all = (query[kSecMatchLimit] as? String) == (kSecMatchLimitAll as String)
                let picked = all ? found : [found[0]]
                if wantsData, picked.contains(where: \.guarded) {
                    if noInteraction(query) { return (errSecInteractionNotAllowed, nil) }
                    state.asks += 1
                }
                guard query[kSecReturnAttributes] as? Bool == true else {
                    return (errSecSuccess, picked[0].data as CFData)
                }
                let rows: [[CFString: Any]] = picked.map { item in
                    var row: [CFString: Any] = [
                        kSecAttrService: item.service, kSecAttrAccount: item.account, kSecAttrAccessGroup: item.group,
                        kSecAttrSynchronizable: item.synchronizable, kSecAttrAccessible: item.accessible,
                        kSecAttrCreationDate: item.created, kSecAttrModificationDate: item.modified,
                    ]
                    if wantsData { row[kSecValueData] = item.data }
                    return row
                }
                return (errSecSuccess, (all ? rows as NSArray : rows[0] as NSDictionary) as CFTypeRef)
            }
        }

        func add(_ attributes: [CFString: Any]) -> OSStatus {
            keychain.state.withLock { state in
                state.calls.append("add")
                if let fail = state.failAdd { return fail }
                let group = attributes[kSecAttrAccessGroup] as? String ?? groups[0]
                guard groups.contains(group) else { return errSecMissingEntitlement }
                guard let service = attributes[kSecAttrService] as? String, let account = attributes[kSecAttrAccount] as? String,
                      let data = attributes[kSecValueData] as? Data
                else { return errSecParam }
                let sync = attributes[kSecAttrSynchronizable] as? Bool ?? false
                if state.items.contains(where: { $0.service == service && $0.account == account && $0.group == group && $0.synchronizable == sync }) {
                    return errSecDuplicateItem
                }
                let guarded = attributes[kSecAttrAccessControl] != nil
                state.clock += 1
                state.items.append(Item(
                    service: service, account: account, group: group, synchronizable: sync,
                    accessible: attributes[kSecAttrAccessible] as? String ?? (guarded ? "guarded" : "ak"), guarded: guarded,
                    data: data, created: state.clock, modified: state.clock
                ))
                return errSecSuccess
            }
        }

        func update(_ query: [CFString: Any], _ changes: [CFString: Any]) -> OSStatus {
            keychain.state.withLock { state in
                state.calls.append("update")
                if let fail = state.failUpdate { return fail }
                let found = state.items.indices.filter { matches(state.items[$0], query) }
                guard !found.isEmpty else { return errSecItemNotFound }
                state.clock += 1
                for index in found {
                    if state.items[index].guarded { state.asks += 1 }
                    if let data = changes[kSecValueData] as? Data { state.items[index].data = data }
                    if let accessible = changes[kSecAttrAccessible] as? String { state.items[index].accessible = accessible }
                    state.items[index].modified = state.clock
                }
                return errSecSuccess
            }
        }

        func delete(_ query: [CFString: Any]) -> OSStatus {
            keychain.state.withLock { state in
                state.calls.append("delete")
                if let fail = state.failDelete { return fail }
                let before = state.items.count
                state.items.removeAll { matches($0, query) }
                return state.items.count == before ? errSecItemNotFound : errSecSuccess
            }
        }
    }
}

/// AutoFill's items move out of the group the app shares with its extensions (docs/decisions.md,
/// "AutoFill: the app's own Keychain group"). Real access groups exist only on a signed build on a
/// phone (`AutoFillDeviceTests`); here a Keychain in memory keeps them as iOS does.
struct AutoFillKeychainMoveTests {
    static let shared = "TEAM123456.com.example.plain.shared"
    static let app = "TEAM123456.com.example.plain"
    /// The app: `keychain-access-groups` first (so the shared group is the default), then its id.
    static let appGroups = [shared, app]
    /// The Share and notification extensions: the shared group and their own ids.
    static let shareGroups = [shared, "TEAM123456.com.example.plain.share"]

    let keychain = FakeKeychain()
    let address = AutoFillAddress(givenName: "Ada", line1: "1 Infinite Loop", city: "Cupertino")
    let card = PaymentCard(number: "4242424242424242", expiryMonth: 3, expiryYear: 2029, holderName: "Ada Lovelace")

    /// The store as this build makes it.
    func store(appGroup: String? = Self.app) -> KeychainAutoFillStore {
        KeychainAutoFillStore(asks: true, keychain: keychain.process(Self.appGroups), appGroup: appGroup) { true }
    }

    /// The store as builds before 2026-12-09 wrote: no group, so the default (shared) one.
    var oldBuild: KeychainAutoFillStore {
        KeychainAutoFillStore(asks: true, keychain: keychain.process(Self.appGroups), appGroup: nil) { true }
    }

    /// What the Share extension could read of AutoFill's services.
    func extensionSees() -> [FakeKeychain.Item] {
        keychain.items.filter { Self.shareGroups.contains($0.group) && $0.service.hasPrefix("plain.autofill.") }
    }

    func groups(_ service: AutoFillKeychainItem) -> [String] {
        keychain.items.filter { $0.service == service.service }.map(\.group).sorted()
    }

    @Test func theAppGroupIsTheTeamPrefixAndTheAppsIdOrNoneWithoutATeam() {
        #expect(KeychainAutoFillStore.appGroup(shared: Self.shared, bundleID: "com.example.plain") == Self.app)
        #expect(KeychainAutoFillStore.appGroup(shared: "ABCDE12345.x.shared", bundleID: "com.example.plain.dev") == "ABCDE12345.com.example.plain.dev")
        // Signed with no team: $(AppIdentifierPrefix) is empty.
        #expect(KeychainAutoFillStore.appGroup(shared: "dev.abrahamgonzalez.plainbrowser.shared", bundleID: "dev.abrahamgonzalez.plainbrowser") == nil)
        #expect(KeychainAutoFillStore.appGroup(shared: "", bundleID: "com.example.plain") == nil)
        #expect(KeychainAutoFillStore.appGroup(shared: "TEAM123456.", bundleID: "com.example.plain") == nil)
        #expect(KeychainAutoFillStore.appGroup(shared: Self.shared, bundleID: "") == nil)
        // A unit test process has no Info.plist group.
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

    @Test func nothingToMove() async {
        let store = store()
        await store.move()
        #expect(keychain.items.isEmpty)
        #expect(!keychain.calls.contains("add") && !keychain.calls.contains("delete"))
        #expect(store.hasMoved)
        // Only the app's group already: nothing is written.
        try? await store.save(address)
        let before = keychain.calls.count
        await store.move()
        #expect(keychain.calls.dropFirst(before).allSatisfy { $0 == "copy" })
    }

    @Test func addressesAndSummariesMoveWithTheirAttributesAndCardsWaitWithoutAnAsk() async throws {
        let second = AutoFillAddress(givenName: "Grace", line1: "2 Navy Way", city: "Arlington")
        try await oldBuild.save(address)
        try await oldBuild.save(second)
        try await oldBuild.save(card)
        let old = keychain.items
        let store = store()
        await store.move()

        #expect(keychain.asks == 0)
        #expect(groups(.address) == [Self.app, Self.app])
        #expect(groups(.cardSummary) == [Self.app])
        // The card is not read at launch: it stays until its next fill.
        #expect(groups(.card) == [Self.shared])
        for item in keychain.items where item.service != AutoFillKeychainItem.card.service {
            let was = try #require(old.first { $0.service == item.service && $0.account == item.account })
            #expect(item.data == was.data && item.synchronizable == was.synchronizable && item.accessible == was.accessible)
        }
        #expect(try await store.addresses() == [address, second])
        #expect(try await store.cards() == [card.summary])

        // The fill asks once, reads the old copy, and moves it with its access control.
        #expect(try await store.card(card.id, reason: "Fill") == card)
        #expect(keychain.asks == 1)
        #expect(groups(.card) == [Self.app])
        #expect(keychain.items.first { $0.service == AutoFillKeychainItem.card.service }?.guarded == true)
        #expect(extensionSees().isEmpty)
        #expect(try await store.card(card.id, reason: "Fill") == card)
        #expect(keychain.asks == 2)
    }

    @Test func theFirstAutoFillCallMovesFirst() async throws {
        try await oldBuild.save(address)
        let store = store()
        #expect(try await store.addresses() == [address])
        #expect(groups(.address) == [Self.app])
        #expect(store.hasMoved)
    }

    @Test func aMoveCutShortShowsOnceAndFinishes() async throws {
        // A crash between the add and the delete: both copies.
        try await oldBuild.save(address)
        let store = store()
        let copy = try #require(keychain.items.first)
        keychain.set { state in
            var mine = copy
            mine.group = Self.app
            state.clock += 1
            mine.created = state.clock
            mine.modified = state.clock
            state.items.append(mine)
        }
        keychain.set { $0.failDelete = errSecIO }
        #expect(try await store.addresses() == [address])
        keychain.set { $0.failDelete = nil }
        await store.move()
        #expect(groups(.address) == [Self.app])
        #expect(try await store.addresses() == [address])
    }

    @Test func anOldCopyEditedLaterWinsOverTheMovedOne() async throws {
        // Another device on an earlier build edited the old copy after this one moved it.
        try await oldBuild.save(address)
        await store().move()
        var edited = address
        edited.city = "London"
        let encoded = try JSONEncoder().encode(edited)
        keychain.set { state in
            state.clock += 1
            var old = state.items.first { $0.group == Self.app }!
            old.group = Self.shared
            old.data = encoded
            old.modified = state.clock
            state.items.append(old)
        }
        let store = store()
        #expect(try await store.addresses().first == edited)
        await store.move()
        #expect(try await store.addresses().first == edited)
        #expect(!keychain.items.contains { $0.group == Self.shared && $0.account == address.id.uuidString })
    }

    @Test func aDuplicateCardLosesItsOldCopyWithoutAnAsk() async throws {
        try await oldBuild.save(card)
        // Its copy is already in the app's group (a fill moved it; the delete didn't go through).
        keychain.set { state in
            var mine = state.items.first { $0.service == AutoFillKeychainItem.card.service }!
            mine.group = Self.app
            state.items.append(mine)
        }
        let store = store()
        await store.move()
        #expect(keychain.asks == 0)
        #expect(groups(.card) == [Self.app])
        #expect(groups(.cardSummary) == [Self.app])
        #expect(try await store.card(card.id, reason: "Fill") == card)
        #expect(keychain.asks == 1)
    }

    @Test func aFailedAddKeepsTheOldCopyAndTheNextMoveFinishes() async throws {
        try await oldBuild.save(address)
        try await oldBuild.save(card)
        let failures = WriteFailures.count
        keychain.set { $0.failAdd = errSecIO }
        let store = store()
        await store.move()
        #expect(groups(.address) == [Self.shared])
        #expect(groups(.cardSummary) == [Self.shared])
        #expect(WriteFailures.count > failures)
        // Nothing is lost: still listed and still fills.
        #expect(try await store.addresses() == [address])
        #expect(try await store.cards() == [card.summary])
        #expect(try await store.card(card.id, reason: "Fill") == card)
        #expect(groups(.card) == [Self.shared])

        keychain.set { $0.failAdd = nil }
        await store.move()
        #expect(groups(.address) == [Self.app])
        #expect(groups(.cardSummary) == [Self.app])
    }

    @Test func aFailedDeleteLeavesTwoCopiesShownOnceAndTheNextMoveFinishes() async throws {
        try await oldBuild.save(address)
        keychain.set { $0.failDelete = errSecIO }
        let store = store()
        await store.move()
        #expect(groups(.address) == [Self.app, Self.shared])
        #expect(try await store.addresses() == [address])
        keychain.set { $0.failDelete = nil }
        await store.move()
        #expect(groups(.address) == [Self.app])
        // Idempotent: a third move changes nothing.
        let before = keychain.items
        await store.move()
        #expect(keychain.items == before)
    }

    @Test func savingOverAnOldItemLeavesOneCopyInTheAppsGroup() async throws {
        try await oldBuild.save(address)
        try await oldBuild.save(card)
        keychain.set { $0.failAdd = errSecIO }
        let store = store()
        await store.move()
        keychain.set { $0.failAdd = nil }
        var edited = address
        edited.city = "London"
        try await store.save(edited)
        try await store.save(card)
        #expect(groups(.address) == [Self.app])
        #expect(groups(.card) == [Self.app])
        #expect(groups(.cardSummary) == [Self.app])
        #expect(try await store.addresses() == [edited])
        #expect(keychain.asks == 0)
    }

    @Test func deletingRemovesEveryCopy() async throws {
        try await oldBuild.save(address)
        try await oldBuild.save(card)
        keychain.set { $0.failDelete = errSecIO }
        let store = store()
        await store.move()
        keychain.set { $0.failDelete = nil }
        try await store.deleteAddress(address.id)
        try await store.deleteCard(card.id)
        #expect(keychain.items.isEmpty)
    }

    @Test func theLimitCountsAnItemInTwoGroupsOnce() async throws {
        keychain.set { $0.failDelete = errSecIO }
        for number in 0..<FixedChoices.autoFillAddressLimit { try await oldBuild.save(AutoFillAddress(givenName: "P\(number)")) }
        let store = store()
        await store.move()
        keychain.set { $0.failDelete = nil }
        #expect(try await store.addresses().count == FixedChoices.autoFillAddressLimit)
        await #expect(throws: AutoFillStoreError.full) { try await store.save(AutoFillAddress(givenName: "One more")) }
    }

    @Test func withoutATeamItemsGoWhereTheyAlwaysWent() async throws {
        let store = store(appGroup: nil)
        try await store.save(address)
        await store.move()
        #expect(groups(.address) == [Self.shared])
        #expect(try await store.addresses() == [address])
    }
}

private final class BundleMarker {}
