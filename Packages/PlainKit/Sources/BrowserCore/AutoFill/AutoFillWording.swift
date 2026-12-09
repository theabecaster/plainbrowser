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
        case .card(let card): "Save \(card.summary.title)?"
        case .address: "Save this address?"
        }
    }

    /// One question for everything a sent form held: a checkout's card and its address are one
    /// decision, not two toasts.
    public static func saveQuestion(_ captures: [AutoFillCapture]) -> String {
        let card = captures.compactMap { capture -> PaymentCard? in
            if case .card(let card) = capture { return card } else { return nil }
        }.first
        let hasAddress = captures.contains { if case .address = $0 { return true } else { return false } }
        if let card, hasAddress { return "Save \(card.summary.title) and this address?" }
        return captures.first.map { saveQuestion($0) } ?? ""
    }

    public static let saveButton = "Save"
    /// After Save: where it went, since nothing else on screen shows it.
    public static let savedMessage = "Saved to AutoFill"
    public static let saveFailedMessage = "Couldn’t save. Try again in Settings."

    // MARK: The suggestion bar

    /// What the system's Face ID or passcode sheet says for a card ("Fill Visa •••• 4242").
    public static func fillReason(_ card: PaymentCardSummary) -> String { "Fill \(card.title)" }
    /// And for opening a card in Settings.
    public static func showReason(_ card: PaymentCardSummary) -> String { "Show \(card.title)" }

    /// VoiceOver's words for a card's suggestion.
    public static func cardLabel(_ card: PaymentCardSummary, site: String?) -> String {
        let name = card.brand == .unknown ? "Card" : card.brand.name
        let digits = card.lastFour.map(String.init).joined(separator: " ")
        let base = "Fill \(name) ending in \(digits)"
        return site.map { "\(base), on \($0)" } ?? base
    }

    /// `detail` is the street that tells two addresses under one name apart.
    public static func addressLabel(_ address: AutoFillAddress, detail: String? = nil) -> String {
        ["Fill address", address.title, detail].compactMap { $0 }.joined(separator: ", ")
    }

    public static let scanCardTitle = "Scan Card"
    public static let addCardTitle = "Add Card"

    /// The Keychain refused: Face ID, Touch ID or Optic ID and the passcode all failed. Names no
    /// method, so it is right on every device.
    public static let notConfirmedMessage = "Couldn’t confirm it’s you. Card not filled."
    /// Anything else went wrong reading the card (nobody was asked, or the Keychain failed):
    /// saying "couldn't confirm it's you" then would blame the person.
    public static let cardFailedMessage = "Couldn’t fill this card. Try again."
    /// The card is gone from the Keychain (the passcode was turned off and on again).
    public static let cardGoneMessage = "This card is no longer saved."
    /// The page changed under the suggestion.
    public static let nothingFilledMessage = "Nothing to fill here."

    // MARK: Settings

    public static let settingsTitle = "AutoFill"

    /// The Settings row's value: what is saved, or nothing to say.
    public static func settingsValue(addresses: Int, cards: Int) -> String {
        func count(_ number: Int, _ one: String, _ many: String) -> String? {
            number == 0 ? nil : number == 1 ? "1 \(one)" : "\(number) \(many)"
        }
        return [count(addresses, "address", "addresses"), count(cards, "card", "cards")].compactMap { $0 }.joined(separator: ", ")
    }

    // The footers never name Face ID or the iPhone: the same words are right on a phone with
    // Touch ID and on an iPad.
    public static let settingsFooter = "Plain fills addresses and cards into forms with a tap."
    public static let addressesFooter = "Addresses sync with iCloud Keychain."
    public static let cardsFooter = "Cards stay on this device. iOS confirms it’s you before one is filled or shown, and Plain never saves the security code."
    /// Under a card's own fields: the list before it already said where cards live.
    public static let cardEditorFooter = "Plain never saves the security code."
    public static let noPasscodeFooter = "Set a passcode on this device to save cards."
}
