#if os(iOS)
import BrowserImport
import DesignSystem
import SwiftUI

/// Import from Another Browser (docs/research/import.md): pushed from Settings, or a sheet of its
/// own from the start screen, the empty Favorites sheet and the system's import. One screen for
/// the whole flow: choose, see what the file holds, Import, the result. Changes happen in place,
/// so nothing moves under the thumb (docs/ui-reference.md, "State rules").
public struct ImportView: View {
    @Bindable private var model: ImportModel
    /// A sheet of its own (Done in the header) rather than a screen pushed in Settings (Back).
    private let onDone: (() -> Void)?
    private let isSheet: Bool
    /// The phase and failure on screen. Within one step they follow the model at once; a change of
    /// step (choosing, the summary, the result) waits until the old step's rows have faded out.
    @State private var shownPhase: ImportModel.Phase
    @State private var shownFailure: String?
    @State private var rowsOpacity = 1.0
    /// A step change is under way: later changes wait for it, and its swap shows the latest.
    @State private var swapping = false

    /// - Parameter onDone: given when the screen is a sheet of its own.
    public init(model: ImportModel, isSheet: Bool = false, onDone: (() -> Void)? = nil) {
        self.model = model
        self.isSheet = isSheet
        self.onDone = onDone
        _shownPhase = State(initialValue: model.phase)
        _shownFailure = State(initialValue: model.failure)
    }

    public var body: some View {
        if isSheet {
            NavigationStack { list.sheetTitle(Self.title, onDone: onDone) }
                .tint(Style.accent)
                .lobbyPlace(.importBrowser)
        } else {
            list.sheetTitle(Self.title)
        }
    }

    static let title = String(localized: "Import")

    /// The in-place changes: the progress bar arriving in Import's row, a failure line. The snappy
    /// reflow most changes use; a crossfade under Reduce Motion.
    private var change: Animation {
        Motion.prefersCrossfade ? .easeInOut(duration: Motion.crossfadeDuration) : Motion.reflow
    }

    /// Which step a phase belongs to: a change between steps swaps the rows in sequence.
    private static func step(_ phase: ImportModel.Phase) -> Int {
        switch phase {
        case .idle, .reading: 0
        case .ready, .importing: 1
        case .done: 2
        }
    }

    /// The model moved on: within a step, at once (with `change`); to another step, the rows fade
    /// out (`Motion.stepFadeOut`), swap unseen, and the next step's fade in
    /// (`Motion.suggestionFade`), so the two never read as one doubled page.
    private func follow(phase: ImportModel.Phase, failure: String?) {
        // One swap at a time; it shows whatever the model holds when the old rows are gone.
        guard !swapping else { return }
        guard Self.step(phase) != Self.step(shownPhase) else {
            withAnimation(change) {
                shownPhase = phase
                shownFailure = failure
            }
            return
        }
        let out = Motion.prefersCrossfade ? Motion.crossfadeDuration / 2 : Motion.stepFadeOut
        let fadeIn = Motion.prefersCrossfade ? Motion.crossfadeDuration / 2 : Motion.suggestionFade
        swapping = true
        withAnimation(.easeOut(duration: out)) {
            rowsOpacity = 0
        } completion: {
            swapping = false
            var swap = Transaction()
            swap.disablesAnimations = true
            withTransaction(swap) {
                // The latest the model has, not the one that started the fade.
                shownPhase = model.phase
                shownFailure = model.failure
            }
            withAnimation(.easeIn(duration: fadeIn)) { rowsOpacity = 1 }
        }
    }

    private var list: some View {
        List {
            Group {
                if let failure = shownFailure {
                    Section {
                        SymbolRow(failure, symbol: "exclamationmark.circle", symbolColor: Style.inkSecondary)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("import.failure")
                    }
                }
                switch shownPhase {
                case .idle, .reading:
                    choose
                case .ready, .importing:
                    summary
                case .done(let result):
                    done(result)
                }
            }
            .paperRows()
        }
        // The whole list, cards and all, fades between steps; the paper under it and the header
        // stay (`paperSheet` and `sheetTitle` come after), so no empty card shows in the swap.
        .opacity(rowsOpacity)
        .paperSheet()
        .animation(change, value: model.showsProgress)
        .onChange(of: model.phase) { _, phase in follow(phase: phase, failure: model.failure) }
        .onChange(of: model.failure) { _, failure in follow(phase: model.phase, failure: failure) }
        .accessibilityIdentifier("importScreen")
    }

    // MARK: Choose

    @ViewBuilder private var choose: some View {
        if model.offersSystemImport {
            Section {
                action("Choose Browser or File…", id: "import.chooseBrowser") { model.chooseFromBrowser() }
            } footer: {
                SettingsFooter(Wording.importBrowserFooter)
            }
        } else {
            Section {
                Button { model.openSafariExport() } label: {
                    HStack {
                        Text("Export from Safari").foregroundStyle(Style.accent)
                        Spacer()
                        Image(systemName: "arrow.up.forward.app")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    .contentShape(.rect)
                }
                .disabled(model.isBusy)
                .accessibilityHint(String(localized: "Opens Safari's export in Settings"))
                .accessibilityIdentifier("import.safariExport")
            } footer: {
                SettingsFooter(Wording.importSafariFooter)
            }
            Section {
                action("Choose File…", id: "import.chooseFile") { model.chooseFiles() }
            } footer: {
                SettingsFooter(Wording.importFilesFooter)
            }
        }
        if shownPhase == .reading, model.showsProgress {
            Section {
                HStack {
                    Text("Reading…").foregroundStyle(.secondary)
                    Spacer()
                    ProgressView()
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("import.reading")
            }
        }
    }

    private func action(_ title: LocalizedStringKey, id: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Text(title).foregroundStyle(model.isBusy ? Style.inkSecondary : Style.accent)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
        }
        .disabled(model.isBusy)
        .accessibilityIdentifier(id)
    }

    // MARK: Summary

    @ViewBuilder private var summary: some View {
        Section {
            ForEach(model.summary) { row in
                if row.kind == .history, let sources = model.contents?.historySources, sources.count > 1 {
                    VStack(alignment: .leading, spacing: 0) {
                        SymbolRow(row.title, symbol: row.symbol)
                        Picker("History From", selection: $model.historySource) {
                            ForEach(sources) { source in
                                Text(source.name ?? String(localized: "Default Profile")).tag(Optional(source.id))
                            }
                        }
                        .pickerStyle(.menu)
                        .disabled(model.isBusy)
                        .accessibilityIdentifier("import.historyFrom")
                    }
                } else {
                    SymbolRow(row.title, symbol: row.symbol)
                        .accessibilityIdentifier("import.count.\(row.kind)")
                }
            }
        } footer: {
            SettingsFooter(model.summaryFooter)
        }
        Section {
            if shownPhase == .importing {
                importing
            } else {
                Button { model.startImport() } label: {
                    Text("Import")
                        .fontWeight(.semibold)
                        .foregroundStyle(Style.accent)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.rect)
                }
                .accessibilityIdentifier("import.start")
            }
        }
        if shownPhase == .ready {
            Section {
                action("Choose Another File…", id: "import.chooseAnother") {
                    model.chooseAnother()
                    model.offersSystemImport ? model.chooseFromBrowser() : model.chooseFiles()
                }
            }
        }
    }

    /// Import's row while it runs: its progress (only after a moment, so a quick import shows no
    /// bar) and Cancel, in the button's place and height.
    private var importing: some View {
        HStack(spacing: Spacing.m) {
            if model.showsProgress {
                ProgressView(value: model.progress)
                    .tint(Style.accent)
                    .accessibilityLabel(String(localized: "Importing"))
                    .accessibilityIdentifier("import.progress")
            } else {
                Text("Importing…").foregroundStyle(.secondary)
                Spacer()
            }
            Button("Cancel") { model.cancel() }
                .buttonStyle(.borderless)
                .foregroundStyle(Style.accent)
                .accessibilityIdentifier("import.cancel")
        }
    }

    // MARK: Done

    @ViewBuilder private func done(_ result: ImportResult) -> some View {
        Section {
            SymbolRow(
                ImportModel.resultText(result), symbol: result.stopped ? "stop.circle" : "checkmark.circle",
                symbolColor: result.stopped ? Style.inkSecondary : Style.accent
            )
            .accessibilityIdentifier("import.result")
        }
        Section {
            action("Import Another File…", id: "import.another") {
                model.chooseAnother()
                model.offersSystemImport ? model.chooseFromBrowser() : model.chooseFiles()
            }
        }
    }
}

/// A symbol and its text, the text's lines kept in one column beside the symbol at every text
/// size (a `Label` in a list row let wrapped lines run under the symbol).
private struct SymbolRow: View {
    let text: String
    let symbol: String
    var symbolColor: Color?
    @ScaledMetric(relativeTo: .body) private var symbolWidth = 24.0

    init(_ text: String, symbol: String, symbolColor: Color? = nil) {
        self.text = text
        self.symbol = symbol
        self.symbolColor = symbolColor
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.m) {
            Image(systemName: symbol)
                .foregroundStyle(symbolColor ?? Style.ink)
                .frame(width: symbolWidth)
                .accessibilityHidden(true)
            Text(text).frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}

#if DEBUG
#Preview("Import") {
    NavigationStack {
        ImportView(model: ImportModel(
            destination: .init(profileName: "Work", fromPrivateWindow: false), offersSystemImport: false,
            read: { _ in ImportContents() }, write: { _, _, _ in ImportResult() }
        ))
    }
}
#endif
#endif
