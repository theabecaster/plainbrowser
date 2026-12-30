#if canImport(UIKit)
import BrowserCore
import Foundation
import Observation
import os
import PerfSignposts
import Storage
import WebEngine

/// Keeps the engine's `Tab` objects in step with BrowserCore's `TabStore`, the one owner of the tab list (docs/decisions.md, "Tab
/// model and persistence"). Both use the same `TabID`. This type maps ids to engine tabs and tells the store what their pages
/// became.
///
/// Engine tabs are made lazily: a tab restored at launch, reopened or brought back from the archive has none until it is shown,
/// and then reads its state file off the main thread (`WebViewPool.makeSavedTab`). Closing or archiving a tab keeps its state
/// file and thumbnail; Storage deletes them once no row names the tab.
final class EngineTabs {
    let pool: WebViewPool
    let app: AppTabs
    var store: TabStore { app.store }
    /// The window this scene shows: every read and change here acts on it.
    private(set) var windowID: WindowID
    /// Tabs the bar swipe and Next/Previous Tab skip: the other pane's tab while a split shows.
    var excludedFromNeighbours: Set<TabID> = []
    private var engineTabs: [TabID: Tab] = [:]
    private var watches: [TabID: TabWatch] = [:]
    private let database: DatabaseProvider
    private let tabStates: TabStateStore?
    /// Called once per main run loop turn after the tab list or a tab's title, address or thumbnail changed.
    var onChange: (() -> Void)?
    /// Another window's "Switch to Tab" asks this window to show one of its tabs. Answers whether it did.
    var onShowRequest: ((TabID) -> Bool)?
    /// A tab of another window changed its address or title, once per turn of the run loop however many did.
    var onPagesChangedElsewhere: (() -> Void)?
    /// What the archive holds changed, here or in another window.
    var onArchiveChange: (() -> Void)?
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
    private(set) var isSessionLoaded = false
    /// `restoreSession()` has ended, with the saved session in or without it. What waits for the saved tabs on screen waits for this,
    /// never longer.
    private(set) var isRestoreDone = false
    var areProfilesKnown: Bool { app.areProfilesKnown }
    private(set) var hasArchivedTabs = false
    /// Other profiles whose archive holds something, as last counted for the switcher, which lists any profile's tabs.
    private var otherArchives: Set<ProfileID> = []
    /// The other profile counted last: counted again whenever the window's is, so a change while its list is up shows there too.
    private var watchedArchive: ProfileID?
    /// The latest count asked for per profile: an older count that ends later is dropped.
    private var archiveCounts: [ProfileID: Int] = [:]
    /// The store's `archiveRevision` when this window last counted its archive.
    private var countedArchiveRevision = 0

    func hasArchivedTabs(in profile: ProfileID) -> Bool {
        profile == activeProfile ? hasArchivedTabs : otherArchives.contains(profile)
    }

    /// Counts `profile`'s archive off the main thread.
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

    /// - Parameter windowID: the window the scene showed last time; `AppTabs` decides which one it shows.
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

    func releaseWindow() {
        app.release(windowID)
    }

    func isLoadWaiting(_ id: TabID) -> Bool {
        engineTabs[id]?.askedURL != nil
    }

    /// Whether this window's engine tab `id` shows or loads something, whatever the store has heard yet.
    func holdsContent(_ id: TabID) -> Bool {
        engineTabs[id] != nil && !isEmpty(id)
    }

    func isBusy(_ id: TabID) -> Bool {
        engineTabs[id]?.isBusy ?? false
    }

    /// Picture in picture included.
    var playsPrivateMedia: Bool {
        engineTabs.values.contains { $0.isPrivate && ($0.isPlayingAudibly || $0.isInPictureInPicture) }
    }

    /// A private tab's first load is on its way, or failed (the error page names the address). The lock hides those too.
    var showsPrivateAddress: Bool {
        engineTabs.values.contains { $0.isPrivate && ($0.isLoading || $0.loadError != nil) }
    }

    /// A private tab's back/forward history now; nil when this window has no engine tab for it.
    func privateHistory(of id: TabID) -> Data?? {
        guard let tab = engineTabs[id] else { return nil }
        return .some(pool.interactionState(ofPrivate: tab))
    }

    func refreshPrivateMedia() async {
        for tab in engineTabs.values where tab.isPrivate { await tab.refreshMediaState() }
    }

    /// Another window changed the store: engine tabs whose tab left it go, and the lists reload.
    func storeChangedElsewhere() {
        for id in engineTabs.keys where store.tabs[id] == nil { drop(id) }
        checkProfile()
        if store.archiveRevision != countedArchiveRevision { refreshArchiveState() }
        scheduleChange()
    }

    /// Another window changed only the archive (a prune).
    func archiveChangedElsewhere() {
        if store.archiveRevision != countedArchiveRevision { refreshArchiveState() }
    }

    private var window: WindowID { windowID }

    var panes: [TabID?] { store.window(windowID)?.panes ?? [nil] }
    var focusedPane: Int { store.window(windowID)?.focusedPane ?? 0 }

    // MARK: Reading

    var selectedID: TabID? {
        store.selectedTabID(in: window)
    }

    var selected: Tab? {
        selectedID.map(tab)
    }

    /// The window's tabs in order: one profile's regular tabs (the window's unless `profile` names another), or the private ones.
    func entries(private isPrivate: Bool, profile: ProfileID? = nil) -> [TabEntry] {
        store.tabs(in: window, private: isPrivate, profile: profile)
    }

    // MARK: Profiles

    var profiles: [Profile] { store.profiles }

    /// The regular tab on screen is always of it, and it changes only by an explicit pick in the switcher.
    var activeProfile: ProfileID { store.profileID(of: window) }

    /// Tabs of the window's other profiles. A list's untouched fallback does not count: Tabs would offer a list that opens on nothing.
    var otherProfilesTabCount: Int {
        guard profiles.count > 1, let window = store.window(windowID) else { return 0 }
        let active = activeProfile
        return window.tabIDs.count { id in
            store.tabs[id].map { $0.profileID != active } == true && !isFallback(id)
        }
    }

    /// The other profile whose tab was on screen last; nil when no other profile has one.
    var profileWithLatestTab: ProfileID? {
        guard profiles.count > 1, let window = store.window(windowID) else { return nil }
        let active = activeProfile
        return window.tabIDs.compactMap { id in isFallback(id) ? nil : store.tabs[id] }
            .filter { $0.profileID != active }
            .max { $0.lastActiveAt < $1.lastActiveAt }?.profileID
    }


    /// Called once per main run loop turn after the window's profile changed: the shell switches history, favorites and the archive.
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

    /// Its tabs close for good (state files and thumbnails too), its archive and recently closed tabs go, and its website data store
    /// is let go. The caller removes the store's data and the profile's history database.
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
        app.profileDeleted(id, from: self)
    }

    /// Another window deleted `profile`: its engine tabs here close for good, and the window moves to another profile if it showed it.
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

    func existingTab(_ id: TabID) -> Tab? {
        engineTabs[id]
    }

    /// The tabs before and after `id` in its own list.
    func neighbours(of id: TabID) -> (previous: TabID?, next: TabID?) {
        guard let entry = store.tabs[id] else { return (nil, nil) }
        let list = entries(private: entry.isPrivate, profile: entry.profileID).map(\.id)
            .filter { $0 == id || !excludedFromNeighbours.contains($0) }
        guard let index = list.firstIndex(of: id) else { return (nil, nil) }
        return (index > 0 ? list[index - 1] : nil, index + 1 < list.count ? list[index + 1] : nil)
    }

    var canReopenClosedTab: Bool { store.lastClosedBatch(in: activeProfile) != nil }

    /// What a Reopen offer made right after a close brings back.
    var lastClosedBatchID: UUID? { store.recentlyClosed.last?.id }

    // MARK: Empty tabs (docs/state-rules.md, principle 7)

    /// No address, not loading, no failed load: it shows the start screen, and is a tab like any other.
    func isEmpty(_ id: TabID) -> Bool {
        // A load asked for and still waiting is not nothing.
        if let tab = engineTabs[id] { return tab.url == nil && tab.askedURL == nil && !tab.isLoading && tab.loadError == nil }
        return store.tabs[id]?.url == nil
    }

    /// Open tabs besides `id`, regular and private together, empty tabs too. A list that holds only its fallback holds no tab.
    func otherTabCount(besides id: TabID?) -> Int {
        var count = 0
        for isPrivate in [false, true] where loneFallback(private: isPrivate) == nil {
            count += entries(private: isPrivate).count { $0.id != id }
        }
        return count
    }

    /// The list's fallback when it is all the list holds, still untouched: it shows on screen, but no card, row or count stands for it.
    func loneFallback(private isPrivate: Bool, profile: ProfileID? = nil) -> TabID? {
        store.loneFallback(in: window, private: isPrivate, profile: profile).flatMap { isEmpty($0) ? $0 : nil }
    }

    /// None while the list holds only its fallback.
    func userTabCount(private isPrivate: Bool, profile: ProfileID? = nil) -> Int {
        loneFallback(private: isPrivate, profile: profile) == nil ? entries(private: isPrivate, profile: profile).count : 0
    }

    /// The user took the fallback as their own (New Tab on it, content on its way into it): its list has a tab from now on.
    func takeFallback(_ id: TabID) {
        guard isFallback(id) else { return }
        store.endFallback(id)
        scheduleChange()
    }

    func mostRecent(private isPrivate: Bool) -> TabID? {
        entries(private: isPrivate).max { $0.lastActiveAt < $1.lastActiveAt }?.id
    }

    /// The engine tab for a store id, made on first use. It reads its state file when it first gets a web view.
    func tab(_ id: TabID) -> Tab {
        if let tab = engineTabs[id] { return tab }
        let entry = store.tabs[id]
        let tab: Tab
        let profile = entry?.profileID ?? activeProfile
        if let entry, entry.isPrivate {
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

    /// A new tab at the end of its list (or after `opener`), in the opener's profile, else `profile`, else the window's. It has no web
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

    /// The list's fallback tab (`TabStore.fallbackTabIDs`), shown where the list's last tab closed.
    func newFallbackTab(isPrivate: Bool, profile: ProfileID? = nil) -> Tab {
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.tabOpen, id: signposter.makeSignpostID(), "fallback")
        defer { signposter.endInterval(Signposts.tabOpen, interval) }
        let id = store.openFallback(in: window, private: isPrivate, profile: profile)
        checkProfile()
        return tab(id)
    }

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

    /// A regular tab that is in no list: the post viewer's page. The pool owns its web view; the store never hears of it, so it has no
    /// card, no saved state and no place in iCloud tabs, until `adoptDetached`.
    func makeDetachedTab() -> Tab {
        pool.makeDetachedTab(profile: activeProfile)
    }

    /// "Open as Tab": the viewer's page joins the window's list at the end, shown, with the web view it already has.
    func adoptDetached(_ tab: Tab) {
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.tabOpen, id: signposter.makeSignpostID(), "viewer")
        defer { signposter.endInterval(Signposts.tabOpen, interval) }
        adopt(tab)
        pool.adoptDetached(tab)
        store.open(tab.savedURL, title: tab.title.isEmpty ? nil : tab.title, in: window, profile: tab.profileID, id: tab.id)
        checkProfile()
    }

    func closeDetached(_ tab: Tab) {
        guard engineTabs[tab.id] == nil, tab.isDetached else { return }
        pool.close(tab, keepingSavedState: false)
    }

    /// The lists draw the selection from the store, so they must hear of a change of it.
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

    /// A tab already in the other pane trades places. Focuses that pane.
    func show(_ id: TabID, inPane pane: Int) {
        store.select(id, pane: pane)
        checkProfile()
    }

    func split(showing id: TabID?) {
        store.split(window, showing: id)
        checkProfile()
    }

    /// Its tab stays open. The other pane is focused.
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

    func splits(private isPrivate: Bool) -> [TabSplit] {
        store.window(windowID)?.splits.filter { $0.tabs.first.flatMap { store.tabs[$0]?.isPrivate } == isPrivate } ?? []
    }

    func split(of tab: TabID) -> TabSplit? { store.window(windowID)?.split(of: tab) }

    var shownSplit: TabSplit? { store.window(windowID)?.shownSplit }

    /// Both tabs stay open, each a tab of its own.
    func separate(_ split: UUID) {
        store.separate(split, in: window)
        checkProfile()
        scheduleChange()
    }

    /// Shown now with `focused` focused, or an entry off screen. False when they can't be one.
    @discardableResult
    func pair(_ left: TabID, _ right: TabID, focused: Int, show: Bool) -> Bool {
        guard store.pair(left, right, focused: focused, in: window, show: show) else { return false }
        checkProfile()
        scheduleChange()
        return true
    }

    /// For a split that is not on screen (`swapPanes` for the one that is).
    func swapSplit(_ split: UUID) {
        store.swapSplit(split, in: window)
        scheduleChange()
    }

    func moveSplit(_ split: UUID, to index: Int) {
        guard let first = store.window(windowID)?.splits.first(where: { $0.id == split })?.tabs.first,
              let entry = store.tabs[first] else { return }
        store.moveSplit(
            split, in: window, to: index, among: entries(private: entry.isPrivate, profile: entry.profileID).map(\.id)
        )
        // sidebar show the new order).
        scheduleChange()
    }

    /// Its state file and thumbnail stay for Reopen Closed Tab (a private tab keeps nothing). The pane then shows `selectedID`.
    func close(_ id: TabID) {
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.tabClose, id: signposter.makeSignpostID())
        defer { signposter.endInterval(Signposts.tabClose, interval) }
        let wasPrivate = store.tabs[id]?.isPrivate == true
        store.close(id)
        drop(id)
        // A closed half of a split can leave the window on the other's profile.
        checkProfile()
        if wasPrivate { privateTabsChanged() }
    }

    /// Closes tabs as one batch, which Reopen brings back together.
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

    /// Removes an empty tab with no Reopen (docs/state-rules.md, principle 7).
    func discard(_ id: TabID, refillingPane: Bool = true) {
        let wasPrivate = store.tabs[id]?.isPrivate == true
        store.discard(id, refillingPane: refillingPane)
        drop(id)
        checkProfile()
        if wasPrivate { privateTabsChanged() }
    }

    /// Every regular tab except pinned ones, or every private tab, as one batch that Reopen Closed Tab brings back (private tabs never
    /// come back).
    func closeAll(private isPrivate: Bool, profile: ProfileID? = nil) {
        Signposts.signposter.emitEvent(Signposts.tabCloseAll, "\(isPrivate ? "private" : "regular")")
        let before = Set(entries(private: isPrivate, profile: profile).map(\.id))
        store.closeAllTabs(in: window, private: isPrivate, profile: profile)
        let after = Set(entries(private: isPrivate, profile: profile).map(\.id))
        for id in before.subtracting(after) { drop(id) }
        checkProfile()
        if isPrivate { privateTabsChanged() }
    }

    /// The rest of its list as one batch; its split partner and pinned tabs stay. Returns the closed ids.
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

    /// The tabs Close Other Tabs on `id` would close now; the close takes exactly these.
    func closeOthersTargets(keeping id: TabID) -> [TabID] {
        store.otherTabs(closedByCloseOthersOn: id)
    }

    /// Reopens the window's profile's last closed batch, the one closed in this window first. Returns its ids.
    @discardableResult
    func reopenLastClosed() -> [TabID] {
        Signposts.signposter.emitEvent(Signposts.tabReopen)
        defer {
            checkProfile()
            app.didChange(from: self)
        }
        return showReopenedElsewhere(store.reopenLastClosed(in: activeProfile, window: window))
    }

    /// Reopens exactly the batch a Reopen offer was made for; nothing if it is gone or not of `profile` (default: the window's): an undo
    /// never moves the window to another profile.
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

    /// Reopened tabs go back to their own window when it is still open: that window shows one through its own path, never a store choice
    /// its screen does not follow. Returns `ids`.
    private func showReopenedElsewhere(_ ids: [TabID]) -> [TabID] {
        var asked: Set<WindowID> = []
        for id in ids {
            guard let other = store.windowID(of: id), other != window, asked.insert(other).inserted,
                  let shown = store.selectedTabID(in: other), ids.contains(shown) else { continue }
            app.requestShow(shown)
        }
        return ids
    }

    /// Only an explicit pick in the switcher shows such a tab. Private tabs belong to no profile.
    func isOfOtherProfile(_ tab: Tab) -> Bool {
        !tab.isPrivate && (store.tabs[tab.id]?.profileID ?? tab.profileID) != activeProfile
    }

    func isWindowProfiles(closedBatch batchID: UUID) -> Bool {
        store.closedBatch(batchID, holds: activeProfile)
    }

    /// `index` in its list as the gallery, strip and sidebar show it.
    func move(_ id: TabID, to index: Int) {
        guard let entry = store.tabs[id] else { return }
        store.move(id, to: index, among: entries(private: entry.isPrivate, profile: entry.profileID).map(\.id))
        if entry.isPrivate { app.privateTabs.scheduleSave() }
        scheduleChange()
    }

    enum ArchiveRestore {
        /// Restored now, or here already.
        case here(Tab)
        /// Another window restored it first: that window shows it (`AppTabs.requestShow`).
        case elsewhere
        /// It left the archive meanwhile (deleted, or restored and closed): nothing came back.
        case gone
    }

    /// Brings an archived tab back at the end of the list and shows it. A tab another window restored meanwhile is never made twice.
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

    /// Reads off the main thread whether the archive holds anything, after the pending tab writes.
    func refreshArchiveState() {
        if countedArchiveRevision != store.archiveRevision { onArchiveChange?() }
        countedArchiveRevision = store.archiveRevision
        let profile = activeProfile
        if let watchedArchive, watchedArchive != profile { refreshArchiveState(of: watchedArchive) }
        // Counts asked for in a row may end out of order: only the latest one counts.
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

    /// Moves tabs not opened for `setting`'s interval to the archive. WebKit is asked first whether hidden tabs play media, so a tab
    /// playing sound stays.
    func archiveIdleTabs(after setting: ArchiveAfter) async {
        guard isSessionLoaded, !store.isArchivePassRunning else { return }
        store.isArchivePassRunning = true
        defer { store.isArchivePassRunning = false }
        // Tabs past their 30 days leave the archive first, whatever the setting.
        store.pruneArchive()
        app.archiveDidChange(from: self)
        guard setting.interval != nil else { return refreshArchiveState() }
        // Empty tabs idle as long go with no trace (nothing to archive).
        let closedEmpty = store.closeIdleEmptyTabs(after: setting)
        for id in closedEmpty { drop(id) }
        if !closedEmpty.isEmpty { app.didChange(from: self) }
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.tabArchive, id: signposter.makeSignpostID())
        let visible = store.visibleTabIDs
        for (id, tab) in engineTabs where !visible.contains(id) && tab.tier != .discarded {
            await tab.refreshMediaState()
        }
        // The archive keeps `archivedTabLimit` tabs and drops the oldest past it: a pass moves only what fits, longest idle
        // first. The count waits for the prune above and every earlier pass to be written, with one pass at a time across
        // windows. Unread, nothing moves.
        guard let archive = await database(), let held = try? await archive.archivedTabCount() else {
            signposter.endInterval(Signposts.tabArchive, interval, "0")
            return refreshArchiveState()
        }
        let archived = await store.archiveIdleTabs(after: setting, room: FixedChoices.archivedTabLimit - held)
        for id in archived { drop(id) }
        // The count reads after the prune and the archive are written.
        refreshArchiveState()
        app.didChange(from: self)
        signposter.endInterval(Signposts.tabArchive, interval, "\(archived.count)")
    }

    func flush() async {
        await app.flush()
    }

    /// Archived tabs past their 30 days leave the archive.
    func pruneArchive() {
        guard isSessionLoaded else { return }
        store.pruneArchive()
        refreshArchiveState()
        app.archiveDidChange(from: self)
    }

    /// Whether the database does not list `profile`: a deletion write that gave up leaves it listed, so its data must stay.
    func isProfileDeletionSaved(_ profile: ProfileID) async -> Bool {
        await store.flush()
        guard let database = await database(), let saved = try? await database.loadTabSession() else { return false }
        return !saved.profiles.contains { $0.id == profile }
    }

    /// The profiles the database lists once what is queued is written: a relaunch brings them back. Nil when it can't be read.
    func savedProfileIDs() async -> Set<ProfileID>? {
        await store.flush()
        guard let database = await database(), let saved = try? await database.savedProfiles() else { return nil }
        return Set(saved.keys)
    }

    // MARK: Restore

    /// Loads the saved session off the main thread and gives the store its persistence. Returns the selected tab, unless the user
    /// opened a page meanwhile.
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
        guard !app.hadTabsBeforeLoad(windowID), let id = selectedID, store.tabs[id] != nil else { return nil }
        return tab(id)
    }

    /// The saved session came in after this window's restore ended without it: the window's tabs joined it, and the tab on screen
    /// stays.
    func sessionLoadedLate() {
        guard app.isLoaded, isRestoreDone, !isSessionLoaded else { return }
        windowID = app.resolved(windowID)
        isSessionLoaded = true
        checkProfile()
        refreshArchiveState()
        scheduleChange()
        onSessionLoadedLate?()
    }

    /// Deletes files no tab row names. Off the main thread, after launch.
    func pruneFiles() async {
        guard let database = await database() else { return }
        // Only files older than this may go: a tab made from here on keeps its new files.
        let cutoff = Date()
        await store.flush()
        // Tabs in the store are kept even when their row is not written yet.
        let open = Set(store.tabs.keys)
        do { try await database.removeOrphanedTabStates(alsoKeeping: open, writtenBefore: cutoff) } catch { WriteFailures.note("tabs.removeOrphanedStates", error) }
        guard let referenced = try? await database.referencedTabIDs() else { return }
        await pool.thumbnails.prune(keeping: referenced.union(open), writtenBefore: cutoff)
    }

    // MARK: Private

    private func adopt(_ tab: Tab) {
        engineTabs[tab.id] = tab
        watches[tab.id] = TabWatch(tab) { [weak self] tab in self?.pageChanged(tab) }
    }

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

    private func drop(_ id: TabID) {
        watches.removeValue(forKey: id)?.cancel()
        if let tab = engineTabs.removeValue(forKey: id) {
            pool.close(tab, keepingSavedState: true)
        }
        scheduleChange()
    }

    /// The last private tab closed, after the pool dropped the private session: its other private-only state goes too.
    var privateSessionDidEnd: (() -> Void)?

    private func privateTabsChanged() {
        app.privateTabs.scheduleSave()
        endPrivateSessionIfEmpty()
    }

    private func endPrivateSessionIfEmpty() {
        guard entries(private: true).isEmpty else { return }
        pool.endPrivateSession()
        privateSessionDidEnd?()
    }

    /// A split's empty half the store let go when a tab took its pane leaves the engine too, on the next turn, once the shell has
    /// moved it off screen.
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

    /// Called after every change that shows a tab, so it costs one comparison.
    private func checkProfile() {
        dropTabsTheStoreLetGo()
        let profile = activeProfile
        guard profile != reportedProfile else { return }
        reportedProfile = profile
        refreshArchiveState()
        onProfileChange?(profile)
    }
}

/// Calls `changed` when an engine tab's address, title or thumbnail changes, at most once per main run loop turn.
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
