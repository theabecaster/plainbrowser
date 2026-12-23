#if canImport(UIKit)
import BrowserCore
import Foundation
import Observation
import os
import PerfSignposts
import Storage
import WebEngine

/// Keeps the engine's `Tab` objects in step with BrowserCore's `TabStore`, the one owner of the tab
/// list, its order, selection, private tabs, the recently closed stack and the archive
/// (docs/decisions.md, "Tab model and persistence"). Both use the same `TabID`. The pool owns the
/// web views; each engine `Tab` owns its page state; this type maps ids to engine tabs, makes them
/// on first use, and tells the store what their pages became.
///
/// Engine tabs are made lazily: a tab restored at launch, reopened or brought back from the
/// archive has none until it is shown, and then reads its state file off the main thread
/// (`WebViewPool.makeSavedTab`). Closing or archiving a tab keeps its state file and thumbnail, so
/// it comes back where it was; Storage deletes them once no row names the tab.
///
/// Signposts `tab.open`, `tab.close`, `tab.select`, `tab.archive` and the `tab.reopen`,
/// `tab.unarchive`, `tab.closeAll` events are emitted here, around the `TabStore` calls.
final class EngineTabs {
    let pool: WebViewPool
    /// The app's tabs in every window (`AppTabs`): one store for all scenes.
    let app: AppTabs
    var store: TabStore { app.store }
    /// The window this scene shows (per-window state, docs/plan.md, section 6): every read and
    /// change here acts on it. The scene keeps it across launches.
    private(set) var windowID: WindowID
    /// Tabs the bar swipe and Next/Previous Tab skip: the other pane's tab while a split shows.
    var excludedFromNeighbours: Set<TabID> = []
    private var engineTabs: [TabID: Tab] = [:]
    private var watches: [TabID: TabWatch] = [:]
    private let database: DatabaseProvider
    private let tabStates: TabStateStore?
    /// Called once per main run loop turn after the tab list or a tab's title, address or
    /// thumbnail changed (the gallery reloads).
    var onChange: (() -> Void)?
    /// Another window's "Switch to Tab" asks this window to show one of its tabs
    /// (`AppTabs.requestShow`). The browser screen answers whether it did.
    var onShowRequest: ((TabID) -> Bool)?
    /// A tab of another window changed its address or title (`AppTabs.pageChanged`), once per
    /// turn of the run loop however many did.
    var onPagesChangedElsewhere: (() -> Void)?
    /// What the archive holds changed (here or in another window): an open Archived Tabs or
    /// Search Tabs sheet reads it again, so it never offers a row that left it.
    var onArchiveChange: (() -> Void)?
    /// The saved session came in late (`sessionLoadedLate`), in that turn.
    var onSessionLoadedLate: (() -> Void)?
    private var pagesChangedElsewhereScheduled = false

    func pagesChangedElsewhere() {
        guard onPagesChangedElsewhere != nil, !pagesChangedElsewhereScheduled else { return }
        pagesChangedElsewhereScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            pagesChangedElsewhereScheduled = false
            onPagesChangedElsewhere?()
        }
    }
    private var changeScheduled = false
    private var dropScheduled = false
    /// The saved session is in the store (after `restoreSession()`).
    private(set) var isSessionLoaded = false
    /// `restoreSession()` has ended: with the saved session in (`isSessionLoaded`), or without it
    /// when the database could not open or the read failed. What waits for the saved tabs on
    /// screen (Show Tabs) waits for this, never longer.
    private(set) var isRestoreDone = false
    /// The saved profile list was read (not a failed read standing in as empty), so data of
    /// profiles missing from it really belongs to deleted ones (`AppTabs`).
    var areProfilesKnown: Bool { app.areProfilesKnown }
    /// The archive holds at least one tab (read off the main thread; `refreshArchiveState()`).
    private(set) var hasArchivedTabs = false
    /// Other profiles whose archive holds something, as last counted for the switcher
    /// (`refreshArchiveState(of:)`): it lists any profile's tabs and offers that list's archive.
    private var otherArchives: Set<ProfileID> = []
    /// The other profile counted last (the list the switcher shows): counted again whenever the
    /// window's is, so an archive pass or a delete while that list is up shows there too.
    private var watchedArchive: ProfileID?
    /// The latest count asked for per profile: an older count that ends later is dropped.
    private var archiveCounts: [ProfileID: Int] = [:]
    /// The store's `archiveRevision` when this window last counted its archive.
    private var countedArchiveRevision = 0

    /// Whether `profile`'s archive holds at least one tab, as last counted.
    func hasArchivedTabs(in profile: ProfileID) -> Bool {
        profile == activeProfile ? hasArchivedTabs : otherArchives.contains(profile)
    }

    /// Counts `profile`'s archive off the main thread, as `refreshArchiveState()` does for the
    /// window's profile.
    func refreshArchiveState(of profile: ProfileID) {
        watchedArchive = profile
        guard profile != activeProfile else { return refreshArchiveState() }
        let request = (archiveCounts[profile] ?? 0) + 1
        archiveCounts[profile] = request
        Task { [weak self, database] in
            guard let database = await database() else { return }
            let count = (try? await database.archivedTabCount(profile: profile)) ?? 0
            guard let self, archiveCounts[profile] == request, otherArchives.contains(profile) != (count > 0) else { return }
            if count > 0 { otherArchives.insert(profile) } else { otherArchives.remove(profile) }
            scheduleChange()
        }
    }

    /// - Parameter windowID: the window the scene showed last time, when it has one (`AppTabs`
    ///   decides which window the scene shows).
    init(
        pool: WebViewPool, app: AppTabs, database: @escaping DatabaseProvider, tabStates: TabStateStore?,
        windowID: WindowID? = nil, isNewWindow: Bool = false
    ) {
        self.pool = pool
        self.app = app
        self.database = database
        self.tabStates = tabStates
        self.windowID = app.claim(saved: windowID, isNew: isNewWindow)
        app.register(self)
    }

    /// The scene went away; its window stays in the store for when it comes back.
    func releaseWindow() {
        app.release(windowID)
    }

    /// Whether a load asked for in this window's engine tab `id` still waits to start.
    func isLoadWaiting(_ id: TabID) -> Bool {
        engineTabs[id]?.askedURL != nil
    }

    /// Whether this window's engine tab `id` shows or loads something, whatever the store has
    /// heard yet (`TabStore.holdsContent`).
    func holdsContent(_ id: TabID) -> Bool {
        engineTabs[id] != nil && !isEmpty(id)
    }

    /// Whether this window's engine tab `id` must stay open (media, a download).
    func isBusy(_ id: TabID) -> Bool {
        engineTabs[id]?.isBusy ?? false
    }

    /// A private tab plays audio or video, or shows one in picture in picture (the private lock
    /// waits for it, as Safari's does).
    var playsPrivateMedia: Bool {
        engineTabs.values.contains { $0.isPrivate && ($0.isPlayingAudibly || $0.isInPictureInPicture) }
    }

    /// A private tab shows an address without a page yet: its first load on its way, or one that
    /// failed (the error page names the address). The lock hides those too.
    var showsPrivateAddress: Bool {
        engineTabs.values.contains { $0.isPrivate && ($0.isLoading || $0.loadError != nil) }
    }

    /// A private tab's back/forward history now, when this window has its engine tab (the
    /// private tabs kept for the next launch, `PrivateTabsKeeper`); nil when it has none.
    func privateHistory(of id: TabID) -> Data?? {
        guard let tab = engineTabs[id] else { return nil }
        return .some(pool.interactionState(ofPrivate: tab))
    }

    /// Asks WebKit what each private tab plays now.
    func refreshPrivateMedia() async {
        for tab in engineTabs.values where tab.isPrivate { await tab.refreshMediaState() }
    }

    /// Another window changed the store (archive, reopen, a closed window): engine tabs whose tab
    /// left it go, and the lists reload.
    func storeChangedElsewhere() {
        for id in engineTabs.keys where store.tabs[id] == nil { drop(id) }
        checkProfile()
        // Another window changed the archive (restored, deleted, archived): Archived Tabs here
        // follows, so an emptied archive is never offered (W14e of the bug audit).
        if store.archiveRevision != countedArchiveRevision { refreshArchiveState() }
        scheduleChange()
    }

    /// Another window changed only the archive (a prune): this window's count and open archive
    /// lists follow, nothing else.
    func archiveChangedElsewhere() {
        if store.archiveRevision != countedArchiveRevision { refreshArchiveState() }
    }

    private var window: WindowID { windowID }

    /// What the window's panes show (one, or two in a split) and which one is focused.
    var panes: [TabID?] { store.window(windowID)?.panes ?? [nil] }
    var focusedPane: Int { store.window(windowID)?.focusedPane ?? 0 }

    // MARK: Reading

    /// The id of the tab the focused pane shows.
    var selectedID: TabID? {
        store.selectedTabID(in: window)
    }

    /// The tab the focused pane shows.
    var selected: Tab? {
        selectedID.map(tab)
    }

    /// The window's tabs in order: one profile's regular tabs (the window's unless `profile` names
    /// another), or the private ones.
    func entries(private isPrivate: Bool, profile: ProfileID? = nil) -> [TabEntry] {
        store.tabs(in: window, private: isPrivate, profile: profile)
    }

    // MARK: Profiles

    /// Every profile, Personal first.
    var profiles: [Profile] { store.profiles }

    /// The window's profile: the regular tab on screen is always of it, and it changes only by an
    /// explicit pick in the switcher (F14 of the tab model).
    var activeProfile: ProfileID { store.profileID(of: window) }

    /// Tabs of the window's other profiles: the switcher can reach them. A list's untouched
    /// fallback is no tab of the user's (`userTabCount`): counted, Tabs would offer a list that
    /// opens on nothing (W14b of the bug audit).
    var otherProfilesTabCount: Int {
        guard profiles.count > 1, let window = store.window(windowID) else { return 0 }
        let active = activeProfile
        return window.tabIDs.count { id in
            store.tabs[id].map { $0.profileID != active } == true && !isFallback(id)
        }
    }

    /// The other profile whose tab was on screen last; nil when no other profile has one (a
    /// fallback is none).
    var profileWithLatestTab: ProfileID? {
        guard profiles.count > 1, let window = store.window(windowID) else { return nil }
        let active = activeProfile
        return window.tabIDs.compactMap { id in isFallback(id) ? nil : store.tabs[id] }
            .filter { $0.profileID != active }
            .max { $0.lastActiveAt < $1.lastActiveAt }?.profileID
    }


    /// Called once per main run loop turn after the window's profile changed (a tab of another
    /// profile was shown, or the profile was deleted): the shell switches history, favorites and
    /// the archive to it.
    var onProfileChange: ((ProfileID) -> Void)?
    private var reportedProfile = Profile.defaultID

    @discardableResult
    func addProfile(named name: String) -> ProfileID? {
        let id = store.addProfile(named: name)
        scheduleChange()
        return id
    }

    @discardableResult
    func renameProfile(_ id: ProfileID, to name: String) -> Bool {
        defer { scheduleChange() }
        return store.renameProfile(id, to: name)
    }

    /// Deletes a profile: its tabs close for good (state files and thumbnails too), its archive
    /// and recently closed tabs go, and its website data store is let go. The caller removes the
    /// store's data and the profile's history database.
    func deleteProfile(_ id: ProfileID) {
        Signposts.signposter.emitEvent(Signposts.profileDelete)
        for tab in store.deleteProfile(id) {
            watches.removeValue(forKey: tab)?.cancel()
            if let engineTab = engineTabs.removeValue(forKey: tab) {
                pool.close(engineTab, keepingSavedState: false)
            }
        }
        pool.forgetProfile(id)
        checkProfile()
        refreshArchiveState()
        scheduleChange()
        // The profile's tabs in other windows went too: they let go of its web views and store.
        app.profileDeleted(id, from: self)
    }

    /// Another window deleted `profile`: its engine tabs here close for good, the pool lets go of
    /// its website data store, and the window moves to another profile if it showed that one.
    func profileDeletedElsewhere(_ profile: ProfileID) {
        for (id, tab) in engineTabs where store.tabs[id] == nil {
            watches.removeValue(forKey: id)?.cancel()
            engineTabs[id] = nil
            pool.close(tab, keepingSavedState: false)
        }
        pool.forgetProfile(profile)
        checkProfile()
        refreshArchiveState()
        scheduleChange()
    }

    func entry(_ id: TabID) -> TabEntry? {
        store.tabs[id]
    }

    /// The engine tab for `id` if one was made already; never makes one.
    func existingTab(_ id: TabID) -> Tab? {
        engineTabs[id]
    }

    /// The tabs before and after `id` in its own list (regular or private): the bar swipe's
    /// neighbours.
    func neighbours(of id: TabID) -> (previous: TabID?, next: TabID?) {
        guard let entry = store.tabs[id] else { return (nil, nil) }
        let list = entries(private: entry.isPrivate, profile: entry.profileID).map(\.id)
            .filter { $0 == id || !excludedFromNeighbours.contains($0) }
        guard let index = list.firstIndex(of: id) else { return (nil, nil) }
        return (index > 0 ? list[index - 1] : nil, index + 1 < list.count ? list[index + 1] : nil)
    }

    /// Reopen Closed Tab has a close of the window's profile to bring back.
    var canReopenClosedTab: Bool { store.lastClosedBatch(in: activeProfile) != nil }

    /// The newest batch on the recently closed stack: what a Reopen offer made right after a close
    /// brings back.
    var lastClosedBatchID: UUID? { store.recentlyClosed.last?.id }

    // MARK: Empty tabs (docs/state-rules.md, principle 7)

    /// A tab with nothing in it: no address, not loading, no failed load. It shows the start
    /// screen (the rules' `start`), and it is a tab like any other: a card, a row, a neighbour and
    /// one of the "others" (owner, 2026-11-29).
    func isEmpty(_ id: TabID) -> Bool {
        // A load asked for and still waiting (the saved cookies, a restore) is not nothing.
        if let tab = engineTabs[id] { return tab.url == nil && tab.askedURL == nil && !tab.isLoading && tab.loadError == nil }
        return store.tabs[id]?.url == nil
    }

    /// Open tabs besides `id`, regular and private together, empty tabs too (the rules' `others`).
    /// A list that holds only its fallback holds no tab (`loneFallback`): closing a list's last
    /// tab leaves it with none, whichever list is on screen (owner, 2026-12-07).
    func otherTabCount(besides id: TabID?) -> Int {
        var count = 0
        for isPrivate in [false, true] where loneFallback(private: isPrivate) == nil {
            count += entries(private: isPrivate).count { $0.id != id }
        }
        return count
    }

    /// The list's fallback when it is all the list holds, still untouched
    /// (`TabStore.loneFallback`): that list has no tab of the user's. It stays the tab on screen
    /// where it shows, but no card, row or count stands for it.
    func loneFallback(private isPrivate: Bool, profile: ProfileID? = nil) -> TabID? {
        store.loneFallback(in: window, private: isPrivate, profile: profile).flatMap { isEmpty($0) ? $0 : nil }
    }

    /// The tabs the user has in a list: none while it holds only its fallback.
    func userTabCount(private isPrivate: Bool, profile: ProfileID? = nil) -> Int {
        loneFallback(private: isPrivate, profile: profile) == nil ? entries(private: isPrivate, profile: profile).count : 0
    }

    /// The user took the fallback as their own (New Tab on it, content on its way into it): its
    /// list has a tab from now on, which the tab row, the sidebar and the counts must hear.
    func takeFallback(_ id: TabID) {
        guard isFallback(id) else { return }
        store.endFallback(id)
        scheduleChange()
    }

    /// The tab of a list the user saw last.
    func mostRecent(private isPrivate: Bool) -> TabID? {
        entries(private: isPrivate).max { $0.lastActiveAt < $1.lastActiveAt }?.id
    }

    /// The engine tab for a store id, made on first use from what the store knows. A tab with an
    /// address reads its state file when it first gets a web view.
    func tab(_ id: TabID) -> Tab {
        if let tab = engineTabs[id] { return tab }
        let entry = store.tabs[id]
        let tab: Tab
        let profile = entry?.profileID ?? activeProfile
        if let entry, entry.isPrivate {
            // A private tab from the last launch comes back with its history.
            tab = pool.makeTab(id: id, restoring: app.privateTabs.takeRestoration(for: id), isPrivate: true, profile: profile)
        } else if let url = entry?.url {
            tab = pool.makeSavedTab(id: id, url: url, title: entry?.title ?? "", profile: profile)
        } else {
            tab = pool.makeTab(id: id, profile: profile)
        }
        adopt(tab)
        return tab
    }

    // MARK: Changing

    /// A new tab at the end of its list (or after `opener`), shown in the focused pane unless
    /// `inBackground`, in the opener's profile, else `profile`, else the window's. It has no web
    /// view until it is shown or loads something.
    @discardableResult
    func newTab(
        url: URL? = nil, isPrivate: Bool = false, opener: Tab? = nil, inBackground: Bool = false, profile: ProfileID? = nil
    ) -> Tab {
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.tabOpen, id: signposter.makeSignpostID(), "\(inBackground ? "background" : "shown")")
        defer { signposter.endInterval(Signposts.tabOpen, interval) }
        let id = store.open(
            url, in: window, opener: opener?.id, inBackground: inBackground, isPrivate: isPrivate || opener?.isPrivate == true,
            profile: profile
        )
        checkProfile()
        // The store shows a new tab itself, so `select` finds nothing to tell the lists.
        scheduleChange()
        return tab(id)
    }

    /// The list's fallback tab (`TabStore.fallbackTabIDs`): a new empty tab of that mode (and
    /// profile), shown in the focused pane, where the list's last tab closed.
    func newFallbackTab(isPrivate: Bool, profile: ProfileID? = nil) -> Tab {
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.tabOpen, id: signposter.makeSignpostID(), "fallback")
        defer { signposter.endInterval(Signposts.tabOpen, interval) }
        let id = store.openFallback(in: window, private: isPrivate, profile: profile)
        checkProfile()
        return tab(id)
    }

    /// The tab is its list's fallback, still untouched (`TabStore.fallbackTabIDs`).
    func isFallback(_ id: TabID) -> Bool {
        store.isFallback(id) && isEmpty(id)
    }

    /// A tab the pool made for a popup: opened next to its opener and shown.
    func add(_ child: Tab, after opener: Tab) {
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.tabOpen, id: signposter.makeSignpostID(), "popup")
        defer { signposter.endInterval(Signposts.tabOpen, interval) }
        adopt(child)
        store.open(child.url, in: window, opener: opener.id, isPrivate: child.isPrivate, id: child.id)
        checkProfile()
        scheduleChange()
    }

    // MARK: The post viewer's page (docs/research/post-viewing.md)

    /// A regular tab of the window's profile that is in no list: the post viewer's page. The
    /// pool owns its web view as any tab's; the store never hears of it, so it has no card, no
    /// row, no saved state and no place in iCloud tabs, until `adoptDetached` makes it a tab.
    func makeDetachedTab() -> Tab {
        pool.makeDetachedTab(profile: activeProfile)
    }

    /// "Open as Tab": the viewer's page joins the window's list at the end, shown, with the
    /// web view it already has.
    func adoptDetached(_ tab: Tab) {
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.tabOpen, id: signposter.makeSignpostID(), "viewer")
        defer { signposter.endInterval(Signposts.tabOpen, interval) }
        adopt(tab)
        pool.adoptDetached(tab)
        store.open(tab.savedURL, title: tab.title.isEmpty ? nil : tab.title, in: window, profile: tab.profileID, id: tab.id)
        checkProfile()
        scheduleChange()
    }

    /// The viewer closed its page for good: the pool releases everything it held for it.
    func closeDetached(_ tab: Tab) {
        guard engineTabs[tab.id] == nil, tab.isDetached else { return }
        pool.close(tab, keepingSavedState: false)
    }

    /// Moves the window's selection to `tab`. The lists (strip, sidebar, switcher) draw the
    /// selection from the store, so a change of it is a change they must hear of; `scheduleChange`
    /// coalesces per run-loop turn.
    func select(_ tab: Tab, pickingProfile: Bool = false) {
        let before = store.selectedTabID(in: window)
        guard before != tab.id else { return }
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.tabSelect, id: signposter.makeSignpostID())
        defer { signposter.endInterval(Signposts.tabSelect, interval) }
        store.select(tab.id, pickingProfile: pickingProfile)
        checkProfile()
        if store.selectedTabID(in: window) != before { scheduleChange() }
    }

    // MARK: Panes

    /// Shows `id` in `pane` (a tab already in the other pane trades places), focusing that pane.
    func show(_ id: TabID, inPane pane: Int) {
        store.select(id, pane: pane)
        checkProfile()
    }

    /// Splits the window, `id` in the new pane, focused; the first pane keeps a tab of its own
    /// (TabStore's rule). No-op when already split.
    func split(showing id: TabID?) {
        store.split(window, showing: id)
        checkProfile()
    }

    /// Closes `pane`; its tab stays open. The other pane is focused.
    func closePane(_ pane: Int, touching: Bool = true) {
        store.closePane(pane, in: window, touching: touching)
        checkProfile()
    }

    func focusPane(_ pane: Int) {
        store.focusPane(pane, in: window)
        checkProfile()
    }

    func swapPanes() {
        store.swapPanes(in: window)
    }

    // MARK: Splits (docs/research/split-tab-entry.md)

    /// The window's splits of one mode, on screen or not.
    func splits(private isPrivate: Bool) -> [TabSplit] {
        store.window(windowID)?.splits.filter { $0.tabs.first.flatMap { store.tabs[$0]?.isPrivate } == isPrivate } ?? []
    }

    /// The split `tab` is a half of, on screen or not.
    func split(of tab: TabID) -> TabSplit? { store.window(windowID)?.split(of: tab) }

    /// The split both panes show now.
    var shownSplit: TabSplit? { store.window(windowID)?.shownSplit }

    /// Separate Tabs: both tabs stay open, each a tab of its own.
    func separate(_ split: UUID) {
        store.separate(split, in: window)
        checkProfile()
        scheduleChange()
    }

    /// Makes two tabs one split (`TabStore.pair`): shown now with `focused` focused, or an entry
    /// off screen. False when they can't be one.
    @discardableResult
    func pair(_ left: TabID, _ right: TabID, focused: Int, show: Bool) -> Bool {
        guard store.pair(left, right, focused: focused, in: window, show: show) else { return false }
        checkProfile()
        scheduleChange()
        return true
    }

    /// Swap Sides for a split that is not on screen (`swapPanes` for the one that is).
    func swapSplit(_ split: UUID) {
        store.swapSplit(split, in: window)
        scheduleChange()
    }

    /// Moves a split's two tabs together to `index` among the tabs its list shows.
    func moveSplit(_ split: UUID, to index: Int) {
        guard let first = store.window(windowID)?.splits.first(where: { $0.id == split })?.tabs.first,
              let entry = store.tabs[first] else { return }
        store.moveSplit(
            split, in: window, to: index, among: entries(private: entry.isPrivate, profile: entry.profileID).map(\.id)
        )
        // The other lists follow (a split card dragged in the switcher: the strip and the
        // sidebar show the new order).
        scheduleChange()
    }

    /// Closes a tab. Its state file and thumbnail stay for Reopen Closed Tab (a private tab keeps
    /// nothing). The pane then shows the store's choice (`selectedID`).
    func close(_ id: TabID) {
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.tabClose, id: signposter.makeSignpostID())
        defer { signposter.endInterval(Signposts.tabClose, interval) }
        let wasPrivate = store.tabs[id]?.isPrivate == true
        store.close(id)
        drop(id)
        // A closed half of a split of two profiles leaves the window on the other's profile.
        checkProfile()
        if wasPrivate { privateTabsChanged() }
    }

    /// Closes tabs as one close: one batch, which Reopen brings back together (a split closed
    /// whole comes back a split).
    func close(_ ids: [TabID]) {
        guard ids.count != 1 else { return close(ids[0]) }
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.tabClose, id: signposter.makeSignpostID(), "\(ids.count)")
        defer { signposter.endInterval(Signposts.tabClose, interval) }
        let wasPrivate = ids.contains { store.tabs[$0]?.isPrivate == true }
        store.close(ids)
        for id in ids { drop(id) }
        checkProfile()
        if wasPrivate { privateTabsChanged() }
    }

    /// Removes an empty tab with no Reopen: a New Tab cancelled, or replaced by Leave Private
    /// (docs/state-rules.md, principle 7).
    func discard(_ id: TabID, refillingPane: Bool = true) {
        let wasPrivate = store.tabs[id]?.isPrivate == true
        store.discard(id, refillingPane: refillingPane)
        drop(id)
        checkProfile()
        if wasPrivate { privateTabsChanged() }
    }

    /// Close All Tabs: every regular tab except pinned ones, or every private tab, as one batch that
    /// Reopen Closed Tab brings back (private tabs never come back).
    func closeAll(private isPrivate: Bool, profile: ProfileID? = nil) {
        Signposts.signposter.emitEvent(Signposts.tabCloseAll, "\(isPrivate ? "private" : "regular")")
        let before = Set(entries(private: isPrivate, profile: profile).map(\.id))
        store.closeAllTabs(in: window, private: isPrivate, profile: profile)
        let after = Set(entries(private: isPrivate, profile: profile).map(\.id))
        for id in before.subtracting(after) { drop(id) }
        checkProfile()
        if isPrivate { privateTabsChanged() }
    }

    /// Close Other Tabs on `id`: the rest of its list (its mode and profile) as one batch; its
    /// split partner and pinned tabs stay (`TabStore.closeOtherTabs(keeping:)`). Returns the
    /// closed ids.
    @discardableResult
    func closeOthers(keeping id: TabID, confirmed: [TabID], source: String) -> [TabID] {
        let isPrivate = store.tabs[id]?.isPrivate == true
        Signposts.signposter.emitEvent(Signposts.tabCloseOthers, "\(source, privacy: .public) \(isPrivate ? "private" : "regular")")
        let closed = store.closeOtherTabs(keeping: id, confirmed: confirmed)
        for closedID in closed { drop(closedID) }
        checkProfile()
        if isPrivate { privateTabsChanged() }
        return closed
    }

    /// The tabs Close Other Tabs on `id` would close now (empty hides it): the menus count them
    /// and the close takes exactly these.
    func closeOthersTargets(keeping id: TabID) -> [TabID] {
        store.otherTabs(closedByCloseOthersOn: id)
    }

    /// Reopens the window's profile's last closed batch, the one closed in this window first;
    /// the store shows it, and tabs of a window that is gone come back here. Returns its ids.
    @discardableResult
    func reopenLastClosed() -> [TabID] {
        Signposts.signposter.emitEvent(Signposts.tabReopen)
        defer {
            checkProfile()
            app.didChange(from: self)
        }
        return showReopenedElsewhere(store.reopenLastClosed(in: activeProfile, window: window))
    }

    /// Reopens exactly the batch a Reopen offer was made for; nothing if it is gone, or if it is
    /// not of `profile` (default: the window's): an undo never moves the window to another
    /// profile (F14 of the tab model). The switcher passes the profile it lists.
    @discardableResult
    func reopenClosed(_ batchID: UUID, profile: ProfileID? = nil, inBackground: Bool = false) -> [TabID] {
        Signposts.signposter.emitEvent(Signposts.tabReopen)
        defer {
            checkProfile()
            app.didChange(from: self)
        }
        return showReopenedElsewhere(
            store.reopenClosed(batchID, fallbackWindow: window, profile: profile ?? activeProfile, inBackground: inBackground)
        )
    }

    /// Reopened tabs go back to their own window when it is still open, and the store may show one
    /// there: that window shows it through its own path (`AppTabs.requestShow`), never a store
    /// choice its screen does not follow (W14c of the bug audit). Returns `ids`.
    private func showReopenedElsewhere(_ ids: [TabID]) -> [TabID] {
        var asked: Set<WindowID> = []
        for id in ids {
            guard let other = store.windowID(of: id), other != window, asked.insert(other).inserted,
                  let shown = store.selectedTabID(in: other), ids.contains(shown) else { continue }
            app.requestShow(shown)
        }
        return ids
    }

    /// A regular tab of a profile other than the window's: only an explicit pick in the switcher
    /// shows one (F14 of the tab model). Private tabs belong to no profile.
    func isOfOtherProfile(_ tab: Tab) -> Bool {
        !tab.isPrivate && (store.tabs[tab.id]?.profileID ?? tab.profileID) != activeProfile
    }

    /// Whether a closed batch is the window's profile's (a Reopen outside the switcher brings back
    /// only those).
    func isWindowProfiles(closedBatch batchID: UUID) -> Bool {
        store.closedBatch(batchID, holds: activeProfile)
    }

    /// Moves `id` to `index` in its list as the gallery, strip and sidebar show it (every tab of
    /// the list, in its order).
    func move(_ id: TabID, to index: Int) {
        guard let entry = store.tabs[id] else { return }
        store.move(id, to: index, among: entries(private: entry.isPrivate, profile: entry.profileID).map(\.id))
        if entry.isPrivate { app.privateTabs.scheduleSave() }
        // The other lists follow (a card dragged in the switcher: the strip and the sidebar).
        scheduleChange()
    }

    /// What a restore from the archive came to (`restoreArchived(_:)`).
    enum ArchiveRestore {
        /// The tab is in this window, shown: restored now, or restored here before.
        case here(Tab)
        /// Another window restored it first: that window shows it (`AppTabs.requestShow`).
        case elsewhere
        /// It left the archive meanwhile (deleted, or restored and closed): nothing came back.
        case gone
    }

    /// Brings an archived tab back at the end of the list and shows it. A tab already back (a
    /// list read before another window restored it) is never made twice: the window that holds
    /// it shows it (W14d of the bug audit).
    @discardableResult
    func restoreArchived(_ archived: ArchivedTab) -> ArchiveRestore {
        Signposts.signposter.emitEvent(Signposts.tabUnarchive)
        defer {
            checkProfile()
            refreshArchiveState()
        }
        guard let id = store.restoreArchived(archived.entry, archivedAt: archived.archivedAt, in: window) else { return .gone }
        guard store.windowID(of: id) == window else {
            app.requestShow(id)
            return .elsewhere
        }
        let tab = tab(id)
        app.didChange(from: self)
        return .here(tab)
    }

    func deleteArchived(_ ids: [TabID]) {
        store.deleteArchived(ids)
        refreshArchiveState()
        app.didChange(from: self)
    }

    /// Reads whether the window's profile's archive holds anything, off the main thread (one
    /// count, after the pending tab writes), so Archived Tabs shows only when it leads somewhere.
    func refreshArchiveState() {
        if countedArchiveRevision != store.archiveRevision { onArchiveChange?() }
        countedArchiveRevision = store.archiveRevision
        let profile = activeProfile
        if let watchedArchive, watchedArchive != profile { refreshArchiveState(of: watchedArchive) }
        // Counts asked for in a row (another window's changes ask too) may end out of order: only
        // the latest one counts.
        let request = (archiveCounts[profile] ?? 0) + 1
        archiveCounts[profile] = request
        Task { [weak self, database] in
            guard let database = await database() else { return }
            let count = (try? await database.archivedTabCount(profile: profile)) ?? 0
            guard let self, activeProfile == profile, archiveCounts[profile] == request, hasArchivedTabs != (count > 0) else { return }
            hasArchivedTabs = count > 0
            scheduleChange()
        }
    }

    /// Moves tabs not opened for `setting`'s interval to the archive (launch and each return to
    /// the foreground). WebKit is asked first whether hidden tabs play media, so a tab playing
    /// sound stays. Archived tabs keep their state file.
    func archiveIdleTabs(after setting: ArchiveAfter) async {
        guard isSessionLoaded, !store.isArchivePassRunning else { return }
        store.isArchivePassRunning = true
        defer { store.isArchivePassRunning = false }
        // Tabs past their 30 days leave the archive first, whatever the setting; every window's
        // archive lists follow.
        store.pruneArchive()
        app.archiveDidChange(from: self)
        guard setting.interval != nil else { return refreshArchiveState() }
        // Empty tabs idle as long go with no trace (nothing to archive), in every window, before
        // the archive's count is read: a New Tab nobody came back to never piles up.
        let closedEmpty = store.closeIdleEmptyTabs(after: setting)
        for id in closedEmpty { drop(id) }
        if !closedEmpty.isEmpty { app.didChange(from: self) }
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.tabArchive, id: signposter.makeSignpostID())
        let visible = store.visibleTabIDs
        for (id, tab) in engineTabs where !visible.contains(id) && tab.tier != .discarded {
            await tab.refreshMediaState()
        }
        // The archive keeps `archivedTabLimit` tabs and drops the oldest past it: a pass moves
        // only what fits, longest idle first, and leaves the rest for the next one. The count
        // waits for the prune above and every earlier pass to be written, and is read last, with
        // one pass at a time across windows. Unread, nothing moves (it is tried again).
        guard let archive = await database(), let held = try? await archive.archivedTabCount() else {
            signposter.endInterval(Signposts.tabArchive, interval, "0")
            return refreshArchiveState()
        }
        let archived = await store.archiveIdleTabs(after: setting, room: FixedChoices.archivedTabLimit - held)
        for id in archived { drop(id) }
        // The count reads after the prune and the archive are written.
        refreshArchiveState()
        // Other windows' idle tabs went too, and the prune may have emptied the archive there.
        app.didChange(from: self)
        signposter.endInterval(Signposts.tabArchive, interval, "\(archived.count)")
    }

    /// Writes what is waiting. Call when the app moves to the background.
    func flush() async {
        await app.flush()
    }

    /// Archived tabs past their 30 days leave the archive (written off the main thread).
    func pruneArchive() {
        guard isSessionLoaded else { return }
        store.pruneArchive()
        refreshArchiveState()
        app.archiveDidChange(from: self)
    }

    /// Whether the database no longer lists `profile`: its deletion is written. A write that gave
    /// up (`TabSessionWriter` retries, then drops) leaves it listed, so its data must stay.
    func isProfileDeletionSaved(_ profile: ProfileID) async -> Bool {
        await store.flush()
        guard let database = await database(), let saved = try? await database.loadTabSession() else { return false }
        return !saved.profiles.contains { $0.id == profile }
    }

    /// The profiles the database lists once what is queued is written: a relaunch brings them
    /// back, so their data must stay. Nil when it can't be read.
    func savedProfileIDs() async -> Set<ProfileID>? {
        await store.flush()
        guard let database = await database(), let saved = try? await database.savedProfiles() else { return nil }
        return Set(saved.keys)
    }

    // MARK: Restore

    /// Loads the saved session off the main thread and gives the store its persistence. Every
    /// saved tab is back in the list; none has a web view yet. Returns the selected tab (it reads
    /// its state file when shown), unless the user opened a page meanwhile.
    func restoreSession() async -> Tab? {
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.launchRestoreTab)
        defer { signposter.endInterval(Signposts.launchRestoreTab, interval) }
        await app.load()
        isRestoreDone = true
        guard app.isLoaded else { return nil }
        windowID = app.resolved(windowID)
        guard !isSessionLoaded else { return nil }
        isSessionLoaded = true
        checkProfile()
        refreshArchiveState()
        scheduleChange()
        // An empty tab comes back too: it is the tab the user was on (its start screen).
        guard !app.hadTabsBeforeLoad(windowID), let id = selectedID, store.tabs[id] != nil else { return nil }
        return tab(id)
    }

    /// The saved session came in after this window's restore ended without it (the first read
    /// failed; `AppTabs.load` read it again): the window's tabs joined it, the tab on screen stays,
    /// and the lists, the archive and the profile follow.
    func sessionLoadedLate() {
        guard app.isLoaded, isRestoreDone, !isSessionLoaded else { return }
        windowID = app.resolved(windowID)
        isSessionLoaded = true
        checkProfile()
        refreshArchiveState()
        scheduleChange()
        onSessionLoadedLate?()
    }

    /// Deletes files no tab row names any more: state files left by a crash between two writes,
    /// and thumbnails of tabs gone for good. Off the main thread, after launch.
    func pruneFiles() async {
        guard let database = await database() else { return }
        // Only files older than this may go: a tab made from here on keeps its new files.
        let cutoff = Date()
        await store.flush()
        // Tabs in the store are kept even when their row is not written yet (a change, or tabs
        // opened before the session loaded, still waiting for the writer).
        let open = Set(store.tabs.keys)
        do { try await database.removeOrphanedTabStates(alsoKeeping: open, writtenBefore: cutoff) } catch { WriteFailures.note("tabs.removeOrphanedStates", error) }
        guard let referenced = try? await database.referencedTabIDs() else { return }
        await pool.thumbnails.prune(keeping: referenced.union(open), writtenBefore: cutoff)
    }

    // MARK: Private

    /// Starts following an engine tab's address, title and thumbnail into the store.
    private func adopt(_ tab: Tab) {
        engineTabs[tab.id] = tab
        watches[tab.id] = TabWatch(tab) { [weak self] tab in self?.pageChanged(tab) }
    }

    /// The store keeps each tab's address and title for relaunch and archive search, and its
    /// thumbnail's revision.
    private func pageChanged(_ tab: Tab) {
        guard store.tabs[tab.id] != nil else { return }
        store.updatePage(tab.id, url: tab.savedURL, title: tab.title.isEmpty ? nil : tab.title)
        app.pageChanged(from: self)
        if tab.isPrivate { app.privateTabs.scheduleSave() }
        // A private tab's entry is never written, so its revision only reaches the gallery.
        if tab.thumbnailRevision > 0 {
            store.setThumbnail(TabThumbnail(fileName: tab.id.uuidString + ".jpg", revision: tab.thumbnailRevision), for: tab.id)
        }
        scheduleChange()
    }

    /// Forgets the engine tab of a tab that left the store; its state file and thumbnail stay.
    private func drop(_ id: TabID) {
        watches.removeValue(forKey: id)?.cancel()
        if let tab = engineTabs.removeValue(forKey: id) {
            pool.close(tab, keepingSavedState: true)
        }
        scheduleChange()
    }

    /// Called when the last private tab closed, after the pool dropped the private session: the
    /// session's other private-only state (cookie banner choices) goes with it.
    var privateSessionDidEnd: (() -> Void)?

    /// A private tab closed: the kept private tabs follow, and the last one ends the session.
    private func privateTabsChanged() {
        app.privateTabs.scheduleSave()
        endPrivateSessionIfEmpty()
    }

    private func endPrivateSessionIfEmpty() {
        guard entries(private: true).isEmpty else { return }
        pool.endPrivateSession()
        privateSessionDidEnd?()
    }

    /// A split's empty half the store let go when a tab took its pane (`TabStore.emptyHalfTabIDs`)
    /// leaves the engine too, on the next turn, once the shell has moved it off screen.
    private func dropTabsTheStoreLetGo() {
        guard !dropScheduled, engineTabs.keys.contains(where: { store.tabs[$0] == nil }) else { return }
        dropScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            dropScheduled = false
            for id in engineTabs.keys where store.tabs[id] == nil { drop(id) }
        }
    }

    private func scheduleChange() {
        guard !changeScheduled else { return }
        changeScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            changeScheduled = false
            onChange?()
        }
    }

    /// Tells the shell when the window's profile changed. Called after every change that shows a
    /// tab (only showing a tab, or deleting a profile, changes it), so it costs one comparison.
    private func checkProfile() {
        dropTabsTheStoreLetGo()
        let profile = activeProfile
        guard profile != reportedProfile else { return }
        reportedProfile = profile
        refreshArchiveState()
        onProfileChange?(profile)
    }
}

/// Calls `changed` when an engine tab's address, title or thumbnail changes, at most once per main
/// run loop turn. One per engine tab, for tabs on screen and off.
private final class TabWatch {
    private weak var tab: Tab?
    private let changed: (Tab) -> Void
    private var isCancelled = false
    private var last: (URL?, String, Int, URL?)?

    init(_ tab: Tab, changed: @escaping (Tab) -> Void) {
        self.tab = tab
        self.changed = changed
        track()
    }

    func cancel() {
        isCancelled = true
    }

    private func track() {
        guard !isCancelled, let tab else { return }
        let value = withObservationTracking {
            (tab.savedURL, tab.title, tab.thumbnailRevision, tab.askedURL)
        } onChange: { [weak self] in
            Task { @MainActor in self?.track() }
        }
        if let last, last == value { return }
        let first = last == nil
        last = value
        // Nothing to report for a tab just made: the store already has what it was made from.
        if !first { changed(tab) }
    }
}
#endif
