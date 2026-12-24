import Foundation

/// Decides what each field of a form asks for (docs/research/autofill.md, "Detection").
///
/// Two signs, in this order:
/// 1. The site's own `autocomplete` token (the HTML standard's autofill field names). It wins.
/// 2. Words in the field's name, id, label, placeholder and accessibility label, in English and
///    the common European languages, the way Chromium's and Firefox's heuristics read them. The
///    word lists here are Plain's own, written from those projects' approach, not their code.
///
/// A guess from words must be backed by the form: card fields need a card number beside them, and
/// contact fields need two more contact fields (Chromium's three-field rule), so a search box
/// named "name" or a coupon field named "code" is never offered a fill. An email field is enough
/// alone.
///
/// Pure and nonisolated: the engine calls it off the main thread.
public enum AutoFillClassifier {
    /// One match per field that asks for something Plain knows, by the field's `index`.
    public static func classify(_ fields: [AutoFillField]) -> [Int: AutoFillMatch] {
        var matches: [Int: AutoFillMatch] = [:]
        for field in fields {
            guard isCandidate(field) else { continue }
            switch declared(field) {
            case .kind(let kind, let section):
                // A field whose own words say "security code" is one, whatever its token says:
                // a page can't have a code filled, or kept, by calling its field a name.
                let read = kind != .cardCode && saysSecurityCode(field) ? AutoFillKind.cardCode : kind
                matches[field.index] = AutoFillMatch(kind: read, isDeclared: true, section: section)
            case .other:
                // The site said what it is, and it is nothing Plain fills (a password, a
                // one-time code, a birthday): never second-guessed from words.
                continue
            case .none:
                if let kind = guessed(field) {
                    matches[field.index] = AutoFillMatch(kind: kind, isDeclared: false)
                }
            }
        }
        fixNames(&matches, fields: fields)
        dropUnbackedGuesses(&matches, fields: fields)
        describeCardFields(&matches, fields: fields)
        return matches
    }

    // MARK: - Which fields count

    private static let skippedTypes: Set<String> = [
        "hidden", "password", "submit", "button", "reset", "image", "file", "checkbox", "radio", "range",
        "color", "search", "date", "datetime-local", "time", "week", "url",
    ]

    static func isCandidate(_ field: AutoFillField) -> Bool {
        if field.tag == "input" { return !skippedTypes.contains(field.type) }
        return field.tag == "select" || field.tag == "textarea"
    }

    // MARK: - The autocomplete attribute

    enum Declared: Equatable {
        case kind(AutoFillKind, section: String)
        /// A token Plain does not fill.
        case other
        /// Nothing useful: missing, `on`, `off`, or not a token of the standard. Sites set `off`
        /// on address and card fields to stop the browser's own list of past entries; Chromium
        /// and Safari both still offer AutoFill there, and so does Plain.
        case none
    }

    private static let tokens: [String: AutoFillKind] = [
        "name": .name, "given-name": .givenName, "additional-name": .middleName, "family-name": .familyName,
        "organization": .organization, "email": .email, "tel": .phone, "tel-national": .phone,
        "street-address": .street, "address-line1": .line1, "address-line2": .line2, "address-line3": .line3,
        "address-level2": .city, "address-level1": .state, "postal-code": .postalCode,
        "country": .country, "country-name": .country,
        "cc-name": .cardName, "cc-given-name": .cardGivenName, "cc-family-name": .cardFamilyName,
        "cc-number": .cardNumber, "cc-exp": .cardExpiry, "cc-exp-month": .cardExpiryMonth,
        "cc-exp-year": .cardExpiryYear, "cc-csc": .cardCode, "cc-type": .cardType,
    ]

    /// The standard's other field names: recognized so their fields are left alone.
    private static let otherTokens: Set<String> = [
        "honorific-prefix", "honorific-suffix", "nickname", "username", "new-password", "current-password",
        "one-time-code", "organization-title", "address-level3", "address-level4", "cc-additional-name",
        "transaction-currency", "transaction-amount", "language", "bday", "bday-day", "bday-month", "bday-year",
        "sex", "url", "photo", "tel-country-code", "tel-area-code", "tel-local", "tel-local-prefix",
        "tel-local-suffix", "tel-extension", "impp", "webauthn",
    ]

    static func declared(_ field: AutoFillField) -> Declared {
        var section = ""
        var hint = ""
        for token in field.autocomplete.lowercased().split(whereSeparator: \.isWhitespace).map(String.init) {
            if token.hasPrefix("section-") {
                section = token
            } else if token == "shipping" || token == "billing" {
                hint = token
            } else if ["home", "work", "mobile", "fax", "pager"].contains(token) {
                continue
            } else if let kind = tokens[token] {
                return .kind(kind, section: [section, hint].filter { !$0.isEmpty }.joined(separator: " "))
            } else if otherTokens.contains(token) {
                return .other
            }
        }
        return .none
    }

    // MARK: - Words

    /// Lowercased, with every run of punctuation one space and `camelCase` split, so a rule can
    /// ask for a whole word: "billingZipCode", "billing_zip-code" and "billing[zip][code]" all
    /// read "billing zip code".
    static func normalized(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count + 8)
        var previousWasLower = false
        for character in text {
            if character.isLetter || character.isNumber {
                if character.isUppercase, previousWasLower { out.append(" ") }
                out.append(contentsOf: character.lowercased())
                previousWasLower = character.isLowercase
            } else {
                if out.last != " " { out.append(" ") }
                previousWasLower = false
            }
        }
        return " " + out.trimmingCharacters(in: .whitespaces).folding(options: .diacriticInsensitive, locale: nil) + " "
    }

    /// One kind's words. A word with spaces around it must stand alone; without, it may be part
    /// of a longer one ("cardnumber" in "txtcardnumber1").
    private struct Rule {
        let kind: AutoFillKind
        let words: [String]
        /// Any of these in the same text and the rule does not apply.
        var unless: [String] = []
    }

    /// In order: the first rule that matches names the field, so the narrow kinds come first
    /// ("name on card" before "name", "address line 2" before "address").
    private static let rules: [Rule] = [
        Rule(kind: .cardCode, words: [
            "cvc", "cvv", "csc", "cvn", "cid ", "cv2", "security code", "securitycode", "card code", "cardcode",
            "verification code", "verification number", "verification value", "card verification",
            "sicherheitscode", "kartenprufnummer", "prufziffer", "prufnummer", "cryptogramme", "code de securite",
            "codigo de seguridad", "codice di sicurezza", "codigo de seguranca", "beveiligingscode",
        ], unless: ["postal", "zip", "sms", "otp", "promo", "coupon", "discount", "voucher", "gift"]),
        Rule(kind: .cardNumber, words: [
            "card number", "cardnumber", "card no ", "cardno ", "card num ", "cardnum", "cc number", "ccnumber",
            "cc num", "ccnum", "cc no ", "ccno ", "credit card", "creditcard", "debit card", "debitcard",
            " pan ", "card nr", "cardnr", "kartennummer", "kreditkartennummer", "kreditkarte", "numero de carte",
            "numero de la carte", "numero carte", "numero de tarjeta", "numero de la tarjeta", "numero tarjeta",
            "numero di carta", "numero della carta", "numero carta", "numero do cartao", "numero cartao",
            "kaartnummer", "kortnummer",
        ], unless: [
            "gift", "loyalty", "member", "reward", "store card", "library", "name", "holder", "expir", "type",
            "id card", "last 4", "last four",
        ]),
        Rule(kind: .cardName, words: [
            "name on card", "nameoncard", "card name", "cardname", "cardholder", "card holder", "cc name", "ccname",
            "holder name", "holdername", "card owner", "name as it appears", "name on the card", "karteninhaber",
            "titulaire", "nom sur la carte", "titular", "nombre en la tarjeta", "nome sulla carta",
            "intestatario", "nome no cartao", "naam op kaart", "kaarthouder",
        ]),
        Rule(kind: .cardExpiryMonth, words: [
            "exp month", "expmonth", "expiry month", "expirymonth", "expiration month", "expirationmonth",
            "exp mm", "expmm", "exp mo ", "expmo ", "cc month", "ccmonth", "card month", "cardmonth", "expire month",
            "month of expir", "ablaufmonat", "gultig monat", "mois d expiration", "mes de vencimiento",
            "mes de caducidad", "mese di scadenza", "mes de validade", "vervalmaand",
        ]),
        Rule(kind: .cardExpiryYear, words: [
            "exp year", "expyear", "expiry year", "expiryyear", "expiration year", "expirationyear", "exp yy",
            "expyy", "exp yr", "expyr", "cc year", "ccyear", "card year", "cardyear", "expire year",
            "year of expir", "ablaufjahr", "gultig jahr", "annee d expiration", "ano de vencimiento",
            "ano de caducidad", "anno di scadenza", "ano de validade", "vervaljaar",
        ]),
        Rule(kind: .cardExpiry, words: [
            "expir", "exp date", "expdate", "cc exp", "ccexp", "card exp", "cardexp", " exp ", "valid thru",
            "valid through", "valid until", "good thru", " mm yy ", " mm aa ", " mm jj ", " mmyy ", "ablaufdatum",
            "gultig bis", "date d expiration", "vencimiento", "caducidad", "scadenza", "validade", "vervaldatum",
            "geldig tot",
        ], unless: [
            "passport", "license", "licence", "visa expir", "id expir", "document", "birth", "geburt", " dob ",
            "naissance", "nacimiento", "nascita",
        ]),
        Rule(kind: .cardType, words: ["card type", "cardtype", "cc type", "cctype", "card brand", "cardbrand", "kartentyp"]),

        Rule(kind: .email, words: ["email", "e mail", " mail ", "courriel", "correo", "posta elettronica"]),
        Rule(kind: .phone, words: [
            "phone", " tel ", "mobile", "cell ", "telefon", "telephone", "telefono", "telefone", "celular",
            "movil", "handy", "portable", "gsm", "contact number", "contactnumber", "mobiel", "cellulare",
        ], unless: ["country code", "countrycode", "area code", "areacode", "extension", " ext ", "prefix"]),

        Rule(kind: .postalCode, words: [
            " zip ", "zipcode", "zip code", "postal", "postcode", "post code", " plz ", "postleitzahl",
            "code postal", "codigo postal", " cap ", " cep ", "postnummer", " pin code ", "pincode", "eircode",
        ]),
        Rule(kind: .country, words: [
            "country", " land ", "pays", " pais ", "paese", "nazione", "nation", "country region", "countryregion",
        ], unless: ["code", "phone", "calling", "dial"]),
        Rule(kind: .state, words: [
            "state", "province", "region", "county", "prefecture", "bundesland", "provincia", "estado",
            "departement", "provincie", "canton", " kanton ", "administrative area", "administrativearea",
            "address level1", "addresslevel1",
        ], unless: ["united states", "country", "real estate", "statement"]),
        Rule(kind: .city, words: [
            "city", "town", "suburb", "locality", " ort ", "stadt", "ville", "ciudad", "localidad", "poblacion",
            "citta", "comune", "cidade", "localidade", "woonplaats", "plaats", "municipality", "address level2",
            "addresslevel2",
        ], unless: ["capacity", "velocity", "ethnicity", "opacity"]),
        Rule(kind: .line2, words: [
            "address line 2", "address line2", "addressline2", "address 2", "address2", "addr 2", "addr2",
            "line 2", "line2", "street 2", "street2", "apartment", " apt ", "suite", " unit ", "apt suite",
            "address complement", "complement", "adresszusatz", "zusatz", "complemento", "appartement",
            "toevoeging", "building", "floor", "address second", "second line",
        ]),
        Rule(kind: .line3, words: ["address line 3", "address line3", "addressline3", "address 3", "address3", "line 3", "line3"]),
        Rule(kind: .line1, words: [
            "address line 1", "address line1", "addressline1", "address 1", "address1", "addr 1", "addr1",
            "line 1", "line1", "street 1", "street1", "street address", "streetaddress", "street", "strasse",
            "straße", "straat", "calle", " rue ", " via ", "house number", "hausnummer",
        ], unless: ["email", "e mail", " mail ", " ip ", "web", "url", "mac address", "wallet"]),
        Rule(kind: .organization, words: [
            "company", "organization", "organisation", "business name", "businessname", "firma", "unternehmen",
            "societe", "entreprise", "empresa", "azienda", "bedrijf",
        ]),

        Rule(kind: .givenName, words: [
            "first name", "firstname", "fname", "given name", "givenname", "forename", "vorname", "prenom",
            "nombre", " nome ", "primeiro nome", "voornaam", "first", "given",
        ], unless: ["last", "user", "apellido", "cognome"]),
        Rule(kind: .familyName, words: [
            "last name", "lastname", "lname", "family name", "familyname", "surname", "nachname", "familienname",
            "nom de famille", "apellido", "cognome", "sobrenome", "ultimo nome", "achternaam", "last", "family",
        ], unless: ["user"]),
        Rule(kind: .middleName, words: [
            "middle name", "middlename", "mname", "middle initial", "middleinitial", " mi ", "additional name",
            "zweiter vorname", "segundo nombre",
        ]),
        Rule(kind: .name, words: [
            "full name", "fullname", "your name", "yourname", "recipient", "contact name", "contactname",
            "customer name", "customername", " name ", " nom ", "nombre completo", "nome completo", " naam ",
            "vollstandiger name",
        ], unless: [
            "user", "login", "company", "business", "organization", "organisation", "nick", "display", "screen",
            "account", "file", "domain", "host", "project", "team", "pet", "school", "bank", "product", "item",
            "list", "group", "street", "city", "event", "gift message",
        ]),
        // Last: "address" alone. Sites prefix whole forms with it ("shipping_address_first_name",
        // "enterAddressCity"), so it names a field only when no narrower word did.
        Rule(kind: .line1, words: ["address", "adresse", "direccion", "indirizzo", "endereco", " adres ", "anschrift", "domicilio"],
             unless: ["email", "e mail", " mail ", " ip ", "web", "url", "mac address", "wallet", "bitcoin"]),
    ]

    /// The field's name and id are the strongest words (a developer wrote them for this field);
    /// then its label, its accessibility label and its placeholder.
    /// The field's name, id, label or placeholder names a card's security code. Any of the
    /// words is enough, with none of the guess's exceptions ("postal", "promo"): a label reading
    /// "Security code (not postal code)" must not talk its way out. Being wrong here only costs
    /// a fill.
    static func saysSecurityCode(_ field: AutoFillField) -> Bool {
        guard let rule = rules.first(where: { $0.kind == .cardCode }) else { return false }
        return [field.name, field.id, field.label, field.ariaLabel, field.placeholder]
            .filter { !$0.isEmpty }.map(normalized)
            .contains { text in rule.words.contains(where: text.contains) }
    }

    static func guessed(_ field: AutoFillField) -> AutoFillKind? {
        if field.type == "month" { return .cardExpiry }
        let texts = [field.name, field.id, field.label, field.ariaLabel, field.placeholder]
            .filter { !$0.isEmpty }.map(normalized)
        for text in texts {
            for rule in rules where rule.words.contains(where: text.contains) {
                // A select named "countryCode" lists countries; a text field so named is a phone's.
                let isCountryList = rule.kind == .country && field.tag == "select"
                if !isCountryList, rule.unless.contains(where: text.contains) { continue }
                if let kind = fitted(rule.kind, to: field) { return kind }
            }
        }
        if field.type == "email" { return .email }
        // A placeholder that shows the shape of a card number or an expiry.
        let placeholder = field.placeholder.lowercased().filter { !$0.isWhitespace }
        if ["mm/yy", "mm/yyyy", "mm/aa", "mm/jj", "mm-yy", "mmyy"].contains(placeholder) { return .cardExpiry }
        if placeholder.count >= 15, placeholder.allSatisfy({ "0123456789x•·*-".contains($0) }) { return .cardNumber }
        return nil
    }

    /// A kind the words named, checked against the control: a select can't take a card number,
    /// an email input is not a street.
    private static func fitted(_ kind: AutoFillKind, to field: AutoFillField) -> AutoFillKind? {
        if field.tag == "select" {
            switch kind {
            case .cardExpiryMonth, .cardExpiryYear, .cardType, .country, .state, .city: return kind
            // "Expiration" on a list is its month or its year: told apart by the options.
            case .cardExpiry: return listHoldsYears(field) ? .cardExpiryYear : .cardExpiryMonth
            default: return nil
            }
        }
        if field.tag == "textarea" {
            switch kind {
            case .line1, .street: return .street
            default: return nil
            }
        }
        if field.type == "email", kind != .email { return nil }
        if field.type == "number", [.name, .givenName, .familyName, .city, .email].contains(kind) { return nil }
        return kind
    }

    /// Years, not months: the options' numbers go past 12 ("2029", or "29" in a two-digit list).
    /// A list of month names, or of 1 to 12, is months.
    private static func listHoldsYears(_ field: AutoFillField) -> Bool {
        let numbers = field.options.compactMap { option -> Int? in
            let digits = option.filter(\.isNumber)
            return digits.isEmpty || digits.count > 4 ? nil : Int(digits)
        }
        return numbers.filter { $0 > 12 }.count >= 3
    }

    // MARK: - The form backs the guess

    private static func dropUnbackedGuesses(_ matches: inout [Int: AutoFillMatch], fields: [AutoFillField]) {
        let kinds = Set(matches.values.map(\.kind))
        let hasNumber = kinds.contains(.cardNumber)
        // A payment provider's frame holds one field of the card (the expiry alone, the code
        // alone): there the frame itself is the sign, and it has almost nothing else in it.
        let isTinyForm = fields.filter(isCandidate).count <= FixedChoices.autoFillCardFrameFields
        let contactKinds = Set(matches.values.map(\.kind).filter(\.isContact).map(merged))
        for (index, match) in matches where !match.isDeclared {
            if match.kind.isCard {
                if !hasNumber, !isTinyForm { matches[index] = nil }
            } else if match.kind == .postalCode, hasNumber {
                // The billing ZIP beside a card: a payment form asks for it and nothing else.
                continue
            } else if match.kind != .email, contactKinds.count < FixedChoices.autoFillContactFieldsNeeded {
                matches[index] = nil
            }
        }
    }

    /// Kinds that are one sign together: three address lines are not three signs of an address.
    private static func merged(_ kind: AutoFillKind) -> AutoFillKind {
        switch kind {
        case .line1, .line2, .line3, .street: .line1
        case .givenName, .familyName, .middleName, .name: .name
        default: kind
        }
    }

    /// A plain "name" field right before or after the card number, in a form with no other
    /// contact field around it, is the name on the card.
    private static func fixNames(_ matches: inout [Int: AutoFillMatch], fields: [AutoFillField]) {
        let ordered = fields.map(\.index).filter { matches[$0] != nil }
        for (place, index) in ordered.enumerated() {
            guard let match = matches[index], match.kind == .name, !match.isDeclared else { continue }
            let neighbors = [place - 1, place + 1].filter(ordered.indices.contains).compactMap { matches[ordered[$0]]?.kind }
            guard neighbors.contains(.cardNumber) else { continue }
            let contact = matches.values.filter { $0.kind.isContact && $0.kind != .name }
            if contact.isEmpty || neighbors.allSatisfy(\.isCard) {
                matches[index] = AutoFillMatch(kind: .cardName, isDeclared: false)
            }
        }
    }

    // MARK: - How the card's fields are written

    private static func describeCardFields(_ matches: inout [Int: AutoFillMatch], fields: [AutoFillField]) {
        let byIndex = Dictionary(fields.map { ($0.index, $0) }, uniquingKeysWith: { first, _ in first })
        for (index, match) in matches {
            guard let field = byIndex[index] else { continue }
            switch match.kind {
            case .cardExpiry:
                matches[index]?.expiryFormat = expiryFormat(of: field)
            case .cardExpiryYear:
                matches[index]?.twoDigitYear = yearIsTwoDigits(field)
            default:
                break
            }
        }
        // A number split over fields: a run of number fields next to each other, each short.
        let ordered = fields.map(\.index)
        var run: [Int] = []
        func close() {
            if run.count >= 2, run.count <= 5 {
                for (part, index) in run.enumerated() {
                    matches[index]?.numberPart = (part, byIndex[index]?.maxLength ?? 4)
                }
            }
            run = []
        }
        for index in ordered {
            if matches[index]?.kind == .cardNumber, let max = byIndex[index]?.maxLength, max <= 7 {
                run.append(index)
            } else {
                close()
            }
        }
        close()
    }

    static func expiryFormat(of field: AutoFillField) -> CardExpiryFormat {
        if field.type == "month" { return .isoMonth }
        let hint = [field.placeholder, field.label, field.ariaLabel].joined(separator: " ").lowercased()
        let compact = hint.filter { !$0.isWhitespace }
        let fourDigitYear = ["yyyy", "aaaa", "jjjj"].contains(where: compact.contains)
        let hasSeparator = ["/", "-", "."].contains { separator in
            ["mm\(separator)yy", "mm\(separator)aa", "mm\(separator)jj"].contains(where: compact.contains)
        }
        if let max = field.maxLength {
            switch max {
            case 4: return .monthYear2
            case 6 where !hasSeparator: return .monthYear4
            case 5: return .monthSlashYear2
            case 7 where fourDigitYear || !hasSeparator: return .monthSlashYear4
            default: break
            }
        }
        if fourDigitYear { return hasSeparator || !compact.contains("mmyyyy") ? .monthSlashYear4 : .monthYear4 }
        if compact.contains("mmyy"), !hasSeparator { return .monthYear2 }
        // The form nearly every card field takes; a field that formats as you type accepts it too.
        return .monthSlashYear2
    }

    static func yearIsTwoDigits(_ field: AutoFillField) -> Bool {
        if field.tag == "select" {
            // The options say it: "29" or "2029". Their values first (odd places), then texts.
            let digits = field.options.map { $0.filter(\.isNumber) }.filter { !$0.isEmpty }
            guard !digits.isEmpty else { return false }
            return digits.filter { $0.count == 2 }.count > digits.filter { $0.count == 4 }.count
        }
        if let max = field.maxLength { return max == 2 }
        let hint = (field.placeholder + " " + field.label).lowercased().filter { !$0.isWhitespace }
        if hint.contains("yyyy") || hint.contains("aaaa") || hint.contains("jjjj") { return false }
        return hint == "yy" || hint.hasSuffix("(yy)") || hint == "aa" || hint == "jj"
    }
}
