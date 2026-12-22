import Foundation

/// A person's contact details for forms: one saved address (docs/decisions.md, "AutoFill").
public struct AutoFillAddress: Sendable, Hashable, Codable, Identifiable {
    public var id: UUID
    public var givenName: String
    public var familyName: String
    public var organization: String
    public var line1: String
    public var line2: String
    public var city: String
    public var state: String
    public var postalCode: String
    /// The ISO 3166 two-letter code ("US"), or what the user typed when Plain doesn't know it.
    public var country: String
    public var phone: String
    public var email: String

    public init(
        id: UUID = UUID(), givenName: String = "", familyName: String = "", organization: String = "",
        line1: String = "", line2: String = "", city: String = "", state: String = "", postalCode: String = "",
        country: String = "", phone: String = "", email: String = ""
    ) {
        self.id = id
        self.givenName = givenName
        self.familyName = familyName
        self.organization = organization
        self.line1 = line1
        self.line2 = line2
        self.city = city
        self.state = state
        self.postalCode = postalCode
        self.country = country
        self.phone = phone
        self.email = email
    }

    public var fullName: String {
        [givenName, familyName].filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Nothing worth saving or filling.
    public var isEmpty: Bool {
        [givenName, familyName, organization, line1, line2, city, state, postalCode, phone, email]
            .allSatisfy { $0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// The suggestion's words: the name, else the street, else the email.
    public var title: String {
        [fullName, line1, email, phone].first { !$0.isEmpty } ?? ""
    }

    /// The line under the name in Settings: the street and the city.
    public var summary: String {
        let place = [line1, city].filter { !$0.isEmpty }.joined(separator: ", ")
        if !fullName.isEmpty, !place.isEmpty { return place }
        return [email, phone].first { !$0.isEmpty && $0 != title } ?? ""
    }

    /// The same details, whatever their capitals and spaces: a form that sends them again is not
    /// a new address.
    public func matches(_ other: AutoFillAddress) -> Bool {
        func key(_ text: String) -> String {
            text.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        let mine = [givenName, familyName, line1, line2, city, postalCode, email].map(key)
        let theirs = [other.givenName, other.familyName, other.line1, other.line2, other.city, other.postalCode, other.email].map(key)
        // Every detail the other one has, this one has the same; a form may send fewer.
        return zip(mine, theirs).allSatisfy { $1.isEmpty || $0 == $1 }
            && (key(phone).hasSuffix(key(other.phone).suffix(7)) || key(other.phone).isEmpty)
    }

    /// What Plain keeps for a country the user typed or a form sent: its two-letter code where
    /// Plain knows the country ("usa" is "US"), else the text as given.
    public static func countryCode(_ typed: String) -> String {
        let trimmed = typed.trimmingCharacters(in: .whitespaces)
        return Regions.countryCode(for: trimmed) ?? trimmed
    }

    /// The country's name for Settings, in the user's language.
    public static func countryName(_ stored: String) -> String { Regions.countryName(stored) }

    /// The text for a field of `kind`, and other spellings a list of choices may use (a state as
    /// "CA" or "California", a country as "US" or "United States"). Empty when the address has
    /// nothing for it.
    public func values(for kind: AutoFillKind) -> [String] {
        switch kind {
        case .name: [fullName]
        case .givenName: [givenName]
        case .familyName: [familyName]
        case .organization: [organization]
        case .email: [email]
        case .phone: [phone]
        case .street: [[line1, line2].filter { !$0.isEmpty }.joined(separator: "\n")]
        case .line1: [line1]
        case .line2: [line2]
        case .city: [city]
        case .state: Regions.spellings(ofState: state)
        case .postalCode: [postalCode]
        case .country: Regions.spellings(ofCountry: country)
        default: []
        }
    }
}

/// A payment card. The security code is not here and never will be: Plain never stores it
/// (`FixedChoices.autoFillNeverStoresSecurityCode`).
public struct PaymentCard: Sendable, Hashable, Codable, Identifiable {
    public var id: UUID
    /// Digits only.
    public var number: String
    public var expiryMonth: Int
    /// Four digits.
    public var expiryYear: Int
    public var holderName: String

    public init(id: UUID = UUID(), number: String, expiryMonth: Int, expiryYear: Int, holderName: String = "") {
        self.id = id
        self.number = number.filter(\.isNumber)
        self.expiryMonth = expiryMonth
        self.expiryYear = expiryYear < 100 ? 2000 + expiryYear : expiryYear
        self.holderName = holderName
    }

    public var brand: CardBrand { CardBrand(number: number) }
    public var lastFour: String { String(number.suffix(4)) }

    /// A number a card can have: the right length for its brand and a valid check digit, and a
    /// month that exists.
    public var isValid: Bool {
        CardNumber.isValid(number) && (1...12).contains(expiryMonth) && (2000...2099).contains(expiryYear)
    }

    public var summary: PaymentCardSummary {
        PaymentCardSummary(id: id, brand: brand, lastFour: lastFour, expiryMonth: expiryMonth, expiryYear: expiryYear)
    }

    /// The text for a field of `kind`, with other spellings for a list of choices.
    public func values(for match: AutoFillMatch) -> [String] {
        let month = String(format: "%02d", expiryMonth)
        let year4 = String(expiryYear)
        let year2 = String(year4.suffix(2))
        switch match.kind {
        case .cardNumber:
            guard let part = match.numberPart else { return [number] }
            return [CardNumber.part(part.index, of: number, length: part.length)]
        case .cardName: return [holderName]
        case .cardGivenName: return [holderName.split(separator: " ").first.map(String.init) ?? ""]
        case .cardFamilyName: return [holderName.split(separator: " ").dropFirst().joined(separator: " ")]
        case .cardExpiry:
            switch match.expiryFormat ?? .monthSlashYear2 {
            case .monthSlashYear2: return ["\(month)/\(year2)"]
            case .monthSlashYear4: return ["\(month)/\(year4)"]
            case .monthYear2: return ["\(month)\(year2)"]
            case .monthYear4: return ["\(month)\(year4)"]
            case .isoMonth: return ["\(year4)-\(month)"]
            }
        case .cardExpiryMonth:
            let calendar = Calendar.current
            let names = calendar.monthSymbols
            let short = calendar.shortMonthSymbols
            let english = CardNumber.englishMonths[expiryMonth - 1]
            return [month, String(expiryMonth), english, String(english.prefix(3))]
                + [names, short].compactMap { $0.indices.contains(expiryMonth - 1) ? $0[expiryMonth - 1] : nil }
        case .cardExpiryYear:
            return match.twoDigitYear ? [year2, year4] : [year4, year2]
        case .cardType:
            return brand.spellings
        default:
            return []
        }
    }
}

/// What Plain shows of a card without asking who is holding the phone: never its number.
public struct PaymentCardSummary: Sendable, Equatable, Codable, Identifiable {
    public var id: UUID
    public var brand: CardBrand
    public var lastFour: String
    public var expiryMonth: Int
    public var expiryYear: Int

    public init(id: UUID, brand: CardBrand, lastFour: String, expiryMonth: Int, expiryYear: Int) {
        self.id = id
        self.brand = brand
        self.lastFour = lastFour
        self.expiryMonth = expiryMonth
        self.expiryYear = expiryYear
    }

    /// "Visa •••• 4242", as Wallet and Safari write a card.
    public var title: String {
        brand == .unknown ? String(localized: "Card •••• \(lastFour)") : "\(brand.name) •••• \(lastFour)"
    }

    /// The bar's shorter form: "•••• 4242".
    public var shortTitle: String { "•••• \(lastFour)" }

    /// "Expires 03/29", or "Expired 03/24".
    public func expiryLine(now: Date = Date(), calendar: Calendar = Calendar(identifier: .gregorian)) -> String {
        let text = String(format: "%02d/%02d", expiryMonth, expiryYear % 100)
        return isExpired(now: now, calendar: calendar) ? String(localized: "Expired \(text)") : String(localized: "Expires \(text)")
    }

    /// A card is good through the last day of its month.
    public func isExpired(now: Date = Date(), calendar: Calendar = Calendar(identifier: .gregorian)) -> Bool {
        let parts = calendar.dateComponents([.year, .month], from: now)
        guard let year = parts.year, let month = parts.month else { return false }
        return (expiryYear, expiryMonth) < (year, month)
    }
}

public enum CardBrand: String, Sendable, Codable, CaseIterable {
    case visa, mastercard, amex, discover, diners, jcb, unionPay, maestro, unknown

    /// From the number's first digits (the issuer ranges of ISO/IEC 7812 as the networks publish them).
    public init(number: String) {
        let digits = number.filter(\.isNumber)
        func prefix(_ count: Int) -> Int { Int(digits.prefix(count)) ?? -1 }
        guard digits.count >= 2 else { self = .unknown; return }
        let two = prefix(2), three = prefix(3), four = prefix(4), six = digits.count >= 6 ? prefix(6) : -1
        if digits.hasPrefix("4") {
            self = .visa
        } else if (51...55).contains(two) || (2221...2720).contains(four) {
            self = .mastercard
        } else if two == 34 || two == 37 {
            self = .amex
        } else if four == 6011 || two == 65 || (644...649).contains(three) || (622126...622925).contains(six) {
            self = .discover
        } else if (3528...3589).contains(four) {
            self = .jcb
        } else if (300...305).contains(three) || two == 36 || two == 38 || two == 39 {
            self = .diners
        } else if two == 62 {
            self = .unionPay
        } else if [50, 56, 57, 58, 63, 67].contains(two) {
            self = .maestro
        } else {
            self = .unknown
        }
    }

    public var name: String {
        switch self {
        case .visa: "Visa"
        case .mastercard: "Mastercard"
        case .amex: "Amex"
        case .discover: "Discover"
        case .diners: "Diners Club"
        case .jcb: "JCB"
        case .unionPay: "UnionPay"
        case .maestro: "Maestro"
        case .unknown: String(localized: "Card")
        }
    }

    /// How a "card type" list may name the brand.
    var spellings: [String] {
        switch self {
        case .visa: ["Visa", "VI", "001"]
        case .mastercard: ["Mastercard", "Master Card", "MC", "002"]
        case .amex: ["American Express", "Amex", "AX", "AE", "003"]
        case .discover: ["Discover", "DI", "DS", "004"]
        case .diners: ["Diners Club", "Diners", "DC"]
        case .jcb: ["JCB"]
        case .unionPay: ["UnionPay", "China UnionPay", "CUP"]
        case .maestro: ["Maestro"]
        case .unknown: []
        }
    }

    /// The lengths a number of the brand can have.
    var lengths: Set<Int> {
        switch self {
        case .amex: [15]
        case .visa: [13, 16, 19]
        case .mastercard: [16]
        case .discover: [16, 19]
        case .diners: [14, 16, 19]
        case .jcb, .unionPay: [16, 17, 18, 19]
        case .maestro, .unknown: Set(12...19)
        }
    }

    /// How the digits are grouped when written out: Amex 4-6-5, the rest in fours.
    public var grouping: [Int] {
        self == .amex ? [4, 6, 5] : [4, 4, 4, 4, 3]
    }
}

public enum CardNumber {
    /// The check digit every payment card number carries (ISO/IEC 7812, the Luhn formula).
    public static func passesLuhn(_ number: String) -> Bool {
        let digits = number.compactMap(\.wholeNumberValue)
        guard digits.count == number.count, !digits.isEmpty else { return false }
        var sum = 0
        for (place, digit) in digits.reversed().enumerated() {
            if place % 2 == 1 {
                let doubled = digit * 2
                sum += doubled > 9 ? doubled - 9 : doubled
            } else {
                sum += digit
            }
        }
        return sum % 10 == 0
    }

    public static func isValid(_ number: String) -> Bool {
        let digits = number.filter(\.isNumber)
        guard digits.count == number.count else { return false }
        return CardBrand(number: digits).lengths.contains(digits.count) && passesLuhn(digits)
            // Sixteen zeros pass the formula and are nobody's card.
            && Set(digits).count > 1
    }

    /// "4242 4242 4242 4242", for a field in Settings and for reading back.
    public static func grouped(_ number: String) -> String {
        let digits = Array(number.filter(\.isNumber))
        var out = ""
        var at = 0
        for size in CardBrand(number: String(digits)).grouping {
            guard at < digits.count else { break }
            if !out.isEmpty { out.append(" ") }
            out.append(contentsOf: digits[at..<min(at + size, digits.count)])
            at += size
        }
        return out
    }

    /// The digits one field of a split number takes: fours, or the field's own length.
    static func part(_ index: Int, of number: String, length: Int) -> String {
        let digits = Array(number)
        let start = index * length
        guard start < digits.count else { return "" }
        return String(digits[start..<min(start + length, digits.count)])
    }

    static let englishMonths = [
        "January", "February", "March", "April", "May", "June", "July", "August", "September", "October",
        "November", "December",
    ]

    /// Reads an expiry as a person or a form writes it: "03/29", "3 / 2029", "0329", "2029-03".
    public static func expiry(from text: String) -> (month: Int, year: Int)? {
        let parts = text.split(whereSeparator: { !$0.isNumber }).map(String.init)
        var month: Int?, year: Int?
        if parts.count == 2 {
            if parts[0].count == 4 { (year, month) = (Int(parts[0]), Int(parts[1])) } else { (month, year) = (Int(parts[0]), Int(parts[1])) }
        } else if parts.count == 1, parts[0].count == 4 || parts[0].count == 6 {
            month = Int(parts[0].prefix(2))
            year = Int(parts[0].dropFirst(2))
        }
        guard let month, var year, (1...12).contains(month) else { return nil }
        if year < 100 { year += 2000 }
        guard (2000...2099).contains(year) else { return nil }
        return (month, year)
    }
}
