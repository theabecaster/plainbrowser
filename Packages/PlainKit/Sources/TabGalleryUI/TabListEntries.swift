import BrowserCore
import Foundation

/// A split as the strip and the sidebar need it: which two listed tabs are one entry
/// (docs/research/split-tab-entry.md). `TabStore` owns the split; this is a reading of it.
public struct TabListSplit: Hashable, Sendable, Identifiable {
    /// The split's own id: the entry keeps it through Swap Sides and a change of focus.
    public let id: UUID
    /// The left pane's tab.
    public var left: UUID
    /// The right pane's tab.
    public var right: UUID
    /// The half focused last: 0 left, 1 right.
    public var focused: Int
    /// The split is on screen now (both panes show).
    public var isOnScreen: Bool

    public init(id: UUID, left: UUID, right: UUID, focused: Int, isOnScreen: Bool) {
        self.id = id
        self.left = left
        self.right = right
        self.focused = focused
        self.isOnScreen = isOnScreen
    }
}

/// One entry of the strip or the sidebar: a tab, or a split's two tabs as one.
public enum TabListEntry: Hashable, Sendable, Identifiable {
    case tab(TabGalleryItem)
    case split(TabListSplit, left: TabGalleryItem, right: TabGalleryItem)

    public var id: UUID {
        switch self {
        case .tab(let item): item.id
        case .split(let split, _, _): split.id
        }
    }

    /// The tabs the entry stands for, in list order (left then right).
    public var tabs: [TabGalleryItem] {
        switch self {
        case .tab(let item): [item]
        case .split(_, let left, let right): [left, right]
        }
    }

    /// The tab a touch on the entry means when it names no half: the tab, or the split's focused half.
    public var primaryTabID: UUID {
        switch self {
        case .tab(let item): item.id
        case .split(let split, let left, let right): split.focused == 1 ? right.id : left.id
        }
    }

    public func contains(_ tab: UUID) -> Bool {
        tabs.contains { $0.id == tab }
    }
}

public enum TabListEntries {
    /// Folds a list's tabs into entries (`TabStore.entries` read for the strip and the sidebar):
    /// a split whose two tabs are both listed (a page and an empty half too: a split's empty
    /// pane is an empty tab) is one entry at the place of the first of them; every other tab is
    /// an entry of its own.
    public static func make(tabs: [TabGalleryItem], splits: [TabListSplit]) -> [TabListEntry] {
        guard !splits.isEmpty else { return tabs.map(TabListEntry.tab) }
        var byID: [UUID: TabGalleryItem] = [:]
        byID.reserveCapacity(tabs.count)
        for item in tabs { byID[item.id] = item }
        var splitOfTab: [UUID: TabListSplit] = [:]
        for split in splits where byID[split.left] != nil && byID[split.right] != nil && split.left != split.right
            && splitOfTab[split.left] == nil && splitOfTab[split.right] == nil {
            splitOfTab[split.left] = split
            splitOfTab[split.right] = split
        }
        var placed = Set<UUID>()
        var entries: [TabListEntry] = []
        entries.reserveCapacity(tabs.count)
        for item in tabs {
            guard let split = splitOfTab[item.id] else {
                entries.append(.tab(item))
                continue
            }
            guard placed.insert(split.id).inserted, let left = byID[split.left], let right = byID[split.right] else { continue }
            entries.append(.split(split, left: left, right: right))
        }
        return entries
    }

    /// Where a moved entry lands in `tabs` (the list's tabs in order) once its own tabs are out
    /// of it: just before the first tab of the entry that will follow it, else at the end. What
    /// `TabStore.move(_:to:among:)` takes. By the neighbour's identity, not by counting tabs: a
    /// split's halves may stand apart in the list (a pinned half).
    public static func tabIndex(forEntry id: UUID, movedTo index: Int, in entries: [TabListEntry], tabs: [UUID]) -> Int {
        let moved = Set(entries.first { $0.id == id }?.tabs.map(\.id) ?? [])
        let rest = tabs.filter { !moved.contains($0) }
        let others = entries.filter { $0.id != id }
        guard index >= 0, others.indices.contains(index) else { return index < 0 ? 0 : rest.count }
        let next = Set(others[index].tabs.map(\.id))
        return rest.firstIndex(where: next.contains) ?? rest.count
    }

    /// A page's title as the entry's menu names it: Close "<title>", cut to
    /// `FixedChoices.splitEntryMenuTitleLimit` characters.
    public static func menuTitle(_ item: TabGalleryItem) -> String {
        let title = item.compactTitle
        let limit = FixedChoices.splitEntryMenuTitleLimit
        guard title.count > limit else { return title }
        return title.prefix(limit - 1).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// What VoiceOver reads for a split's entry.
    public static func accessibilityLabel(left: TabGalleryItem, right: TabGalleryItem, isPrivate: Bool) -> String {
        let label = String(localized: "Split, \(left.displayTitle) and \(right.displayTitle)")
        return isPrivate ? String(localized: "Private, \(label)") : label
    }

    /// The entry's VoiceOver value: nothing while it is not on screen.
    public static func accessibilityValue(_ split: TabListSplit, left: TabGalleryItem, right: TabGalleryItem) -> String? {
        guard split.isOnScreen else { return nil }
        let focused = split.focused == 1 ? right : left
        return String(localized: "Selected, \(focused.displayTitle) focused")
    }
}
