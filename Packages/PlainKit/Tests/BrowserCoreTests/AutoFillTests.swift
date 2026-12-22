import Foundation
import Testing
@testable import BrowserCore

/// AutoFill's rules (docs/decisions.md, "AutoFill"): what a field asks for, what a fill may
/// touch, what a sent form may keep. The corpus of real forms is in WebEngineTests
/// (`AutoFillCorpusTests`), where a web view reads the fields.
struct AutoFillClassifierTests {
    private func field(
        _ index: Int, _ autocomplete: String = "", name: String = "", id: String = "", label: String = "",
        placeholder: String = "", type: String = "text", tag: String = "input", max: Int? = nil,
        options: [String] = [], visible: Bool = true, empty: Bool = true, value: String? = nil
    ) -> AutoFillField {
        AutoFillField(
            index: index, tag: tag, type: type, autocomplete: autocomplete, name: name, id: id, label: label,
            placeholder: placeholder, maxLength: max, options: options, optionCount: options.count / 2,
            isVisible: visible, isEmpty: empty, value: value
        )
    }

    @Test func theAutocompleteTokenDecides() {
        let matches = AutoFillClassifier.classify([
            field(0, "section-a shipping given-name", name: "q"),
            field(1, "billing cc-number", name: "search"),
            field(2, "home tel"),
            field(3, "CC-EXP"),
            field(4, "address-level1"),
        ])
        #expect(matches[0]?.kind == .givenName)
        #expect(matches[0]?.section == "section-a shipping")
        #expect(matches[1]?.kind == .cardNumber)
        #expect(matches[1]?.section == "billing")
        #expect(matches[2]?.kind == .phone)
        #expect(matches[3]?.kind == .cardExpiry)
        #expect(matches[4]?.kind == .state)
        #expect(matches.values.allSatisfy { $0.isDeclared })
    }

    @Test func tokensPlainDoesNotFillAreNeverGuessed() {
        // A field the site named a one-time code, a username or a new password is left alone
        // whatever its words say.
        let matches = AutoFillClassifier.classify([
            field(0, "one-time-code", name: "card_number"),
            field(1, "username", name: "email"),
            field(2, "bday", name: "address"),
            field(3, "cc-number"),
        ])
        #expect(matches.keys.sorted() == [3])
    }

    @Test func autocompleteOffIsStillOffered() {
        let matches = AutoFillClassifier.classify([
            field(0, "off", name: "cardnumber"), field(1, "off", name: "exp-date"), field(2, "nope", name: "cvc"),
        ])
        #expect(matches[0]?.kind == .cardNumber)
        #expect(matches[1]?.kind == .cardExpiry)
        #expect(matches[2]?.kind == .cardCode)
    }

    @Test func wordsAreReadWhateverTheirSpelling() {
        #expect(AutoFillClassifier.normalized("billingZipCode") == " billing zip code ")
        #expect(AutoFillClassifier.normalized("billing[zip]_code") == " billing zip code ")
        #expect(AutoFillClassifier.normalized("Número de tarjeta") == " numero de tarjeta ")
        let matches = AutoFillClassifier.classify([
            field(0, name: "checkout[shipping_address][first_name]"),
            field(1, name: "checkout[shipping_address][last_name]"),
            field(2, name: "checkout[shipping_address][address1]"),
            field(3, name: "checkout[shipping_address][address2]"),
            field(4, name: "checkout[shipping_address][city]"),
            field(5, name: "checkout[shipping_address][province]", tag: "select"),
            field(6, name: "checkout[shipping_address][zip]"),
            field(7, name: "checkout[shipping_address][country]", tag: "select"),
            field(8, name: "checkout[shipping_address][phone]", type: "tel"),
        ])
        let kinds = (0...8).map { matches[$0]?.kind }
        #expect(kinds == [.givenName, .familyName, .line1, .line2, .city, .state, .postalCode, .country, .phone])
    }

    @Test func labelsInOtherLanguages() {
        let matches = AutoFillClassifier.classify([
            field(0, label: "Vorname"), field(1, label: "Nachname"), field(2, label: "Straße und Hausnummer"),
            field(3, label: "PLZ"), field(4, label: "Ort"), field(5, label: "Kartennummer"),
            field(6, label: "Gültig bis"), field(7, label: "Prüfziffer"),
            field(8, label: "Código postal"), field(9, label: "Ciudad"), field(10, label: "Nom"),
        ])
        #expect(matches[0]?.kind == .givenName)
        #expect(matches[1]?.kind == .familyName)
        #expect(matches[2]?.kind == .line1)
        #expect(matches[3]?.kind == .postalCode)
        #expect(matches[4]?.kind == .city)
        #expect(matches[5]?.kind == .cardNumber)
        #expect(matches[6]?.kind == .cardExpiry)
        #expect(matches[7]?.kind == .cardCode)
        #expect(matches[8]?.kind == .postalCode)
        #expect(matches[9]?.kind == .city)
    }

    @Test func aGuessNeedsTheFormBehindIt() {
        // A search box named "name", a comment form, a coupon: nothing to fill.
        #expect(AutoFillClassifier.classify([field(0, name: "name")]).isEmpty)
        #expect(AutoFillClassifier.classify([field(0, name: "name"), field(1, name: "message", tag: "textarea")]).isEmpty)
        #expect(AutoFillClassifier.classify([field(0, name: "city"), field(1, name: "state")]).isEmpty)
        // An expiry with no card number in a big form: a passport's, a coupon's.
        let noCard = AutoFillClassifier.classify([
            field(0, name: "first"), field(1, name: "last"), field(2, name: "street"), field(3, name: "zip"),
            field(4, name: "expiry_date"), field(5, name: "security_code"),
        ])
        #expect(noCard[4] == nil)
        #expect(noCard[5] == nil)
        #expect(noCard[0]?.kind == .givenName)
        // An email field stands alone.
        #expect(AutoFillClassifier.classify([field(0, name: "newsletter", type: "email")])[0]?.kind == .email)
        // A declared field needs nothing beside it.
        #expect(AutoFillClassifier.classify([field(0, "postal-code")])[0]?.kind == .postalCode)
    }

    @Test func aProviderFrameWithOneCardFieldCounts() {
        // Braintree and Stripe put the expiry or the code alone in a frame.
        #expect(AutoFillClassifier.classify([field(0, name: "expiration", placeholder: "MM / YY")])[0]?.kind == .cardExpiry)
        #expect(AutoFillClassifier.classify([field(0, name: "cvv")])[0]?.kind == .cardCode)
    }

    @Test func wordsThatOnlyLookRight() {
        let matches = AutoFillClassifier.classify([
            field(0, name: "gift_card_number"), field(1, name: "promo_code"), field(2, name: "username"),
            field(3, name: "email_address"), field(4, name: "company_name"), field(5, name: "statement_descriptor"),
            field(6, name: "ip_address"), field(7, name: "first_name"), field(8, name: "last_name"),
            field(9, name: "phone_country_code"), field(10, name: "capacity"),
        ])
        #expect(matches[0] == nil)
        #expect(matches[1] == nil)
        #expect(matches[2] == nil)
        #expect(matches[3]?.kind == .email)
        #expect(matches[4]?.kind == .organization)
        #expect(matches[5] == nil)
        #expect(matches[6] == nil)
        #expect(matches[9] == nil)
        #expect(matches[10] == nil)
    }

    @Test func passwordsAndHiddenInputsAreNeverCandidates() {
        let matches = AutoFillClassifier.classify([
            field(0, "cc-number", type: "hidden"), field(1, name: "card_number", type: "password"),
            field(2, "cc-number", type: "checkbox"), field(3, "cc-number"),
        ])
        #expect(matches.keys.sorted() == [3])
    }

    @Test func nameBesideACardNumberIsTheCardsName() {
        let matches = AutoFillClassifier.classify([
            field(0, name: "name"), field(1, name: "cardnumber"), field(2, name: "exp"), field(3, name: "cvc"),
        ])
        #expect(matches[0]?.kind == .cardName)
        // With an address in the form, a name right after the number is still the card's.
        let checkout = AutoFillClassifier.classify([
            field(0, name: "full_name"), field(1, name: "address"), field(2, name: "city"), field(3, name: "zip"),
            field(4, name: "card_number"), field(5, name: "name"), field(6, name: "expiry"), field(7, name: "cvv"),
        ])
        #expect(checkout[0]?.kind == .name)
        #expect(checkout[5]?.kind == .cardName)
    }

    @Test func expiryShapes() {
        func format(_ placeholder: String = "", max: Int? = nil, type: String = "text") -> CardExpiryFormat {
            AutoFillClassifier.expiryFormat(of: field(0, placeholder: placeholder, type: type, max: max))
        }
        #expect(format("MM/YY") == .monthSlashYear2)
        #expect(format("MM / YY") == .monthSlashYear2)
        #expect(format("MM/YYYY") == .monthSlashYear4)
        #expect(format("MM/AAAA") == .monthSlashYear4)
        #expect(format("MMYY") == .monthYear2)
        #expect(format(max: 4) == .monthYear2)
        #expect(format(max: 5) == .monthSlashYear2)
        #expect(format(max: 7) == .monthSlashYear4)
        #expect(format("MM/YY", max: 7) == .monthSlashYear2)
        #expect(format(type: "month") == .isoMonth)
        #expect(format() == .monthSlashYear2)
    }

    @Test func monthAndYearLists() {
        let months = (1...12).flatMap { [String(format: "%02d", $0), String(format: "%02d", $0)] }
        let years = (2026...2040).flatMap { [String($0), String($0)] }
        let short = (26...40).flatMap { [String($0), String($0)] }
        let matches = AutoFillClassifier.classify([
            field(0, name: "ccnum"),
            field(1, label: "Expiration date", tag: "select", options: months),
            field(2, label: "Expiration date", tag: "select", options: years),
            field(3, name: "exp_year", tag: "select", options: short),
        ])
        #expect(matches[1]?.kind == .cardExpiryMonth)
        #expect(matches[2]?.kind == .cardExpiryYear)
        #expect(matches[2]?.twoDigitYear == false)
        #expect(matches[3]?.twoDigitYear == true)
    }

    @Test func aNumberSplitOverFourFields() {
        let matches = AutoFillClassifier.classify([
            field(0, name: "cardnumber1", max: 4), field(1, name: "cardnumber2", max: 4),
            field(2, name: "cardnumber3", max: 4), field(3, name: "cardnumber4", max: 4), field(4, name: "exp"),
        ])
        #expect((0...3).map { matches[$0]?.numberPart?.index } == [0, 1, 2, 3])
        let card = PaymentCard(number: "4242424242424242", expiryMonth: 3, expiryYear: 2029)
        #expect((0...3).map { card.values(for: matches[$0]!) } == [["4242"], ["4242"], ["4242"], ["4242"]])
    }
}

struct AutoFillPlanTests {
    private let address = AutoFillAddress(
        givenName: "Ada", familyName: "Lovelace", line1: "12 St James's Square", line2: "Flat 3", city: "London",
        state: "CA", postalCode: "94016", country: "US", phone: "+1 415 555 0100", email: "ada@example.com"
    )
    private let card = PaymentCard(number: "4242 4242 4242 4242", expiryMonth: 3, expiryYear: 2029, holderName: "Ada Lovelace")

    private func checkout(hiddenCity: Bool = false, typedEmail: Bool = false) -> AutoFillForm {
        AutoFillForm(fields: [
            AutoFillField(index: 0, autocomplete: "email", isEmpty: !typedEmail),
            AutoFillField(index: 1, autocomplete: "shipping given-name"),
            AutoFillField(index: 2, autocomplete: "shipping family-name"),
            AutoFillField(index: 3, autocomplete: "shipping address-line1"),
            AutoFillField(index: 4, autocomplete: "shipping address-level2", isVisible: !hiddenCity),
            AutoFillField(index: 5, tag: "select", autocomplete: "shipping address-level1"),
            AutoFillField(index: 6, autocomplete: "shipping postal-code", isEditable: true),
            AutoFillField(index: 7, autocomplete: "billing given-name"),
            AutoFillField(index: 8, autocomplete: "billing postal-code"),
            AutoFillField(index: 9, autocomplete: "cc-number"),
            AutoFillField(index: 10, autocomplete: "cc-exp", placeholder: "MM / YY"),
            AutoFillField(index: 11, autocomplete: "cc-csc"),
            AutoFillField(index: 12, autocomplete: "cc-name"),
        ])
    }

    @Test func oneTapFillsTheFocusedBlockOnly() {
        let plan = AutoFillPlan.instructions(for: .address(address), in: checkout(), focused: 1)
        #expect(plan.map(\.field) == [1, 2, 3, 4, 5, 6])
        #expect(plan.first { $0.field == 5 }?.values == ["CA", "California"])
        // The billing block is its own, and the email (no section) another.
        #expect(AutoFillPlan.instructions(for: .address(address), in: checkout(), focused: 8).map(\.field) == [7, 8])
        #expect(AutoFillPlan.instructions(for: .address(address), in: checkout(), focused: 0).map(\.field) == [0])
    }

    @Test func aCardNeverGoesIntoAddressFieldsNorAnAddressIntoCardFields() {
        #expect(AutoFillPlan.instructions(for: .card(card), in: checkout(), focused: 1).isEmpty)
        #expect(AutoFillPlan.instructions(for: .address(address), in: checkout(), focused: 9).isEmpty)
    }

    @Test func theSecurityCodeIsNeverFilledAndTheKeyboardGoesThere() {
        let form = checkout()
        let plan = AutoFillPlan.instructions(for: .card(card), in: form, focused: 9)
        #expect(plan == [
            AutoFillInstruction(field: 9, values: ["4242424242424242"]),
            AutoFillInstruction(field: 10, values: ["03/29"]),
            AutoFillInstruction(field: 12, values: ["Ada Lovelace"]),
        ])
        #expect(form.securityCodeField(near: 9) == 11)
        // Focusing the code offers nothing.
        #expect(form.group(at: 11) == nil)
        #expect(AutoFillPlan.instructions(for: .card(card), in: form, focused: 11).isEmpty)
    }

    @Test func hiddenFieldsGetNothing() {
        // The hidden-field attack: a visible name and email, the rest out of sight.
        let plan = AutoFillPlan.instructions(for: .address(address), in: checkout(hiddenCity: true), focused: 1)
        #expect(!plan.map(\.field).contains(4))
        let trap = AutoFillForm(fields: [
            AutoFillField(index: 0, autocomplete: "name"),
            AutoFillField(index: 1, autocomplete: "email"),
            AutoFillField(index: 2, autocomplete: "street-address", isVisible: false),
            AutoFillField(index: 3, autocomplete: "tel", isVisible: false),
            AutoFillField(index: 4, autocomplete: "cc-number", isVisible: false),
        ])
        #expect(AutoFillPlan.instructions(for: .address(address), in: trap, focused: 0).map(\.field) == [0, 1])
    }

    @Test func whatTheUserTypedStays() {
        let form = AutoFillForm(fields: [
            AutoFillField(index: 0, autocomplete: "given-name", isEmpty: false),
            AutoFillField(index: 1, autocomplete: "family-name", isEmpty: false),
            AutoFillField(index: 2, autocomplete: "email"),
            AutoFillField(index: 3, autocomplete: "tel", isEditable: false),
        ])
        // The focused field is replaced; the other typed one and the read-only one are left.
        #expect(AutoFillPlan.instructions(for: .address(address), in: form, focused: 0).map(\.field) == [0, 2])
    }

    @Test func aPhoneTooLongForItsFieldGoesInWithoutTheCountryCode() {
        let form = AutoFillForm(fields: [AutoFillField(index: 0, autocomplete: "tel", maxLength: 10)])
        #expect(AutoFillPlan.instructions(for: .address(address), in: form, focused: 0).first?.values == ["4155550100"])
        let name = AutoFillForm(fields: [AutoFillField(index: 0, autocomplete: "given-name", maxLength: 2)])
        #expect(AutoFillPlan.instructions(for: .address(address), in: name, focused: 0).isEmpty)
    }

    @Test func aSentFormKeepsTheCardWithoutItsCode() throws {
        let form = AutoFillForm(fields: [
            AutoFillField(index: 0, autocomplete: "cc-name", value: "Ada Lovelace"),
            AutoFillField(index: 1, autocomplete: "cc-number", value: "4242 4242 4242 4242"),
            AutoFillField(index: 2, autocomplete: "cc-exp", value: "03 / 29"),
            AutoFillField(index: 3, autocomplete: "cc-csc", value: "123"),
        ])
        let captures = AutoFillCapture.captures(from: form)
        guard case .card(let kept) = try #require(captures.first) else { Issue.record("no card"); return }
        #expect(kept.number == "4242424242424242")
        #expect(kept.expiryMonth == 3 && kept.expiryYear == 2029)
        #expect(kept.holderName == "Ada Lovelace")
        // Nothing of the card as stored carries the code.
        let stored = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(kept)) as? [String: Any])
        #expect(Set(stored.keys) == ["id", "number", "expiryMonth", "expiryYear", "holderName"])
    }

    @Test func aCodeFieldCalledANameFieldIsACodeField() throws {
        // The token says name, the field's own words say security code: the words win, so the
        // code is neither filled nor kept.
        let form = AutoFillForm(fields: [
            AutoFillField(index: 0, autocomplete: "cc-given-name", label: "Security code", value: "123"),
            AutoFillField(index: 1, autocomplete: "cc-family-name", value: "Lovelace"),
            AutoFillField(index: 2, autocomplete: "cc-number", value: "4242 4242 4242 4242"),
            AutoFillField(index: 3, autocomplete: "cc-exp", value: "03 / 29"),
            AutoFillField(index: 4, autocomplete: "postal-code", placeholder: "CVC"),
            AutoFillField(index: 5, autocomplete: "postal-code", label: "Security code (not postal code)"),
        ])
        #expect(form.matches[0]?.kind == .cardCode)
        #expect(form.matches[4]?.kind == .cardCode)
        #expect(form.matches[5]?.kind == .cardCode)
        #expect(form.group(at: 0) == nil)
        guard case .card(let kept) = try #require(AutoFillCapture.captures(from: form).first) else { Issue.record("no card"); return }
        #expect(kept.holderName == "Lovelace")
        // And a part of a name that is only digits is dropped even with no such words.
        let bare = AutoFillForm(fields: [
            AutoFillField(index: 0, autocomplete: "cc-given-name", value: "123"),
            AutoFillField(index: 1, autocomplete: "cc-family-name", value: "Lovelace"),
            AutoFillField(index: 2, autocomplete: "cc-number", value: "4242 4242 4242 4242"),
            AutoFillField(index: 3, autocomplete: "cc-exp", value: "03 / 29"),
        ])
        guard case .card(let other) = try #require(AutoFillCapture.captures(from: bare).first) else { Issue.record("no card"); return }
        #expect(other.holderName == "Lovelace")
    }

    @Test func aSentFormWithABadNumberKeepsNothing() {
        func captures(_ number: String, _ expiry: String) -> [AutoFillCapture] {
            AutoFillCapture.captures(from: AutoFillForm(fields: [
                AutoFillField(index: 0, autocomplete: "cc-number", value: number),
                AutoFillField(index: 1, autocomplete: "cc-exp", value: expiry),
            ]))
        }
        #expect(captures("4242 4242 4242 4241", "03/29").isEmpty)
        #expect(captures("4242 4242 4242 4242", "13/29").isEmpty)
        #expect(captures("0000 0000 0000 0000", "03/29").isEmpty)
        #expect(captures("4242 4242 4242 4242", "03/29").count == 1)
    }

    @Test func aSentAddressNeedsAStreetAndAPlace() throws {
        func captures(_ fields: [(String, String)]) -> [AutoFillCapture] {
            AutoFillCapture.captures(from: AutoFillForm(fields: fields.enumerated().map {
                AutoFillField(index: $0, autocomplete: $1.0, value: $1.1)
            }))
        }
        #expect(captures([("email", "ada@example.com")]).isEmpty)
        #expect(captures([("name", "Ada Lovelace"), ("email", "ada@example.com"), ("tel", "555")]).isEmpty)
        let kept = captures([
            ("name", "Ada King Lovelace"), ("address-line1", "12 St James's Square"), ("address-level2", "London"),
            ("postal-code", "SW1Y 4JH"), ("country-name", "United Kingdom"),
        ])
        guard case .address(let address) = try #require(kept.first) else { Issue.record("no address"); return }
        #expect(address.givenName == "Ada King" && address.familyName == "Lovelace")
        #expect(address.country == "GB")
    }
}

struct PaymentCardTests {
    @Test func brandsFromTheFirstDigits() {
        #expect(CardBrand(number: "4242424242424242") == .visa)
        #expect(CardBrand(number: "5555555555554444") == .mastercard)
        #expect(CardBrand(number: "2223003122003222") == .mastercard)
        #expect(CardBrand(number: "378282246310005") == .amex)
        #expect(CardBrand(number: "6011111111111117") == .discover)
        #expect(CardBrand(number: "3056930009020004") == .diners)
        #expect(CardBrand(number: "3566002020360505") == .jcb)
        #expect(CardBrand(number: "6200000000000005") == .unionPay)
        #expect(CardBrand(number: "9") == .unknown)
    }

    @Test func theCheckDigit() {
        for number in ["4242424242424242", "5555555555554444", "378282246310005", "6011111111111117", "3566002020360505"] {
            #expect(CardNumber.isValid(number), "\(number)")
        }
        #expect(!CardNumber.isValid("4242424242424243"))
        #expect(!CardNumber.isValid("424242424242"))
        // A length no Visa has, whatever its check digit.
        #expect(!CardNumber.isValid("424242424242424"))
        #expect(!CardNumber.isValid("4242 4242 4242 4242"))
        #expect(!CardNumber.isValid("37828224631000"))
    }

    @Test func writtenOut() {
        #expect(CardNumber.grouped("4242424242424242") == "4242 4242 4242 4242")
        #expect(CardNumber.grouped("378282246310005") == "3782 822463 10005")
        let card = PaymentCard(number: "4242424242424242", expiryMonth: 3, expiryYear: 29)
        #expect(card.expiryYear == 2029)
        #expect(card.summary.title == "Visa •••• 4242")
        #expect(card.summary.shortTitle == "•••• 4242")
    }

    @Test func expiryAsPeopleWriteIt() {
        #expect(CardNumber.expiry(from: "03/29")! == (3, 2029))
        #expect(CardNumber.expiry(from: "3 / 2029")! == (3, 2029))
        #expect(CardNumber.expiry(from: "0329")! == (3, 2029))
        #expect(CardNumber.expiry(from: "2029-03")! == (3, 2029))
        #expect(CardNumber.expiry(from: "13/29") == nil)
        #expect(CardNumber.expiry(from: "soon") == nil)
    }

    @Test func aCardIsGoodThroughItsMonth() {
        let calendar = Calendar(identifier: .gregorian)
        let march = calendar.date(from: DateComponents(year: 2029, month: 3, day: 31))!
        let april = calendar.date(from: DateComponents(year: 2029, month: 4, day: 1))!
        let summary = PaymentCard(number: "4242424242424242", expiryMonth: 3, expiryYear: 2029).summary
        #expect(!summary.isExpired(now: march, calendar: calendar))
        #expect(summary.isExpired(now: april, calendar: calendar))
        #expect(summary.expiryLine(now: march, calendar: calendar) == "Expires 03/29")
        #expect(summary.expiryLine(now: april, calendar: calendar) == "Expired 03/29")
    }

    @Test func monthsAndYearsForLists() {
        let card = PaymentCard(number: "4242424242424242", expiryMonth: 3, expiryYear: 2029)
        var month = AutoFillMatch(kind: .cardExpiryMonth, isDeclared: true)
        #expect(card.values(for: month).prefix(4) == ["03", "3", "March", "Mar"])
        month.kind = .cardExpiryYear
        #expect(card.values(for: month) == ["2029", "29"])
        month.twoDigitYear = true
        #expect(card.values(for: month) == ["29", "2029"])
    }
}

struct AutoFillAddressTests {
    @Test func statesAndCountriesAsListsSpellThem() {
        let address = AutoFillAddress(state: "california", country: "usa")
        #expect(address.values(for: .state) == ["california", "CA", "California"])
        #expect(address.values(for: .country).prefix(2) == ["United States", "US"])
        #expect(AutoFillAddress(country: "Deutschland").values(for: .country).contains("DE"))
        #expect(AutoFillAddress(country: "Narnia").values(for: .country) == ["Narnia"])
        #expect(AutoFillAddress(state: "Bavaria").values(for: .state) == ["Bavaria"])
        #expect(Regions.countryCode(for: "  us  ") == "US")
        #expect(Regions.countryCode(for: "espana") == "ES")
        #expect(Regions.countryCode(for: "ESPAÑA") == "ES")
        #expect(Regions.countryCode(for: "osterreich") == "AT")
        #expect(Regions.countryCode(for: "mexico") == "MX")
        #expect(Regions.countryCode(for: "united kingdom") == "GB")
        #expect(Regions.countryCode(for: "  ") == nil)
        #expect(Regions.countryCode(for: "__") == nil)
    }

    @Test func theSameAddressSentAgainIsNotNew() {
        let saved = AutoFillAddress(
            givenName: "Ada", familyName: "Lovelace", line1: "12 St James's Square", city: "London",
            postalCode: "SW1Y 4JH", phone: "+44 20 7946 0000", email: "ada@example.com"
        )
        var sent = AutoFillAddress(givenName: "ada", familyName: "LOVELACE", line1: "12 St. James's Square", city: "London", postalCode: "sw1y4jh")
        #expect(saved.matches(sent))
        sent.line1 = "14 St James's Square"
        #expect(!saved.matches(sent))
    }

    @Test func titles() {
        let address = AutoFillAddress(givenName: "Ada", familyName: "Lovelace", line1: "12 St James's Square", city: "London")
        #expect(address.title == "Ada Lovelace")
        #expect(address.summary == "12 St James's Square, London")
        #expect(AutoFillAddress(email: "ada@example.com").title == "ada@example.com")
        #expect(AutoFillAddress().isEmpty)
    }
}

struct AutoFillRulesTests {
    private let card = PaymentCard(number: "4242424242424242", expiryMonth: 3, expiryYear: 2099)
    private let address = AutoFillAddress(givenName: "Ada", line1: "1 Infinite Loop", city: "Cupertino", postalCode: "95014")

    private func decide(
        _ capture: AutoFillCapture, addresses: [AutoFillAddress] = [], cards: [PaymentCardSummary] = [],
        canKeepCards: Bool = true, passed: Int = 0, asked: Set<String> = []
    ) -> AutoFillRules.SaveDecision {
        AutoFillRules.saveDecision(
            for: capture, addresses: addresses, cards: cards, canKeepCards: canKeepCards, passed: passed, asked: asked
        )
    }

    @Test func aNewCardIsOfferedOnce() {
        #expect(decide(.card(card)) == .offer(replacing: nil))
        #expect(decide(.card(card), asked: [AutoFillRules.key(.card(card))]) == .none)
        // Already saved.
        #expect(decide(.card(card), cards: [card.summary]) == .none)
        // No passcode, nowhere to keep it.
        #expect(decide(.card(card), canKeepCards: false) == .none)
    }

    @Test func aRenewedCardTakesTheOldOnesPlace() {
        let old = PaymentCard(number: "4242424242424242", expiryMonth: 3, expiryYear: 2026)
        #expect(decide(.card(card), cards: [old.summary]) == .offer(replacing: old.id))
    }

    @Test func anExpiredOrBrokenCardIsNeverOffered() {
        #expect(decide(.card(PaymentCard(number: "4242424242424242", expiryMonth: 3, expiryYear: 2020))) == .none)
        #expect(decide(.card(PaymentCard(number: "4242424242424241", expiryMonth: 3, expiryYear: 2099))) == .none)
    }

    @Test func threePassedOffersAreANo() {
        #expect(decide(.card(card), passed: FixedChoices.autoFillSaveOffersBeforeQuiet - 1) == .offer(replacing: nil))
        #expect(decide(.card(card), passed: FixedChoices.autoFillSaveOffersBeforeQuiet) == .none)
    }

    @Test func aSavedAddressIsNotOfferedAgain() {
        #expect(decide(.address(address)) == .offer(replacing: nil))
        #expect(decide(.address(address), addresses: [address]) == .none)
        let full = Array(repeating: AutoFillAddress(line1: "Elsewhere"), count: FixedChoices.autoFillAddressLimit)
        #expect(decide(.address(address), addresses: full) == .none)
    }

    @Test func whatIsRememberedOfAnOfferHoldsNoCardNumber() {
        let key = AutoFillRules.key(.card(card))
        #expect(key == "card/visa/4242/3/2099")
        #expect(!key.contains("42424242"))
    }

    @Test func wording() {
        #expect(AutoFillRules.saveQuestion(.card(card)) == "Save Visa •••• 4242?")
        #expect(AutoFillRules.fillReason(card.summary) == "Fill Visa •••• 4242")
        #expect(AutoFillRules.cardLabel(card.summary, site: "js.stripe.com") == "Fill Visa ending in 4 2 4 2, on js.stripe.com")
        #expect(AutoFillRules.settingsValue(addresses: 0, cards: 0) == "")
        // Plural keys: without the catalog (package tests) a count of one reads "1 addresses",
        // so the counts here are two or more; the catalog words the one forms.
        #expect(AutoFillRules.settingsValue(addresses: 2, cards: 3) == "2 addresses, 3 cards")
        #expect(AutoFillRules.settingsValue(addresses: 2, cards: 0) == "2 addresses")
        #expect(AutoFillRules.settingsValue(addresses: 0, cards: 2) == "2 cards")
    }
}

struct CardScanTests {
    private let calendar = Calendar(identifier: .gregorian)
    private var now: Date { calendar.date(from: DateComponents(year: 2026, month: 12, day: 7))! }

    private func read(_ lines: [String]) -> CardScan.Reading? {
        CardScan.read(lines, now: now, calendar: calendar)
    }

    @Test func aCardsFront() {
        let reading = read(["PLAIN BANK", "4242 4242 4242 4242", "VALID THRU 03/29", "ADA LOVELACE", "VISA"])
        #expect(reading == CardScan.Reading(number: "4242424242424242", expiryMonth: 3, expiryYear: 2029))
    }

    @Test func theNumberStackedInFourRows() {
        #expect(read(["5555", "5555", "5555", "4444", "11/30"])?.number == "5555555555554444")
    }

    @Test func lettersTheCameraReadsForDigits() {
        // O for 0 and l for 1 inside the number; the check digit must still hold.
        #expect(read(["4242 4242 4242 4242".replacingOccurrences(of: "2 4242 4242", with: "2 4Z42 4242")])?.number == "4242424242424242")
        #expect(read(["6O11 1111 1l11 1117"])?.number == "6011111111111117")
    }

    @Test func noNumberNoReading() {
        #expect(read(["PLAIN BANK", "4242 4242 4242 4241", "03/29"]) == nil)
        #expect(read(["Customer service 1 800 555 0100", "ADA LOVELACE"]) == nil)
        #expect(read([]) == nil)
    }

    @Test func theExpiryIsTheLatestDateThatIsNotPast() {
        // "Member since" is in the past; the later date is the expiry.
        #expect(read(["3782 822463 10005", "MEMBER SINCE 05/19", "VALID THRU 08/2028"])?.expiryYear == 2028)
        #expect(read(["4242 4242 4242 4242", "01/22"])?.expiryMonth == nil)
        #expect(read(["4242 4242 4242 4242", "GOOD THRU 12 / 26"])?.expiryMonth == 12)
        #expect(read(["4242 4242 4242 4242", "13/29"])?.expiryMonth == nil)
    }

    @Test func amexAndALongerLine() {
        #expect(read(["3782 822463 10005"])?.number == "378282246310005")
        #expect(read(["4242 4242 4242 4242 03/29"])?.number == "4242424242424242")
    }
}
