import Foundation

/// What AutoFill says, and when it offers to save (docs/decisions.md, "AutoFill";
/// docs/state-rules.md, "AutoFill"). One place, so the bar, the toasts and Settings agree.
public enum AutoFillRules {
    // MARK: The offer to save

    /// What Plain remembers of an offer for the rest of the launch, so the same details are
    /// offered once: nothing a card's number could be worked back from (brand, last four and
    /// expiry only).
    public static func key(_ capture: AutoFillCapture) -> String {
        switch capture {
        case .card(let card):
            return "card/\(card.brand.rawValue)/\(card.lastFour)/\(card.expiryMonth)/\(card.expiryYear)"
        case .address(let address):
            let street = address.line1.lowercased().filter { $0.isLetter || $0.isNumber }
            return "address/\(street)/\(address.postalCode.lowercased().filter { $0.isLetter || $0.isNumber })"
        }
    }

    public enum SaveDecision: Equatable, Sendable {
        /// Nothing to ask: already saved, already asked this launch, no place to keep it, or
        /// the user has let these offers pass.
        case none
        /// Ask. `replacing` is the saved card these details renew (same brand and last four,
        /// another expiry): saving takes its place.
        case offer(replacing: UUID?)
    }

    /// - Parameters:
    ///   - passed: offers of this kind the user let pass in a row (`autoFillSaveOffersBeforeQuiet`).
    ///   - asked: the keys offered this launch.
    public static func saveDecision(
        for capture: AutoFillCapture, addresses: [AutoFillAddress], cards: [PaymentCardSummary], canKeepCards: Bool,
        passed: Int, asked: Set<String>
    ) -> SaveDecision {
        guard passed < FixedChoices.autoFillSaveOffersBeforeQuiet, !asked.contains(key(capture)) else { return .none }
        switch capture {
        case .card(let card):
            guard canKeepCards, card.isValid, !card.summary.isExpired() else { return .none }
            let same = cards.filter { $0.brand == card.brand && $0.lastFour == card.lastFour }
            if same.contains(where: { $0.expiryMonth == card.expiryMonth && $0.expiryYear == card.expiryYear }) { return .none }
            if let renewed = same.first { return .offer(replacing: renewed.id) }
            return cards.count < FixedChoices.autoFillCardLimit ? .offer(replacing: nil) : .none
        case .address(let address):
            guard !address.isEmpty, !addresses.contains(where: { $0.matches(address) }) else { return .none }
            return addresses.count < FixedChoices.autoFillAddressLimit ? .offer(replacing: nil) : .none
        }
    }

    /// The toast's question. Sentence case, as messages are; the button is `saveButton`.
    public static func saveQuestion(_ capture: AutoFillCapture) -> String {
        switch capture {
        case .card(let card): String(localized: "Save \(card.summary.title)?")
        case .address: String(localized: "Save this address?")
        }
    }

    /// One question for everything a sent form held: a checkout's card and its address are one
    /// decision, not two toasts.
    public static func saveQuestion(_ captures: [AutoFillCapture]) -> String {
        let card = captures.compactMap { capture -> PaymentCard? in
            if case .card(let card) = capture { return card } else { return nil }
        }.first
        let hasAddress = captures.contains { if case .address = $0 { return true } else { return false } }
        if let card, hasAddress { return String(localized: "Save \(card.summary.title) and this address?") }
        return captures.first.map { saveQuestion($0) } ?? ""
    }

    public static let saveButton = String(localized: "Save")
    /// After Save: where it went, since nothing else on screen shows it.
    public static let savedMessage = String(localized: "Saved to AutoFill")
    public static let saveFailedMessage = String(localized: "Couldn’t save. Try again in Settings.")

    // MARK: The suggestion bar

    /// What the system's Face ID or passcode sheet says for a card ("Fill Visa •••• 4242").
    public static func fillReason(_ card: PaymentCardSummary) -> String { String(localized: "Fill \(card.title)") }
    /// And for opening a card in Settings.
    public static func showReason(_ card: PaymentCardSummary) -> String { String(localized: "Show \(card.title)") }

    /// VoiceOver's words for a card's suggestion.
    public static func cardLabel(_ card: PaymentCardSummary, site: String?) -> String {
        let digits = card.lastFour.map(String.init).joined(separator: " ")
        // Whole sentences per case: Spanish words "card" and a brand's name differently.
        switch (card.brand == .unknown, site) {
        case (true, nil): return String(localized: "Fill Card ending in \(digits)")
        case (true, let site?): return String(localized: "Fill Card ending in \(digits), on \(site)")
        case (false, nil): return String(localized: "Fill \(card.brand.name) ending in \(digits)")
        case (false, let site?): return String(localized: "Fill \(card.brand.name) ending in \(digits), on \(site)")
        }
    }

    /// `detail` is the street that tells two addresses under one name apart.
    public static func addressLabel(_ address: AutoFillAddress, detail: String? = nil) -> String {
        if let detail { return String(localized: "Fill address, \(address.title), \(detail)") }
        return String(localized: "Fill address, \(address.title)")
    }

    public static let scanCardTitle = String(localized: "Scan Card")
    public static let addCardTitle = String(localized: "Add Card")

    /// The Keychain refused: Face ID, Touch ID and the passcode all failed.
    public static let notConfirmedMessage = String(localized: "Couldn’t confirm it’s you. Card not filled.")
    /// The card is gone from the Keychain (the passcode was turned off and on again).
    public static let cardGoneMessage = String(localized: "This card is no longer saved.")
    /// The page changed under the suggestion.
    public static let nothingFilledMessage = String(localized: "Nothing to fill here.")

    // MARK: Settings

    public static let settingsTitle = String(localized: "AutoFill")

    /// The Settings row's value: what is saved, or nothing to say.
    public static func settingsValue(addresses: Int, cards: Int) -> String {
        switch (addresses > 0, cards > 0) {
        case (true, true): String(localized: "\(addresses) addresses, \(cards) cards")
        case (true, false): String(localized: "\(addresses) addresses")
        case (false, true): String(localized: "\(cards) cards")
        case (false, false): ""
        }
    }

    // No footers explain AutoFill (owner, 2026-12-09: "just provide the feature"): how it works,
    // where cards live and what syncs are the privacy policy's (docs/ui-reference.md, "Settings").
    /// The one line Settings > AutoFill shows, and only on a device with no passcode: the state
    /// where cards can't be saved and the user can change that. Never names Face ID or the
    /// iPhone: the same words are right with Touch ID and on an iPad.
    public static let noPasscodeLine = String(localized: "Set a passcode to save cards.")
}
