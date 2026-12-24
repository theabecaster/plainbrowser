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
        .paperList()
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
    /// Settings' symbol column (`GlyphRow`); it grows with the text.
    @ScaledMetric(relativeTo: .body) private var glyphColumn: CGFloat = 28

    var body: some View {
        HStack(spacing: Spacing.m) {
            Image(systemName: glyph.rawValue)
                .foregroundStyle(Style.accent)
                .frame(width: glyphColumn)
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
                        // The system's own chevron color (Add Card, under it): the row's tint
                        // made it darker.
                        .foregroundStyle(Color(uiColor: .tertiaryLabel))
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
                    field(String(localized: "First Name"), \.givenName, .givenName, content: .givenName)
                    field(String(localized: "Last Name"), \.familyName, .familyName, content: .familyName)
                    field(String(localized: "Company"), \.organization, .organization, content: .organizationName)
                }
                Section {
                    field(String(localized: "Street"), \.line1, .line1, content: .streetAddressLine1)
                    field(String(localized: "Apartment, Suite"), \.line2, .line2, content: .streetAddressLine2)
                    field(String(localized: "City"), \.city, .city, content: .addressCity)
                    field(String(localized: "State", comment: "An address field: the state or province"), \.state, .state, content: .addressState)
                    field(String(localized: "ZIP", comment: "An address field: the postal code"), \.postalCode, .postalCode, content: .postalCode, capitals: .characters)
                    NamedField(String(localized: "Country"), isEmpty: country.isEmpty) {
                        TextField("Country", text: $country, prompt: fieldPrompt(String(localized: "Country")))
                            .textContentType(.countryName)
                            .focused($focus, equals: .country)
                            .submitLabel(.next)
                            .onSubmit { focus = .phone }
                            .accessibilityIdentifier("autoFill.field.country")
                    }
                }
                Section {
                    field(String(localized: "Phone"), \.phone, .phone, content: .telephoneNumber, keyboard: .phonePad)
                    field(String(localized: "Email"), \.email, .email, content: .emailAddress, keyboard: .emailAddress, capitals: .never)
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
        .paperList()
        .scrollDismissesKeyboard(.interactively)
        .sheetTitle(isNew ? String(localized: "Add Address") : String(localized: "Address"), leading: { EditorBack() }, trailing: {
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
    /// A new card's id, made once: every read of `edited` is the same card, so a second Save
    /// replaces it instead of adding another (bug audit W11).
    @State private var draftID = UUID()
    /// The app is not in front: the card is not drawn, so the app switcher's picture has none.
    @State private var isCovered = false
    /// The name's focus (a SwiftUI field).
    @FocusState private var focus: Field?
    /// The number's or the expiry's focus (UIKit fields, `CardTextField`).
    @State private var cardFocus: Field?

    enum Field { case number, expiry, name }

    var body: some View {
        List {
            Group {
                if card == nil, CardScannerView.isSupported {
                    Section {
                        Button {
                            focus = nil
                            cardFocus = nil
                            isScanning = true
                        } label: {
                            Label(AutoFillRules.scanCardTitle, systemImage: Glyph.scanCard.rawValue)
                                .foregroundStyle(Style.accent)
                        }
                        .accessibilityIdentifier("autoFill.scanCard")
                    }
                }
                Section {
                    NamedField(String(localized: "Card Number"), isEmpty: number.isEmpty) {
                        // Wraps: at the accessibility sizes the number's last digits stay in view.
                        CardTextField(title: String(localized: "Card Number"), kind: .number, text: $number, isFocused: cardFocus == .number) {
                            moveCardFocus(.number, took: $0)
                        }
                    }
                    NamedField(String(localized: "Expires"), isEmpty: expiry.isEmpty) {
                        CardTextField(title: String(localized: "Expires MM/YY"), kind: .expiry, text: $expiry, isFocused: cardFocus == .expiry) {
                            moveCardFocus(.expiry, took: $0)
                        }
                    }
                    NamedField(String(localized: "Name on Card"), isEmpty: name.isEmpty) {
                        TextField("Name on Card", text: $name, prompt: fieldPrompt(String(localized: "Name on Card")))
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
        .paperList()
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in isCovered = true }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in isCovered = false }
        .scrollDismissesKeyboard(.interactively)
        .sheetTitle(card == nil ? AutoFillRules.addCardTitle : String(localized: "Card"), leading: { EditorBack(isSheetRoot: isSheetRoot) }, trailing: {
            Button("Save") { save() }
                .buttonStyle(SheetHeaderButtonStyle(font: .headline, alignment: .trailing))
                .disabled(edited == nil || model.isSaving)
                .accessibilityIdentifier("autoFill.save")
        })
        .fullScreenCover(isPresented: $isScanning) {
            CardScannerScreen { reading in
                isScanning = false
                guard let reading else { return }
                (number, expiry) = Self.scanned(
                    number: reading.number, month: reading.expiryMonth, year: reading.expiryYear,
                    over: (number, expiry)
                )
                // What the camera can't read reliably is asked for next.
                if expiry.isEmpty { cardFocus = .expiry } else { focus = .name }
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
                cardFocus = .number
            }
        }
    }

    /// The card as typed, once it is one a bank could have issued.
    private var edited: PaymentCard? {
        guard let date = CardNumber.expiry(from: expiry) else { return nil }
        let card = PaymentCard(
            id: card?.id ?? draftID, number: number, expiryMonth: date.month, expiryYear: date.year,
            holderName: name.trimmingCharacters(in: .whitespaces)
        )
        return card.isValid ? card : nil
    }

    /// One line under the fields while what is typed can't be a card, said only once the field
    /// is complete enough to judge (never while the user is still typing the number).
    private var problem: String? {
        let digits = number.filter(\.isNumber)
        if digits.count >= 15, cardFocus != .number, !CardNumber.isValid(digits) { return String(localized: "Check the card number.") }
        if expiry.count >= 5, CardNumber.expiry(from: expiry) == nil { return String(localized: "Check the expiry date.") }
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

    /// The number and expiry after a scan. A scan that read no expiry keeps the one typed only
    /// for the same card: another card never takes the last one's date (bug audit W11).
    static func scanned(
        number scannedNumber: String, month: Int?, year: Int?, over current: (number: String, expiry: String)
    ) -> (number: String, expiry: String) {
        let number = CardNumber.grouped(scannedNumber)
        if let month, let year { return (number, String(format: "%02d/%02d", month, year % 100)) }
        let sameCard = current.number.filter(\.isNumber) == scannedNumber.filter(\.isNumber)
        return (number, sameCard ? current.expiry : "")
    }

    /// A card field took or left the keyboard: the editor's focus follows it.
    private func moveCardFocus(_ field: Field, took: Bool) {
        if took { cardFocus = field } else if cardFocus == field { cardFocus = nil }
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
