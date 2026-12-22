#if os(iOS)
import DesignSystem
import Storage
import SwiftUI

/// The Favorites sheet: tap a favorite to open it, as people expect of a list of pages (clarity
/// audit 7). Rename and Delete are a swipe away and in the row's menu (touch and hold); Edit
/// shows the reorder handles and the delete buttons, and while editing a tap on a row renames.
/// No line under the list: each action is where people look for it (owner: no explanatory hints).
///
/// `onOpen` gets the page to open; the presenter decides where and dismisses the sheet.
public struct FavoritesEditor: View {
    @Bindable private var model: FavoritesModel
    private let onOpen: (URL) -> Void
    private let onDone: (() -> Void)?
    @State private var renaming: Favorite?
    @State private var newTitle = ""
    @State private var editMode: EditMode
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Opens Import from Another Browser; the empty list offers it (where people look for the
    /// bookmarks they had). Nil leaves it out.
    private let onImport: (() -> Void)?

    /// - Parameter startsEditing: opens with the reorder handles showing (from "Edit Favorites"
    ///   on the favorites above the keyboard).
    public init(
        model: FavoritesModel, startsEditing: Bool = false, onOpen: @escaping (URL) -> Void = { _ in },
        onImport: (() -> Void)? = nil, onDone: (() -> Void)? = nil
    ) {
        self.model = model
        self.onImport = onImport
        self.onOpen = onOpen
        self.onDone = onDone
        _editMode = State(initialValue: startsEditing ? .active : .inactive)
    }

    private var isEditing: Bool { editMode.isEditing }

    public var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(model.favorites, id: \.id) { favorite in
                        row(favorite)
                    }
                    .onMove { model.move(fromOffsets: $0, toOffset: $1) }
                    .onDelete { model.delete(atOffsets: $0) }
                }
                .paperRows()
            }
            .environment(\.editMode, $editMode)
            .animation(reduceMotion ? nil : Motion.reflow, value: isEditing)
            .paperSheet()
            .overlay {
                if model.loadFailed {
                    ReadFailedView(message: Wording.favoritesReadFailed, systemImage: "star") { await model.load() }
                } else if model.isLoaded, model.favorites.isEmpty {
                    VStack(spacing: Spacing.l) {
                        PaperEmptyState(message: Wording.favoritesEmpty, systemImage: "star", symbolMessage: Wording.favoritesEmptySymbol)
                            .fixedSize(horizontal: false, vertical: true)
                        if let onImport {
                            // The one quiet button of the empty state: bookmarks from the browser
                            // used before (docs/state-rules.md, Sheets).
                            Button("Import from Another Browser", action: onImport)
                                .foregroundStyle(Style.accent)
                                .accessibilityIdentifier("favorites.import")
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .sheetTitle(String(localized: "Favorites")) {
                if !isEditing, !model.favorites.isEmpty {
                    Button("Edit") { editMode = .active }
                        .buttonStyle(SheetHeaderButtonStyle(alignment: .leading))
                        .accessibilityHint("Shows the handles to reorder and delete favorites")
                }
            } trailing: {
                if isEditing {
                    // Ends the editing, not the sheet: the sheet's own Done comes back after.
                    Button("Done") { editMode = .inactive }
                        .buttonStyle(SheetHeaderButtonStyle(font: .headline, alignment: .trailing))
                } else {
                    SheetDone(onDone: onDone)
                }
            }
            .onChange(of: model.favorites.isEmpty) { _, isEmpty in
                if isEmpty { editMode = .inactive }
            }
            .alert("Rename Favorite", isPresented: Binding(
                get: { renaming != nil }, set: { if !$0 { renaming = nil } }
            ), presenting: renaming) { favorite in
                TextField("Name", text: $newTitle)
                Button("Cancel", role: .cancel) {}
                Button("Rename") { model.rename(favorite, to: newTitle) }
            }
            .alert(model.errorMessage ?? "", isPresented: Binding(
                get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            }
        }
        .tint(Style.accent)
        .task { await model.load() }
    }

    private func row(_ favorite: Favorite) -> some View {
        Button {
            // Editing (the minus and the handles showing): a tap renames, as the swipe right does;
            // otherwise it opens the page.
            if isEditing { rename(favorite) } else { onOpen(favorite.url) }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(FavoritesModel.displayTitle(favorite))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(HistoryModel.displayAddress(favorite.url))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        .tint(.primary)
        .accessibilityIdentifier("favoriteRow")
        .accessibilityHint(isEditing ? String(localized: "Renames this favorite") : String(localized: "Opens this page"))
        .swipeActions(edge: .leading) {
            Button("Rename", systemImage: "pencil") { rename(favorite) }
                .tint(Style.accent)
        }
        .swipeActions(edge: .trailing) {
            Button("Delete", role: .destructive) { delete(favorite) }
                .tint(Style.destructive)
        }
        .contextMenu {
            Button("Open", systemImage: "arrow.up.forward.app") { onOpen(favorite.url) }
            Button("Rename", systemImage: "pencil") { rename(favorite) }
            Button("Copy Link", systemImage: "link") { copyLink(favorite.url) }
            Section {
                Button("Delete", systemImage: "trash", role: .destructive) { delete(favorite) }
            }
        }
    }

    private func rename(_ favorite: Favorite) {
        newTitle = FavoritesModel.displayTitle(favorite)
        renaming = favorite
    }

    private func delete(_ favorite: Favorite) {
        guard let index = model.favorites.firstIndex(where: { $0.id == favorite.id }) else { return }
        model.delete(atOffsets: IndexSet(integer: index))
    }
}

#if DEBUG
#Preview("Favorites") {
    FavoritesEditor(model: PreviewData.favoritesModel())
}
#endif
#endif
