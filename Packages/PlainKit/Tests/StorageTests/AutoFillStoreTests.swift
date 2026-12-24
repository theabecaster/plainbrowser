import BrowserCore
import Foundation
import Security
import Testing
@testable import Storage

/// The AutoFill store's rules (docs/decisions.md, "AutoFill"). The Keychain itself can't run in a
/// test process (no access group) and the simulator's skips access control, so these check the
/// rules as values and the store's behavior in memory; the real guard is checked on the phone
/// (docs/research/autofill.md, "Device checks").
struct AutoFillStoreTests {
    private let card = PaymentCard(number: "4242424242424242", expiryMonth: 3, expiryYear: 2029, holderName: "Ada Lovelace")

    @Test func cardsStayOnTheDeviceBehindUserPresence() {
        let item = AutoFillKeychainItem.card
        #expect(item.needsUserPresence)
        #expect(!item.synchronizable)
        #expect(item.accessible == kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly)
        #expect(FixedChoices.autoFillCardsNeedUserPresence && FixedChoices.autoFillCardsStayOnDevice)
    }

    @Test func aCardsSummaryNeverLeavesTheDeviceEither() {
        let item = AutoFillKeychainItem.cardSummary
        #expect(!item.needsUserPresence)
        #expect(!item.synchronizable)
        #expect(item.accessible == kSecAttrAccessibleWhenUnlockedThisDeviceOnly)
    }

    @Test func addressesFollowTheUser() {
        let item = AutoFillKeychainItem.address
        #expect(item.synchronizable == FixedChoices.autoFillAddressesSyncWithKeychain)
        #expect(!item.needsUserPresence)
        #expect(item.accessible == kSecAttrAccessibleWhenUnlocked)
    }

    @Test func theThreeKindsNeverShareAService() {
        let services = [AutoFillKeychainItem.address, .card, .cardSummary].map(\.service)
        #expect(Set(services).count == 3)
    }

    @Test func whatIsStoredOfACardHasNoSecurityCodeAndTheSummaryNoNumber() throws {
        let stored = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(card)) as? [String: Any])
        #expect(Set(stored.keys) == ["id", "number", "expiryMonth", "expiryYear", "holderName"])
        let summary = String(decoding: try JSONEncoder().encode(card.summary), as: UTF8.self)
        #expect(!summary.contains("424242424242"))
        #expect(!summary.contains("Ada"))
        #expect(summary.contains("4242"))
    }

    @Test func aCardIsReadOnlyAfterTheAsk() async throws {
        let store = InMemoryAutoFillStore { _ in .failure(.cancelled) }
        try await store.save(card)
        // Listed without an ask: brand, last four, expiry.
        #expect(try await store.cards() == [card.summary])
        #expect(await store.asks.isEmpty)
        await #expect(throws: AutoFillStoreError.cancelled) { try await store.card(card.id, reason: "Fill Visa •••• 4242") }
        #expect(await store.asks == ["Fill Visa •••• 4242"])

        let open = InMemoryAutoFillStore(cards: [card])
        #expect(try await open.card(card.id, reason: "Fill") == card)
        #expect(await open.asks.count == 1)
        // Every read asks again.
        _ = try await open.card(card.id, reason: "Fill")
        #expect(await open.asks.count == 2)
    }

    @Test func noPasscodeNoCards() async throws {
        let store = InMemoryAutoFillStore(cards: [card], hasPasscode: false)
        #expect(await store.canKeepCards() == false)
        #expect(try await store.cards().isEmpty)
        await #expect(throws: AutoFillStoreError.noPasscode) { try await store.save(card) }
        await #expect(throws: AutoFillStoreError.noPasscode) { try await store.card(card.id, reason: "Fill") }
    }

    @Test func savingAgainReplacesAndTheListHasALimit() async throws {
        let store = InMemoryAutoFillStore()
        var address = AutoFillAddress(givenName: "Ada", line1: "1 Infinite Loop", city: "Cupertino")
        try await store.save(address)
        address.city = "London"
        try await store.save(address)
        #expect(try await store.addresses() == [address])
        for number in 1..<FixedChoices.autoFillAddressLimit {
            try await store.save(AutoFillAddress(givenName: "Person \(number)"))
        }
        await #expect(throws: AutoFillStoreError.full) { try await store.save(AutoFillAddress(givenName: "One more")) }
        try await store.deleteAddress(address.id)
        #expect(try await store.addresses().count == FixedChoices.autoFillAddressLimit - 1)

        try await store.save(card)
        try await store.deleteCard(card.id)
        #expect(try await store.cards().isEmpty)
        await #expect(throws: AutoFillStoreError.notFound) { try await store.card(card.id, reason: "Fill") }
    }

    @Test func anIsolatedRunNeverTouchesTheKeychain() async throws {
        let store = KeychainAutoFillStore.make(isolated: true, arguments: ["-PlainAutoFillSeed", "address,cards"])
        #expect(store is InMemoryAutoFillStore)
        #expect(try await store.addresses() == [InMemoryAutoFillStore.testAddress])
        #expect(try await store.cards().map(\.lastFour) == ["4242", "4444"])
        let locked = KeychainAutoFillStore.make(isolated: true, arguments: ["-PlainAutoFillSeed", "card", "-PlainAutoFillAuth", "cancel"])
        let id = try #require(try await locked.cards().first?.id)
        await #expect(throws: AutoFillStoreError.cancelled) { try await locked.card(id, reason: "Fill") }
    }
}
