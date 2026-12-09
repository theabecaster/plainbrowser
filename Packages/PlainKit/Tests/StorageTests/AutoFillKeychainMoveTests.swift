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
        var generic: Data?
    }

    struct State {
        var items: [Item] = []
        var clock = Date(timeIntervalSince1970: 1_000_000)
        var asks = 0
        var failAdd: OSStatus?
        var failDelete: OSStatus?
        var failUpdate: OSStatus?
        var calls: [String] = []
        /// Seconds each write moves the clock: 0 for writes within one second (the Keychain's
        /// dates are in whole seconds).
        var tick: TimeInterval = 1
        /// A locked phone: items can be listed by attributes, not read or written.
        var locked = false
        /// Runs before each call, by name ("copy", "add", "update", "delete"): what iCloud
        /// Keychain does meanwhile.
        var meanwhile: (@Sendable (String, inout State) -> Void)?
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
                state.meanwhile?("copy", &state)
                let found = state.items.filter { matches($0, query) }
                guard !found.isEmpty else { return (errSecItemNotFound, nil) }
                let wantsData = query[kSecReturnData] as? Bool == true
                // Locked (after the first unlock): attributes still list, data does not.
                if state.locked, wantsData { return (errSecInteractionNotAllowed, nil) }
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
                    if let generic = item.generic { row[kSecAttrGeneric] = generic }
                    return row
                }
                return (errSecSuccess, (all ? rows as NSArray : rows[0] as NSDictionary) as CFTypeRef)
            }
        }

        func add(_ attributes: [CFString: Any]) -> OSStatus {
            keychain.state.withLock { state in
                state.calls.append("add")
                state.meanwhile?("add", &state)
                if state.locked { return errSecInteractionNotAllowed }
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
                if guarded, attributes[kSecAttrAccessible] != nil { return errSecParam }
                state.clock += state.tick
                state.items.append(Item(
                    service: service, account: account, group: group, synchronizable: sync,
                    accessible: attributes[kSecAttrAccessible] as? String ?? (guarded ? "guarded" : "ak"), guarded: guarded,
                    data: data, created: state.clock, modified: state.clock, generic: attributes[kSecAttrGeneric] as? Data
                ))
                return errSecSuccess
            }
        }

        func update(_ query: [CFString: Any], _ changes: [CFString: Any]) -> OSStatus {
            keychain.state.withLock { state in
                state.calls.append("update")
                state.meanwhile?("update", &state)
                if state.locked { return errSecInteractionNotAllowed }
                if let fail = state.failUpdate { return fail }
                let found = state.items.indices.filter { matches(state.items[$0], query) }
                guard !found.isEmpty else { return errSecItemNotFound }
                state.clock += state.tick
                for index in found {
                    if state.items[index].guarded { state.asks += 1 }
                    if let data = changes[kSecValueData] as? Data { state.items[index].data = data }
                    if let accessible = changes[kSecAttrAccessible] as? String { state.items[index].accessible = accessible }
                    if let generic = changes[kSecAttrGeneric] as? Data { state.items[index].generic = generic }
                    state.items[index].modified = state.clock
                }
                return errSecSuccess
            }
        }

        func delete(_ query: [CFString: Any]) -> OSStatus {
            keychain.state.withLock { state in
                state.calls.append("delete")
                state.meanwhile?("delete", &state)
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
    /// An App Group, which iOS also counts as a Keychain group of the app and its extensions.
    static let container = "group.com.example.plain"
    /// The app: `keychain-access-groups` first (so the shared group is the default), then its id,
    /// then its App Group.
    static let appGroups = [shared, app, container]
    /// The Share and notification extensions: the shared group and their own ids.
    static let shareGroups = [shared, "TEAM123456.com.example.plain.share"]

    let keychain = FakeKeychain()
    let address = AutoFillAddress(givenName: "Ada", line1: "1 Infinite Loop", city: "Cupertino")
    let card = PaymentCard(number: "4242424242424242", expiryMonth: 3, expiryYear: 2029, holderName: "Ada Lovelace")

    /// The store as this build makes it.
    func store(appGroup: String? = Self.app) -> KeychainAutoFillStore {
        let keychain = keychain
        return KeychainAutoFillStore(
            asks: true, keychain: keychain.process(Self.appGroups), appGroup: appGroup, clock: { keychain.state.withLock { $0.clock } },
            hasPasscode: { true }
        )
    }

    /// The store as builds before 2026-12-09 wrote: no group, so the default (shared) one.
    var oldBuild: KeychainAutoFillStore {
        KeychainAutoFillStore(asks: true, keychain: keychain.process(Self.appGroups), appGroup: nil, hasPasscode: { true })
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
        #expect(store.moveState.done)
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
        #expect(store.moveState.done)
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

    @Test func anEditMadeBeforeTheMoveThatArrivesAfterItWins() async throws {
        // Another device on an earlier build edits the address while offline; this phone moves the
        // old version, and the move is cut short before the old copy goes. Then the edit arrives,
        // dated before the move.
        try await oldBuild.save(address)
        // Whole seconds, as the Keychain keeps them: the same second as the copy that moved.
        let editedAt = try #require(keychain.items.first).modified
        keychain.set { $0.failDelete = errSecIO }
        let store = store()
        await store.move()
        keychain.set { $0.failDelete = nil }
        var edited = address
        edited.city = "London"
        let encoded = try JSONEncoder().encode(edited)
        keychain.set { state in
            let at = state.items.firstIndex { $0.group == Self.shared }!
            state.items[at].data = encoded
            state.items[at].modified = editedAt
        }
        #expect(try await store.addresses() == [edited])
        await store.move()
        #expect(groups(.address) == [Self.app])
        #expect(try await store.addresses() == [edited])
    }

    @Test func anOldCopyChangedDuringTheMoveIsNotDeleted() async throws {
        try await oldBuild.save(address)
        var edited = address
        edited.city = "London"
        let encoded = try JSONEncoder().encode(edited)
        let original = try #require(keychain.items.first).data
        // iCloud Keychain changes the old copy right after the move copied it.
        keychain.set { state in
            state.meanwhile = { name, state in
                guard name == "add", let at = state.items.firstIndex(where: { $0.group == Self.shared && $0.data == original }) else { return }
                state.items[at].data = encoded
                state.clock += 1
                state.items[at].modified = state.clock
            }
        }
        let store = store()
        await store.move()
        keychain.set { $0.meanwhile = nil }
        #expect(groups(.address) == [Self.app, Self.shared])
        #expect(store.moveState.failed == 1)
        #expect(try await store.addresses() == [edited])
        // The next pass (here, before that call) finished it with the newer data.
        #expect(groups(.address) == [Self.app])
        #expect(try await store.addresses() == [edited])
    }

    @Test func anAddressSyncedAfterTheMoveMovesAtTheNextCall() async throws {
        let store = store()
        #expect(try await store.addresses().isEmpty)
        #expect(store.moveState.done)
        // An earlier build on another device adds one; iCloud Keychain brings it in.
        try await oldBuild.save(address)
        #expect(try await store.addresses() == [address])
        _ = try await store.cards()
        #expect(groups(.address) == [Self.app])
        #expect(extensionSees().isEmpty)
    }

    @Test func aFailingPassRetriesOnTheNextCallsThenWaitsForTheNextLaunch() async throws {
        try await oldBuild.save(address)
        keychain.set { $0.failAdd = errSecIO }
        let before = keychain.calls.filter { $0 == "add" }.count
        let store = store()
        for _ in 0..<5 { _ = try await store.addresses() }
        #expect(store.moveState.failed == FixedChoices.autoFillMoveTries)
        #expect(keychain.calls.filter { $0 == "add" }.count - before == FixedChoices.autoFillMoveTries)
        #expect(try await store.addresses() == [address])
    }

    @Test func aLockedPhoneIsNotAFailureAndTheMoveRunsOnceUnlocked() async throws {
        try await oldBuild.save(address)
        keychain.set { $0.locked = true }
        let store = store()
        await store.move()
        #expect(!store.moveState.done)
        #expect(store.moveState.failed == 0)
        keychain.set { $0.locked = false }
        #expect(try await store.addresses() == [address])
        #expect(groups(.address) == [Self.app])
    }

    @Test func movedAddressesKeepTheirOrderWithinOneSecond() async throws {
        let names = ["Ada", "Grace", "Hedy", "Joan"]
        for name in names { try await oldBuild.save(AutoFillAddress(givenName: name)) }
        keychain.set { $0.tick = 0 }
        let store = store()
        await store.move()
        #expect(groups(.address) == Array(repeating: Self.app, count: names.count))
        #expect(try await store.addresses().map(\.givenName) == names)
    }

    @Test func savingAnOldCardThatFailsKeepsTheOldCard() async throws {
        try await oldBuild.save(card)
        let store = store()
        await store.move()
        keychain.set { $0.failAdd = errSecIO }
        var renamed = card
        renamed.holderName = "A. Lovelace"
        await #expect(throws: AutoFillStoreError.keychain(errSecIO)) { try await store.save(renamed) }
        keychain.set { $0.failAdd = nil }
        #expect(groups(.card) == [Self.shared])
        #expect(try await store.card(card.id, reason: "Fill") == card)
    }

    @Test func aCardReadFromTheAppsGroupDropsItsOldCopy() async throws {
        try await oldBuild.save(card)
        keychain.set { state in
            var mine = state.items.first { $0.service == AutoFillKeychainItem.card.service }!
            mine.group = Self.app
            state.items.append(mine)
            state.failDelete = errSecIO
        }
        let store = store()
        await store.move()
        keychain.set { $0.failDelete = nil }
        #expect(groups(.card) == [Self.app, Self.shared])
        #expect(try await store.card(card.id, reason: "Fill") == card)
        #expect(keychain.asks == 1)
        #expect(groups(.card) == [Self.app])
    }

    @Test func aScopedStoreMovesOnlyItsOwnItems() async throws {
        let other = AutoFillAddress(givenName: "Not the probe's")
        try await oldBuild.save(address)
        try await oldBuild.save(other)
        let store = KeychainAutoFillStore(
            asks: false, keychain: keychain.process(Self.appGroups), appGroup: Self.app, moveScope: [address.id.uuidString],
            hasPasscode: { true }
        )
        await store.move()
        _ = try await store.addresses()
        #expect(keychain.items.first { $0.account == address.id.uuidString }?.group == Self.app)
        #expect(keychain.items.first { $0.account == other.id.uuidString }?.group == Self.shared)
    }

    @Test func anOlderCopyLeftBehindNeverReplacesTheNewerMovedOne() async throws {
        // Two copies outside: the newer one moved, the older one's delete didn't go through.
        var older = address
        older.city = "Older"
        try await oldBuild.save(address)
        let newer = try #require(keychain.items.first)
        keychain.set { state in
            let at = state.items.firstIndex { $0.account == newer.account }!
            state.items[at].group = Self.container
        }
        let store = store()
        await store.move()
        #expect(groups(.address) == [Self.app])
        let encoded = try JSONEncoder().encode(older)
        keychain.set { state in
            var stale = newer
            stale.group = Self.shared
            stale.data = encoded
            stale.modified = newer.modified - 10
            state.items.append(stale)
        }
        #expect(try await store.addresses() == [address])
        await store.move()
        #expect(groups(.address) == [Self.app])
        #expect(try await store.addresses() == [address])
    }

    @Test func anEditSavedBackToTheMovedDataStillBeatsAnOlderCopy() async throws {
        try await oldBuild.save(address)
        let store = store()
        await store.move()
        var edited = address
        edited.city = "London"
        try await store.save(edited)
        try await store.save(address)
        // An older copy turns up outside (an earlier build on another device, offline).
        var stale = address
        stale.city = "Stale"
        let encoded = try JSONEncoder().encode(stale)
        keychain.set { state in
            var old = state.items.first { $0.group == Self.app }!
            old.group = Self.shared
            old.data = encoded
            // After the moved source's date, before the re-save: only the edit clearing the mark
            // keeps the re-save ahead.
            old.modified = old.modified - 1
            old.generic = nil
            state.items.append(old)
        }
        await store.move()
        #expect(try await store.addresses() == [address])
        #expect(groups(.address) == [Self.app])
    }

    @Test func aSaveNeverDeletesAnEditThatArrivesDuringIt() async throws {
        try await oldBuild.save(address)
        let store = store()
        await store.move()
        // A copy left outside (a delete that didn't go through), found after the pass finished.
        keychain.set { state in
            var left = state.items.first { $0.group == Self.app }!
            left.group = Self.shared
            left.generic = nil
            state.items.append(left)
        }
        var mine = address
        mine.city = "Mine"
        var theirs = address
        theirs.city = "Theirs"
        let encoded = try JSONEncoder().encode(theirs)
        // While this phone saves, iCloud Keychain brings a later edit into the old copy.
        keychain.set { state in
            state.meanwhile = { name, state in
                guard name == "update", let at = state.items.firstIndex(where: { $0.group == Self.shared && $0.data != encoded }) else { return }
                state.items[at].data = encoded
                state.items[at].modified = state.clock + 5
            }
        }
        try await store.save(mine)
        keychain.set { $0.meanwhile = nil }
        #expect(keychain.items.contains { $0.data == encoded })
        // The next pass compares: the later edit wins.
        await store.move()
        #expect(groups(.address) == [Self.app])
        #expect(try await store.addresses() == [theirs])
    }

    @Test func aCardWhoseOldCopyCouldNotGoIsCleanedUpAtTheNextCall() async throws {
        try await oldBuild.save(card)
        let store = store()
        await store.move()
        keychain.set { $0.failDelete = errSecIO }
        #expect(try await store.card(card.id, reason: "Fill") == card)
        // The retry right after the fill fails too while deletes do: both copies are still there.
        _ = try await store.cards()
        #expect(groups(.card) == [Self.app, Self.shared])
        keychain.set { $0.failDelete = nil }
        _ = try await store.cards()
        #expect(groups(.card) == [Self.app])
        #expect(keychain.asks == 1)
    }

    @Test func anEarlierBuildsEditAndRevertOfAMovedCopyStillCountsAsAnEdit() async throws {
        try await oldBuild.save(address)
        let store = store()
        await store.move()
        var edited = address
        edited.city = "London"
        // An earlier build (another device) edits the moved copy and then puts it back.
        try await oldBuild.save(edited)
        try await oldBuild.save(address)
        // A copy dated after the moved source but before that revert turns up outside.
        var stale = address
        stale.city = "Stale"
        let encoded = try JSONEncoder().encode(stale)
        keychain.set { state in
            var old = state.items.first { $0.group == Self.app }!
            old.group = Self.shared
            old.data = encoded
            old.modified = old.modified - 1
            old.generic = nil
            state.items.append(old)
        }
        await store.move()
        #expect(try await store.addresses() == [address])
        #expect(groups(.address) == [Self.app])
    }

    @Test func aSameDataSaveDuringTheMoveIsNotDeleted() async throws {
        // The old copy gets a later save with the same bytes (an edit and a revert) between the
        // listing and its delete: it waits for the next pass.
        try await oldBuild.save(address)
        keychain.set { state in
            state.meanwhile = { name, state in
                guard name == "add", let at = state.items.firstIndex(where: { $0.group == Self.shared }) else { return }
                state.clock += 5
                state.items[at].modified = state.clock
            }
        }
        let store = store()
        await store.move()
        keychain.set { $0.meanwhile = nil }
        #expect(groups(.address) == [Self.app, Self.shared])
        await store.move()
        #expect(groups(.address) == [Self.app])
        #expect(try await store.addresses() == [address])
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
