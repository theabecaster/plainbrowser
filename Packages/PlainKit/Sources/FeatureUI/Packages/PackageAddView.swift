#if os(iOS)
import BrowserCore
import DesignSystem
import PerfSignposts
import Storage
import SwiftUI
import UIKit

/// Add Package (packages-polish, owner 2026-12-19): a code saved by hand, never sent in a chat.
/// Type or paste the code; Plain reads it with the rules a chat uses (`PackageCodes.typed`, off
/// the main thread) and names its carrier under it; name it; Save. A code none of the rules know
/// is saved with no carrier, and Track searches it. A code saved already says so, and a tap opens
/// it. The clipboard's Paste is the system's own button, shown only when Apple's detector sees a
/// tracking number or a number there (patterns only, never the text), so iOS shows no paste alert.
struct PackageAddView: View {
    @Bindable var model: PackagesModel
    /// A page's code (the pill's package glyph): filled in with its carrier, the name focused,
    /// the page kept as its source.
    let seed: PackageAddSeed?
    /// Saved from a page: the whole sheet closes (the page's glyph fills) instead of going back.
    let onSaved: (() -> Void)?
    /// A code saved already, tapped: its detail in place of this screen.
    let showPackage: (String) -> Void
    @State private var entered: String
    @State private var name = ""
    /// What Plain read in `entered`, for that text (nil while it reads, or for nothing typed).
    @State private var read: (text: String, code: PackageCode?)?
    @State private var offersPaste = false
    @State private var saving = false
    @FocusState private var focus: Field?
    @Environment(\.dismiss) private var dismiss

    private enum Field { case code, name }

    init(model: PackagesModel, seed: PackageAddSeed? = nil, onSaved: (() -> Void)? = nil, showPackage: @escaping (String) -> Void) {
        self.model = model
        self.seed = seed
        self.onSaved = onSaved
        self.showPackage = showPackage
        // The page's code as the carrier's page has it, read already: its carrier is the page's.
        let text = seed?.code.key ?? ""
        _entered = State(initialValue: text)
        _read = State(initialValue: seed.map { (text, $0.code) })
    }

    /// The code read from what is typed now; nil while it is read again or when it is no code.
    private var code: PackageCode? {
        guard let read, read.text == entered else { return nil }
        return read.code
    }

    private var trimmed: String { entered.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var saved: SavedPackage? { code.flatMap { model.package(forKey: $0.key) } }
    private var canSave: Bool { code != nil && saved == nil && !saving }

    var body: some View {
        List {
            Section {
                HStack(spacing: Spacing.s) {
                    TextField(PackagesWording.trackingCode, text: $entered, prompt: Text(PackagesWording.trackingCode).foregroundStyle(Style.inkSecondary))
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .keyboardType(.asciiCapable)
                        // iOS offers codes from Mail and Messages above the keyboard.
                        .textContentType(.shipmentTrackingNumber)
                        .submitLabel(.next)
                        .focused($focus, equals: .code)
                        .onSubmit { focus = .name }
                        .accessibilityIdentifier("packages.add.code")
                    if offersPaste, trimmed.isEmpty {
                        PasteButton(payloadType: String.self) { strings in
                            guard let text = strings.first else { return }
                            Signposts.signposter.emitEvent(Signposts.packageAddPaste)
                            Task { @MainActor in await paste(text) }
                        }
                        .labelStyle(.titleAndIcon)
                        .buttonBorderShape(.capsule)
                        .tint(Style.accent)
                        .fixedSize()
                        .accessibilityIdentifier("packages.add.paste")
                    }
                }
                if !trimmed.isEmpty, let read, read.text == entered {
                    status(read.code)
                }
            }
            Section {
                TextField(PackagesWording.name, text: $name, prompt: Text(namePrompt).foregroundStyle(Style.inkSecondary))
                    .textInputAutocapitalization(.sentences)
                    .submitLabel(.done)
                    .focused($focus, equals: .name)
                    .onSubmit(save)
                    .accessibilityIdentifier("packages.add.name")
            }
        }
        .paperRows()
        .paperSheet()
        .scrollDismissesKeyboard(.interactively)
        .animation(.snappy(duration: 0.2), value: read?.code?.key)
        .sheetTitle(PackagesWording.addPackage, leading: { SheetBack() }, trailing: {
            Button(PackagesWording.save, action: save)
                .buttonStyle(SheetHeaderButtonStyle(font: .headline, alignment: .trailing))
                .disabled(!canSave)
                .accessibilityIdentifier("packages.add.save")
        })
        // Read off the main thread as the field changes; only the newest answer counts.
        .task(id: entered) {
            let text = entered
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                read = nil
                return
            }
            // The page's code (typed away and back too): its carrier stays the page's.
            if let seed, PackageCodes.key(text) == seed.code.key {
                read = (text, seed.code)
                return
            }
            let code = await Self.recognize(text)
            guard !Task.isCancelled, text == entered else { return }
            read = (text, code)
        }
        .task { await lookAtClipboard() }
        .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification, object: UIPasteboard.pasted)) { _ in
            Task { await lookAtClipboard() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            Task { await lookAtClipboard() }
        }
        // The keyboard comes up once the screen has arrived, never during the push: rising
        // mid-push drops frames, and left XCUITest waiting on animations already ended (2026-12-19).
        // From a page the code is filled in, so the name is the field to type.
        .onArrival { focus = seed == nil ? .code : .name }
    }

    /// The line under the code: its carrier, "Carrier unknown", "Not a tracking number", or the
    /// package it is saved as already (a tap opens it).
    @ViewBuilder
    private func status(_ code: PackageCode?) -> some View {
        if let code, let saved = model.package(forKey: code.key) {
            Button {
                showPackage(saved.key)
            } label: {
                Label(PackagesWording.savedAs(saved.name), systemImage: "shippingbox.fill")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Style.accent)
            }
            .accessibilityIdentifier("packages.add.saved")
        } else if let code, code.carrier == .other {
            Label(PackagesWording.carrierUnknown, systemImage: "questionmark.circle")
                .font(.footnote)
                .foregroundStyle(Style.inkSecondary)
                .accessibilityIdentifier("packages.add.carrier")
        } else if let code {
            Label(code.carrier.name, systemImage: "checkmark.circle.fill")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Style.ink)
                .symbolRenderingMode(.multicolor)
                .accessibilityIdentifier("packages.add.carrier")
        } else {
            Label(PackagesWording.notACode, systemImage: "exclamationmark.circle")
                .font(.footnote)
                .foregroundStyle(Style.inkSecondary)
                .accessibilityIdentifier("packages.add.notACode")
        }
    }

    /// The name's prompt: what an empty name saves as ("UPS package"), or "Name" with no carrier.
    private var namePrompt: String {
        guard let code, code.carrier != .other else { return PackagesWording.name }
        return PackagesWording.suggestion(carrier: code.carrier, from: nil)
    }

    private func save() {
        guard canSave, let code else { return }
        saving = true
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // An empty name saves as its prompt said: "UPS package", or "Package" with no carrier.
        let chosen = !typed.isEmpty ? typed : code.carrier == .other ? code.carrier.name : namePrompt
        Signposts.signposter.emitEvent(Signposts.packageAddSave, "\(code.carrier.rawValue, privacy: .public)")
        Task {
            // The page is the source of its own code only, never of another one typed over it.
            let fromPage = seed.flatMap { $0.code.key == code.key ? $0 : nil }
            let stored = await model.save(code, name: chosen, sourceURL: fromPage?.sourceURL, sourceTitle: fromPage?.sourceTitle)
            saving = false
            guard stored != nil else { return }
            // The glyph a strip fills with says "saved" in the chat; here the list's new row and
            // the success tap say it (Haptic's table: a save that landed). From a page, the
            // sheet closes onto the page, whose glyph has filled.
            Haptic.success.play()
            if let onSaved { onSaved() } else { dismiss() }
        }
    }

    /// The system Paste button's text: the code in it fills the field (a pasted message's other
    /// words stay out), else what was pasted, which then reads "Not a tracking number".
    private func paste(_ text: String) async {
        let before = entered
        let code = await Self.recognize(text)
        // Typed over while it was read: the typing wins.
        guard entered == before else { return }
        let shown = code?.written ?? text.trimmingCharacters(in: .whitespacesAndNewlines)
        entered = shown
        read = (shown, code)
        focus = code == nil ? .code : .name
    }

    /// Whether the clipboard holds what looks like a code, by Apple's detector's patterns only:
    /// no text is read, so iOS shows no paste alert. An isolated test run never looks (and the
    /// field's own Paste still works): its private board is made on each look, which posts a
    /// change, which would look again.
    private func lookAtClipboard() async {
        guard !TestIsolation.isActive else {
            offersPaste = false
            return
        }
        let board = UIPasteboard.pasted
        let change = board.changeCount
        guard board.hasStrings else {
            offersPaste = false
            return
        }
        // A number too: Apple's tracking detector knows few carriers outside the US, and a
        // number that is no code reads "Not a tracking number" once pasted.
        let found = try? await board.detectedPatterns(for: [\.shipmentTrackingNumbers, \.number])
        // The clipboard changed while it was looked at: the later look decides.
        guard board.changeCount == change else { return }
        offersPaste = !(found?.isEmpty ?? true)
    }

    @concurrent
    nonisolated private static func recognize(_ text: String) async -> PackageCode? {
        let interval = Signposts.signposter.beginInterval(Signposts.packageAddRecognize)
        defer { Signposts.signposter.endInterval(Signposts.packageAddRecognize, interval) }
        return PackageCodes.typed(text)
    }
}
#endif
