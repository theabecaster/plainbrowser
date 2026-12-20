#if os(iOS)
import BrowserCore
@testable import FeatureUI
import Foundation
import Storage
import Testing

/// Settings > AutoFill's model and the card editor's rules (bug audit W11).
@MainActor
@Suite struct AutoFillSettingsModelTests {
    private func card(_ number: String = "4242424242424242") -> PaymentCard {
        PaymentCard(id: UUID(), number: number, expiryMonth: 3, expiryYear: 2030, holderName: "Ana Ruiz")
    }

    /// A failed Keychain read showed an empty list as if it was loaded.
    @Test func aFailedReadIsNotAnEmptyList() async throws {
        let store = FlakyAutoFillStore(cards: [card()])
        await store.setFailReads(true)
        let model = AutoFillSettingsModel(store: store)
        await model.load()
        #expect(!model.isLoaded)
        #expect(model.summary.isEmpty, "no count until a read works")
        #expect(model.errorMessage == AutoFillSettingsModel.loadFailedLine)

        await store.setFailReads(false)
        await model.load()
        #expect(model.isLoaded)
        #expect(model.cards.count == 1)
        #expect(model.errorMessage == nil)

        // A later read fails: the count goes rather than stays out of date.
        await store.setFailReads(true)
        await model.load()
        #expect(!model.isLoaded && model.summary.isEmpty)
    }

    /// Save tapped twice (or Return, then Save) made two cards.
    @Test func aSecondSaveWhileOneRunsIsRefused() async throws {
        let store = FlakyAutoFillStore(holdsSaves: true)
        let model = AutoFillSettingsModel(store: store)
        await model.load()
        let first = Task { await model.save(card()) }
        while !model.isSaving { await Task.yield() }
        #expect(await model.save(card()) == false)
        await store.releaseSave()
        #expect(await first.value)
        #expect(!model.isSaving)
        #expect(try await store.cards().count == 1)
    }

    /// A second scan kept the first card's expiry.
    @Test func aScanOfAnotherCardNeverKeepsTheLastExpiry() {
        let other = AutoFillCardEditor.scanned(
            number: "5555555555554444", month: nil, year: nil, over: ("4242 4242 4242 4242", "03/30")
        )
        #expect(other.number == CardNumber.grouped("5555555555554444"))
        #expect(other.expiry.isEmpty)
        let same = AutoFillCardEditor.scanned(
            number: "4242424242424242", month: nil, year: nil, over: ("4242 4242 4242 4242", "03/30")
        )
        #expect(same.expiry == "03/30", "the same card keeps the date typed for it")
        let read = AutoFillCardEditor.scanned(
            number: "5555555555554444", month: 7, year: 2031, over: ("4242 4242 4242 4242", "03/30")
        )
        #expect(read.expiry == "07/31")
    }
}

/// The in-memory store, with reads that fail and saves held until released, on demand.
private actor FlakyAutoFillStore: AutoFillStoring {
    private let base: InMemoryAutoFillStore
    private var holdsSaves: Bool
    private var released = false
    private var held: CheckedContinuation<Void, Never>?
    private var failReads = false

    init(cards: [PaymentCard] = [], holdsSaves: Bool = false) {
        base = InMemoryAutoFillStore(cards: cards)
        self.holdsSaves = holdsSaves
    }

    func setFailReads(_ fail: Bool) { failReads = fail }

    /// Lets the held save (or the next one) go on.
    func releaseSave() {
        released = true
        held?.resume()
        held = nil
    }

    struct Failure: Error {}

    func addresses() async throws -> [AutoFillAddress] { try await base.addresses() }
    func save(_ address: AutoFillAddress) async throws { try await base.save(address) }
    func deleteAddress(_ id: UUID) async throws { try await base.deleteAddress(id) }
    func canKeepCards() async -> Bool { await base.canKeepCards() }
    func cards() async throws -> [PaymentCardSummary] {
        if failReads { throw Failure() }
        return try await base.cards()
    }
    func save(_ card: PaymentCard) async throws {
        if holdsSaves, !released { await withCheckedContinuation { held = $0 } }
        try await base.save(card)
    }
    func card(_ id: UUID, reason: String) async throws -> PaymentCard { try await base.card(id, reason: reason) }
    func deleteCard(_ id: UUID) async throws { try await base.deleteCard(id) }
}
#endif
