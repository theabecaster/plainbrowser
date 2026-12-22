#if os(iOS)
import BrowserCore
import DesignSystem
import SwiftUI

/// The Settings sheet: its rows (docs/ui-reference.md, "Settings"), each showing its value, and
/// one Done button.
///
/// Present it in a sheet. `onDone` runs when Done is tapped; without it the view dismisses itself.
public struct SettingsView: View {
    @Bindable private var model: SettingsModel
    private let onDone: (() -> Void)?
    @State private var confirmingClear = false
    /// The Home Screen icon. Read from the system, not stored: the system owns it.
    @State private var appIcon = AppIcons.current
    /// The App Icon row shows only where the icon can change (`AppIconSupport`).
    private let showsAppIcon: Bool
    /// The window's profile's Privacy Report; nil leaves its row out.
    @State private var privacyReport: PrivacyReportModel?
    /// The window's import (docs/research/import.md); nil until its profile's data is open.
    private let importModel: ImportModel?
    /// Saved addresses and cards; nil leaves the AutoFill row out.
    private let autoFill: AutoFillSettingsModel?
    /// The account behind Messages, for the first row; nil (no Messages here) leaves it out.
    private let passport: SettingsPassport?
    /// Plain can be the default browser and is not known to be it (`DefaultBrowserPrompts`).
    @State private var offersDefaultBrowser = DefaultBrowserPrompts.showsSettingsRow()
    /// This window is the active one (`readsSceneFront`).
    @State private var isFront = false
    /// A Plain Team card's mark: the row it names scrolls into view and pulses once.
    private let mark: PlaceMarkRequest?

    /// - Parameter showsAppIcon: whether the icon can change here; the system's answer unless a
    ///   caller (a preview, a test) says otherwise.
    ///   - privacyReport: the window's profile's last 30 days, for the Privacy Report row.
    ///   - passport: the account and the way to the Passport, for the first row.
    ///   - mark: a Plain Team card's mark, by the place's id (`HelpPlace.id`).
    public init(
        model: SettingsModel, importModel: ImportModel? = nil, showsAppIcon: Bool = AppIcons.isSupported,
        privacyReport: (any PrivacyReportStoring)? = nil, autoFill: AutoFillSettingsModel? = nil,
        passport: SettingsPassport? = nil, mark: PlaceMarkRequest? = nil, onDone: (() -> Void)? = nil
    ) {
        self.model = model
        self.mark = mark
        self.autoFill = autoFill
        self.importModel = importModel
        self.showsAppIcon = showsAppIcon
        self.passport = passport
        self.onDone = onDone
        _privacyReport = State(initialValue: privacyReport.map(PrivacyReportModel.init(store:)))
    }

    // One card per kind of thing, in the order people need them (docs/ui-reference.md,
    // "Settings"): who you are, how you browse, how Plain looks, what Plain keeps for you, the
    // app itself, then the one destructive button, alone at the end.
    public var body: some View {
        NavigationStack {
            List {
                Group {
                    if let passport {
                        Section { SettingsPassportRow(passport: passport) }.paperRows()
                    }
                    browsingSection
                    lookSection
                    dataSection
                    Section {
                        NavigationLink {
                            AboutView(info: model.about)
                        } label: {
                            ValueLabel(String(localized: "About"), value: model.about.version, glyph: "info.circle")
                        }
                        .accessibilityIdentifier("settings.about")
                        .placeMarkRow("settings.about")
                    }
                    clearSection
                }
                // Every other row has its paper from `placeMarkRow`.
            }
            .placeMarkScrolling(mark)
            .paperList()
            .sheetTitle(String(localized: "Settings"), onDone: onDone)
            .alert(model.errorMessage ?? "", isPresented: Binding(
                get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            }
        }
        .tint(Style.accent)
        .task { await model.load() }
        .task { await privacyReport?.load() }
        .task { await autoFill?.load() }
        // Back from the system's Settings, which an iPad can show beside Plain (the browser asks only
        // on a return to the foreground). Only this window's return: another one's says nothing of
        // a choice still being made. As the default browser, the row leaves.
        .readsSceneFront($isFront)
        .onChange(of: isFront) { _, front in
            if front, offersDefaultBrowser { Task { await DefaultBrowserPrompts.refreshStatusIfDue() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: DefaultBrowserPrompts.changed)) { _ in
            withAnimation(Motion.orCrossfade(Motion.content)) { offersDefaultBrowser = DefaultBrowserPrompts.showsSettingsRow() }
        }
        // Clear History and Data empties the report too.
        .onChange(of: model.isClearing) { _, clearing in
            if !clearing { Task { await privacyReport?.load() } }
        }
    }

    /// How you browse: where a search goes and what happens to tabs. Tab Layout last, only where
    /// a tab list fits.
    private var browsingSection: some View {
        Section {
            // A door to the system's Settings, where the choice is made; Plain stores nothing.
            if offersDefaultBrowser {
                Button { DefaultBrowserPrompts.openSettings() } label: {
                    SettingsLabel(DefaultBrowserPrompts.cardButtonTitle, glyph: Glyph.open.rawValue)
                }
                .accessibilityIdentifier("settings.defaultBrowser")
                .placeMarkRow("settings.defaultBrowser")
            }

            NavigationLink {
                SearchEngineView(model: model)
            } label: {
                ValueLabel(String(localized: "Search Engine"), value: model.isLoaded ? model.settings.searchEngine.name : "", glyph: Glyph.search.rawValue)
            }
            .disabled(!model.isLoaded)
            .accessibilityIdentifier("settings.searchEngine")
            .placeMarkRow("settings.searchEngine")

            GlyphRow(glyph: "archivebox") {
                Picker(selection: Binding(
                    get: { model.settings.archiveAfter }, set: { model.setArchiveAfter($0) }
                )) {
                    ForEach(ArchiveAfter.allCases, id: \.self) { Text($0.title).tag($0) }
                } label: {
                    Text(String(localized: "Archive Tabs")).foregroundStyle(Style.ink)
                }
                .pickerStyle(.menu)
                .disabled(!model.isLoaded)
                .accessibilityIdentifier("settings.archiveTabs")
            }
            .placeMarkRow("settings.archiveTabs")

            // Only where a tab list fits: on a screen too narrow for one the row is left out,
            // never dimmed with a line saying why (docs/state-rules.md).
            if model.isTabLayoutAvailable {
                GlyphRow(glyph: "sidebar.left") {
                    Picker(selection: Binding(
                        get: { model.settings.tabLayout }, set: { model.setTabLayout($0) }
                    )) {
                        ForEach(TabLayout.allCases, id: \.self) { Text($0.title).tag($0) }
                    } label: {
                        Text(String(localized: "Tab Layout")).foregroundStyle(Style.ink)
                    }
                    .pickerStyle(.menu)
                    .disabled(!model.isLoaded)
                    .accessibilityIdentifier("settings.tabLayout")
                }
                .placeMarkRow("settings.tabLayout")
            }
        }
    }

    /// How Plain and the pages in it look. Appearance is Plain's own colors; Page Appearance,
    /// right under it with its own name, is websites' (docs/decisions.md, "Page appearance").
    private var lookSection: some View {
        Section {
            GlyphRow(glyph: "paintpalette") {
                Picker(selection: Binding(
                    get: { model.settings.appearance }, set: { model.setAppearance($0) }
                )) {
                    ForEach(Appearance.allCases, id: \.self) { Text($0.title).tag($0) }
                } label: {
                    Text(String(localized: "Appearance")).foregroundStyle(Style.ink)
                }
                .pickerStyle(.menu)
                .disabled(!model.isLoaded)
                .accessibilityIdentifier("settings.appearance")
            }
            .placeMarkRow("settings.appearance")

            // The Page Appearance suggestion's own symbol.
            GlyphRow(glyph: "circle.lefthalf.filled") {
                Picker(selection: Binding(
                    get: { model.settings.pageAppearance ?? .off }, set: { model.setPageAppearance($0) }
                )) {
                    ForEach(PageAppearance.allCases, id: \.self) { Text($0.settingsTitle).tag($0) }
                } label: {
                    Text(String(localized: "Page Appearance")).foregroundStyle(Style.ink)
                }
                .pickerStyle(.menu)
                .disabled(!model.isLoaded)
                .accessibilityIdentifier("settings.pageAppearance")
            }
            .placeMarkRow("settings.pageAppearance")

            if showsAppIcon {
                NavigationLink {
                    AppIconView(current: $appIcon)
                } label: {
                    ValueLabel(String(localized: "App Icon"), value: appIcon.title, glyph: "apps.iphone")
                }
                .accessibilityIdentifier("settingsAppIcon")
                .placeMarkRow("settings.appIcon")
            }
        }
    }

    /// What Plain keeps for you: what it fills forms with, what blocking did, and what came in
    /// from another browser.
    @ViewBuilder private var dataSection: some View {
        Section {
            // Its value says what is saved.
            if let autoFill {
                NavigationLink {
                    AutoFillSettingsView(model: autoFill)
                } label: {
                    ValueLabel(AutoFillRules.settingsTitle, value: autoFill.summary, glyph: "rectangle.and.pencil.and.ellipsis")
                }
                .accessibilityIdentifier("settings.autoFill")
                .placeMarkRow("settings.autofill")
            }

            if let privacyReport {
                NavigationLink {
                    PrivacyReportView(model: privacyReport)
                } label: {
                    ValueLabel(
                        String(localized: "Privacy Report"), value: privacyReport.summary.map { Wording.trackers($0.trackerCount) } ?? "",
                        glyph: Glyph.contentBlocking.rawValue
                    )
                }
                .accessibilityIdentifier("settings.privacyReport")
                .placeMarkRow("settings.privacyReport")
            }

            NavigationLink {
                if let importModel { ImportView(model: importModel) }
            } label: {
                SettingsLabel(String(localized: "Import from Another Browser"), glyph: "square.and.arrow.down")
            }
            .disabled(importModel == nil)
            .accessibilityIdentifier("settings.import")
            .placeMarkRow("settings.import")
        }
    }

    /// The one destructive button, alone in the last card.
    private var clearSection: some View {
        Section {
            Button(role: .destructive) {
                confirmingClear = true
            } label: {
                HStack {
                    // Its own red: the sheet's ink would otherwise override the role's color.
                    Text("Clear History and Data").foregroundStyle(Color(uiColor: .systemRed))
                    Spacer()
                    if model.isClearing { ProgressView() }
                }
            }
            .disabled(model.isClearing)
            .accessibilityIdentifier("settings.clear")
            .placeMarkRow("settings.clearHistory")
            .confirmationDialog(Wording.clearConfirmTitle, isPresented: $confirmingClear, titleVisibility: .visible) {
                Button("Clear History and Data", role: .destructive) {
                    Task { await model.clearHistoryAndData() }
                }
            } message: {
                Text(CloudSyncStatus.isOn
                    ? Wording.clearConfirmMessage + " " + CloudSyncStatus.clearsOtherDevices
                    : Wording.clearConfirmMessage)
            }
        }
    }
}

/// Settings > Search Engine: the catalog, the custom engine when there is one, and the field to
/// set a custom engine.
struct SearchEngineView: View {
    @Bindable var model: SettingsModel
    @FocusState private var fieldFocused: Bool

    var body: some View {
        List {
            Group {
                Section {
                    ForEach(model.engineChoices) { engine in
                        Button {
                            model.selectSearchEngine(engine)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(engine.name).foregroundStyle(.primary)
                                    if engine.isCustom {
                                        Text("Custom").font(.footnote).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                if engine == model.settings.searchEngine {
                                    Image(systemName: "checkmark")
                                        .fontWeight(.semibold)
                                        .foregroundStyle(Style.accent)
                                        .accessibilityLabel("Selected")
                                }
                            }
                            .contentShape(.rect)
                        }
                        .tint(.primary)
                        .accessibilityAddTraits(engine == model.settings.searchEngine ? .isSelected : [])
                    }
                }

                Section {
                    // An example address, not words: shown as is.
                    TextField("https://example.com/search?q=%s" as String, text: $model.customTemplate)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .focused($fieldFocused)
                        .onSubmit { if model.useCustomTemplate() { fieldFocused = false } }
                    let noTemplate = model.customTemplate.trimmingCharacters(in: .whitespaces).isEmpty
                    Button("Use Custom Engine") {
                        if model.useCustomTemplate() { fieldFocused = false }
                    }
                    // An action in the accent: the sheet's ink would otherwise take the button's tint.
                    .foregroundStyle(noTemplate ? Style.inkSecondary : Style.accent)
                    .disabled(noTemplate)
                } header: {
                    Text("Custom")
                } footer: {
                    if let error = model.customError {
                        Text(error).foregroundStyle(.red)
                    } else {
                        Text(Wording.customEngineFooter).foregroundStyle(.secondary)
                    }
                }
            }
            .paperRows()
        }
        .paperList()
        .sheetTitle(String(localized: "Search Engine"))
    }
}

/// A section footer that breaks its lines as plain text does. SwiftUI's `Text` keeps a last
/// word from standing alone by pushing the one before it down too (`NSLineBreakStrategy
/// .pushOut`), so "Tabs you haven't opened in a week move to / the archive." broke a word early,
/// under the picker's value (clarity audit 23). A label with no line-break strategy fills each
/// line. Low-frequency screen: one label per footer.
struct SettingsFooter: UIViewRepresentable {
    let text: String

    init(_ text: String) { self.text = text }

    func makeUIView(context: Context) -> UILabel {
        let label = UILabel()
        label.numberOfLines = 0
        label.lineBreakStrategy = []
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = Palette.inkSecondary
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    func updateUIView(_ label: UILabel, context: Context) {
        if label.text != text { label.text = text }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView label: UILabel, context: Context) -> CGSize? {
        let width = proposal.width ?? label.intrinsicContentSize.width
        let height = label.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return CGSize(width: width, height: ceil(height))
    }
}

#if DEBUG
#Preview("Settings") {
    SettingsView(model: PreviewData.settingsModel())
}
#endif
#endif
