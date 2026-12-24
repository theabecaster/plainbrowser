import Foundation

/// A form as the page's script reported it and the classifier read it.
public struct AutoFillForm: Sendable, Equatable {
    public var fields: [AutoFillField]
    public var matches: [Int: AutoFillMatch]

    public init(fields: [AutoFillField]) {
        self.fields = fields
        matches = AutoFillClassifier.classify(fields)
    }

    /// What the field at `index` can be filled from, nil when Plain fills nothing there. The
    /// security code is never filled, so focusing it offers nothing.
    public func group(at index: Int) -> AutoFillGroup? {
        guard let kind = matches[index]?.kind, kind != .cardCode else { return nil }
        return kind.isCard ? .card : .address
    }

    /// The fields that go with the one at `focused`: the same group, the same section, and one
    /// set of details. A form with a shipping and a billing address is two blocks; a kind coming
    /// round again (a second first name, a second postal code) starts the next one.
    public func block(around focused: Int) -> [Int] {
        guard let group = group(at: focused), let section = matches[focused]?.section else { return [] }
        let candidates = fields.map(\.index).filter { index in
            guard let match = matches[index] else { return false }
            return (match.kind.isCard ? AutoFillGroup.card : .address) == group && match.section == section
        }
        var blocks: [[Int]] = [[]]
        var seen = Set<AutoFillKind>()
        for index in candidates {
            guard let match = matches[index] else { continue }
            // The parts of a split card number are one number.
            let repeats = seen.contains(match.kind) && !(match.kind == .cardNumber && (match.numberPart?.index ?? 0) > 0)
            if repeats {
                blocks.append([])
                seen = []
            }
            blocks[blocks.count - 1].append(index)
            seen.insert(match.kind)
        }
        return blocks.first { $0.contains(focused) } ?? []
    }

    /// The form's security-code field of the block, where the keyboard goes after a card fill.
    public func securityCodeField(near focused: Int) -> Int? {
        let block = Set(block(around: focused))
        guard let section = matches[focused]?.section else { return nil }
        return fields.first { field in
            matches[field.index]?.kind == .cardCode && matches[field.index]?.section == section
                && field.isVisible && field.isEditable && !block.isEmpty
        }?.index
    }
}

/// One field to fill: its place in the snapshot and the text for it. `values` has more than one
/// entry for a list of choices, where the script picks the option that matches any.
public struct AutoFillInstruction: Sendable, Equatable {
    public var field: Int
    public var values: [String]

    public init(field: Int, values: [String]) {
        self.field = field
        self.values = values
    }
}

/// What to fill a form with.
public enum AutoFillSource: Sendable, Equatable {
    case address(AutoFillAddress)
    case card(PaymentCard)

    public var group: AutoFillGroup {
        switch self {
        case .address: .address
        case .card: .card
        }
    }
}

public enum AutoFillPlan {
    /// The fields to fill when the user picks `source` with the field at `focused` open.
    ///
    /// Safety rules of the fill, all decided here from the script's report and checked again by
    /// the script as it fills (docs/research/autofill.md, "Security"):
    /// - only the focused field's block, never the whole page;
    /// - only fields a person can see and edit: a hidden, transparent, tiny or off-page field
    ///   gets nothing, which is the hidden-field phishing attack answered;
    /// - only fields that are empty, and the focused one: what the user typed stays;
    /// - never the security code.
    public static func instructions(for source: AutoFillSource, in form: AutoFillForm, focused: Int) -> [AutoFillInstruction] {
        guard form.group(at: focused) == source.group else { return [] }
        let fields = Dictionary(form.fields.map { ($0.index, $0) }, uniquingKeysWith: { first, _ in first })
        return form.block(around: focused).compactMap { index -> AutoFillInstruction? in
            guard let field = fields[index], let match = form.matches[index], match.kind != .cardCode,
                  field.isVisible, field.isEditable, field.isEmpty || index == focused || field.tag == "select"
            else { return nil }
            let values: [String]
            switch source {
            case .address(let address): values = address.values(for: match.kind)
            case .card(let card): values = card.values(for: match)
            }
            let usable = values.filter { !$0.isEmpty }
            guard !usable.isEmpty else { return nil }
            // A text field shorter than the text would cut it: a phone with its country code in a
            // ten-digit field takes the national number; anything else that can't fit is left.
            if field.tag != "select", let max = field.maxLength, let first = usable.first, first.count > max {
                guard match.kind == .phone else { return nil }
                let digits = first.filter(\.isNumber)
                guard digits.count >= max, max >= 7 else { return nil }
                return AutoFillInstruction(field: index, values: [String(digits.suffix(max))])
            }
            return AutoFillInstruction(field: index, values: field.tag == "select" ? usable : [usable[0]])
        }
    }
}

/// What a submitted form held that Plain could keep: the user typed it, the form was sent.
public enum AutoFillCapture: Sendable, Equatable {
    case address(AutoFillAddress)
    /// Never with a security code: the script doesn't read that field and nothing here has a
    /// place for it.
    case card(PaymentCard)

    /// Reads a submitted form (its fields carry `value`). One of each at most: the first block's.
    public static func captures(from form: AutoFillForm) -> [AutoFillCapture] {
        var out: [AutoFillCapture] = []
        let fields = Dictionary(form.fields.map { ($0.index, $0) }, uniquingKeysWith: { first, _ in first })
        func value(_ index: Int) -> String {
            (fields[index]?.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func firstField(_ group: AutoFillGroup) -> Int? {
            form.fields.first { form.group(at: $0.index) == group && !value($0.index).isEmpty && $0.isVisible }?.index
        }

        if let start = firstField(.card) {
            var number = "", name = "", given = "", family = "", month: Int?, year: Int?
            for index in form.block(around: start) {
                guard let match = form.matches[index], fields[index]?.isVisible == true else { continue }
                let text = value(index)
                // A list left alone beside a typed "MM / YY" says nothing about the card.
                guard !text.isEmpty else { continue }
                switch match.kind {
                case .cardNumber: number += text.filter(\.isNumber)
                case .cardName: name = text
                case .cardGivenName: given = text
                case .cardFamilyName: family = text
                case .cardExpiry:
                    if let expiry = CardNumber.expiry(from: text) { (month, year) = (expiry.month, expiry.year) }
                case .cardExpiryMonth: month = monthNumber(text)
                case .cardExpiryYear: year = Int(text.filter(\.isNumber)).map { $0 < 100 ? 2000 + $0 : $0 }
                default: break
                }
            }
            // A name, or a part of one, with no letter in it is not a name: a page that calls
            // its security code field a name field gets nothing kept from it.
            if name.isEmpty {
                name = [given, family].filter { $0.contains(where: \.isLetter) }.joined(separator: " ")
            }
            if !name.contains(where: \.isLetter) { name = "" }
            if let month, let year {
                let card = PaymentCard(number: number, expiryMonth: month, expiryYear: year, holderName: name)
                if card.isValid { out.append(.card(card)) }
            }
        }

        if let start = firstField(.address) {
            var address = AutoFillAddress()
            var kinds = Set<AutoFillKind>()
            for index in form.block(around: start) {
                guard let match = form.matches[index], fields[index]?.isVisible == true else { continue }
                let text = value(index)
                guard !text.isEmpty else { continue }
                // A card's number in an address field is never kept: addresses sync, cards don't.
                let digits = text.filter(\.isNumber)
                if (13...19).contains(digits.count), match.kind != .phone, CardNumber.passesLuhn(digits) { continue }
                kinds.insert(match.kind)
                switch match.kind {
                case .name:
                    let parts = text.split(separator: " ")
                    address.givenName = parts.dropLast(parts.count > 1 ? 1 : 0).joined(separator: " ")
                    address.familyName = parts.count > 1 ? String(parts[parts.count - 1]) : ""
                case .givenName: address.givenName = text
                case .familyName: address.familyName = text
                case .organization: address.organization = text
                case .email: address.email = text
                case .phone: address.phone = text
                case .street:
                    let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
                    address.line1 = lines.first ?? ""
                    address.line2 = lines.dropFirst().joined(separator: ", ")
                case .line1: address.line1 = text
                case .line2: address.line2 = text
                case .city: address.city = text
                case .state: address.state = text
                case .postalCode: address.postalCode = text
                case .country: address.country = AutoFillAddress.countryCode(text)
                default: break
                }
            }
            // An address worth offering to keep: a street and a place. A newsletter's email or a
            // contact form's name is not one.
            if !address.line1.isEmpty, kinds.contains(.postalCode) || kinds.contains(.city) {
                out.append(.address(address))
            }
        }
        return out
    }

    private static func monthNumber(_ text: String) -> Int? {
        if let number = Int(text.filter(\.isNumber)), (1...12).contains(number) { return number }
        let lowered = text.lowercased()
        return CardNumber.englishMonths.firstIndex { lowered.hasPrefix($0.lowercased().prefix(3)) }.map { $0 + 1 }
    }
}
