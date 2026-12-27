#if os(iOS)
import BrowserCore
import DesignSystem
import Foundation
import Observation
import PerfSignposts
import Storage

/// Settings > AutoFill: the saved addresses and cards (docs/decisions.md, "AutoFill"). Every read
/// and write is the store's, off the main thread; the model keeps what the list shows.
@MainActor @Observable
public final class AutoFillSettingsModel {
    public private(set) var addresses: [AutoFillAddress] = []
    public private(set) var cards: [PaymentCardSummary] = []
    /// The device has a passcode, so cards can be kept.
    public private(set) var canKeepCards = true
    public private(set) var isLoaded = false
    /// One line under the list when a save or a delete failed.
    public var errorMessage: String?
    /// A name to start the first address with (the user's Passport name), so the form is not
    /// empty where Plain already knows something.
    public var suggestedName: String?
    private let store: any AutoFillStoring
    /// Runs after every change, so the suggestion bar and the save offers see it.
    public var onChange: () -> Void = {}

    public init(store: any AutoFillStoring) {
        self.store = store
    }

    /// The Settings row's value.
    public var summary: String {
        isLoaded ? AutoFillRules.settingsValue(addresses: addresses.count, cards: cards.count) : ""
    }

    public func load() async {
        canKeepCards = await store.canKeepCards()
        // The no-passcode line belongs to that state only: once a passcode is back it goes.
        if canKeepCards, errorMessage == AutoFillRules.noPasscodeLine { errorMessage = nil }
        let readAddresses = try? await store.addresses()
        let readCards = try? await store.cards()
        addresses = readAddresses ?? addresses
        cards = readCards ?? cards
        // A failed read is not an empty list (bug audit W11): the list says so, and the Settings
        // row shows no count until a read works.
        guard readAddresses != nil, readCards != nil else {
            if errorMessage == nil { errorMessage = Self.loadFailedLine }
            // What was read before may be out of date: no count until a read works again.
            isLoaded = false
            return
        }
        if errorMessage == Self.loadFailedLine { errorMessage = nil }
        isLoaded = true
    }

    static let loadFailedLine = String(localized: "Couldn't load.")
    /// A save is running: a second tap (Save, or Return then Save) waits for it, so one card is
    /// never saved twice.
    public private(set) var isSaving = false

    public var canAddAddress: Bool { addresses.count < FixedChoices.autoFillAddressLimit }
    public var canAddCard: Bool { canKeepCards && cards.count < FixedChoices.autoFillCardLimit }

    @discardableResult
    public func save(_ address: AutoFillAddress) async -> Bool {
        await saving { await self.change("address") { try await self.store.save(address) } }
    }

    public func deleteAddress(_ id: UUID) async {
        addresses.removeAll { $0.id == id }
        await change("address deleted") { try await self.store.deleteAddress(id) }
    }

    @discardableResult
    public func save(_ card: PaymentCard) async -> Bool {
        await saving { await self.change("card") { try await self.store.save(card) } }
    }

    /// Runs one save at a time; one asked for while another runs is refused (false).
    private func saving(_ work: () async -> Bool) async -> Bool {
        guard !isSaving else { return false }
        isSaving = true
        defer { isSaving = false }
        return await work()
    }

    public func deleteCard(_ id: UUID) async {
        cards.removeAll { $0.id == id }
        await change("card deleted") { try await self.store.deleteCard(id) }
    }

    /// The card itself, after the Keychain asked for Face ID, Touch ID or the passcode. Nil when
    /// the user said no; `errorMessage` says so when the ask failed.
    public func open(_ summary: PaymentCardSummary) async -> PaymentCard? {
        do {
            let card = try await store.card(summary.id, reason: AutoFillRules.showReason(summary))
            Signposts.signposter.emitEvent(Signposts.autoFillSettings, "card opened")
            return card
        } catch AutoFillStoreError.cancelled {
            return nil
        } catch AutoFillStoreError.notFound {
            errorMessage = AutoFillRules.cardGoneMessage
            await load()
            return nil
        } catch {
            errorMessage = String(localized: "Couldn’t confirm it’s you.")
            Haptic.failed.play()
            return nil
        }
    }

    private func change(_ what: StaticString, _ work: @escaping () async throws -> Void) async -> Bool {
        errorMessage = nil
        do {
            try await work()
            Signposts.signposter.emitEvent(Signposts.autoFillSettings, "\(what)")
            await load()
            onChange()
            return true
        } catch AutoFillStoreError.full {
            errorMessage = String(localized: "That’s as many as Plain keeps. Delete one first.")
        } catch AutoFillStoreError.noPasscode {
            errorMessage = AutoFillRules.noPasscodeLine
        } catch {
            errorMessage = String(localized: "Couldn’t save. Try again.")
        }
        await load()
        return false
    }
}
#endif
