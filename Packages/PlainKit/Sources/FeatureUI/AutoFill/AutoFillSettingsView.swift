#if os(iOS)
import BrowserCore
import DesignSystem
import PerfSignposts
import SwiftUI
import UIKit

/// Settings > AutoFill: saved addresses and cards, each list with its Add row (docs/ui-reference.md,
/// "AutoFill"). No switch: with nothing saved, nothing is ever offered. No footers either (owner,
/// 2026-12-09: "just provide the feature"): the one line is the no-passcode state's, where Add
/// Card can't work. A card's row shows its brand, last four digits and expiry; opening it asks
/// for Face ID.
public struct AutoFillSettingsView: View {
    @Bindable var model: AutoFillSettingsModel

    /// A card the Keychain released: its editor is on screen.
    @State private var openedCard: PaymentCard?

    public init(model: AutoFillSettingsModel) {
        self.model = model
    }

    public var body: some View {
        List {
            Group {
                Section {
                    ForEach(model.addresses) { address in
                        NavigationLink {
                            AutoFillAddressEditor(model: model, address: address, isNew: false)
                        } label: {
                            AutoFillRow(glyph: .address, title: address.title, detail: address.summary)
                        }
                        .accessibilityIdentifier("autoFill.address.\(address.title)")
                        .swipeActions {
                            Button("Delete", role: .destructive) { Task { await model.deleteAddress(address.id) } }
                                .tint(Style.destructive)
                        }
                    }
                    NavigationLink {
                        AutoFillAddressEditor(model: model, address: newAddress, isNew: true)
                    } label: {
                        Text("Add Address").foregroundStyle(model.canAddAddress ? Style.accent : Style.inkSecondary)
                    }
                    .disabled(!model.canAddAddress)
                    .accessibilityIdentifier("autoFill.addAddress")
                } header: {
                    Text("Addresses")
                }

                Section {
                    ForEach(model.cards) { card in
                        AutoFillCardRow(model: model, card: card) { openedCard = $0 }
                            .swipeActions {
                                Button("Delete", role: .destructive) { Task { await model.deleteCard(card.id) } }
                                    .tint(Style.destructive)
                            }
                    }
                    NavigationLink {
                        AutoFillCardEditor(model: model, card: nil)
                    } label: {
                        Text("Add Card").foregroundStyle(model.canAddCard ? Style.accent : Style.inkSecondary)
                    }
                    .disabled(!model.canAddCard)
                    // Dimmed for want of a passcode: VoiceOver says why on the row itself too.
                    .accessibilityHint(model.canKeepCards ? "" : AutoFillRules.noPasscodeLine)
                    .accessibilityIdentifier("autoFill.addCard")
                } header: {
                    Text("Cards")
                } footer: {
                    if !model.canKeepCards {
                        SettingsFooter(AutoFillRules.noPasscodeLine).accessibilityIdentifier("autoFill.noPasscode")
                    }
                }

                // The no-passcode line already shows under Cards in that state: never twice.
                if let error = model.errorMessage, error != AutoFillRules.noPasscodeLine || model.canKeepCards {
                    Section {
                        Text(error).foregroundStyle(.secondary).accessibilityIdentifier("autoFill.error")
                    }
                }
            }
            .paperRows()
        }
        .paperSheet()
        .sheetTitle(AutoFillRules.settingsTitle)
        // On the list, not a row: a destination inside a lazy row is dropped when the row is.
        .navigationDestination(item: $openedCard) { card in
            AutoFillCardEditor(model: model, card: card)
        }
        // A card on screen was released by Face ID for this look at it: leaving the app ends the
        // look, and the next one asks again.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            openedCard = nil
        }
        .task { await model.load() }
    }

    /// A new address starts with the name Plain already knows (the Passport's), when there is one.
    private var newAddress: AutoFillAddress {
        var address = AutoFillAddress()
        if model.addresses.isEmpty, let name = model.suggestedName {
            let parts = name.split(separator: " ")
            address.givenName = parts.dropLast(parts.count > 1 ? 1 : 0).joined(separator: " ")
            address.familyName = parts.count > 1 ? String(parts[parts.count - 1]) : ""
        }
        return address
    }
}

/// A saved address or card in the list: its glyph, what it is, and one quieter line.
struct AutoFillRow: View {
    let glyph: Glyph
    let title: String
    let detail: String

    var body: some View {
        HStack(spacing: Spacing.m) {
            Image(systemName: glyph.rawValue)
                .foregroundStyle(Style.accent)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(title).foregroundStyle(.primary)
                if !detail.isEmpty {
                    Text(detail).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// A card's row: a tap asks for Face ID, Touch ID or the passcode, then opens the card.
private struct AutoFillCardRow: View {
    @Bindable var model: AutoFillSettingsModel
    let card: PaymentCardSummary
    let onOpen: (PaymentCard) -> Void
    @State private var isAsking = false

    var body: some View {
        Button {
            guard !isAsking else { return }
            isAsking = true
            Task {
                if let opened = await model.open(card) { onOpen(opened) }
                isAsking = false
            }
        } label: {
            HStack {
                AutoFillRow(glyph: .card, title: card.title, detail: card.expiryLine())
                Spacer()
                if isAsking {
                    ProgressView()
                } else {
                    Image(systemName: Glyph.disclosure.rawValue)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(.rect)
        }
        .tint(.primary)
        .accessibilityIdentifier("autoFill.card.\(card.lastFour)")
    }
}

/// One address: every field with the content type iOS fills from the user's own contact card, so
/// adding the first address is a tap on the keyboard's suggestion.
struct AutoFillAddressEditor: View {
    @Bindable var model: AutoFillSettingsModel
    @State var address: AutoFillAddress
    let isNew: Bool
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focus: Field?
    @State private var country = ""

    enum Field: Int, CaseIterable {
        case givenName, familyName, organization, line1, line2, city, state, postalCode, country, phone, email
    }

    var body: some View {
        List {
            Group {
                Section {
                    field("First Name", \.givenName, .givenName, content: .givenName)
                    field("Last Name", \.familyName, .familyName, content: .familyName)
                    field("Company", \.organization, .organization, content: .organizationName)
                }
                Section {
                    field("Street", \.line1, .line1, content: .streetAddressLine1)
                    field("Apartment, Suite", \.line2, .line2, content: .streetAddressLine2)
                    field("City", \.city, .city, content: .addressCity)
                    field("State", \.state, .state, content: .addressState)
                    field("ZIP", \.postalCode, .postalCode, content: .postalCode, capitals: .characters)
                    NamedField("Country", isEmpty: country.isEmpty) {
                        TextField("Country", text: $country, prompt: fieldPrompt("Country"))
                            .textContentType(.countryName)
                            .focused($focus, equals: .country)
                            .submitLabel(.next)
                            .onSubmit { focus = .phone }
                            .accessibilityIdentifier("autoFill.field.country")
                    }
                }
                Section {
                    field("Phone", \.phone, .phone, content: .telephoneNumber, keyboard: .phonePad)
                    field("Email", \.email, .email, content: .emailAddress, keyboard: .emailAddress, capitals: .never)
                } footer: {
                    // A save that failed says so here; what was typed stays.
                    if let problem { SettingsFooter(problem) }
                }
                if !isNew {
                    Section {
                        Button("Delete Address", role: .destructive) {
                            Task {
                                await model.deleteAddress(address.id)
                                dismiss()
                            }
                        }
                        .foregroundStyle(Style.destructive)
                        .accessibilityIdentifier("autoFill.deleteAddress")
                    }
                }
            }
            .paperRows()
        }
        .paperSheet()
        .scrollDismissesKeyboard(.interactively)
        .sheetTitle(isNew ? "Add Address" : "Address", leading: { EditorBack() }, trailing: {
            Button("Save") { save() }
                .buttonStyle(SheetHeaderButtonStyle(font: .headline, alignment: .trailing))
                .disabled(edited.isEmpty)
                .accessibilityIdentifier("autoFill.save")
        })
        .onAppear {
            country = address.country.isEmpty ? "" : AutoFillCountry.name(address.country)
            if isNew, address.givenName.isEmpty { focus = .givenName }
        }
    }

    private var edited: AutoFillAddress {
        var out = address
        out.country = AutoFillCountry.code(country)
        return out
    }

    @State private var problem: String?

    private func save() {
        let address = edited
        Task {
            if await model.save(address) { dismiss() } else { problem = model.errorMessage }
        }
    }

    private func field(
        _ title: String, _ path: WritableKeyPath<AutoFillAddress, String>, _ which: Field, content: UITextContentType,
        keyboard: UIKeyboardType = .default, capitals: TextInputAutocapitalization = .words
    ) -> some View {
        NamedField(title, isEmpty: address[keyPath: path].isEmpty) {
            addressField(title, path, which, content: content, keyboard: keyboard, capitals: capitals)
        }
    }

    private func addressField(
        _ title: String, _ path: WritableKeyPath<AutoFillAddress, String>, _ which: Field, content: UITextContentType,
        keyboard: UIKeyboardType, capitals: TextInputAutocapitalization
    ) -> some View {
        TextField(title, text: Binding(get: { address[keyPath: path] }, set: { address[keyPath: path] = $0 }), prompt: fieldPrompt(title))
            .textContentType(content)
            .keyboardType(keyboard)
            .textInputAutocapitalization(capitals)
            .autocorrectionDisabled()
            .focused($focus, equals: which)
            // Next moves on; the last field's Done saves (docs/ui-reference.md, "The Return key").
            .submitLabel(which == .email ? .done : .next)
            .onSubmit {
                if which == .email {
                    if !edited.isEmpty { save() }
                } else {
                    focus = Field(rawValue: which.rawValue + 1)
                }
            }
            .accessibilityIdentifier("autoFill.field.\(which)")
    }
}

/// One card: number, expiry and the name on it. Never a security code: there is no field for it.
/// A saved card shows here only after the Keychain released it.
struct AutoFillCardEditor: View {
    @Bindable var model: AutoFillSettingsModel
    /// Nil for a new card.
    let card: PaymentCard?
    /// Opens with the camera up (the suggestion bar's Scan Card).
    var startsScanning = false
    /// Runs with the saved card (the bar's Add Card fills it at once).
    var onSaved: ((PaymentCard) -> Void)?
    /// The editor is a sheet's only screen: its way out is Cancel, not Back.
    var isSheetRoot = false
    @Environment(\.dismiss) private var dismiss
    @State private var number = ""
    @State private var expiry = ""
    @State private var name = ""
    @State private var isScanning = false
    @State private var didAppear = false
    /// The app is not in front: the card is not drawn, so the app switcher's picture has none.
    @State private var isCovered = false
    @FocusState private var focus: Field?

    enum Field { case number, expiry, name }

    var body: some View {
        List {
            Group {
                if card == nil, CardScannerView.isSupported {
                    Section {
                        Button {
                            focus = nil
                            isScanning = true
                        } label: {
                            Label(AutoFillRules.scanCardTitle, systemImage: Glyph.scanCard.rawValue)
                                .foregroundStyle(Style.accent)
                        }
                        .accessibilityIdentifier("autoFill.scanCard")
                    }
                }
                Section {
                    NamedField("Card Number", isEmpty: number.isEmpty) {
                        // Vertical: at the accessibility sizes the number wraps instead of scrolling
                        // its last digits out of view. The number pad has no Return to add a line.
                        TextField("Card Number", text: shaped($number, by: Self.shapedNumber), prompt: fieldPrompt("Card Number"), axis: .vertical)
                            .textContentType(.creditCardNumber)
                            .keyboardType(.numberPad)
                            .focused($focus, equals: .number)
                            .accessibilityIdentifier("autoFill.field.number")
                    }
                    NamedField("Expires", isEmpty: expiry.isEmpty) {
                        TextField("Expires MM/YY", text: shaped($expiry, by: Self.shapedExpiry), prompt: fieldPrompt("Expires MM/YY"))
                            .textContentType(.creditCardExpiration)
                            .keyboardType(.numberPad)
                            .focused($focus, equals: .expiry)
                            .accessibilityIdentifier("autoFill.field.expiry")
                    }
                    NamedField("Name on Card", isEmpty: name.isEmpty) {
                        TextField("Name on Card", text: $name, prompt: fieldPrompt("Name on Card"))
                            .textContentType(.creditCardName)
                            .textInputAutocapitalization(.words)
                            .autocorrectionDisabled()
                            .focused($focus, equals: .name)
                            .submitLabel(.done)
                            .onSubmit { if edited != nil { save() } }
                            .accessibilityIdentifier("autoFill.field.name")
                    }
                } footer: {
                    // Only what is wrong with what was typed, or a failed save.
                    if let problem { SettingsFooter(problem) }
                }
                if let card {
                    Section {
                        Button("Delete Card", role: .destructive) {
                            Task {
                                await model.deleteCard(card.id)
                                dismiss()
                            }
                        }
                        .foregroundStyle(Style.destructive)
                        .accessibilityIdentifier("autoFill.deleteCard")
                    }
                }
            }
            .paperRows()
        }
        .opacity(isCovered ? 0 : 1)
        .paperSheet()
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in isCovered = true }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in isCovered = false }
        .scrollDismissesKeyboard(.interactively)
        .sheetTitle(card == nil ? AutoFillRules.addCardTitle : "Card", leading: { EditorBack(isSheetRoot: isSheetRoot) }, trailing: {
            Button("Save") { save() }
                .buttonStyle(SheetHeaderButtonStyle(font: .headline, alignment: .trailing))
                .disabled(edited == nil)
                .accessibilityIdentifier("autoFill.save")
        })
        .fullScreenCover(isPresented: $isScanning) {
            CardScannerScreen { reading in
                isScanning = false
                guard let reading else { return }
                number = CardNumber.grouped(reading.number)
                if let month = reading.expiryMonth, let year = reading.expiryYear {
                    expiry = String(format: "%02d/%02d", month, year % 100)
                }
                // What the camera can't read reliably is asked for next.
                focus = expiry.isEmpty ? .expiry : .name
            }
        }
        .onAppear {
            guard !didAppear else { return }
            didAppear = true
            if let card {
                number = CardNumber.grouped(card.number)
                expiry = String(format: "%02d/%02d", card.expiryMonth, card.expiryYear % 100)
                name = card.holderName
            } else if startsScanning, CardScannerView.isSupported {
                isScanning = true
            } else {
                focus = .number
            }
        }
    }

    /// The card as typed, once it is one a bank could have issued.
    private var edited: PaymentCard? {
        guard let date = CardNumber.expiry(from: expiry) else { return nil }
        let card = PaymentCard(
            id: card?.id ?? UUID(), number: number, expiryMonth: date.month, expiryYear: date.year,
            holderName: name.trimmingCharacters(in: .whitespaces)
        )
        return card.isValid ? card : nil
    }

    /// One line under the fields while what is typed can't be a card, said only once the field
    /// is complete enough to judge (never while the user is still typing the number).
    private var problem: String? {
        let digits = number.filter(\.isNumber)
        if digits.count >= 15, focus != .number, !CardNumber.isValid(digits) { return "Check the card number." }
        if expiry.count >= 5, CardNumber.expiry(from: expiry) == nil { return "Check the expiry date." }
        return model.errorMessage
    }

    private func save() {
        guard let card = edited else { return }
        Task {
            guard await model.save(card) else { return }
            onSaved?(card)
            dismiss()
        }
    }

    /// The field's text, shaped as it is set: the text a key leaves is shaped in the same turn.
    /// Shaping in `onChange` came a view update later and, when the next key came first, wrote the
    /// older text back over it (AutoFillTests saw "03/9" for "03/29" on a loaded test Mac,
    /// 2026-12-10). The shape is a function of the text alone, so a key that lands before the last
    /// shaping is drawn ("3" typed, "03" not drawn yet, "2" typed: the field says "32") still goes
    /// where it was typed.
    private func shaped(_ text: Binding<String>, by shape: @escaping (String) -> String) -> Binding<String> {
        Binding(get: { text.wrappedValue }, set: { text.wrappedValue = shape($0) })
    }

    /// "4242424242424242" becomes "4242 4242 4242 4242" as it is typed, at most 19 digits.
    nonisolated static func shapedNumber(_ text: String) -> String {
        CardNumber.grouped(String(text.filter(\.isNumber).prefix(19)))
    }

    /// MM/YY from whatever the field holds. Typed, "0329" and "329" become "03/29" (a first digit
    /// over 1 can only be a one-digit month) and the slash comes with the year's first digit, so
    /// Delete never has to step over it. A separator, typed or pasted, splits month from year:
    /// "3/2029" and "2029-03" are "03/29", and "/29" (the month deleted) keeps its year.
    nonisolated static func shapedExpiry(_ text: String) -> String {
        let month = { (digits: Substring) -> Substring in
            digits.count == 1 && digits > "1" ? Substring("0" + digits) : digits.prefix(2)
        }
        if let split = text.firstIndex(where: { !$0.isNumber }) {
            let before = text[..<split].filter(\.isNumber)
            let after = text[text.index(after: split)...].filter(\.isNumber)
            // The year first: "2029-03".
            if before.count == 4, (1...2).contains(after.count) {
                return String(month(Substring(after)) + "/" + before.suffix(2))
            }
            // A four-digit year is a whole one only when it starts with 20; otherwise its first
            // two digits are the year and the rest a key too many ("03/295" stays "03/29").
            let year = after.count >= 4 && after.hasPrefix("20") ? after.prefix(4).suffix(2) : after.prefix(2)
            let shapedMonth = month(Substring(before))
            return year.isEmpty ? String(shapedMonth) : String(shapedMonth + "/" + year)
        }
        var digits = Substring(text)
        if let first = digits.first, first > "1" { digits = "0" + digits }
        digits = digits.prefix(4)
        return digits.count > 2 ? String(digits.prefix(2) + "/" + digits.dropFirst(2)) : String(digits)
    }
}

/// The editor's way out, in its pinned header: Back on a pushed screen, Cancel where the editor
/// is the sheet's only screen. Either leaves without saving.
private struct EditorBack: View {
    var isSheetRoot = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if isSheetRoot {
            Button("Cancel") { dismiss() }
                .buttonStyle(SheetHeaderButtonStyle(font: .body, alignment: .leading))
                .accessibilityIdentifier("autoFill.cancel")
        } else {
            Button { dismiss() } label: {
                Label("Back", systemImage: Glyph.back.rawValue).labelStyle(.iconOnly)
            }
            .buttonStyle(SheetHeaderButtonStyle(font: .body.weight(.semibold), alignment: .leading))
            .accessibilityIdentifier("BackButton")
        }
    }
}

/// An empty field's name in the sheets' secondary ink: the system's placeholder grey read as a
/// disabled field on paper and on Deep Lagoon (design review, 2026-12-09).
private func fieldPrompt(_ title: String) -> Text {
    Text(title).foregroundStyle(Style.inkSecondary)
}

/// A field whose name stays readable once it holds a value: the placeholder while empty, then
/// the name small above the value, since "Ada" or "Suite 4" alone doesn't say which field it is.
/// VoiceOver already reads the field's own label, so the small name is hidden from it.
struct NamedField<Field: View>: View {
    let title: String
    let isEmpty: Bool
    @ViewBuilder let field: Field
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(_ title: String, isEmpty: Bool, @ViewBuilder field: () -> Field) {
        self.title = title
        self.isEmpty = isEmpty
        self.field = field()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            if !isEmpty {
                Text(title)
                    .font(.footnote)
                    .foregroundStyle(Style.inkSecondary)
                    .accessibilityHidden(true)
                    .transition(.opacity)
            }
            field
        }
        // The name arrives with the first character: content changing size, never under Reduce
        // Motion, where it is there at once.
        .animation(reduceMotion ? nil : Motion.content, value: isEmpty)
    }
}

/// The country as the user reads it, and as Plain keeps it (a two-letter code where it knows one).
enum AutoFillCountry {
    static func name(_ stored: String) -> String { AutoFillAddress.countryName(stored) }
    static func code(_ typed: String) -> String { AutoFillAddress.countryCode(typed) }
}

/// The sheet the suggestion bar's Add Card opens: the card editor alone, with Cancel.
public struct AutoFillAddCardSheet: View {
    @Bindable var model: AutoFillSettingsModel
    let startsScanning: Bool
    let onSaved: (PaymentCard) -> Void

    public init(model: AutoFillSettingsModel, startsScanning: Bool, onSaved: @escaping (PaymentCard) -> Void) {
        self.model = model
        self.startsScanning = startsScanning
        self.onSaved = onSaved
    }

    /// The device has a camera that reads text (never the simulator): the bar's suggestion says
    /// Scan Card and the sheet opens with the camera up.
    public static var canScan: Bool { CardScannerView.isSupported }

    public var body: some View {
        NavigationStack {
            AutoFillCardEditor(model: model, card: nil, startsScanning: startsScanning, onSaved: onSaved, isSheetRoot: true)
        }
        .tint(Style.accent)
    }
}
#endif
