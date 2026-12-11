import Foundation

/// A tab's identity. The same id names the tab everywhere: `TabStore`, the web engine's `Tab`,
/// its state file and its thumbnail.
public typealias TabID = UUID

/// A browser window (one scene). Each window has its own tabs and pane selection, so "Open in
/// New Window" can ship later without a rewrite (docs/plan.md, section 6).
public typealias WindowID = UUID

/// Where a tab's thumbnail lives. The web engine takes and stores the image; this is only the
/// metadata that survives a relaunch.
public struct TabThumbnail: Hashable, Sendable, Codable {
    /// File name inside the engine's thumbnail folder.
    public var fileName: String
    /// Bumped by each new capture, so a gallery cell can tell a stale image from a new one.
    public var revision: Int

    public init(fileName: String, revision: Int) {
        self.fileName = fileName
        self.revision = revision
    }
}

/// What `TabStore` knows about one tab. Page state (loading, back/forward, security) belongs to
/// the engine's `Tab`; the shell copies the URL and title here so they survive a relaunch and the
/// archive can be searched.
public struct TabEntry: Identifiable, Hashable, Sendable, Codable {
    public let id: TabID
    public var url: URL?
    public var title: String?
    /// The tab whose page (or link) opened this one. Kept while the opener is open.
    public var openerID: TabID?
    /// Pinned tabs sit first in their window and are never archived or closed by Close All Tabs.
    public var isPinned: Bool
    /// Private tabs live in their own list and are never written to the database (a file of
    /// their own, with complete protection, keeps them for a relaunch: `PrivateTabsStore`).
    public let isPrivate: Bool
    /// The profile whose cookies, history and favorites the tab uses. A private tab records the
    /// profile it was opened from but uses the private session's store, never the profile's.
    public let profileID: ProfileID
    public var createdAt: Date
    /// The last time the tab was on screen. Auto-archive counts from here.
    public var lastActiveAt: Date
    public var thumbnail: TabThumbnail?

    public init(
        id: TabID = TabID(), url: URL? = nil, title: String? = nil, openerID: TabID? = nil,
        isPinned: Bool = false, isPrivate: Bool = false, profileID: ProfileID = Profile.defaultID, createdAt: Date,
        lastActiveAt: Date? = nil, thumbnail: TabThumbnail? = nil
    ) {
        self.id = id
        self.url = url
        self.title = title
        self.openerID = openerID
        self.isPinned = isPinned
        self.isPrivate = isPrivate
        self.profileID = profileID
        self.createdAt = createdAt
        self.lastActiveAt = lastActiveAt ?? createdAt
        self.thumbnail = thumbnail
    }
}

/// Two tabs the user put side by side. They stay a pair while another tab is on screen (the lists
/// show them as one entry) until one closes or the user separates them
/// (docs/research/split-tab-entry.md).
public struct TabSplit: Identifiable, Hashable, Sendable, Codable {
    /// Stable through Swap Sides: the entry's identity in the strip and the sidebar.
    public let id: UUID
    /// Exactly two: the left pane's tab, then the right one's.
    public internal(set) var tabs: [TabID]
    /// The half focused last (0 or 1): the split comes back with it.
    public internal(set) var focused: Int

    public init(id: UUID = UUID(), tabs: [TabID], focused: Int = 0) {
        self.id = id
        self.tabs = tabs
        self.focused = min(max(0, focused), 1)
    }
}

/// One entry of a window's list (docs/research/tab-model-2026-11-30.md, section 4): a tab, or a
/// split's two tabs as one. The list's order is its tabs' order, with a split's halves always
/// next to each other (`TabStore.seat`); this is that list read as entries, the one reading every
/// surface shares (the strip, the sidebar, the wide switcher, Close and Reopen).
public enum WindowEntry: Hashable, Sendable, Identifiable {
    case tab(TabID)
    case split(TabSplit)

    /// The tab's id, or the split's own (stable through Swap Sides and a change of focus).
    public var id: UUID {
        switch self {
        case .tab(let id): id
        case .split(let split): split.id
        }
    }

    /// The tabs it stands for, left then right.
    public var tabIDs: [TabID] {
        switch self {
        case .tab(let id): [id]
        case .split(let split): split.tabs
        }
    }

    /// The tab a touch on the entry means when it names no half: the tab, or the split's focused half.
    public var focusedTabID: TabID {
        switch self {
        case .tab(let id): id
        case .split(let split): split.tabs[min(max(0, split.focused), split.tabs.count - 1)]
        }
    }

    public var isSplit: Bool {
        if case .split = self { return true }
        return false
    }

    public func contains(_ tab: TabID) -> Bool {
        tabIDs.contains(tab)
    }
}

/// One window's tabs and what its panes show.
///
/// A window has one pane, or two in a split (the Duo's inner screen). Each pane shows one tab or
/// nothing (the start page). The focused pane is the one touched last; the shared bar buttons and
/// a plain `select` act on it.
public struct TabWindow: Identifiable, Hashable, Sendable {
    public let id: WindowID
    /// Regular tabs of every profile in order, pinned ones first. Each profile's tabs keep their
    /// own order inside it; `TabStore.tabs(in:private:profile:)` reads one profile's.
    public internal(set) var tabIDs: [TabID]
    /// The window's profile: the regular tab in its focused pane is always of it, and it changes
    /// only by an explicit pick in the switcher (F14 of the tab model). New tabs open in it and the
    /// gallery opens on its tabs.
    public internal(set) var profileID: ProfileID
    /// Private tabs in order. Never persisted.
    public internal(set) var privateTabIDs: [TabID]
    /// The tab each pane shows; nil shows the start page. One or two panes.
    public internal(set) var panes: [TabID?]
    public internal(set) var focusedPane: Int
    /// The window's splits, on screen or not: the list's split entries (`TabStore.entries`), each
    /// with its id and its own focus. `panes` says what is on screen; this says which tabs are one
    /// entry. A split is two tabs of one mode and, when regular, one profile (D9); a half may be an
    /// empty tab (a split's empty pane is a tab, never nil). `TabStore` keeps the two in step
    /// (`settleSplits`).
    public internal(set) var splits: [TabSplit]

    public init(
        id: WindowID = WindowID(), tabIDs: [TabID] = [], privateTabIDs: [TabID] = [], panes: [TabID?] = [nil],
        focusedPane: Int = 0, profileID: ProfileID = Profile.defaultID, splits: [TabSplit] = []
    ) {
        self.splits = splits
        self.id = id
        self.tabIDs = tabIDs
        self.profileID = profileID
        self.privateTabIDs = privateTabIDs
        self.panes = panes.isEmpty ? [nil] : panes
        self.focusedPane = min(max(0, focusedPane), self.panes.count - 1)
    }

    /// The tab in the focused pane.
    public var selectedTabID: TabID? { panes[focusedPane] }

    /// The split `tab` belongs to, on screen or not.
    public func split(of tab: TabID) -> TabSplit? {
        splits.first { $0.tabs.contains(tab) }
    }

    /// The split on screen: both panes hold a tab.
    public var shownSplit: TabSplit? {
        guard panes.count == 2, let left = panes[0], let right = panes[1] else { return nil }
        return splits.first { $0.tabs == [left, right] }
    }
}

/// A tab as it was when closed, with enough to put it back where it was.
public struct ClosedTab: Hashable, Sendable, Codable {
    public var entry: TabEntry
    public var windowID: WindowID
    /// Its index in the window's list when it closed.
    public var index: Int
    /// The tab right before it then; reopening goes after it when it is still open.
    public var previousTabID: TabID?
    /// The pane it was shown in, if any; reopening shows it there again.
    public var pane: Int?
    /// Its pane was the focused one; reopening focuses it again.
    public var wasFocused: Bool
    /// The split it was in, when its partner closed in the same batch, and its side there (0
    /// left, 1 right): reopening the batch makes them a split again.
    public var splitID: UUID?
    public var splitSide: Int?
    /// It was its split's focused half (`TabSplit.focused`), on screen or parked: the split comes
    /// back with that half focused, not with the window's focus (a parked split has none of it).
    public var splitFocused: Bool

    public init(
        entry: TabEntry, windowID: WindowID, index: Int, previousTabID: TabID?, pane: Int? = nil, wasFocused: Bool = false,
        splitID: UUID? = nil, splitSide: Int? = nil, splitFocused: Bool = false
    ) {
        self.splitID = splitID
        self.splitSide = splitSide
        self.splitFocused = splitFocused
        self.entry = entry
        self.windowID = windowID
        self.index = index
        self.previousTabID = previousTabID
        self.pane = pane
        self.wasFocused = wasFocused
    }
}

/// Tabs closed by one action: a single close, Close All Tabs or a closed window. Reopen brings
/// back the whole batch.
public struct ClosedTabBatch: Identifiable, Hashable, Sendable, Codable {
    public let id: UUID
    public var closedAt: Date
    /// In window order.
    public var tabs: [ClosedTab]

    public init(id: UUID = UUID(), closedAt: Date, tabs: [ClosedTab]) {
        self.id = id
        self.closedAt = closedAt
        self.tabs = tabs
    }
}

/// A window as persisted: only regular tabs, and pane tabs only when they are regular.
public struct WindowSession: Hashable, Sendable {
    public var id: WindowID
    public var tabIDs: [TabID]
    public var panes: [TabID?]
    public var focusedPane: Int
    public var profileID: ProfileID
    /// Splits of regular tabs, on screen or not.
    public var splits: [TabSplit]

    public init(
        id: WindowID, tabIDs: [TabID], panes: [TabID?], focusedPane: Int, profileID: ProfileID = Profile.defaultID,
        splits: [TabSplit] = []
    ) {
        self.splits = splits
        self.id = id
        self.tabIDs = tabIDs
        self.panes = panes
        self.focusedPane = focusedPane
        self.profileID = profileID
    }
}

/// Everything about open tabs that survives a relaunch: windows in order, their regular tabs and
/// selection, and the recently closed stack. The archive is not part of it; it is read on demand.
public struct TabSession: Hashable, Sendable {
    public var windows: [WindowSession]
    /// Every open regular tab, in no particular order; windows hold the order.
    public var tabs: [TabEntry]
    /// Oldest first; the last batch reopens first.
    public var recentlyClosed: [ClosedTabBatch]
    /// Profiles in the order the switcher lists them, Personal first. Empty in a session saved
    /// before profiles: the store then has Personal alone.
    public var profiles: [Profile]

    public init(
        windows: [WindowSession] = [], tabs: [TabEntry] = [], recentlyClosed: [ClosedTabBatch] = [], profiles: [Profile] = []
    ) {
        self.windows = windows
        self.tabs = tabs
        self.recentlyClosed = recentlyClosed
        self.profiles = profiles
    }

    public static let empty = TabSession()
}

/// A change `TabStore` hands to persistence. Changes arrive in the order they happened.
public enum TabChange: Sendable, Equatable {
    /// The whole open session after a change. A later one supersedes an earlier one.
    case session(TabSession)
    /// These tabs moved to the archive at `at`.
    case archive([TabEntry], at: Date)
    /// These archived tabs were restored: they leave the archive, whatever happens to them next.
    case unarchive([TabID])
    /// Delete these archived tabs; nil deletes the whole archive.
    case deleteArchived([TabID]?)
    /// Delete archived tabs (of every profile) that moved to the archive before this date.
    case pruneArchive(archivedBefore: Date)
    /// A profile was deleted: its archived tabs go with it (its open and recently closed tabs
    /// already left the session).
    case deleteProfile(ProfileID)
}

/// Where `TabStore` sends its changes. Storage's `TabSessionWriter` implements it.
///
/// `enqueue` is called on the main thread after every change, so it must return at once and
/// keep the order; the writing happens elsewhere.
public protocol TabPersistence: Sendable {
    func enqueue(_ change: TabChange)
    /// Writes everything enqueued so far. Call it when the app moves to the background.
    func flush() async
}
