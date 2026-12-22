#if os(iOS)
import DesignSystem
import SwiftUI

/// The Reading List sheet: pages saved to read later, unread first, then read ones, searchable.
/// Tap a row to open it (it is read from then on); swipe right to mark it read or unread, left to
/// delete it. A saved copy opens in the reader when the page can't load.
///
/// `onOpen` gets the page to open; the presenter decides where and dismisses the sheet.
public struct ReadingListView: View {
    @Bindable private var model: ReadingListModel
    private let onOpen: (URL) -> Void
    private let onDone: (() -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(model: ReadingListModel, onOpen: @escaping (URL) -> Void, onDone: (() -> Void)? = nil) {
        self.model = model
        self.onOpen = onOpen
        self.onDone = onDone
    }

    public var body: some View {
        NavigationStack {
            List {
                SheetSearchRow(prompt: String(localized: "Search Reading List"), text: $model.query)
                if !model.unread.isEmpty {
                    Section {
                        rows(model.unread)
                    }
                }
                if !model.read.isEmpty {
                    Section(String(localized: "readingList.section.read", defaultValue: "Read", comment: "Reading List section header: the pages already read")) {
                        rows(model.read)
                    }
                }
            }
            .paperSheet()
            .animation(reduceMotion ? nil : Motion.reflow, value: model.unread)
            .animation(reduceMotion ? nil : Motion.reflow, value: model.read)
            .overlay {
                if model.loadFailed {
                    ReadFailedView(message: Wording.readingListReadFailed, systemImage: "eyeglasses") { await model.load() }
                } else if model.isLoaded, model.isEmpty {
                    if model.query.isEmpty {
                        PaperEmptyState(message: Wording.readingListEmpty, systemImage: "eyeglasses", symbolMessage: Wording.readingListEmptySymbol)
                    } else {
                        ContentUnavailableView.search(text: model.query)
                    }
                }
            }
            .sheetTitle(String(localized: "Reading List"), onDone: onDone)
            .alert(model.errorMessage ?? "", isPresented: Binding(
                get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            }
        }
        .tint(Style.accent)
        .task { await model.load() }
    }

    private func rows(_ rows: [ReadingListRow]) -> some View {
        ForEach(rows) { row in
            ReadingListRowView(row: row) { open(row) }
                .swipeActions(edge: .leading) {
                    Button(row.isRead ? "Mark Unread" : "Mark Read", systemImage: row.isRead ? "eyeglasses" : "checkmark") {
                        model.toggleRead(row)
                    }
                    .tint(Style.accent)
                }
                .swipeActions(edge: .trailing) {
                    Button("Delete", role: .destructive) { model.delete(row) }
                        .tint(Style.destructive)
                }
                .contextMenu {
                    Button("Open", systemImage: "arrow.up.forward.app") { open(row) }
                    Button(row.isRead ? "Mark as Unread" : "Mark as Read", systemImage: row.isRead ? "eyeglasses" : "checkmark") {
                        model.toggleRead(row)
                    }
                    Button("Copy Link", systemImage: "link") { copyLink(row.url) }
                    Section {
                        Button("Delete", systemImage: "trash", role: .destructive) { model.delete(row) }
                    }
                }
        }
        .paperRows()
    }

    private func open(_ row: ReadingListRow) {
        model.opened(row)
        onOpen(row.url)
    }
}

struct ReadingListRowView: View {
    let row: ReadingListRow
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Text(row.detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        .tint(.primary)
        .accessibilityIdentifier("readingListRow")
        // One page's state, not the Read section's heading over many (Spanish: "Leída", "Leídas").
        .accessibilityValue(row.isRead
            ? String(localized: "readingList.row.read", defaultValue: "Read", comment: "VoiceOver value: this page has been read")
            : String(localized: "readingList.row.unread", defaultValue: "Unread", comment: "VoiceOver value: this page has not been read"))
    }
}

#if DEBUG
#Preview("Reading List") {
    ReadingListView(model: PreviewData.readingListModel(), onOpen: { _ in })
}
#endif
#endif
