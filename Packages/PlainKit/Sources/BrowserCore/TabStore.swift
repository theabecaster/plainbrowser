import Foundation
import Observation

/// The single owner of tabs (AGENTS.md, "One owner per piece of state"): which tabs are open, in
/// which window and order, what each pane shows, the recently closed stack and moves to and from
/// the archive. The engine's `Tab` objects and web views are keyed by the same ids, and the shell
/// keeps them in step with this store.
///
/// Every change is synchronous and in memory; persistence gets an ordered change through
/// `TabPersistence.enqueue` and writes off the main thread. Private tabs live in their own list
/// per window and are never handed to persistence.
///
/// Signposts (`tab.open`, `tab.close`, `tab.select`, `tab.archive`, ...) are emitted by the shell
/// around these calls: BrowserCore is Foundation-only.
@MainActor
@Observable
public final class TabStore {
    /// Windows in order. There is always at least one.
    public private(set) var windows: [TabWindow]
    /// Every open tab, regular and private, by id.
    public private(set) var tabs: [TabID: TabEntry]
    /// Oldest first; `reopenLastClosed` takes the last.
    public private(set) var recentlyClosed: [ClosedTabBatch]
    /// Profiles in the switcher's order, Personal first. There is always at least Personal.
    public private(set) var profiles: [Profile]
    /// Fallback tabs: the empty tab Plain made where a list's last tab closed, or at launch with
    /// none (docs/state-rules.md, principle 1: a window always shows a tab). Reopen and content
    /// arriving from outside fill it instead of adding a tab; an empty tab the user opened is
    /// never filled. A tab stops being one once something loads in it. When another tab of its
    /// list shows in its place, it goes with no trace (it held nothing, and the user never opened
    /// it: left in the list it was a New Tab nobody asked for, lane fix-phantom-new-tabs). Memory
    /// only: a relaunch brings it back as an ordinary empty tab.
    public private(set) var fallbackTabIDs: Set<TabID> = []
    /// Empty halves: the empty tab Plain made for a split's empty pane (a split's pane is never
    /// nil, docs/research/tab-model-2026-11-30.md, section 4). A tab chosen into that pane takes
    /// its place, as a chosen tab filled the empty pane before, and the empty half goes with no
    /// trace. It stops being one once something loads in it. Memory only: at launch an empty tab
    /// in a split on screen is one again, since it stands where the empty pane stood.
    public private(set) var emptyHalfTabIDs: Set<TabID> = []
    /// Profiles this store named (made, renamed, or named by iCloud sync) and deleted: a store
    /// that takes over from it (`AppTabs`, a session read late) keeps those changes over its own.
    /// Memory only.
    @ObservationIgnored public private(set) var namedProfileIDs: Set<ProfileID> = []
    @ObservationIgnored public private(set) var deletedProfileIDs: Set<ProfileID> = []

    /// The engine's answer to "must this tab stay open?": playing media, in picture in picture or
    /// fullscreen, capturing camera or microphone, or downloading. Such tabs are never archived.
    @ObservationIgnored public var isTabInUse: ((TabID) -> Bool)?
    /// Whether a load asked for in the tab still waits to start (the saved cookies, a restore),
    /// from the engine (`Tab.askedURL`). Such a tab is no untouched empty half: another tab
    /// chosen does not take its pane. Its fallback and empty-half marks stay, so a Stop before the
    /// load went out leaves it as it was.
    @ObservationIgnored public var isLoadWaiting: (TabID) -> Bool = { _ in false }
    /// Whether the engine's tab shows or loads something (a page, a load under way, an error
    /// page): its address reaches the store a turn later (`TabWatch`), so an entry with no address
    /// is no proof the tab is empty. Plain never lets such a tab go as an empty one.
    @ObservationIgnored public var holdsContent: (TabID) -> Bool = { _ in false }

    /// Tabs the archive passes moved since the switcher last said so, by profile (D5 of
    /// docs/research/tab-model-2026-11-30.md): the switcher says "3 tabs archived" once, then the
    /// count clears (`takeArchiveNotice(for:)`). In memory only: a relaunch never repeats it.
    /// True while a window's archive pass runs: the archive's room is counted once per pass, so a
    /// second window's pass waits for the next (it covers every window's tabs anyway).
    @ObservationIgnored public var isArchivePassRunning = false
    /// Goes up each time this store changes what the archive holds (a pass moved tabs, a tab came
    /// back, tabs were deleted): every window compares it, so one emptied in one window is never
    /// offered in another (W14e of the bug audit).
    @ObservationIgnored public private(set) var archiveRevision = 0
    /// Archived tabs that left the archive in this run (restored or deleted) and were not archived
    /// again since: a second restore of one (another window's list, read before it left) brings
    /// back nothing new (W14d of the bug audit). In memory only: a relaunch reads the archive anew.
    @ObservationIgnored private var leftArchive: Set<TabID> = []
    /// The latest prune's cutoff: rows archived before it are gone (`pruneArchive`).
    @ObservationIgnored private var prunedBefore: Date?
    /// When the whole archive was last deleted: rows archived until then are gone (`clearArchive`).
    @ObservationIgnored private var clearedAt: Date?
    @ObservationIgnored public private(set) var unannouncedArchived: [ProfileID: Int] = [:]

    @ObservationIgnored private let persistence: (any TabPersistence)?
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var windowOfTab: [TabID: WindowID] = [:]

    /// A store holding `session` (from `AppDatabase.loadTabSession()`), or an empty window.
    public init(
        session: TabSession = .empty,
        persistence: (any TabPersistence)? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.persistence = persistence
        self.now = now
        let profiles = Self.normalizedProfiles(session.profiles)
        let known = Set(profiles.map(\.id))
        var entries: [TabID: TabEntry] = [:]
        entries.reserveCapacity(session.tabs.count)
        // A tab of a profile that is gone never comes back, not even in another profile: its
        // pages belonged to that profile's logins.
        for entry in session.tabs where !entry.isPrivate && known.contains(entry.profileID) {
            entries[entry.id] = entry
        }
        var placed: [TabID: WindowID] = [:]
        placed.reserveCapacity(entries.count)
        var windows: [TabWindow] = []
        for stored in session.windows where !windows.contains(where: { $0.id == stored.id }) {
            var ids: [TabID] = []
            ids.reserveCapacity(stored.tabIDs.count)
            for id in stored.tabIDs where entries[id] != nil && placed[id] == nil {
                placed[id] = stored.id
                ids.append(id)
            }
            let panes = stored.panes.prefix(FixedChoices.maxPanesPerWindow).map { id in
                id.flatMap { placed[$0] == stored.id ? $0 : nil }
            }
            let profile = known.contains(stored.profileID) ? stored.profileID : Profile.defaultID
            windows.append(TabWindow(
                id: stored.id, tabIDs: ids, panes: panes, focusedPane: stored.focusedPane, profileID: profile,
                splits: stored.splits
            ))
        }
        if windows.isEmpty { windows.append(TabWindow()) }
        // Sessions saved before splits were list entries (docs/research/tab-model-2026-11-30.md,
        // section 4, lane 7): a split's empty pane was nil. It is an empty tab now, beside its
        // partner in the list, so the split the user had open comes back whole, as an entry.
        for index in windows.indices where windows[index].panes.count == 2 {
            let panes = windows[index].panes
            guard let page = panes.compactMap({ $0 }).first, panes.contains(nil), let partner = entries[page],
                  let position = windows[index].tabIDs.firstIndex(of: page) else { continue }
            let date = now()
            let empty = TabEntry(profileID: partner.profileID, createdAt: date, lastActiveAt: date)
            entries[empty.id] = empty
            placed[empty.id] = windows[index].id
            windows[index].tabIDs.insert(empty.id, at: position + 1)
            windows[index].panes = panes.map { $0 ?? empty.id }
        }
        // Tabs no window lists (an older database, or a damaged one) join the first window.
        let unplaced = session.tabs.filter { entries[$0.id] != nil && placed[$0.id] == nil }
        for entry in unplaced {
            placed[entry.id] = windows[0].id
            windows[0].tabIDs.append(entry.id)
        }
        for index in windows.indices {
            Self.normalizePinned(&windows[index].tabIDs, entries: entries)
            // A tab shown in two panes would need two web views; keep the first.
            var seen = Set<TabID>()
            for pane in windows[index].panes.indices {
                if let id = windows[index].panes[pane], !seen.insert(id).inserted {
                    windows[index].panes[pane] = nil
                }
            }
        }
        self.windows = windows
        tabs = entries
        windowOfTab = placed
        self.profiles = profiles
        recentlyClosed = Array(Self.batches(session.recentlyClosed, keeping: known).suffix(FixedChoices.recentlyClosedLimit))
        // Saved splits are checked like everything else read back (`settleSplits`, rule 1).
        for index in self.windows.indices { settleSplits(index) }
        // The regular tab on screen is always of the window's profile (F14 of the tab model): a
        // window whose page is another profile's (a tab opened by a link before the saved tabs were
        // read, in the profile known then) takes that page's profile, so New Tab never opens in a
        // profile other than the page's.
        for index in self.windows.indices {
            if let id = self.windows[index].selectedTabID, let entry = entries[id], !entry.isPrivate {
                self.windows[index].profileID = entry.profileID
            }
        }
        for window in self.windows where window.shownSplit != nil {
            for id in window.panes.compactMap({ $0 }) where tabs[id]?.url == nil { emptyHalfTabIDs.insert(id) }
        }
    }

    // MARK: Reading

    public func window(_ id: WindowID) -> TabWindow? {
        windows.first { $0.id == id }
    }

    /// The window a tab is in.
    public func windowID(of tab: TabID) -> WindowID? {
        windowOfTab[tab]
    }

    /// A window's tabs in order: the regular tabs of one profile (the window's own unless
    /// `profile` names another), or its private tabs, which are one list for every profile.
    public func tabs(in window: WindowID, private isPrivate: Bool = false, profile: ProfileID? = nil) -> [TabEntry] {
        guard let window = self.window(window) else { return [] }
        if isPrivate { return window.privateTabIDs.compactMap { tabs[$0] } }
        let profile = profile ?? window.profileID
        return window.tabIDs.compactMap { id in tabs[id].flatMap { $0.profileID == profile ? $0 : nil } }
    }

    /// A window's list as entries (docs/research/tab-model-2026-11-30.md, section 4): the tabs of
    /// `tabs(in:private:profile:)` in order, a split's two tabs folded into one entry at the place
    /// of its left half. Every split's halves are one mode and one profile and sit together in
    /// the list (`settleSplits`), so a list shows a split whole or not at all.
    public func entries(in window: WindowID, private isPrivate: Bool = false, profile: ProfileID? = nil) -> [WindowEntry] {
        let listed = tabs(in: window, private: isPrivate, profile: profile).map(\.id)
        guard let splits = self.window(window)?.splits, !splits.isEmpty else { return listed.map(WindowEntry.tab) }
        let shown = Set(listed)
        var splitOfTab: [TabID: TabSplit] = [:]
        for split in splits where split.tabs.allSatisfy(shown.contains) {
            for tab in split.tabs { splitOfTab[tab] = split }
        }
        var placed = Set<UUID>()
        var result: [WindowEntry] = []
        result.reserveCapacity(listed.count)
        for id in listed {
            guard let split = splitOfTab[id] else {
                result.append(.tab(id))
                continue
            }
            if placed.insert(split.id).inserted { result.append(.split(split)) }
        }
        return result
    }

    /// The entry `tab` belongs to: its split, else the tab alone. Nil for a tab not open.
    public func entry(of tab: TabID) -> WindowEntry? {
        guard tabs[tab] != nil, let windowID = windowOfTab[tab], let window = window(windowID) else { return nil }
        return window.split(of: tab).map(WindowEntry.split) ?? .tab(tab)
    }

    /// The window's profile: new tabs open in it and the gallery opens on its tabs.
    public func profileID(of window: WindowID) -> ProfileID {
        self.window(window)?.profileID ?? Profile.defaultID
    }

    public func profile(_ id: ProfileID) -> Profile? {
        profiles.first { $0.id == id }
    }

    /// The tab in the window's focused pane.
    public func selectedTabID(in window: WindowID) -> TabID? {
        self.window(window)?.selectedTabID
    }

    /// Tabs on screen in any pane of any window. They are never archived.
    public var visibleTabIDs: Set<TabID> {
        Set(windows.flatMap { $0.panes.compactMap { $0 } })
    }

    // MARK: Windows

    /// Adds an empty window (a new scene) and returns its id. A window with `id` already in the
    /// store is left as it is.
    @discardableResult
    public func addWindow(id: WindowID = WindowID()) -> WindowID {
        guard windowIndex(id) == nil else { return id }
        windows.append(TabWindow(id: id))
        saveSession()
        return id
    }

    /// Moves every tab of `source` to the end of `target`'s lists and removes `source`: a window
    /// whose scene is gone for good joins one that has a scene, so no tab is left where no window
    /// shows it. `target`'s panes stay as they are. Its fallbacks (the empty tab Plain made, as for
    /// a New Window opened empty, untouched) are not the user's and not the target window's: they
    /// go with no trace instead of joining as New Tabs nobody opened there (lane
    /// fix-phantom-new-tabs). Every other tab comes along, an empty one the user opened too (an
    /// idle one leaves with the archive pass, `closeIdleEmptyTabs`).
    public func mergeWindow(_ source: WindowID, into target: WindowID) {
        guard source != target, let from = windowIndex(source), windowIndex(target) != nil else { return }
        for id in windows[from].tabIDs + windows[from].privateTabIDs
        where fallbackTabIDs.contains(id) && isUntouchedEmpty(id) && tabs[id]?.isPinned != true && windows[from].split(of: id) == nil {
            removeEmptyHalf(id, windowIndex: from)
        }
        let moving = windows.remove(at: from)
        let index = windowIndex(target)!
        windows[index].tabIDs += moving.tabIDs
        windows[index].privateTabIDs += moving.privateTabIDs
        windows[index].splits += moving.splits
        Self.normalizePinned(&windows[index].tabIDs, entries: tabs)
        for id in moving.tabIDs + moving.privateTabIDs { windowOfTab[id] = target }
        settleSplits(index)
        saveSession()
    }

    /// Closes a window: its regular tabs become one recently closed batch, its private tabs are
    /// gone. The last window is emptied instead, so the store always has one.
    public func closeWindow(_ id: WindowID) {
        guard let index = windowIndex(id) else { return }
        let window = windows[index]
        recordClosed(window.tabIDs, from: window)
        for tab in window.tabIDs + window.privateTabIDs {
            tabs[tab] = nil
            windowOfTab[tab] = nil
            fallbackTabIDs.remove(tab)
            emptyHalfTabIDs.remove(tab)
        }
        clearOpeners(of: Set(window.tabIDs + window.privateTabIDs))
        if windows.count == 1 {
            windows[0] = TabWindow(id: id)
        } else {
            windows.remove(at: index)
        }
        saveSession()
    }

    // MARK: Tabs

    /// Opens a tab and returns its id.
    ///
    /// - A tab with an opener goes right after the opener and the tabs it already opened, and is
    ///   private when the opener is.
    /// - Other tabs go at the end of the window's list.
    /// - In the foreground it shows in `pane` (default: the focused pane).
    /// - `id` is for a tab the engine already made (a popup); new tabs get a fresh one.
    /// - It belongs to its opener's profile, else `profile`, else the window's.
    @discardableResult
    public func open(
        _ url: URL? = nil, title: String? = nil, in window: WindowID? = nil, opener: TabID? = nil,
        inBackground: Bool = false, isPrivate: Bool = false, pane: Int? = nil, profile: ProfileID? = nil,
        id: TabID = TabID()
    ) -> TabID {
        let openerEntry = opener.flatMap { tabs[$0] }
        let isPrivate = isPrivate || openerEntry?.isPrivate == true
        let windowID = window.flatMap { windowIndex($0) != nil ? $0 : nil }
            ?? opener.flatMap { windowOfTab[$0] }
            ?? windows[0].id
        let index = windowIndex(windowID)!
        let date = now()
        let profileID = openerEntry?.profileID
            ?? profile.flatMap { self.profile($0)?.id }
            ?? windows[index].profileID
        // Only a profile named by the caller (New Tab in the switcher's list of that profile) may
        // move the window to it. A child of another profile's tab (a late popup of a page left
        // behind) opens in the background instead (F14 of the tab model).
        let inBackground = inBackground
            || (!isPrivate && profileID != windows[index].profileID && profile != profileID)
        let entry = TabEntry(
            id: id, url: url, title: title, openerID: openerEntry?.id, isPrivate: isPrivate, profileID: profileID,
            createdAt: date
        )
        tabs[entry.id] = entry
        windowOfTab[entry.id] = windowID

        // A split's two halves sit together in the list (one entry, one switcher card): a tab is
        // never put between them.
        let splits = windows[index].splits
        func isSplitPair(_ a: TabID, _ b: TabID) -> Bool {
            splits.contains { $0.tabs.contains(a) && $0.tabs.contains(b) }
        }
        func insert(into list: inout [TabID]) {
            var position = list.count
            if FixedChoices.childTabsOpenNextToOpener, let opener = openerEntry?.id,
               let openerIndex = list.firstIndex(of: opener) {
                position = openerIndex + 1
                // A child of a split's left half goes after the whole split.
                if position < list.count, isSplitPair(opener, list[position]) { position += 1 }
                while position < list.count, tabs[list[position]]?.openerID == opener {
                    position += 1
                }
                if position > 0, position < list.count, isSplitPair(list[position - 1], list[position]) {
                    position += 1
                }
            }
            if !isPrivate { position = max(position, pinnedCount(list)) }
            list.insert(entry.id, at: position)
        }
        if isPrivate {
            insert(into: &windows[index].privateTabIDs)
        } else {
            insert(into: &windows[index].tabIDs)
        }
        if !inBackground {
            show(entry.id, inPane: pane, windowIndex: index)
        }
        if !isPrivate || !inBackground { saveSession() }
        return entry.id
    }

    /// Opens a list's fallback tab (`fallbackTabIDs`): an empty tab of that mode (and, for a
    /// regular one, that profile) at the end of the list, shown in the focused pane.
    @discardableResult
    public func openFallback(in window: WindowID, private isPrivate: Bool, profile: ProfileID? = nil) -> TabID {
        let id = open(in: window, isPrivate: isPrivate, profile: profile)
        fallbackTabIDs.insert(id)
        return id
    }

    /// The tab left its first page: closing it picks its neighbour, not its opener (docs/state-
    /// rules.md, "Closing a tab": the opener is Next only for a child still on its first page).
    public func forgetOpener(of id: TabID) {
        guard tabs[id]?.openerID != nil else { return }
        tabs[id]?.openerID = nil
    }

    /// Marks an empty tab as its list's fallback (a lone empty tab restored at launch stands where
    /// "no tab" stood, as the one Plain makes).
    public func markFallback(_ id: TabID) {
        guard let entry = tabs[id], entry.url == nil else { return }
        fallbackTabIDs.insert(id)
    }

    /// The user took the fallback as their own (New Tab on it): an ordinary empty tab from now on.
    public func endFallback(_ id: TabID) {
        fallbackTabIDs.remove(id)
    }

    /// The tab is its list's fallback: an empty tab Plain made, still untouched.
    public func isFallback(_ id: TabID) -> Bool {
        fallbackTabIDs.contains(id)
    }

    /// The list's fallback when it is all the list holds: the list has no tab of the user's
    /// (docs/state-rules.md, principle 1, "no tabs"). Closing a list's last tab, regular or
    /// private, ends here; the switcher, the sidebar and the bar count no tab for it, and a New
    /// Tab of that list takes it instead of adding one beside it. Nil when the list holds
    /// anything else.
    public func loneFallback(in window: WindowID, private isPrivate: Bool, profile: ProfileID? = nil) -> TabID? {
        let list = tabs(in: window, private: isPrivate, profile: profile)
        guard list.count == 1, fallbackTabIDs.contains(list[0].id) else { return nil }
        return list[0].id
    }

    /// The tabs the user has in a list: none while it holds only its fallback (`loneFallback`).
    public func userTabCount(in window: WindowID, private isPrivate: Bool, profile: ProfileID? = nil) -> Int {
        loneFallback(in: window, private: isPrivate, profile: profile) == nil
            ? tabs(in: window, private: isPrivate, profile: profile).count : 0
    }

    /// Shows a tab in a pane of its window and focuses that pane. Without `pane`, a tab already on
    /// screen just gets focus; a tab of a split that is not on screen brings its split; any other
    /// tab shows alone when a split is on screen (the split stays a pair, off screen), else in the
    /// focused pane. With `pane`, a tab already in the other pane trades places with what `pane`
    /// showed.
    /// `pickingProfile`: the user picked the tab in a list of its profile (the switcher), so the
    /// window may move to that profile. Otherwise a regular tab of another profile than the
    /// window's is not shown: the window's profile changes only by an explicit pick (F14 of the
    /// tab model).
    public func select(_ id: TabID, pane: Int? = nil, pickingProfile: Bool = false) {
        guard let windowID = windowOfTab[id], let index = windowIndex(windowID), let entry = tabs[id] else { return }
        guard pickingProfile || entry.isPrivate || entry.profileID == windows[index].profileID else { return }
        show(id, inPane: pane, windowIndex: index)
        saveSession()
    }

    /// Closes a tab. A pane that showed it shows the tab's opener when that is still open and not
    /// in the other pane, else the next tab, else the previous one, else the start page. A half of
    /// the split on screen takes its pane with it: the other half fills the window.
    public func close(_ id: TabID) {
        close([id])
    }

    /// Closes tabs as one action: one recently closed batch, reopened together.
    public func close(_ ids: [TabID]) {
        guard !closeTabs(ids).isEmpty else { return }
        saveSession()
    }

    /// Removes a tab without a trace: no recently closed batch, nothing to reopen. For an empty tab
    /// whose New Tab was cancelled (its field closed untouched) or that Leave Private replaced
    /// (docs/state-rules.md, principle 7). A pane that showed it is filled as for `close`, or left
    /// on the start page with `refillingPane: false`.
    public func discard(_ id: TabID, refillingPane: Bool = true) {
        guard let windowID = windowOfTab[id], let index = windowIndex(windowID), let entry = tabs[id] else { return }
        let before = Set(windows[index].panes.compactMap { $0 })
        remove(id, windowIndex: index)
        if !refillingPane { clearRefilledPanes(index, shownBefore: before) }
        clearOpeners(of: [id])
        if !entry.isPrivate { saveSession() }
    }

    /// Close All Tabs: every regular tab of one profile (the window's unless `profile` names
    /// another) except pinned ones, or every private tab, as one batch that Reopen Closed Tab
    /// brings back. Panes that showed them show the start page.
    public func closeAllTabs(in window: WindowID, private isPrivate: Bool = false, profile: ProfileID? = nil) {
        guard let index = windowIndex(window) else { return }
        let ids = isPrivate
            ? windows[index].privateTabIDs
            : tabs(in: window, profile: profile).map(\.id)
                .filter { !(FixedChoices.closeAllKeepsPinnedTabs && tabs[$0]?.isPinned == true) }
        guard !ids.isEmpty else { return }
        let before = Set(windows[index].panes.compactMap { $0 })
        _ = closeTabs(ids)
        clearRefilledPanes(index, shownBefore: before)
        saveSession()
    }

    /// The tabs Close Other Tabs on `id` keeps: the tabs of its entry (`entry(of:)`), so a split
    /// stays whole, its empty half too (the split is one entry the user sees as one thing, tab
    /// model principle 6).
    public func tabsKept(byCloseOthersOn id: TabID) -> [TabID] {
        guard FixedChoices.closeOthersKeepsSplitPartner else { return [id] }
        return entry(of: id)?.tabIDs ?? [id]
    }

    /// The tabs Close Other Tabs on `id` would close: the rest of its own list in its window (its
    /// mode, and a regular tab's profile), besides the tabs it keeps (`tabsKept(byCloseOthersOn:)`).
    /// Pinned tabs stay, as for Close All. Never the other mode, another profile or another window.
    public func otherTabs(closedByCloseOthersOn id: TabID) -> [TabID] {
        guard let entry = tabs[id], let windowID = windowOfTab[id] else { return [] }
        let kept = Set(tabsKept(byCloseOthersOn: id))
        return tabs(in: windowID, private: entry.isPrivate, profile: entry.profileID).map(\.id).filter { other in
            !kept.contains(other) && !(FixedChoices.closeAllKeepsPinnedTabs && tabs[other]?.isPinned == true)
        }
    }

    /// Close Other Tabs: closes `otherTabs(closedByCloseOthersOn: id)` as one batch that Reopen
    /// Closed Tab brings back whole (private tabs never come back). With `confirmed`, only those of
    /// them: what the menu counted and the question named, never a tab opened since. When the
    /// window showed only tabs that closed, the kept tab takes it (with its split); a tab on
    /// screen that stays (the other mode's, a pinned one) stays. Returns the closed ids.
    @discardableResult
    public func closeOtherTabs(keeping id: TabID, confirmed: [TabID]? = nil) -> [TabID] {
        guard let windowID = windowOfTab[id], let index = windowIndex(windowID) else { return [] }
        var ids = otherTabs(closedByCloseOthersOn: id)
        if let confirmed {
            let named = Set(confirmed)
            ids.removeAll { !named.contains($0) }
        }
        guard !ids.isEmpty else { return [] }
        let before = Set(windows[index].panes.compactMap { $0 })
        let closed = closeTabs(ids)
        clearRefilledPanes(index, shownBefore: before)
        if !before.isDisjoint(with: closed), windows[index].panes.allSatisfy({ $0 == nil }) {
            show(id, inPane: nil, windowIndex: index)
        }
        saveSession()
        return ids
    }

    /// Moves a tab within its list (its profile's tabs, or the private ones), so it sits at
    /// `destination` in that list. Pinned tabs stay before unpinned ones.
    public func move(_ id: TabID, to destination: Int) {
        guard let windowID = windowOfTab[id], let index = windowIndex(windowID), let entry = tabs[id] else { return }
        if !entry.isPrivate {
            // One profile's tabs move among their own places in the window's list; the other
            // profiles' tabs keep theirs.
            let all = windows[index].tabIDs
            let places = all.indices.filter { tabs[all[$0]]?.profileID == entry.profileID }
            var mine = places.map { all[$0] }
            reorder(&mine, id: id, entry: entry, destination: destination, pinnedBound: true)
            var merged = all
            for (place, tab) in zip(places, mine) { merged[place] = tab }
            windows[index].tabIDs = merged
            saveSession()
            return
        }
        reorder(&windows[index].privateTabIDs, id: id, entry: entry, destination: destination, pinnedBound: false)
    }

    /// Moves a tab to `index` of `shown`: its list as a screen shows it, which may leave tabs out
    /// (empty tabs are never a card or a row). The tab lands just before the shown tab that holds
    /// that place after the move, or just after the last shown one. Pinned tabs stay first.
    public func move(_ id: TabID, to index: Int, among shown: [TabID]) {
        guard let windowID = windowOfTab[id], let entry = tabs[id] else { return }
        let without = tabs(in: windowID, private: entry.isPrivate, profile: entry.profileID).map(\.id).filter { $0 != id }
        let others = shown.filter { $0 != id && without.contains($0) }
        let destination: Int
        if others.indices.contains(index), let place = without.firstIndex(of: others[index]) {
            destination = place
        } else if index >= others.count, let last = others.last, let place = without.firstIndex(of: last) {
            destination = place + 1
        } else {
            destination = index
        }
        move(id, to: destination)
    }

    private func reorder(_ list: inout [TabID], id: TabID, entry: TabEntry, destination: Int, pinnedBound: Bool) {
        guard let from = list.firstIndex(of: id) else { return }
        list.remove(at: from)
        var to = min(max(0, destination), list.count)
        if pinnedBound {
            let pinned = pinnedCount(list)
            to = entry.isPinned ? min(to, pinned) : max(to, pinned)
        }
        list.insert(id, at: to)
    }

    // MARK: Profiles

    /// Whether `name` (cleaned) is another profile's name already, ignoring case.
    public func isProfileNameTaken(_ name: String, besides id: ProfileID? = nil) -> Bool {
        guard let clean = Profile.cleanName(name) else { return false }
        return profiles.contains { $0.id != id && $0.name.compare(clean, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
    }

    /// Whether another profile fits (`FixedChoices.maxProfiles`).
    public var canAddProfile: Bool { profiles.count < FixedChoices.maxProfiles }

    /// Adds a profile at the end of the list and returns its id; nil when the name is empty or
    /// taken, or no more fit. It starts with no tabs; nothing switches to it.
    @discardableResult
    public func addProfile(named name: String) -> ProfileID? {
        guard canAddProfile, let clean = Profile.cleanName(name), !isProfileNameTaken(clean) else { return nil }
        let profile = Profile(name: clean)
        profiles.append(profile)
        namedProfileIDs.insert(profile.id)
        saveSession()
        return profile.id
    }

    /// Renames a profile. Returns false when the name is empty or another profile's.
    @discardableResult
    public func renameProfile(_ id: ProfileID, to name: String) -> Bool {
        guard let index = profiles.firstIndex(where: { $0.id == id }), let clean = Profile.cleanName(name),
              !isProfileNameTaken(clean, besides: id) else { return false }
        namedProfileIDs.insert(id)
        guard profiles[index].name != clean else { return true }
        profiles[index].name = clean
        saveSession()
        return true
    }

    /// Profiles made or renamed on another device (iCloud sync, docs/decisions.md): new ones join
    /// the end of the list (the limit is for making one here, not for the user's own profiles from
    /// elsewhere), known ones take the name. Two profiles with one name (made on two devices
    /// before they synced) stay two: the one with the larger id gets " 2", the same on every
    /// device. Returns whether anything changed.
    @discardableResult
    public func applyRemoteProfiles(_ remote: [Profile]) -> Bool {
        var changed = false
        for incoming in remote {
            guard let name = Profile.cleanName(incoming.name) else { continue }
            namedProfileIDs.insert(incoming.id)
            deletedProfileIDs.remove(incoming.id)
            if let index = profiles.firstIndex(where: { $0.id == incoming.id }) {
                if profiles[index].name != name {
                    profiles[index].name = name
                    changed = true
                }
            } else {
                profiles.append(Profile(id: incoming.id, name: name))
                changed = true
            }
        }
        changed = Self.separateClashingNames(&profiles) || changed
        if changed { saveSession() }
        return changed
    }

    /// Gives every profile but the first of a name (by id; Personal always keeps its own) a
    /// numbered name: "Work", "Work 2".
    static func separateClashingNames(_ profiles: inout [Profile]) -> Bool {
        var changed = false
        let order = profiles.indices.sorted { a, b in
            if profiles[a].isDefault != profiles[b].isDefault { return profiles[a].isDefault }
            return profiles[a].id.uuidString < profiles[b].id.uuidString
        }
        var taken: Set<String> = []
        for index in order {
            let key = { (name: String) in name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
            var name = profiles[index].name
            var number = 2
            while taken.contains(key(name)) {
                let suffix = " \(number)"
                name = String(profiles[index].name.prefix(FixedChoices.profileNameLimit - suffix.count)) + suffix
                number += 1
            }
            taken.insert(key(name))
            if name != profiles[index].name {
                profiles[index].name = name
                changed = true
            }
        }
        return changed
    }

    /// Deletes a profile and every tab of it: open ones (no recently closed batch: their data is
    /// gone), recently closed ones and archived ones. Personal can't be deleted. Windows on the
    /// profile move to Personal, and a pane that showed one of its tabs shows Personal's most
    /// recent tab, else the start page. Private tabs stay. Returns the open tabs removed, so
    /// the engine can drop them.
    @discardableResult
    public func deleteProfile(_ id: ProfileID) -> [TabID] {
        guard id != Profile.defaultID, profiles.contains(where: { $0.id == id }) else { return [] }
        var removed: [TabID] = []
        for index in windows.indices {
            // Private tabs stay: they use the private session's store, never the profile's.
            let doomed = windows[index].tabIDs.filter { tabs[$0]?.profileID == id }
            let gone = Set(doomed)
            let emptied = windows[index].panes.indices.filter { windows[index].panes[$0].map(gone.contains) == true }
            for tab in doomed { remove(tab, windowIndex: index) }
            removed += doomed
            if windows[index].profileID == id { windows[index].profileID = Profile.defaultID }
            // Panes the deletion emptied show Personal's latest tab, else the start page.
            // By what the panes show now, not by the indices from before: a pane may have gone
            // with its tab.
            for pane in windows[index].panes.indices where !emptied.isEmpty && windows[index].panes[pane] == nil {
                let shown = Set(windows[index].panes.compactMap { $0 })
                let latest = tabs(in: windows[index].id, profile: Profile.defaultID)
                    .filter { !shown.contains($0.id) }
                    .max { $0.lastActiveAt < $1.lastActiveAt }
                windows[index].panes[pane] = latest?.id
            }
            settleSplits(index)
        }
        clearOpeners(of: Set(removed))
        recentlyClosed = Self.batches(recentlyClosed, keeping: Set(profiles.map(\.id)).subtracting([id]))
        profiles.removeAll { $0.id == id }
        namedProfileIDs.remove(id)
        deletedProfileIDs.insert(id)
        persistence?.enqueue(.deleteProfile(id))
        // Its archive goes too: open archive lists follow.
        archiveRevision += 1
        saveSession()
        return removed
    }

    /// The newest recently closed batch of `profile`: what Reopen Closed Tab brings back there. A
    /// closed window's batch may hold several profiles' tabs: it counts for each of them.
    public func lastClosedBatch(in profile: ProfileID) -> ClosedTabBatch? {
        recentlyClosed.last { $0.tabs.contains { $0.entry.profileID == profile } }
    }

    /// Personal first, then the others once each, in their saved order.
    private static func normalizedProfiles(_ saved: [Profile]) -> [Profile] {
        var seen: Set<ProfileID> = [Profile.defaultID]
        let personal = saved.first { $0.isDefault } ?? .personal
        return [personal] + saved.filter { seen.insert($0.id).inserted }
    }

    /// `batches` with only the tabs of `profiles`; a batch left empty goes.
    private static func batches(_ batches: [ClosedTabBatch], keeping profiles: Set<ProfileID>) -> [ClosedTabBatch] {
        batches.compactMap { batch in
            var batch = batch
            batch.tabs.removeAll { !profiles.contains($0.entry.profileID) }
            return batch.tabs.isEmpty ? nil : batch
        }
    }

    /// Pins or unpins a regular tab. Pinning moves it to the end of the pinned tabs; unpinning to
    /// the start of the others.
    public func setPinned(_ pinned: Bool, for id: TabID) {
        guard var entry = tabs[id], !entry.isPrivate, entry.isPinned != pinned,
              let windowID = windowOfTab[id], let index = windowIndex(windowID) else { return }
        windows[index].tabIDs.removeAll { $0 == id }
        let boundary = pinnedCount(windows[index].tabIDs)
        entry.isPinned = pinned
        tabs[id] = entry
        windows[index].tabIDs.insert(id, at: boundary)
        saveSession()
    }

    /// The page's address and title, from the engine's `Tab`, so they survive a relaunch and the
    /// archive can find them.
    public func updatePage(_ id: TabID, url: URL?, title: String?) {
        guard var entry = tabs[id], entry.url != url || entry.title != title else { return }
        // Something loads in it: a tab of the user's now, never filled by Plain.
        if url != nil {
            fallbackTabIDs.remove(id)
            emptyHalfTabIDs.remove(id)
        }
        entry.url = url
        entry.title = title
        tabs[id] = entry
        if !entry.isPrivate { saveSession() }
    }

    /// The tab's latest thumbnail file, from the engine.
    public func setThumbnail(_ thumbnail: TabThumbnail?, for id: TabID) {
        guard var entry = tabs[id], entry.thumbnail != thumbnail else { return }
        entry.thumbnail = thumbnail
        tabs[id] = entry
        if !entry.isPrivate { saveSession() }
    }

    // MARK: Panes

    /// Splits the window into two panes with `id` in the new one, focused. A tab that was in the
    /// first pane moves, and the first pane shows its neighbour. Does nothing when already split.
    public func split(_ window: WindowID, showing id: TabID?) {
        guard let index = windowIndex(window), windows[index].panes.count < FixedChoices.maxPanesPerWindow else { return }
        if let id, windowOfTab[id] != window { return }
        // A split pairs one profile's tabs (D9): a regular tab of another profile than the window's
        // never opens a split, so it never moves the window to its profile (F14).
        if let id, let entry = tabs[id], !entry.isPrivate, entry.profileID != windows[index].profileID { return }
        windows[index].panes.append(nil)
        if let id {
            show(id, inPane: windows[index].panes.count - 1, windowIndex: index, refillVacated: true)
        } else if let partner = windows[index].panes[0] {
            // A split's empty pane is an empty tab of its partner's mode and profile (section 4).
            let empty = emptyHalf(beside: partner, windowIndex: index)
            windows[index].panes[1] = empty
            windows[index].focusedPane = 1
            settleSplits(index)
        } else {
            windows[index].focusedPane = windows[index].panes.count - 1
        }
        saveSession()
    }

    /// Closes a pane; its tab stays open. The remaining pane is focused. `touching`: the closed
    /// pane's tab counts as seen now (Close Pane); not when the window leaves its mode, so the tab
    /// seen last in that mode stays the one the user was on.
    public func closePane(_ pane: Int, in window: WindowID, touching: Bool = true) {
        guard let index = windowIndex(window), windows[index].panes.count > 1,
              windows[index].panes.indices.contains(pane) else { return }
        if touching, let id = windows[index].panes[pane] { touch(id) }
        // The pair on screen ends with its pane: both are tabs of their own again.
        if let shown = windows[index].shownSplit { windows[index].splits.removeAll { $0.id == shown.id } }
        windows[index].panes.remove(at: pane)
        windows[index].focusedPane = 0
        // The remaining pane's tab decides the window's profile.
        if let id = windows[index].panes[0], let entry = tabs[id], !entry.isPrivate {
            windows[index].profileID = entry.profileID
        }
        settleSplits(index)
        saveSession()
    }

    /// The pane touched last; shared bar buttons act on it, and its tab's profile is the window's.
    public func focusPane(_ pane: Int, in window: WindowID) {
        guard let index = windowIndex(window), windows[index].panes.indices.contains(pane),
              windows[index].focusedPane != pane else { return }
        windows[index].focusedPane = pane
        if let id = windows[index].panes[pane], let entry = tabs[id], !entry.isPrivate {
            windows[index].profileID = entry.profileID
        }
        settleSplits(index)
        saveSession()
    }

    /// Swaps what the two panes show; focus follows its tab.
    public func swapPanes(in window: WindowID) {
        guard let index = windowIndex(window), windows[index].panes.count == 2 else { return }
        windows[index].panes.swapAt(0, 1)
        windows[index].focusedPane = 1 - windows[index].focusedPane
        settleSplits(index)
        saveSession()
    }

    // MARK: Splits (docs/research/split-tab-entry.md)

    /// Separate Tabs: the two tabs of a split are tabs of their own again. When the split is on
    /// screen the window shows its focused tab alone.
    public func separate(_ split: UUID, in window: WindowID) {
        guard let index = windowIndex(window), let position = windows[index].splits.firstIndex(where: { $0.id == split })
        else { return }
        let isShown = windows[index].shownSplit?.id == split
        windows[index].splits.remove(at: position)
        if isShown {
            let other = 1 - windows[index].focusedPane
            if let id = windows[index].panes[other] { touch(id) }
            windows[index].panes.remove(at: other)
            windows[index].focusedPane = 0
        }
        settleSplits(index)
        saveSession()
    }

    /// Makes `left` and `right` one split, `right` placed right after `left` in their list, so
    /// the pair stands where `left` was (owner, 2026-12-02: a tab dragged onto another's row in the
    /// sidebar joins it; also the undo of Separate Tabs). `show`: the split takes the screen now
    /// with the `focused` half (0 left, 1 right) focused; otherwise it is an entry off screen
    /// (rule 3 of `settleSplits` still brings it when one of them is on screen). Refused (false)
    /// when the two can't be a split (one tab, another window, another mode or profile: D9), one
    /// of them is in a split already, or they are another profile's than the window's (F14).
    /// `id`: the split's identity, kept when a split moves to another store (`adoptPrivateTabs`),
    /// so a menu opened on it still acts on it.
    @discardableResult
    public func pair(
        _ left: TabID, _ right: TabID, focused: Int, in window: WindowID, show: Bool, id: UUID = UUID()
    ) -> Bool {
        guard let index = windowIndex(window), canPair(left, right, in: window), let entry = tabs[left], let other = tabs[right],
              windows[index].split(of: left) == nil, windows[index].split(of: right) == nil,
              entry.isPrivate || entry.profileID == windows[index].profileID else { return false }
        if entry.isPinned == other.isPinned {
            var list = entry.isPrivate ? windows[index].privateTabIDs : windows[index].tabIDs
            list.removeAll { $0 == right }
            if let at = list.firstIndex(of: left) {
                list.insert(right, at: at + 1)
                if entry.isPrivate {
                    windows[index].privateTabIDs = list
                } else {
                    windows[index].tabIDs = list
                }
            }
        }
        // A tab Plain made to fill the window is the user's once it shares the screen with another.
        fallbackTabIDs.remove(left)
        fallbackTabIDs.remove(right)
        let half = focused == 1 ? 1 : 0
        let split = TabSplit(id: id, tabs: [left, right], focused: half)
        windows[index].splits.append(split)
        if show {
            let focusedTab = half == 1 ? right : left
            endFallbacks(besides: focusedTab, windowIndex: index)
            for old in windows[index].panes.compactMap({ $0 }) where old != left && old != right { touch(old) }
            windows[index].panes = [left, right]
            windows[index].focusedPane = half
            touch(half == 1 ? left : right)
            touch(focusedTab)
        }
        settleSplits(index)
        saveSession()
        return true
    }

    /// Private tabs a window had before the saved session was read, put back in `window`: the
    /// store read from disk never holds them (`early` is the store of that first moment, `source`
    /// its window). They come back whole (opener, dates) in their order with their splits whole,
    /// and the private tab that was on screen shows again (its split with it, that half focused).
    /// Pairing waits until every tab is in, as a split needs both of its halves. `homes`: a tab
    /// named there goes to that window instead, when it is in this store and the tab was neither
    /// on screen nor in a split.
    public func adoptPrivateTabs(
        of source: WindowID, from early: TabStore, into window: WindowID, homes: [TabID: WindowID] = [:]
    ) {
        guard let earlyWindow = early.window(source), windowIndex(window) != nil else { return }
        let held = Set(earlyWindow.panes.compactMap { $0 } + earlyWindow.splits.flatMap(\.tabs))
        for entry in early.tabs(in: source, private: true) {
            let home = homes[entry.id].flatMap { held.contains(entry.id) || windowIndex($0) == nil ? nil : $0 }
            restorePrivateTabs([entry], in: home ?? window)
        }
        for split in earlyWindow.splits where split.tabs.count == 2 && split.tabs.allSatisfy({ early.tabs[$0]?.isPrivate == true }) {
            pair(split.tabs[0], split.tabs[1], focused: split.focused, in: window, show: false, id: split.id)
        }
        if let id = early.selectedTabID(in: source), early.tabs[id]?.isPrivate == true, tabs[id] != nil { select(id) }
    }

    /// Takes `early`'s empty halves for its tabs this store holds (a store that took over from it):
    /// `init` counts every empty tab of a split on screen as one, which an empty tab the user
    /// paired is not, and none off screen, which a split's empty half off screen still is.
    public func keepEmptyHalves(of early: TabStore) {
        for id in early.tabs.keys where tabs[id] != nil {
            if early.emptyHalfTabIDs.contains(id), tabs[id]?.url == nil {
                emptyHalfTabIDs.insert(id)
            } else {
                emptyHalfTabIDs.remove(id)
            }
        }
    }

    /// Private tabs a relaunch brings back (docs/decisions.md, "Private tabs come back, locked"),
    /// at the end of `window`'s private list (the first window when it is gone), in their order,
    /// off screen: a launch is never private. A tab already in the store stays as it is.
    public func restorePrivateTabs(_ entries: [TabEntry], in window: WindowID) {
        guard let index = windowIndex(window) ?? windows.indices.first else { return }
        for entry in entries where entry.isPrivate && tabs[entry.id] == nil {
            tabs[entry.id] = entry
            windowOfTab[entry.id] = windows[index].id
            windows[index].privateTabIDs.append(entry.id)
        }
    }

    /// Swap Sides for a split, on screen (as `swapPanes`) or not.
    public func swapSplit(_ split: UUID, in window: WindowID) {
        guard let index = windowIndex(window), let position = windows[index].splits.firstIndex(where: { $0.id == split })
        else { return }
        if windows[index].shownSplit?.id == split { return swapPanes(in: window) }
        windows[index].splits[position].tabs.swapAt(0, 1)
        windows[index].splits[position].focused = 1 - windows[index].splits[position].focused
        let swapped = windows[index].splits[position]
        seat(swapped, in: &windows[index])
        saveSession()
    }

    /// Moves a split's two tabs together so they sit at `index` of `shown` (their list as a screen
    /// shows it, as `move(_:to:among:)`), left then right. A pinned half and an unpinned one each
    /// stay in their own part of the list.
    public func moveSplit(_ split: UUID, in window: WindowID, to index: Int, among shown: [TabID]) {
        guard let position = self.window(window)?.splits.firstIndex(where: { $0.id == split }),
              let pair = self.window(window)?.splits[position].tabs, pair.count == 2 else { return }
        let others = shown.filter { !pair.contains($0) }
        move(pair[0], to: index, among: others)
        // Right after its partner, wherever the pinned bound let that land.
        var withLeft = others
        withLeft.insert(pair[0], at: min(max(0, index), others.count))
        move(pair[1], to: min(max(0, index), others.count) + 1, among: withLeft)
    }

    /// Keeps `splits` and `panes` in step after any change of either (one place for the rules).
    /// Running it again changes nothing.
    /// 1. A split is two different tabs of this window, of one mode (both private or both
    ///    regular) and, when regular, one profile (D9), each in one split only; any other is gone
    ///    (a split of two profiles saved before D9 separates on load).
    /// 2. Two tabs on screen are a split, in pane order, and sit together in the list; a split
    ///    either was in before is gone. Tabs that can't be a split (rule 1) never share the
    ///    screen: the focused one stays.
    /// 3. A tab on screen whose split is not on screen brings it: the panes become that split
    ///    (the tab a closed tab hands its pane to, a reopened tab).
    private func settleSplits(_ index: Int) {
        var window = windows[index]
        let windowID = window.id
        var used = Set<TabID>()
        var ids = Set<UUID>()
        window.splits.removeAll { split in
            guard split.tabs.count == 2, canPair(split.tabs[0], split.tabs[1], in: windowID),
                  !used.contains(split.tabs[0]), !used.contains(split.tabs[1]), ids.insert(split.id).inserted
            else { return true }
            used.formUnion(split.tabs)
            return false
        }
        for position in window.splits.indices where !(0...1).contains(window.splits[position].focused) {
            window.splits[position].focused = 0
        }
        if window.panes.count == 2, let left = window.panes[0], let right = window.panes[1] {
            if !canPair(left, right, in: window.id) {
                window.panes = [window.panes[window.focusedPane]]
                window.focusedPane = 0
            } else if let position = window.splits.firstIndex(where: { Set($0.tabs) == [left, right] }) {
                window.splits[position].tabs = [left, right]
                window.splits[position].focused = window.focusedPane
                let seated = window.splits[position]
                seat(seated, in: &window)
            } else {
                window.splits.removeAll { $0.tabs.contains(left) || $0.tabs.contains(right) }
                let split = TabSplit(tabs: [left, right], focused: window.focusedPane)
                window.splits.append(split)
                seat(split, in: &window)
            }
        }
        // Two start pages side by side are one start page.
        if window.panes.count == 2, window.panes.allSatisfy({ $0 == nil }) {
            window.panes = [nil]
            window.focusedPane = 0
        }
        if window.shownSplit == nil {
            let onScreen = ([window.panes[window.focusedPane]] + window.panes).compactMap { $0 }
            if let id = onScreen.first(where: { window.split(of: $0) != nil }),
               let position = window.splits.firstIndex(where: { $0.tabs.contains(id) }) {
                let focused = window.splits[position].tabs.firstIndex(of: id) ?? 0
                window.splits[position].focused = focused
                window.panes = window.splits[position].tabs
                window.focusedPane = focused
                let seated = window.splits[position]
                seat(seated, in: &window)
            }
        }
        windows[index] = window
    }

    /// Whether two tabs may be a split: different tabs of `window`, both private or both regular,
    /// and two regular ones of one profile (owner, D9 A, 2026-11-30: a split pairs tabs of one
    /// profile only, so one window is signed in as one person).
    private func canPair(_ left: TabID, _ right: TabID, in window: WindowID) -> Bool {
        guard left != right, let a = tabs[left], let b = tabs[right] else { return false }
        return windowOfTab[left] == window && windowOfTab[right] == window && a.isPrivate == b.isPrivate
            && (a.isPrivate || a.profileID == b.profileID)
    }

    /// Whether `tab` may share the screen with the tab on screen in `window`'s focused pane as one
    /// split: Open in Other Pane offers only these (one mode, one profile: D9).
    public func canPairWithShown(_ tab: TabID, in window: WindowID) -> Bool {
        guard let shown = self.window(window)?.selectedTabID else { return tabs[tab] != nil }
        return shown == tab || canPair(shown, tab, in: window)
    }

    /// A new empty tab for a split's empty half: `partner`'s mode and profile, right after it in
    /// the list (`before`: right before it), not shown yet. The caller puts it in its pane.
    private func emptyHalf(beside partner: TabID, windowIndex index: Int, before: Bool = false) -> TabID {
        let date = now()
        let partnerEntry = tabs[partner]
        let isPrivate = partnerEntry?.isPrivate == true
        let entry = TabEntry(
            isPrivate: isPrivate, profileID: partnerEntry?.profileID ?? windows[index].profileID, createdAt: date
        )
        tabs[entry.id] = entry
        windowOfTab[entry.id] = windows[index].id
        emptyHalfTabIDs.insert(entry.id)
        if isPrivate {
            let at = windows[index].privateTabIDs.firstIndex(of: partner).map { before ? $0 : $0 + 1 }
            windows[index].privateTabIDs.insert(entry.id, at: at ?? windows[index].privateTabIDs.count)
        } else {
            let at = windows[index].tabIDs.firstIndex(of: partner).map { before ? $0 : $0 + 1 }
                .map { max($0, pinnedCount(windows[index].tabIDs)) }
            windows[index].tabIDs.insert(entry.id, at: at ?? windows[index].tabIDs.count)
        }
        return entry.id
    }

    /// Puts a split's tabs next to each other in their list, left then right, at the place of the
    /// first of them: Separate Tabs then parts the entry in place, and the switcher shows them as
    /// neighbours. Not a pinned tab with an unpinned one, or tabs of two profiles: each stays in
    /// its own part of the list.
    private func seat(_ split: TabSplit, in window: inout TabWindow) {
        guard split.tabs.count == 2, let left = tabs[split.tabs[0]], let right = tabs[split.tabs[1]],
              left.isPinned == right.isPinned, left.isPrivate || left.profileID == right.profileID else { return }
        var list = left.isPrivate ? window.privateTabIDs : window.tabIDs
        guard let first = list.firstIndex(of: left.id), let second = list.firstIndex(of: right.id), second != first + 1
        else { return }
        let place = min(first, second)
        list.removeAll { $0 == left.id || $0 == right.id }
        list.insert(contentsOf: [left.id, right.id], at: min(place, list.count))
        if left.isPrivate {
            window.privateTabIDs = list
        } else {
            window.tabIDs = list
        }
    }

    /// After tabs closed with "panes that showed them show the start page": a pane now showing a
    /// tab that was not on screen before (the tab a closed one handed its pane to) is emptied. A
    /// tab that was on screen and stays open keeps its pane.
    private func clearRefilledPanes(_ index: Int, shownBefore: Set<TabID>) {
        for pane in windows[index].panes.indices {
            if let id = windows[index].panes[pane], !shownBefore.contains(id) { windows[index].panes[pane] = nil }
        }
        // A refill may have brought a whole split: one start-page pane is enough.
        if windows[index].panes.allSatisfy({ $0 == nil }) {
            windows[index].panes = [nil]
            windows[index].focusedPane = 0
        }
        settleSplits(index)
    }

    // MARK: Recently closed

    /// Reopens the last closed batch (of `profile`, when given) where it was: after the tab that
    /// preceded it when that is still open, else at its old index. Tabs that were on screen show
    /// again, else the first. Returns the reopened ids in order. With `window`, that profile's last
    /// batch closed in the window comes first; tabs whose window is gone come back in `window`.
    @discardableResult
    public func reopenLastClosed(in profile: ProfileID? = nil, window: WindowID? = nil) -> [TabID] {
        // A closed window's batch may hold several profiles' tabs: it is a batch of each of them.
        let candidates = profile.map { id in recentlyClosed.filter { $0.tabs.contains { $0.entry.profileID == id } } }
            ?? recentlyClosed
        let mine = window.flatMap { id in candidates.last { $0.tabs.contains { $0.windowID == id } } }
        guard let batch = mine ?? candidates.last else { return [] }
        return reopenClosed(batch.id, fallbackWindow: window, profile: profile)
    }

    /// Whether a closed batch holds a tab of `profile` (a closed window's batch may hold several
    /// profiles' tabs; any other close holds one profile's).
    public func closedBatch(_ batchID: UUID, holds profile: ProfileID) -> Bool {
        recentlyClosed.last { $0.id == batchID }?.tabs.contains { $0.entry.profileID == profile } == true
    }

    /// Reopens one closed batch, as `reopenLastClosed` does, wherever it is in the stack: a Reopen
    /// offer brings back exactly the close it was made for. Nothing when that batch is gone.
    /// `fallbackWindow` takes tabs whose window is gone (default: the first window).
    /// `profile`: only a batch of that profile comes back; another profile's stays on the stack, so
    /// an undo never moves the window to a profile the user did not pick (F14 of the tab model).
    /// Its tabs show only in a window of their profile; anywhere else, or with `inBackground` (the
    /// switcher's Reopen in another profile's list), they come back to their list without showing:
    /// opening the card there is the pick (owner, 2026-12-01).
    @discardableResult
    public func reopenClosed(
        _ batchID: UUID, fallbackWindow: WindowID? = nil, profile: ProfileID? = nil, inBackground: Bool = false
    ) -> [TabID] {
        guard let position = recentlyClosed.lastIndex(where: { $0.id == batchID }) else { return [] }
        if let profile, !recentlyClosed[position].tabs.contains(where: { $0.entry.profileID == profile }) { return [] }
        let batch = recentlyClosed.remove(at: position)
        let date = now()
        var reopened: [TabID] = []
        var toShow: [ClosedTab] = []
        for closed in batch.tabs where tabs[closed.entry.id] == nil {
            let fallback = fallbackWindow.flatMap { windowIndex($0) != nil ? $0 : nil } ?? windows[0].id
            let windowID = windowIndex(closed.windowID) != nil ? closed.windowID : fallback
            let index = windowIndex(windowID)!
            var entry = closed.entry
            entry.lastActiveAt = date
            var list = windows[index].tabIDs
            var position = closed.previousTabID.flatMap { list.firstIndex(of: $0).map { $0 + 1 } }
                ?? min(closed.index, list.count)
            let pinned = pinnedCount(list)
            position = entry.isPinned ? min(position, pinned) : max(position, pinned)
            list.insert(entry.id, at: position)
            windows[index].tabIDs = list
            tabs[entry.id] = entry
            windowOfTab[entry.id] = windowID
            reopened.append(entry.id)
            if closed.pane != nil { toShow.append(closed) }
        }
        // Splits closed whole are splits again, before anything shows (a tab shown brings its split).
        // Each comes back with the half that was its own focus, parked or on screen; a batch saved
        // before that was recorded falls back to the window's focus, then the left half.
        var focusedHalf: [TabID: TabID] = [:]
        for (splitID, halves) in Dictionary(grouping: batch.tabs.filter { $0.splitID != nil }, by: { $0.splitID! }) {
            let sides = halves.sorted { ($0.splitSide ?? 0) < ($1.splitSide ?? 0) }.map(\.entry.id)
            guard sides.count == 2, sides.allSatisfy(reopened.contains), let windowID = windowOfTab[sides[0]],
                  let index = windowIndex(windowID) else { continue }
            let focused = (halves.first { $0.splitFocused } ?? halves.first { $0.wasFocused })
                .flatMap { sides.firstIndex(of: $0.entry.id) } ?? 0
            windows[index].splits.append(TabSplit(id: splitID, tabs: sides, focused: focused))
            for side in sides { focusedHalf[side] = sides[focused] }
            settleSplits(index)
        }
        // Openers are checked once the whole batch is back: a child may come before its opener.
        for id in reopened {
            if let opener = tabs[id]?.openerID, tabs[opener] == nil { tabs[id]?.openerID = nil }
        }
        // A tab shows only in a window of its profile: a reopen never moves a window to another
        // profile (F14).
        func showable(_ closed: ClosedTab) -> Bool {
            guard !inBackground, let windowID = windowOfTab[closed.entry.id], let index = windowIndex(windowID)
            else { return false }
            return closed.entry.isPrivate || windows[index].profileID == closed.entry.profileID
        }
        toShow = toShow.filter(showable)
        // The profile asked for comes first: a closed window's batch reopened from a list of one
        // of its profiles shows a tab of that profile.
        if let profile, !toShow.contains(where: { $0.entry.profileID == profile }),
           let pick = batch.tabs.first(where: { reopened.contains($0.entry.id) && $0.entry.profileID == profile && showable($0) }) {
            toShow = [pick]
        }
        if toShow.isEmpty, let first = batch.tabs.first(where: { reopened.contains($0.entry.id) && showable($0) }) {
            toShow = [first]
        }
        // The focused one last. A half of a split closed whole brings its split (`show`); any
        // other tab shows as a tab chosen by hand, never into a pane beside a page it was not
        // paired with.
        for closed in toShow.sorted(by: { !$0.wasFocused && $1.wasFocused }) {
            // A half shows its split with the split's own focused half focused.
            let id = focusedHalf[closed.entry.id] ?? closed.entry.id
            guard let windowID = windowOfTab[id], let index = windowIndex(windowID) else { continue }
            show(id, inPane: nil, windowIndex: index, alone: true)
        }
        saveSession()
        return reopened
    }

    public func clearRecentlyClosed() {
        guard !recentlyClosed.isEmpty else { return }
        recentlyClosed = []
        saveSession()
    }

    // MARK: Archive

    /// Moves tabs not opened for `setting`'s interval to the archive (Arc-style): never pinned
    /// tabs, tabs on screen, private tabs or tabs the engine reports in use (`isTabInUse`).
    /// Returns the archived ids; the shell drops their engine tabs but keeps their state files,
    /// so a restored tab comes back where it was. Run it at launch and on each return to the
    /// foreground. The due check runs off the main thread; the store changes on it.
    /// - Parameter room: how many tabs the archive can still take (`archivedTabLimit` minus what
    ///   it holds). Past it the archive would drop its oldest tabs, so only the longest idle
    ///   `room` tabs move now and the rest wait for a pass with room.
    @discardableResult
    public func archiveIdleTabs(after setting: ArchiveAfter, room: Int = .max) async -> [TabID] {
        guard setting.interval != nil else { return [] }
        let date = now()
        let visible = visibleTabIDs
        let candidates = windows.flatMap(\.tabIDs).compactMap { id -> IdleCandidate? in
            // An empty tab stays open: archived, it would bring nothing back.
            guard let entry = tabs[id], entry.url != nil, !entry.isPinned, !entry.isPrivate, !visible.contains(id) else { return nil }
            return IdleCandidate(id: id, lastActiveAt: entry.lastActiveAt)
        }
        guard !candidates.isEmpty else { return [] }
        let due = await Self.dueTabs(candidates, setting: setting, now: date)
        guard !due.isEmpty, room > 0 else { return [] }

        // The store may have changed during the hop: check every rule again.
        let visibleNow = visibleTabIDs
        var archived: [TabEntry] = []
        for id in due {
            // The room counts tabs that moved, not tabs tried: a busy one does not use a slot.
            guard archived.count < room else { break }
            guard let entry = tabs[id], !entry.isPrivate, !entry.isPinned, !visibleNow.contains(id),
                  setting.isDue(lastActive: entry.lastActiveAt, now: date), isTabInUse?(id) != true,
                  let windowID = windowOfTab[id], let index = windowIndex(windowID) else { continue }
            remove(id, windowIndex: index)
            archived.append(entry)
        }
        guard !archived.isEmpty else { return [] }
        for entry in archived {
            unannouncedArchived[entry.profileID, default: 0] += 1
            leftArchive.remove(entry.id)
        }
        clearOpeners(of: Set(archived.map(\.id)))
        persistence?.enqueue(.archive(archived, at: date))
        archiveRevision += 1
        saveSession()
        return archived.map(\.id)
    }

    /// Closes empty tabs not opened for `setting`'s interval, with no trace (no batch, no archive
    /// row: archived, an empty tab would bring nothing back). Runs with each archive pass, so an
    /// empty tab left behind (by an older build, a gone window, a New Tab never used) leaves the
    /// list as the pages around it leave for the archive, instead of staying for good (lane
    /// fix-phantom-new-tabs). The same rules as the archive: never pinned or private tabs, tabs
    /// on screen, tabs the engine reports in use, or one with a load waiting; nor a split's empty
    /// half, which stays with its split (state rules, principle 7). Returns the closed
    /// ids, for the shell to drop their engine tabs.
    @discardableResult
    public func closeIdleEmptyTabs(after setting: ArchiveAfter) -> [TabID] {
        guard setting.interval != nil else { return [] }
        let date = now()
        let visible = visibleTabIDs
        var closed: [TabID] = []
        for index in windows.indices {
            let inSplits = Set(windows[index].splits.flatMap(\.tabs))
            let idle = windows[index].tabIDs.filter { id in
                guard let entry = tabs[id], !entry.isPinned, !entry.isPrivate, !visible.contains(id),
                      isUntouchedEmpty(id), !inSplits.contains(id), setting.isDue(lastActive: entry.lastActiveAt, now: date),
                      isTabInUse?(id) != true else { return false }
                return true
            }
            guard !idle.isEmpty else { continue }
            // In one pass, not one list scan per tab: a list may have piled up hundreds of them.
            let gone = Set(idle)
            windows[index].tabIDs.removeAll { gone.contains($0) }
            for id in idle {
                tabs[id] = nil
                windowOfTab[id] = nil
                fallbackTabIDs.remove(id)
                emptyHalfTabIDs.remove(id)
            }
            closed += idle
        }
        guard !closed.isEmpty else { return [] }
        clearOpeners(of: Set(closed))
        saveSession()
        return closed
    }

    /// How many of `profile`'s tabs the archive passes moved since the switcher last said so, and
    /// clears it: the switcher's notice shows once per pass, however often it opens after.
    public func takeArchiveNotice(for profile: ProfileID) -> Int {
        unannouncedArchived.removeValue(forKey: profile) ?? 0
    }

    /// Brings an archived tab (from `AppDatabase.archivedTabs` or its search) back as an open tab
    /// at the end of the window's list, shown unless `inBackground`.
    ///
    /// A tab leaves the archive once (W14d of the bug audit). Restored again (two windows' lists
    /// read before it left), it stays where it is: shown here when it is in `window` (any window
    /// when nil), else untouched, for its own window to show (`windowID(of:)`). One deleted, or
    /// restored and closed since, comes back as nothing: returns nil. So does one whose row a
    /// prune or a clear took (by `archivedAt`, the row's), or whose profile was deleted.
    @discardableResult
    public func restoreArchived(
        _ archived: TabEntry, archivedAt: Date? = nil, in window: WindowID? = nil, inBackground: Bool = false
    ) -> TabID? {
        if tabs[archived.id] != nil {
            if !inBackground, window == nil || windowOfTab[archived.id] == window { select(archived.id) }
            return archived.id
        }
        guard !leftArchive.contains(archived.id) else { return nil }
        if let archivedAt {
            if let prunedBefore, archivedAt < prunedBefore { return nil }
            if let clearedAt, archivedAt <= clearedAt { return nil }
        }
        // Its own profile's tab again; a deleted profile's archive went with it.
        guard let profileID = profile(archived.profileID)?.id else { return nil }
        let windowID = window.flatMap { windowIndex($0) != nil ? $0 : nil } ?? windows[0].id
        let index = windowIndex(windowID)!
        let entry = TabEntry(
            id: archived.id, url: archived.url, title: archived.title, profileID: profileID,
            createdAt: archived.createdAt, lastActiveAt: now(), thumbnail: archived.thumbnail
        )
        tabs[entry.id] = entry
        windowOfTab[entry.id] = windowID
        windows[index].tabIDs.append(entry.id)
        if !inBackground { show(entry.id, inPane: nil, windowIndex: index) }
        persistence?.enqueue(.unarchive([entry.id]))
        leftArchive.insert(entry.id)
        archiveRevision += 1
        saveSession()
        return entry.id
    }

    /// Deletes archived tabs for good.
    public func deleteArchived(_ ids: [TabID]) {
        guard !ids.isEmpty else { return }
        leftArchive.formUnion(ids)
        persistence?.enqueue(.deleteArchived(ids))
        archiveRevision += 1
    }

    /// Archived tabs clear themselves `FixedChoices.archivedTabLifetime` after they moved there,
    /// in every profile; their pages stay in History. The shell runs it with each archive pass
    /// (launch, each return) and when the app moves to the background; the delete is written off
    /// the main thread, after every change before it.
    public func pruneArchive() {
        let cutoff = now().addingTimeInterval(-FixedChoices.archivedTabLifetime)
        prunedBefore = max(prunedBefore ?? cutoff, cutoff)
        persistence?.enqueue(.pruneArchive(archivedBefore: cutoff))
        archiveRevision += 1
    }

    /// Deletes the whole archive (Clear History and Data).
    public func clearArchive() {
        clearedAt = now()
        persistence?.enqueue(.deleteArchived(nil))
        archiveRevision += 1
    }

    // MARK: Persistence

    /// Writes the session as it is now, with no change behind it: after a load that took in tabs
    /// opened before it (`AppTabs.load`), so they never wait for a later change to be written.
    public func save() {
        saveSession()
    }

    /// Writes every change so far. Call it when the app moves to the background.
    public func flush() async {
        await persistence?.flush()
    }

    /// What persistence stores: windows, regular tabs and the recently closed stack.
    public var session: TabSession {
        TabSession(
            windows: windows.map { window in
                WindowSession(
                    id: window.id, tabIDs: window.tabIDs,
                    panes: window.panes.map { id in id.flatMap { tabs[$0]?.isPrivate == false ? $0 : nil } },
                    focusedPane: window.focusedPane, profileID: window.profileID,
                    splits: window.splits.filter { $0.tabs.allSatisfy { tabs[$0]?.isPrivate == false } }
                )
            },
            tabs: windows.flatMap(\.tabIDs).compactMap { tabs[$0] },
            recentlyClosed: recentlyClosed,
            profiles: profiles
        )
    }

    // MARK: Private

    private struct IdleCandidate: Sendable {
        let id: TabID
        let lastActiveAt: Date
    }

    @concurrent
    private nonisolated static func dueTabs(_ candidates: [IdleCandidate], setting: ArchiveAfter, now: Date) async -> [TabID] {
        // Oldest first, so a pass that has room for only some archives the longest idle.
        candidates.filter { setting.isDue(lastActive: $0.lastActiveAt, now: now) }
            .sorted { $0.lastActiveAt < $1.lastActiveAt }.map(\.id)
    }

    private func saveSession() {
        persistence?.enqueue(.session(session))
    }

    private func windowIndex(_ id: WindowID) -> Int? {
        windows.firstIndex { $0.id == id }
    }

    private func pinnedCount(_ list: [TabID]) -> Int {
        list.prefix { tabs[$0]?.isPinned == true }.count
    }

    private static func normalizePinned(_ list: inout [TabID], entries: [TabID: TabEntry]) {
        let pinned = list.filter { entries[$0]?.isPinned == true }
        guard !pinned.isEmpty else { return }
        list = pinned + list.filter { entries[$0]?.isPinned != true }
    }

    /// Stamps a tab as seen now (it is leaving the screen or arriving on it).
    private func touch(_ id: TabID) {
        guard var entry = tabs[id] else { return }
        entry.lastActiveAt = now()
        tabs[id] = entry
    }

    /// Puts `id` in a pane of window `index` and focuses it. When the tab is already in the other
    /// pane, the two panes trade tabs, unless `refillVacated`, which fills the vacated pane with a
    /// neighbour instead (a split moving the tab over).
    /// `alone`: a tab without a split takes the whole window even beside a start-page pane (a
    /// reopened tab never pairs with a page it was not closed with).
    private func show(
        _ id: TabID, inPane pane: Int?, windowIndex index: Int, refillVacated: Bool = false, alone: Bool = false
    ) {
        let ended = endFallbacks(besides: id, windowIndex: index)
        defer {
            dropFallbacksLeftBehind(ended, windowIndex: index)
            settleSplits(index)
        }
        var window = windows[index]
        // A tab of no split chosen while the focused pane shows the split's empty half (the empty
        // tab Plain made, untouched): it takes that half's place, and the empty half goes with no
        // trace, as a chosen tab filled the empty pane before. Not a tab that can't share the
        // screen with the other half (another mode or profile): that one shows alone and the
        // split stays an entry, its other half untouched (F17).
        if pane == nil, !alone, !window.panes.contains(id), window.split(of: id) == nil, window.panes.count == 2,
           let half = window.panes[window.focusedPane], emptyHalfTabIDs.contains(half), tabs[half]?.url == nil,
           !isLoadWaiting(half),
           let other = window.panes[1 - window.focusedPane], canPair(other, id, in: window.id) {
            let focused = window.focusedPane
            removeEmptyHalf(half, windowIndex: index)
            windows[index].panes[focused] = id
            windows[index].focusedPane = focused
            if let entry = tabs[id], !entry.isPrivate { windows[index].profileID = entry.profileID }
            touch(id)
            return
        }
        // An ordinary choice of a tab that is not on screen: a tab with a split brings its split;
        // any other tab shows alone while a split is on screen (the split stays a pair).
        if pane == nil, !window.panes.contains(id) {
            let split = window.split(of: id)
            if split != nil || (window.panes.count == 2 && (alone || window.panes.allSatisfy { $0 != nil })) {
                for old in window.panes.compactMap({ $0 }) where split?.tabs.contains(old) != true { touch(old) }
                window.panes = split?.tabs ?? [id]
                window.focusedPane = window.panes.firstIndex(of: id) ?? 0
                if let entry = tabs[id], !entry.isPrivate { window.profileID = entry.profileID }
                windows[index] = window
                touch(id)
                return
            }
        }
        // Without a pane, a tab already on screen keeps its pane, which gets focus.
        let target = pane.flatMap { window.panes.indices.contains($0) ? $0 : nil }
            ?? window.panes.firstIndex(of: id) ?? window.focusedPane
        if let current = window.panes.firstIndex(of: id) {
            if current != target {
                if refillVacated {
                    window.panes[current] = nil
                    window.panes[target] = id
                    windows[index] = window
                    let isPrivate = tabs[id]?.isPrivate == true
                    let list = isPrivate ? window.privateTabIDs : window.tabIDs
                    // Never a tab of another split: taking it would undo that split unasked.
                    // With no other tab to take it, the vacated pane is an empty tab: a split's
                    // empty pane is a tab, never nil (section 4).
                    let refill = replacement(
                        nearIndex: list.firstIndex(of: id), in: window, opener: nil, isPrivate: isPrivate,
                        profile: tabs[id]?.profileID ?? window.profileID, skippingSplits: true
                    ) ?? emptyHalf(beside: id, windowIndex: index, before: true)
                    windows[index].panes[current] = refill
                    windows[index].focusedPane = target
                    if let entry = tabs[id], !entry.isPrivate { windows[index].profileID = entry.profileID }
                    touch(id)
                    return
                }
                window.panes.swapAt(current, target)
            }
            window.focusedPane = target
            if let entry = tabs[id], !entry.isPrivate { window.profileID = entry.profileID }
            windows[index] = window
            touch(id)
            return
        }
        if let old = window.panes[target] { touch(old) }
        window.panes[target] = id
        window.focusedPane = target
        if let entry = tabs[id], !entry.isPrivate { window.profileID = entry.profileID }
        windows[index] = window
        touch(id)
    }

    /// Takes an empty half (or any untouched empty tab Plain lets go: a fallback another tab
    /// replaced, a gone window's empty tab, an idle empty tab) out of its list and its split
    /// without a trace (no batch: nothing to reopen). Its pane is left for the caller to fill.
    private func removeEmptyHalf(_ id: TabID, windowIndex index: Int) {
        guard let entry = tabs[id] else { return }
        emptyHalfTabIDs.remove(id)
        fallbackTabIDs.remove(id)
        if entry.isPrivate {
            windows[index].privateTabIDs.removeAll { $0 == id }
        } else {
            windows[index].tabIDs.removeAll { $0 == id }
        }
        windows[index].splits.removeAll { $0.tabs.contains(id) }
        tabs[id] = nil
        windowOfTab[id] = nil
        clearOpeners(of: [id])
    }

    /// Another tab of a fallback's list shows: the fallback stops being one (`fallbackTabIDs`).
    /// Returns those that stopped, for `dropFallbacksLeftBehind`.
    private func endFallbacks(besides id: TabID, windowIndex index: Int) -> [TabID] {
        guard !fallbackTabIDs.isEmpty, let entry = tabs[id] else { return [] }
        let list = entry.isPrivate ? windows[index].privateTabIDs : windows[index].tabIDs
        var ended: [TabID] = []
        for other in list where other != id && fallbackTabIDs.contains(other) {
            if entry.isPrivate || tabs[other]?.profileID == entry.profileID {
                fallbackTabIDs.remove(other)
                ended.append(other)
            }
        }
        return ended
    }

    /// The fallbacks `endFallbacks` ended that are off screen now, still empty: another tab took
    /// their place, so they go with no trace (no batch: nothing to reopen), as New Tab and
    /// arriving content take a fallback instead of adding beside it. Left in the list, each was a
    /// New Tab the user never opened, written down and kept for good (the archive leaves empty
    /// tabs open): a link from Messages, an archived tab, a link from another app or a summary's
    /// source opened over the start screen each left one (lane fix-phantom-new-tabs). One still on
    /// screen (the other pane) or with a load waiting stays, as an ordinary empty tab.
    private func dropFallbacksLeftBehind(_ ended: [TabID], windowIndex index: Int) {
        for id in ended where isUntouchedEmpty(id) && !windows[index].panes.contains(id) {
            removeEmptyHalf(id, windowIndex: index)
        }
    }

    /// A tab with nothing in it and nothing on its way: no address, no load waiting, and nothing
    /// in its engine tab the store has not heard of yet (`holdsContent`).
    private func isUntouchedEmpty(_ id: TabID) -> Bool {
        guard let entry = tabs[id] else { return false }
        return entry.url == nil && !isLoadWaiting(id) && !holdsContent(id)
    }

    /// Removes a tab from window `index` and from every pane, filling those panes per `close`.
    private func remove(_ id: TabID, windowIndex index: Int) {
        guard let entry = tabs[id] else { return }
        fallbackTabIDs.remove(id)
        emptyHalfTabIDs.remove(id)
        var window = windows[index]
        let list = entry.isPrivate ? window.privateTabIDs : window.tabIDs
        let position = list.firstIndex(of: id)
        if entry.isPrivate {
            window.privateTabIDs.removeAll { $0 == id }
        } else {
            window.tabIDs.removeAll { $0 == id }
        }
        if let pane = window.panes.firstIndex(of: id) {
            if window.panes.count == 2, let other = window.panes[1 - pane] {
                // A tab beside another: its pane goes with it and the other fills the window. A
                // close never leaves an empty pane (owner, 2026-11-29).
                window.panes = [other]
                window.focusedPane = 0
                if let entry = tabs[other], !entry.isPrivate { window.profileID = entry.profileID }
            } else {
                window.panes[pane] = nil
                window.panes[pane] = replacement(
                    nearIndex: position, in: window, opener: entry.openerID, isPrivate: entry.isPrivate,
                    profile: entry.profileID
                )
            }
        }
        windows[index] = window
        tabs[id] = nil
        windowOfTab[id] = nil
        settleSplits(index)
    }

    /// The tab a pane shows after its tab goes away: the closing tab's opener, else the tab now at
    /// its index, else earlier ones; never one already in another pane, and for a regular tab
    /// only one of the same profile (another profile's page would sign in as someone else).
    private func replacement(
        nearIndex position: Int?, in window: TabWindow, opener: TabID?, isPrivate: Bool, profile: ProfileID,
        skippingSplits: Bool = false
    ) -> TabID? {
        let shown = Set(window.panes.compactMap { $0 })
        let list = isPrivate ? window.privateTabIDs : window.tabIDs
        let fits = { (id: TabID) in
            !shown.contains(id) && (isPrivate || self.tabs[id]?.profileID == profile)
                && !(skippingSplits && window.split(of: id) != nil)
        }
        if FixedChoices.closingChildSelectsOpener, let opener, list.contains(opener), fits(opener) {
            return opener
        }
        guard let position else { return nil }
        let start = min(position, list.count)
        if let next = list[start...].first(where: fits) { return next }
        return list[..<start].last(where: fits)
    }

    /// Tabs opened by a closed tab no longer have an opener to return to.
    private func clearOpeners(of closed: Set<TabID>) {
        for (id, entry) in tabs where entry.openerID.map(closed.contains) == true {
            tabs[id]?.openerID = nil
        }
    }

    /// Removes tabs and records the regular ones as one batch, each with its place in the window
    /// as it was before any of them closed, so reopening rebuilds the same order.
    @discardableResult
    private func closeTabs(_ ids: [TabID]) -> Set<TabID> {
        guard !ids.isEmpty else { return [] }
        // Single-tab fast path: avoid batch lookup and linked-list allocations on ordinary close.
        if ids.count == 1 {
            let id = ids[0]
            guard let windowID = windowOfTab[id], let index = windowIndex(windowID), let entry = tabs[id] else {
                return []
            }
            let window = windows[index]
            var batch: [ClosedTab] = []
            if !entry.isPrivate, entry.url != nil, let position = window.tabIDs.firstIndex(of: id) {
                let split = window.split(of: id)
                batch.append(ClosedTab(
                    entry: entry, windowID: windowID, index: position,
                    previousTabID: position > 0 ? window.tabIDs[position - 1] : nil,
                    pane: split != nil ? nil : window.panes.firstIndex(of: id),
                    wasFocused: window.selectedTabID == id,
                    splitID: nil, splitSide: nil, splitFocused: false
                ))
            }
            remove(id, windowIndex: index)
            let closed: Set<TabID> = [id]
            clearOpeners(of: closed)
            pushClosed(batch)
            return closed
        }

        let windowIndexByID = Dictionary(uniqueKeysWithValues: windows.enumerated().map { ($1.id, $0) })
        let requested = Set(ids)
        var seen = Set<TabID>(minimumCapacity: ids.count)
        var regularPositionsByWindow: [Int: [TabID: Int]] = [:]
        var splitByTabByWindow: [Int: [TabID: TabSplit]] = [:]
        var batch: [ClosedTab] = []
        var targets: [(id: TabID, windowIndex: Int)] = []
        targets.reserveCapacity(ids.count)

        for id in ids where seen.insert(id).inserted {
            guard let windowID = windowOfTab[id], let wi = windowIndexByID[windowID], let entry = tabs[id] else {
                continue
            }
            targets.append((id, wi))
            // An empty tab closes like any tab, but has nothing to reopen: it joins no batch, so
            // a close of empty tabs alone offers no Reopen (docs/state-rules.md, principle 7).
            if !entry.isPrivate, entry.url != nil {
                let window = windows[wi]
                let positions: [TabID: Int]
                if let cached = regularPositionsByWindow[wi] {
                    positions = cached
                } else {
                    var built: [TabID: Int] = [:]
                    built.reserveCapacity(window.tabIDs.count)
                    for (pos, tabID) in window.tabIDs.enumerated() where built[tabID] == nil {
                        built[tabID] = pos
                    }
                    regularPositionsByWindow[wi] = built
                    positions = built
                }
                if let position = positions[id] {
                    let splitMap: [TabID: TabSplit]
                    if let cached = splitByTabByWindow[wi] {
                        splitMap = cached
                    } else {
                        var built: [TabID: TabSplit] = [:]
                        built.reserveCapacity(window.splits.count * 2)
                        for split in window.splits {
                            for member in split.tabs where built[member] == nil {
                                built[member] = split
                            }
                        }
                        splitByTabByWindow[wi] = built
                        splitMap = built
                    }
                    // A split closed whole comes back a split. A half closed without its partner comes
                    // back a tab of its own: back in its pane it would pair with whatever shows then.
                    // An empty half has nothing to reopen, so its page comes back alone.
                    let split = splitMap[id]
                    let whole = split.map { $0.tabs.allSatisfy { requested.contains($0) && tabs[$0]?.url != nil } } ?? false
                    batch.append(ClosedTab(
                        entry: entry, windowID: windowID, index: position,
                        previousTabID: position > 0 ? window.tabIDs[position - 1] : nil,
                        pane: split != nil && !whole ? nil : window.panes.firstIndex(of: id),
                        wasFocused: window.selectedTabID == id,
                        splitID: whole ? split?.id : nil, splitSide: whole ? split?.tabs.firstIndex(of: id) : nil,
                        splitFocused: whole && split.map { $0.tabs.firstIndex(of: id) == $0.focused } == true
                    ))
                }
            }
        }
        guard !targets.isEmpty else { return [] }

        var touchedWindowIndices: [Int] = []
        var touchedWindowSet = Set<Int>()
        for target in targets where touchedWindowSet.insert(target.windowIndex).inserted {
            touchedWindowIndices.append(target.windowIndex)
        }

        removeBatch(targets, touchedWindows: touchedWindowIndices, regularPositionsByWindow: &regularPositionsByWindow)

        let closed = Set(targets.map(\.id))
        clearOpeners(of: closed)
        // Window order, so each tab's predecessor is back before it.
        batch.sort { (windowIndexByID[$0.windowID] ?? 0, $0.index) < (windowIndexByID[$1.windowID] ?? 0, $1.index) }
        pushClosed(batch)
        return closed
    }

    /// Per-window O(1)-unlink working state used by `removeBatch(_:touchedWindows:regularPositionsByWindow:)`.
    /// Regular tabs are linked within each profile bucket and private tabs in their own list, so
    /// finding a closing pane's next/previous same-profile replacement is O(1) worst-case.
    /// Reference type to avoid Copy-on-Write array copies when mutating through the per-window map.
    private final class BatchRemoveState {
        var window: TabWindow
        var nodeIDs: [TabID]
        var prevNode: [Int]
        var nextNode: [Int]
        var nodeOfTab: [TabID: Int]
        var liveSplitByTab: [TabID: TabSplit]
        /// Tabs belonging to a valid split that is not currently adjacent in its list (e.g. after
        /// opening a background child tab inside a split or moving a tab). As long as none of these
        /// tabs is shown or promoted onto screen during the batch, `seat` never runs and the O(N)
        /// pass stays bit-for-bit identical; if one does enter `panes`, this window flushes its
        /// removals so far and delegates remaining targets in this window to sequential `remove`.
        var unseatedSplitTabs: Set<TabID>
        var closed: Set<TabID> = []
        var fellBackToSequential = false

        init(
            window: TabWindow, nodeIDs: [TabID], prevNode: [Int], nextNode: [Int],
            nodeOfTab: [TabID: Int], liveSplitByTab: [TabID: TabSplit],
            unseatedSplitTabs: Set<TabID>
        ) {
            self.window = window
            self.nodeIDs = nodeIDs
            self.prevNode = prevNode
            self.nextNode = nextNode
            self.nodeOfTab = nodeOfTab
            self.liveSplitByTab = liveSplitByTab
            self.unseatedSplitTabs = unseatedSplitTabs
        }
    }

    /// Removes `targets` in order in O(N + K) time while preserving exact per-step pane refill,
    /// opener fallback, two-pane collapse, and split-promotion semantics. Per-window fallback to
    /// sequential `remove` handles malformed duplicate list entries or an unseated split that
    /// actually needs `seat` on screen mid-batch, without penalizing other windows or parked splits.
    private func removeBatch(
        _ targets: [(id: TabID, windowIndex: Int)],
        touchedWindows: [Int],
        regularPositionsByWindow: inout [Int: [TabID: Int]]
    ) {
        var states: [Int: BatchRemoveState] = [:]
        states.reserveCapacity(touchedWindows.count)

        for wi in touchedWindows {
            let window = windows[wi]
            let total = window.tabIDs.count + window.privateTabIDs.count
            var nodeIDs: [TabID] = []
            var prevNode: [Int] = []
            var nextNode: [Int] = []
            var nodeOfTab: [TabID: Int] = [:]
            nodeIDs.reserveCapacity(total)
            prevNode.reserveCapacity(total)
            nextNode.reserveCapacity(total)
            nodeOfTab.reserveCapacity(total)

            var hasDuplicateInList = false
            var lastByProfile: [ProfileID: Int] = [:]
            for tabID in window.tabIDs {
                if nodeOfTab[tabID] != nil || windowOfTab[tabID] != window.id {
                    hasDuplicateInList = true
                    break
                }
                guard let profile = tabs[tabID]?.profileID else { continue }
                let node = nodeIDs.count
                let prev = lastByProfile[profile] ?? -1
                nodeIDs.append(tabID)
                prevNode.append(prev)
                nextNode.append(-1)
                if prev >= 0 { nextNode[prev] = node }
                lastByProfile[profile] = node
                nodeOfTab[tabID] = node
            }

            if !hasDuplicateInList {
                var lastPrivate = -1
                for tabID in window.privateTabIDs {
                    if nodeOfTab[tabID] != nil || windowOfTab[tabID] != window.id {
                        hasDuplicateInList = true
                        break
                    }
                    let node = nodeIDs.count
                    nodeIDs.append(tabID)
                    prevNode.append(lastPrivate)
                    nextNode.append(-1)
                    if lastPrivate >= 0 { nextNode[lastPrivate] = node }
                    lastPrivate = node
                    nodeOfTab[tabID] = node
                }
            }

            if hasDuplicateInList {
                // Malformed duplicate list membership: delegate only this window to sequential `remove`.
                continue
            }

            var liveSplitByTab: [TabID: TabSplit] = [:]
            var unseatedSplitTabs = Set<TabID>()
            if !window.splits.isEmpty {
                var used = Set<TabID>()
                var splitIDs = Set<UUID>()
                var privatePositions: [TabID: Int]?
                liveSplitByTab.reserveCapacity(window.splits.count * 2)
                for split in window.splits {
                    guard split.tabs.count == 2, canPair(split.tabs[0], split.tabs[1], in: window.id),
                          !used.contains(split.tabs[0]), !used.contains(split.tabs[1]),
                          splitIDs.insert(split.id).inserted
                    else { continue }
                    used.formUnion(split.tabs)
                    liveSplitByTab[split.tabs[0]] = split
                    liveSplitByTab[split.tabs[1]] = split

                    if let left = tabs[split.tabs[0]], let right = tabs[split.tabs[1]],
                       left.isPinned == right.isPinned {
                        let first: Int?
                        let second: Int?
                        if left.isPrivate {
                            let map: [TabID: Int]
                            if let cached = privatePositions {
                                map = cached
                            } else {
                                var built: [TabID: Int] = [:]
                                built.reserveCapacity(window.privateTabIDs.count)
                                for (pos, tabID) in window.privateTabIDs.enumerated() where built[tabID] == nil {
                                    built[tabID] = pos
                                }
                                privatePositions = built
                                map = built
                            }
                            first = map[left.id]
                            second = map[right.id]
                        } else {
                            let map: [TabID: Int]
                            if let cached = regularPositionsByWindow[wi] {
                                map = cached
                            } else {
                                var built: [TabID: Int] = [:]
                                built.reserveCapacity(window.tabIDs.count)
                                for (pos, tabID) in window.tabIDs.enumerated() where built[tabID] == nil {
                                    built[tabID] = pos
                                }
                                regularPositionsByWindow[wi] = built
                                map = built
                            }
                            first = map[left.id]
                            second = map[right.id]
                        }
                        if let first, let second, second != first + 1 {
                            unseatedSplitTabs.insert(left.id)
                            unseatedSplitTabs.insert(right.id)
                        }
                    }
                }
            }

            // If an unseated split is already shown on screen at batch entry, the very first
            // `settleSplits` would reseat it; delegate only this window to sequential `remove`.
            if !unseatedSplitTabs.isEmpty,
               window.panes.compactMap({ $0 }).contains(where: { unseatedSplitTabs.contains($0) }) {
                continue
            }

            states[wi] = BatchRemoveState(
                window: window,
                nodeIDs: nodeIDs,
                prevNode: prevNode,
                nextNode: nextNode,
                nodeOfTab: nodeOfTab,
                liveSplitByTab: liveSplitByTab,
                unseatedSplitTabs: unseatedSplitTabs
            )
        }

        func flushBatchWindow(_ wi: Int, _ state: BatchRemoveState) {
            guard !state.closed.isEmpty else { return }
            state.window.tabIDs.removeAll { state.closed.contains($0) }
            state.window.privateTabIDs.removeAll { state.closed.contains($0) }
            state.closed.removeAll(keepingCapacity: true)
            windows[wi] = state.window
            settleSplits(wi)
        }

        for target in targets {
            let id = target.id
            let wi = target.windowIndex
            guard let state = states[wi], !state.fellBackToSequential else {
                remove(id, windowIndex: wi)
                continue
            }
            guard let entry = tabs[id] else { continue }

            // If closing this on-screen tab would promote an unseated split onto screen (which
            // invokes `seat` and reorders the physical list), flush prior removals for this window
            // and let sequential `remove` handle this target and any remaining targets in this window.
            if !state.unseatedSplitTabs.isEmpty,
               let pane = state.window.panes.firstIndex(of: id) {
                let willRefill = !(state.window.panes.count == 2 && state.window.panes[1 - pane] != nil)
                if willRefill {
                    let node = state.nodeOfTab[id]
                    let beforeNode = node.map { state.prevNode[$0] } ?? -1
                    let afterNode = node.map { state.nextNode[$0] } ?? -1
                    let candidate = batchReplacement(
                        after: afterNode, before: beforeNode, in: state, opener: entry.openerID,
                        isPrivate: entry.isPrivate, profile: entry.profileID
                    )
                    if let candidate, state.unseatedSplitTabs.contains(candidate) {
                        state.fellBackToSequential = true
                        flushBatchWindow(wi, state)
                        remove(id, windowIndex: wi)
                        continue
                    }
                }
            }

            fallbackTabIDs.remove(id)
            emptyHalfTabIDs.remove(id)
            state.closed.insert(id)

            var beforeNode = -1
            var afterNode = -1
            if let node = state.nodeOfTab.removeValue(forKey: id) {
                beforeNode = state.prevNode[node]
                afterNode = state.nextNode[node]
                if beforeNode >= 0 { state.nextNode[beforeNode] = afterNode }
                if afterNode >= 0 { state.prevNode[afterNode] = beforeNode }
                state.prevNode[node] = -1
                state.nextNode[node] = -1
            }

            tabs[id] = nil
            windowOfTab[id] = nil
            if let dead = state.liveSplitByTab.removeValue(forKey: id) {
                for member in dead.tabs {
                    state.liveSplitByTab.removeValue(forKey: member)
                    state.unseatedSplitTabs.remove(member)
                }
            }

            if let pane = state.window.panes.firstIndex(of: id) {
                if state.window.panes.count == 2, let other = state.window.panes[1 - pane] {
                    state.window.panes = [other]
                    state.window.focusedPane = 0
                    if let otherEntry = tabs[other], !otherEntry.isPrivate {
                        state.window.profileID = otherEntry.profileID
                    }
                } else {
                    state.window.panes[pane] = nil
                    state.window.panes[pane] = batchReplacement(
                        after: afterNode, before: beforeNode, in: state, opener: entry.openerID,
                        isPrivate: entry.isPrivate, profile: entry.profileID
                    )
                }

                // Apply `settleSplits`'s pane rules in O(1) so subsequent targets in the same
                // batch see the exact same on-screen panes and splits as sequential `remove`.
                if state.window.panes.count == 2, let left = state.window.panes[0], let right = state.window.panes[1] {
                    if !canPair(left, right, in: state.window.id) {
                        state.window.panes = [state.window.panes[state.window.focusedPane]]
                        state.window.focusedPane = 0
                    } else if var existing = state.liveSplitByTab[left], Set(existing.tabs) == [left, right] {
                        existing.tabs = [left, right]
                        existing.focused = state.window.focusedPane
                        state.liveSplitByTab[left] = existing
                        state.liveSplitByTab[right] = existing
                    } else {
                        if let old = state.liveSplitByTab.removeValue(forKey: left) {
                            for member in old.tabs { state.liveSplitByTab.removeValue(forKey: member) }
                        }
                        if let old = state.liveSplitByTab.removeValue(forKey: right) {
                            for member in old.tabs { state.liveSplitByTab.removeValue(forKey: member) }
                        }
                        let split = TabSplit(tabs: [left, right], focused: state.window.focusedPane)
                        state.liveSplitByTab[left] = split
                        state.liveSplitByTab[right] = split
                    }
                }
                if state.window.panes.count == 2, state.window.panes.allSatisfy({ $0 == nil }) {
                    state.window.panes = [nil]
                    state.window.focusedPane = 0
                }
                let hasShownSplit = state.window.panes.count == 2
                    && state.window.panes[0] != nil && state.window.panes[1] != nil
                if !hasShownSplit {
                    let onScreen = ([state.window.panes[state.window.focusedPane]] + state.window.panes).compactMap { $0 }
                    if let shownID = onScreen.first(where: { state.liveSplitByTab[$0] != nil }),
                       var split = state.liveSplitByTab[shownID] {
                        let focused = split.tabs.firstIndex(of: shownID) ?? 0
                        split.focused = focused
                        state.liveSplitByTab[split.tabs[0]] = split
                        state.liveSplitByTab[split.tabs[1]] = split
                        state.window.panes = split.tabs
                        state.window.focusedPane = focused
                    }
                }
            }
        }

        for wi in touchedWindows {
            guard let state = states[wi], !state.fellBackToSequential, !state.closed.isEmpty else { continue }
            flushBatchWindow(wi, state)
        }
    }

    private func batchReplacement(
        after afterNode: Int, before beforeNode: Int, in state: BatchRemoveState,
        opener: TabID?, isPrivate: Bool, profile: ProfileID
    ) -> TabID? {
        if FixedChoices.closingChildSelectsOpener,
           let opener,
           state.nodeOfTab[opener] != nil,
           let openerEntry = tabs[opener],
           openerEntry.isPrivate == isPrivate,
           isPrivate || openerEntry.profileID == profile,
           !state.window.panes.contains(opener) {
            return opener
        }
        var cur = afterNode
        while cur >= 0 {
            let candidate = state.nodeIDs[cur]
            if !state.window.panes.contains(candidate) { return candidate }
            cur = state.nextNode[cur]
        }
        cur = beforeNode
        while cur >= 0 {
            let candidate = state.nodeIDs[cur]
            if !state.window.panes.contains(candidate) { return candidate }
            cur = state.prevNode[cur]
        }
        return nil
    }

    private func recordClosed(_ ids: [TabID], from window: TabWindow) {
        let batch = ids.enumerated().compactMap { position, id -> ClosedTab? in
            // Empty tabs have nothing to reopen.
            guard let entry = tabs[id], entry.url != nil else { return nil }
            // A split with an empty half reopens its page alone.
            let split = window.split(of: id).flatMap { split in split.tabs.allSatisfy { tabs[$0]?.url != nil } ? split : nil }
            return ClosedTab(
                entry: entry, windowID: window.id, index: position,
                previousTabID: position > 0 ? ids[position - 1] : nil,
                pane: window.panes.firstIndex(of: id), wasFocused: window.selectedTabID == id,
                splitID: split?.id, splitSide: split?.tabs.firstIndex(of: id),
                splitFocused: split.map { $0.tabs.firstIndex(of: id) == $0.focused } ?? false
            )
        }
        pushClosed(batch)
    }

    private func pushClosed(_ tabs: [ClosedTab]) {
        guard !tabs.isEmpty else { return }
        recentlyClosed.append(ClosedTabBatch(closedAt: now(), tabs: tabs))
        if recentlyClosed.count > FixedChoices.recentlyClosedLimit {
            recentlyClosed.removeFirst(recentlyClosed.count - FixedChoices.recentlyClosedLimit)
        }
    }
}
