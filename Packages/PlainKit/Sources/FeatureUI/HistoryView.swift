#if os(iOS)
import BrowserCore
import DesignSystem
import SwiftUI

/// The History sheet: visits grouped by day, searchable, swipe a row to delete it, tap to open it.
///
/// `onOpen` gets the page to open; the presenter decides where and dismisses the sheet. In the
/// side pane (`isInPane`) there is nothing to dismiss: no Done button, the pane has its own close.
public struct HistoryView: View {
    @Bindable private var model: HistoryModel
    private let onOpen: (URL) -> Void
    private let onDone: (() -> Void)?
    private let isInPane: Bool
    @State private var pendingClear: HistoryClearRange?
    /// The list is a side pane's width: a row's time goes under its title.
    @State private var isNarrow = false

    public init(model: HistoryModel, onOpen: @escaping (URL) -> Void, onDone: (() -> Void)? = nil, isInPane: Bool = false) {
        self.model = model
        self.onOpen = onOpen
        self.onDone = onDone
        self.isInPane = isInPane
    }

    public var body: some View {
        Group {
            if isInPane { paneBody } else { sheetBody }
        }
        .alert(model.errorMessage ?? "", isPresented: Binding(
            get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        }
        .tint(Style.accent)
        .task { await model.load() }
        // The search field goes with the last visit: its query must not linger out of sight.
        .onChange(of: model.hasHistory) { _, hasHistory in
            if !hasHistory, !model.query.isEmpty { model.query = "" }
        }
    }

    /// The sheet: a pinned header with Clear, the title and Done; the search field is the list's
    /// first row and scrolls away with the rows.
    private var sheetBody: some View {
        NavigationStack {
            list(searchRow: true)
                .sheetTitle(String(localized: "History"), onDone: onDone) {
                    // An empty history has nothing to search or clear: the empty state alone.
                    if !isEmptyHistory { clearMenu.menuStyle(.button).buttonStyle(SheetHeaderButtonStyle(alignment: .leading)) }
                }
        }
    }

    /// The side pane: no bar (the pane's picker says where you are, its x closes it), one compact
    /// row with the search field and Clear on the same paper as the rows.
    private var paneBody: some View {
        VStack(spacing: 8) {
            if !isEmptyHistory { paneSearchRow }
            list(searchRow: false)
                .contentMargins(.horizontal, Self.paneMargin, for: .scrollContent)
        }
        .background { PaperBackground().ignoresSafeArea() }
    }

    /// From the pane's edges to the search row and the cards: the side pane's one margin. Clear…
    /// sat 12 pt from the edge while the cards under it ended further in.
    static let paneMargin = CGFloat(FixedChoices.sidePaneMargin)

    /// No history at all (not a search that found nothing): no search field and no Clear.
    private var isEmptyHistory: Bool { model.isLoaded && !model.hasHistory }

    private var paneSearchRow: some View {
        HStack(spacing: 8) {
            HStack(spacing: CGFloat(FixedChoices.sidePaneFieldSymbolGap)) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search History", text: $model.query)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
            }
            .padding(.horizontal, CGFloat(FixedChoices.sidePaneFieldPadding))
            .frame(minHeight: CGFloat(FixedChoices.sidePaneFieldHeight))
            .background(Style.card, in: Capsule())
            clearMenu
                .font(.subheadline)
        }
        .padding(.horizontal, Self.paneMargin)
    }

    /// Clear the last hour, today or everything, each confirmed from the Clear button that asked
    /// (on a wide screen, a popover pointing at it; on the whole screen it came up at the top).
    private var clearMenu: some View {
        Menu("Clear…") {
            Button("Last Hour") { pendingClear = .lastHour }
            Button("Today") { pendingClear = .today }
            Button("All History", role: .destructive) { pendingClear = .all }
        }
        .confirmationDialog(
            pendingClear.map(Self.confirmTitle) ?? "",
            isPresented: Binding(get: { pendingClear != nil }, set: { if !$0 { pendingClear = nil } }),
            titleVisibility: .visible,
            presenting: pendingClear
        ) { range in
            Button(Self.confirmButton(range), role: .destructive) {
                Task { await model.clear(range) }
            }
        } message: { _ in
            if CloudSyncStatus.isOn { Text(CloudSyncStatus.clearsOtherDevices) }
        }
    }

    private func list(searchRow: Bool) -> some View {
        List {
            if searchRow, !isEmptyHistory { SheetSearchRow(prompt: String(localized: "Search History"), text: $model.query) }
            ForEach(model.days) { day in
                Section(day.title) {
                    ForEach(day.rows) { row in
                        HistoryRowView(row: row) { open(row) }
                            .swipeActions {
                                Button("Delete", role: .destructive) {
                                    Task { await model.delete(row) }
                                }
                                .tint(Style.destructive)
                            }
                            .contextMenu {
                                Button("Open", systemImage: "arrow.up.forward.app") { open(row) }
                                Button("Copy Link", systemImage: "link") { copyLink(row.url) }
                                Section {
                                    Button("Delete", systemImage: "trash", role: .destructive) {
                                        Task { await model.delete(row) }
                                    }
                                }
                            }
                            .onAppear { model.rowAppeared(row) }
                    }
                    .paperRows()
                }
            }
        }
        .paperList()
        .environment(\.listIsNarrow, isNarrow)
        .onGeometryChange(for: Bool.self) { $0.size.width < CGFloat(FixedChoices.timedRowOneLineWidth) } action: { isNarrow = $0 }
        .overlay {
            if model.loadFailed {
                ReadFailedView(message: Wording.historyReadFailed, systemImage: "clock") { await model.load() }
            } else if model.isLoaded, model.isEmpty {
                // No history at all says so even mid-search (Clear All during a search).
                if model.query.isEmpty || !model.hasHistory {
                    PaperEmptyState(message: String(localized: "Pages you visit show up here."), systemImage: "clock")
                } else {
                    ContentUnavailableView.search(text: model.query)
                }
            }
        }
    }

    private func open(_ row: HistoryRow) {
        model.opened(row)
        onOpen(row.url)
    }

    static func confirmTitle(_ range: HistoryClearRange) -> String {
        switch range {
        case .lastHour: String(localized: "Clear the last hour of history?")
        case .today: String(localized: "Clear today's history?")
        case .all: String(localized: "Clear all history?")
        }
    }

    static func confirmButton(_ range: HistoryClearRange) -> String {
        switch range {
        case .lastHour: String(localized: "Clear Last Hour")
        case .today: String(localized: "Clear Today")
        case .all: String(localized: "Clear All History")
        }
    }
}

struct HistoryRowView: View {
    let row: HistoryRow
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            TimedRowLabel(title: row.title, detail: row.address, time: row.visitedAt.formatted(.dateTime.hour().minute()))
                .contentShape(.rect)
        }
        .tint(.primary)
    }
}

#if DEBUG
#Preview("History") {
    HistoryView(model: PreviewData.historyModel(), onOpen: { _ in })
}
#endif
#endif
