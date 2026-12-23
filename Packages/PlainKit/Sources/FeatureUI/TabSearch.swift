import BrowserCore
import DesignSystem
import Foundation
import Observation
import PerfSignposts
import Storage

/// One open tab in the Search Tabs results.
public nonisolated struct TabSearchRow: Hashable, Sendable, Identifiable {
    public var id: TabID
    public var url: URL
    /// The page title, else the address.
    public var title: String
    /// The address without scheme or `www.`.
    public var address: String

    init(_ candidate: OpenTabSearch.Candidate) {
        id = candidate.id
        url = candidate.url
        address = ArchiveRow.address(of: candidate.url)
        let title = candidate.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.title = title.isEmpty ? address : title
    }
}

/// State for the Search Tabs sheet over the switcher (docs/decisions.md, "Find an open tab"):
/// the shown list's open tabs that match, live on every keystroke from memory, then the listed
/// profile's archived tabs that match, read after a short pause (the archive's own search). Opening
/// and restoring are the shell's (`onOpen`, `onRestore`), as on the Archive screen.
@MainActor
@Observable
public final class TabSearchModel {
    /// The private list: only its tabs, never the archive (private tabs are never archived).
    public let isPrivate: Bool
    public var query = "" {
        didSet {
            guard query != oldValue else { return }
            searchOpenTabs()
            scheduleArchiveRead()
        }
    }
    public private(set) var open: [TabSearchRow] = []
    /// More open tabs matched than `FixedChoices.tabSearchOpenLimit`: the section says to type more.
    public private(set) var hasMoreOpen = false
    public private(set) var archived: [ArchiveRow] = []
    /// The archive's answer for the current text is in (or there is no archive to read).
    public private(set) var isArchiveLoaded = true
    /// The last archive read failed: the sheet says so with Try Again, never as no results.
    public private(set) var archiveFailed = false

    /// Nothing typed yet: the sheet shows its one sentence.
    public var isIdle: Bool { OpenTabSearch.Query(query).isEmpty }
    /// Typed, every answer in, and nothing matched.
    public var hasNoResults: Bool { !isIdle && isArchiveLoaded && !archiveFailed && open.isEmpty && archived.isEmpty }

    private let openTabs: () -> [OpenTabSearch.Candidate]
    private let archive: (any ArchiveStoring)?
    private let onOpen: (TabID) -> Void
    private let onRestore: (ArchivedTab) -> Void
    private var index = OpenTabSearch.Index()
    private var foldTask: Task<Void, Never>?
    private var foldsAgain = false
    private var archiveTask: Task<Void, Never>?
    private var generation = 0

    /// - Parameters:
    ///   - openTabs: the shown list's tabs with a page, read again on every keystroke (tabs can
    ///     change under the sheet: a page loads, another window closes one).
    ///   - archive: the listed profile's archive; nil for the private list.
    public init(
        isPrivate: Bool,
        openTabs: @escaping () -> [OpenTabSearch.Candidate],
        archive: (any ArchiveStoring)?,
        onOpen: @escaping (TabID) -> Void,
        onRestore: @escaping (ArchivedTab) -> Void
    ) {
        self.isPrivate = isPrivate
        self.openTabs = openTabs
        self.archive = isPrivate ? nil : archive
        self.onOpen = onOpen
        self.onRestore = onRestore
        // The tabs' words fold off the main thread while the sheet rises, before the first
        // keystroke needs them.
        foldStale()
    }

    /// The tabs changed while the sheet is up: closed tabs leave the results at once, and changed
    /// or new tabs are folded off the main thread, the results following when they land.
    public func tabsChanged() {
        searchOpenTabs()
        foldStale()
    }

    /// The archive changed outside this sheet (another window restored, deleted or archived
    /// tabs): the archived results for the current text are read again at once; the rows shown
    /// stay until the new ones land.
    public func archiveChanged() {
        guard archive != nil, !isIdle else { return }
        archiveTask?.cancel()
        // A read already under way (a retry, the last change's) is older: its answer is dropped.
        generation += 1
        archiveTask = Task { [weak self] in await self?.readArchive() }
    }

    /// Waits for the fold under way, if any (tests).
    func foldSettled() async {
        while let task = foldTask { await task.value; if foldTask == task { break } }
    }

    /// Folds the words of the tabs that have none or out-of-date ones, off the main thread, then
    /// searches again. One fold at a time; a change during it is folded right after.
    private func foldStale(_ known: [OpenTabSearch.Candidate]? = nil) {
        guard foldTask == nil else {
            foldsAgain = true
            return
        }
        let stale = known ?? index.stale(in: openTabs())
        guard !stale.isEmpty else { return }
        foldTask = Task { [weak self] in
            let warmed = await OpenTabSearch.Index.warmed(stale)
            guard let self else { return }
            index.adopt(warmed, current: openTabs())
            foldTask = nil
            searchOpenTabs()
            if foldsAgain {
                foldsAgain = false
                foldStale()
            }
        }
    }

    public func open(_ row: TabSearchRow) {
        Signposts.signposter.emitEvent(Signposts.tabSearchPick, "open")
        onOpen(row.id)
    }

    public func restore(_ row: ArchiveRow) {
        Signposts.signposter.emitEvent(Signposts.tabSearchPick, "archived")
        archived.removeAll { $0.id == row.id }
        onRestore(row.tab)
    }

    /// Waits for the archive read under way, if any (tests).
    func archiveSettled() async {
        await archiveTask?.value
    }

    /// Try Again after a failed archive read.
    public func retry() async {
        await readArchive()
    }

    private func searchOpenTabs() {
        let query = OpenTabSearch.Query(query)
        guard !query.isEmpty else {
            open = []
            hasMoreOpen = false
            return
        }
        let limit = FixedChoices.tabSearchOpenLimit
        let tabs = openTabs()
        // Only words already folded are compared here (the main thread); the rest fold off it.
        let matches = index.matches(query, in: tabs, limit: limit + 1, foldsMissing: false)
        if foldTask == nil {
            let stale = index.stale(in: tabs)
            if !stale.isEmpty { foldStale(stale) }
        }
        hasMoreOpen = matches.count > limit
        open = matches.prefix(limit).map { TabSearchRow($0.candidate) }
    }

    private func scheduleArchiveRead() {
        archiveTask?.cancel()
        generation += 1
        guard archive != nil, !isIdle else {
            archived = []
            isArchiveLoaded = true
            archiveFailed = false
            return
        }
        isArchiveLoaded = false
        // Rows for the old text never stay tappable under the new one.
        archived = []
        archiveFailed = false
        archiveTask = Task { [weak self] in
            try? await Task.sleep(for: FixedChoices.historySearchDelay)
            guard !Task.isCancelled else { return }
            await self?.readArchive()
        }
    }

    private func readArchive() async {
        guard let archive else { return }
        let current = generation
        let text = query
        let state = Signposts.signposter.beginInterval(Signposts.tabSearchLoad)
        defer { Signposts.signposter.endInterval(Signposts.tabSearchLoad, state) }
        do {
            let tabs = try await archive.archivedTabs(matching: text, limit: FixedChoices.archiveSearchLimit)
            guard current == generation, !Task.isCancelled else { return }
            archived = tabs.map(ArchiveRow.init)
            archiveFailed = false
        } catch {
            guard current == generation, !Task.isCancelled, !(error is CancellationError) else { return }
            archived = []
            archiveFailed = true
        }
        isArchiveLoaded = true
    }
}

#if os(iOS)
import SwiftUI

/// The Search Tabs sheet, over the switcher (More → Search Tabs, ⌘F): the field first with the
/// keyboard up, then the shown list's open tabs that match ("Open Tabs", or "Private Tabs"), then
/// the archived ones ("Archived"). A tap opens or restores; nothing else happens here (closing
/// stays on the cards).
public struct TabSearchView: View {
    @Bindable private var model: TabSearchModel
    private let onDone: (() -> Void)?
    @FocusState private var fieldFocused: Bool

    public init(model: TabSearchModel, onDone: (() -> Void)? = nil) {
        self.model = model
        self.onDone = onDone
    }

    public var body: some View {
        NavigationStack {
            List {
                if !model.open.isEmpty {
                    Section {
                        ForEach(model.open) { row in
                            TabSearchRowView(title: row.title, detail: row.address, time: nil) { model.open(row) }
                                .accessibilityIdentifier("tabSearch.open")
                                .contextMenu { copyLinkButton(row.url) }
                        }
                    } header: {
                        Text(model.isPrivate ? "Private Tabs" : "Open Tabs")
                    } footer: {
                        if model.hasMoreOpen {
                            Text("Showing the first \(FixedChoices.tabSearchOpenLimit). Type more to narrow the list.")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .paperRows()
                }
                if !model.archived.isEmpty {
                    Section {
                        ForEach(model.archived) { row in
                            TabSearchRowView(title: row.title, detail: row.address, time: archivedTime(row)) { model.restore(row) }
                                .accessibilityIdentifier("tabSearch.archived")
                                .contextMenu { row.tab.entry.url.map(copyLinkButton) }
                        }
                    } header: {
                        Text("Archived")
                    }
                    .paperRows()
                } else if model.archiveFailed {
                    Section {
                        HStack {
                            Text(Wording.archiveReadFailed).foregroundStyle(.secondary)
                            Spacer(minLength: Spacing.s)
                            Button("Try Again") { Task { await model.retry() } }
                                .accessibilityIdentifier("sheetTryAgain")
                        }
                    } header: {
                        Text("Archived")
                    }
                    .paperRows()
                }
            }
            .paperSheet()
            // The field stays put above the results, outside the list: rows coming and going
            // under it never rebuild it, so the keyboard never drops mid-typing.
            .safeAreaInset(edge: .top, spacing: 0) {
                SheetSearchRow(prompt: String(localized: "Title or Address"), text: $model.query, focus: $fieldFocused, identifier: "tabSearchField")
                    .padding(.horizontal, Spacing.l)
                    .padding(.vertical, Spacing.s)
            }
            .overlay {
                if model.isIdle {
                    PaperEmptyState(
                        message: model.isPrivate
                            ? String(localized: "Find a private tab by its title or address.")
                            : String(localized: "Find an open or archived tab by its title or address."),
                        systemImage: "magnifyingglass"
                    )
                    .allowsHitTesting(false)
                } else if model.hasNoResults {
                    ContentUnavailableView.search(text: model.query)
                }
            }
            .sheetTitle(String(localized: "Search Tabs"), onDone: onDone)
        }
        .tint(Style.accent)
        // Over the private list the sheet is Pine, as the private search sheet is.
        .environment(\.sheetIsPrivate, model.isPrivate)
        // The field is what the sheet is for: the keyboard comes up with it, rising with the
        // sheet. A focus asked for before the list has its row is dropped, so it is asked again
        // once the sheet is in place.
        .onAppear { fieldFocused = true }
        .task {
            try? await Task.sleep(for: .milliseconds(300))
            if !fieldFocused { fieldFocused = true }
        }
    }

    private func copyLinkButton(_ url: URL) -> some View {
        Button("Copy Link", systemImage: "link") { copyLink(url) }
    }

    /// When it moved to the archive, short: a time today, else the day.
    private func archivedTime(_ row: ArchiveRow) -> String {
        let date = row.tab.archivedAt
        return Calendar.autoupdatingCurrent.isDateInToday(date)
            ? date.formatted(.dateTime.hour().minute())
            : date.formatted(.dateTime.month(.abbreviated).day())
    }
}

/// A result: the title over the address (an archived one with when it moved), as the Archive's rows.
private struct TabSearchRowView: View {
    let title: String
    let detail: String
    let time: String?
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            TimedRowLabel(title: title, detail: detail, time: time ?? "")
                .contentShape(.rect)
        }
        .tint(.primary)
    }
}
#endif
