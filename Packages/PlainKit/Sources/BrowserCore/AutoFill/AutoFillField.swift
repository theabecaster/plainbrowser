import Foundation

/// What one form field asks for (docs/research/autofill.md). The contact kinds make an address,
/// the card kinds a payment card; a field is one or neither, never both.
public enum AutoFillKind: String, Sendable, CaseIterable, Codable {
    case name, givenName, middleName, familyName
    case organization
    case email, phone
    /// The whole street address in one field (a `textarea`, or `street-address`).
    case street
    case line1, line2, line3
    case city, state, postalCode, country

    case cardNumber, cardName, cardGivenName, cardFamilyName
    /// Month and year in one field.
    case cardExpiry
    case cardExpiryMonth, cardExpiryYear
    /// The security code (CVC, CVV). Recognized so Plain never fills it and never saves it.
    case cardCode
    case cardType

    public var isCard: Bool {
        switch self {
        case .cardNumber, .cardName, .cardGivenName, .cardFamilyName, .cardExpiry, .cardExpiryMonth,
             .cardExpiryYear, .cardCode, .cardType:
            true
        default:
            false
        }
    }

    public var isContact: Bool { !isCard }
}

/// The two things Plain fills.
public enum AutoFillGroup: String, Sendable, Codable {
    case address, card
}

/// One field of a form, as the page's script describes it: what the site wrote about the field,
/// never what the user typed in it (`value` is set only in a submitted form, `AutoFillCapture`).
public struct AutoFillField: Sendable, Equatable, Codable {
    /// Its place in the snapshot: the script fills by this number.
    public var index: Int
    /// `input`, `select` or `textarea`.
    public var tag: String
    /// The `type` attribute of an input, lowercased ("text" when missing).
    public var type: String
    public var autocomplete: String
    public var name: String
    public var id: String
    /// The text of its `<label>`, or of the text just before it.
    public var label: String
    public var placeholder: String
    public var ariaLabel: String
    public var maxLength: Int?
    /// A select's options, the first few: their values and texts.
    public var options: [String]
    public var optionCount: Int
    /// On screen for a person: laid out, not transparent, not tiny, not pushed off the page.
    public var isVisible: Bool
    /// Not disabled and not read-only.
    public var isEditable: Bool
    public var isEmpty: Bool
    /// What the user typed, in a submitted form only.
    public var value: String?

    public init(
        index: Int, tag: String = "input", type: String = "text", autocomplete: String = "", name: String = "",
        id: String = "", label: String = "", placeholder: String = "", ariaLabel: String = "", maxLength: Int? = nil,
        options: [String] = [], optionCount: Int = 0, isVisible: Bool = true, isEditable: Bool = true,
        isEmpty: Bool = true, value: String? = nil
    ) {
        self.index = index
        self.tag = tag
        self.type = type
        self.autocomplete = autocomplete
        self.name = name
        self.id = id
        self.label = label
        self.placeholder = placeholder
        self.ariaLabel = ariaLabel
        self.maxLength = maxLength
        self.options = options
        self.optionCount = optionCount
        self.isVisible = isVisible
        self.isEditable = isEditable
        self.isEmpty = isEmpty
        self.value = value
    }

    /// Reads the script's report. Every string is cut to `FixedChoices.autoFillTextLimit`: a page
    /// writes these attributes, so a page can make them any size.
    public init?(report: [String: Any], index: Int) {
        func text(_ key: String) -> String {
            String((report[key] as? String ?? "").prefix(FixedChoices.autoFillTextLimit))
        }
        let tag = text("tag").lowercased()
        guard ["input", "select", "textarea"].contains(tag) else { return nil }
        self.index = index
        self.tag = tag
        type = text("type").lowercased().isEmpty ? "text" : text("type").lowercased()
        autocomplete = text("ac")
        name = text("name")
        id = text("id")
        label = text("label")
        placeholder = text("ph")
        ariaLabel = text("aria")
        maxLength = (report["max"] as? Int).flatMap { $0 > 0 && $0 < 1_000 ? $0 : nil }
        options = (report["opts"] as? [String] ?? []).prefix(FixedChoices.autoFillOptionsRead).map {
            String($0.prefix(FixedChoices.autoFillTextLimit))
        }
        optionCount = report["optCount"] as? Int ?? 0
        isVisible = report["vis"] as? Bool ?? false
        isEditable = report["edit"] as? Bool ?? false
        isEmpty = report["empty"] as? Bool ?? true
        value = (report["val"] as? String).map { String($0.prefix(FixedChoices.autoFillTextLimit)) }
    }
}

/// How a card's expiry is written in one field.
public enum CardExpiryFormat: String, Sendable, Codable {
    /// 03/29
    case monthSlashYear2
    /// 03/2029
    case monthSlashYear4
    /// 0329
    case monthYear2
    /// 032029
    case monthYear4
    /// 2029-03 (`<input type="month">`)
    case isoMonth
}

/// What the classifier decided about one field.
public struct AutoFillMatch: Sendable, Equatable {
    public var kind: AutoFillKind
    /// The site named the kind itself (`autocomplete`), so it needs no second sign.
    public var isDeclared: Bool
    /// The section the site put the field in (`section-*`, `shipping`, `billing`), "" for none.
    public var section: String
    /// For `cardExpiry`.
    public var expiryFormat: CardExpiryFormat?
    /// For `cardExpiryYear`: two digits, not four.
    public var twoDigitYear: Bool
    /// For a card number split over several fields: which part, and how many digits it takes.
    public var numberPart: (index: Int, length: Int)?

    public init(kind: AutoFillKind, isDeclared: Bool, section: String = "") {
        self.kind = kind
        self.isDeclared = isDeclared
        self.section = section
        twoDigitYear = false
    }

    public static func == (a: AutoFillMatch, b: AutoFillMatch) -> Bool {
        a.kind == b.kind && a.isDeclared == b.isDeclared && a.section == b.section
            && a.expiryFormat == b.expiryFormat && a.twoDigitYear == b.twoDigitYear
            && a.numberPart?.index == b.numberPart?.index && a.numberPart?.length == b.numberPart?.length
    }
}
