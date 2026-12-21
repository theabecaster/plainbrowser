#if canImport(UIKit)
import BrowserCore
import Foundation
import Storage
import Synchronization

/// The app's tabs across all its windows (per-window browser state, docs/plan.md, section 6): one
/// `TabStore` for every scene, so two windows never save over each other's tabs. Each scene's
/// `EngineTabs` acts on its own window in it; the web views stay with each window's pool.
///
/// The saved session is read once, off the main thread, by the first window that asks
/// (`load()`). A window that connects before that works on a store in memory; its tabs join the
/// saved window it maps to once the session is in.
///
/// Which window a scene shows (`claim`):
/// - its saved window, when the store has it and no other scene shows it;
/// - with no saved window (the system made the scene new): the first window no scene shows, when
///   it is the only scene (the app's first window after an update or a lost scene), else a new
///   empty window ("Open in New Window");
/// - a saved window the store no longer has: a new window with that id.
/// Windows no open scene names any more (their scene was discarded while the app was not running)
/// join the first scene's window, so no tab is left where no window shows it.
public final class AppTabs {
    public private(set) var store: TabStore
    private let database: DatabaseProvider
    private var loading: Task<Void, Never>?
    /// A read has ended (with the session in, or without: no database, or a read that failed).
    private var isLoadDone = false
    /// The write that follows `loading`, which every save on leaving before it ends waits for
    /// (`flush`).
    private(set) var flushAfterLoad: Task<Void, Never>?
    /// The saves waiting for `flushAfterLoad`, resumed when it ends (`flush`).
    private var writeWaiters: [WaitOnce] = []
    /// How many saves are waiting for `flushAfterLoad` (AppTabsLoadTests).
    var flushWaiters: Int { writeWaiters.count }
    /// Called each time `flushWaiters` changes: AppTabsLoadTests wait on it, never on a time.
    var onFlushWaitersChange: () -> Void = {}
    /// The last write a save started once the session was in (`flush`). It goes on when the save
    /// stops waiting for it (AppTabsLoadTests wait on it).
    private(set) var lastWrite: Task<Void, Never>?
    /// Called when a save starts `lastWrite`: AppTabsLoadTests wait on it, never on a time.
    var onWriteStart: () -> Void = {}
    /// The saved session is in the store.
    private(set) var isLoaded = false
    /// The saved profile list was read (not a failed read standing in as empty), so data of
    /// profiles missing from it really belongs to deleted ones.
    private(set) var areProfilesKnown = false
    /// Windows a connected scene shows.
    private var claimed: Set<WindowID> = []
    /// Windows claimed before the load without a saved id: each takes a saved window at load.
    private var unbound: [WindowID] = []
    /// A window claimed before the load that became a saved one.
    private var remapped: [WindowID: WindowID] = [:]
    /// Saved windows that took a scene's window id at a late load (`performLoad(isRetry:)`): the
    /// private tabs file still names them by their saved id.
    private var savedWindowIDs: [WindowID: WindowID] = [:]
    /// Private tabs that came back while the session was unread, into a window other than their
    /// saved one (it was not open then), by that saved window's id: at the late load each goes to
    /// the window that took its saved one, unless the user had it on screen or in a split.
    private var privateHomes: [TabID: WindowID] = [:]
    /// Windows that had tabs opened in them before the load: their own tabs stay on screen.
    private var openedBeforeLoad: Set<WindowID> = []
    /// Windows whose scene the system discarded before the load: closed once it is in.
    private var discardedBeforeLoad: Set<WindowID> = []
    /// Profiles deleted while the session was unread: their deletion could not be written then,
    /// so their data stayed. It goes once the late read has written the deletion
    /// (`takeProfileDeletionsToFinish`).
    private var profileDeletionsToFinish: Set<ProfileID> = []
    private var engines: [WeakEngine] = []
    /// The window ids every open scene session names (`UIApplication.openSessions`, through
    /// `SceneState`); windows outside it are orphans. Nil: none are.
    public var sessionWindowIDs: (() -> Set<WindowID>)?

    /// The store's clock (`TabStore(now:)`): the archive's idle check and every tab's last use.
    private let now: @Sendable () -> Date

    /// - Parameter now: the tabs' clock; UI tests run it ahead (`-PlainAwayOffset`) to reach an
    ///   archive pass without waiting a week.
    public init(database: @escaping DatabaseProvider, now: @escaping @Sendable () -> Date = { Date() }) {
        self.database = database
        self.now = now
        privateTabs = PrivateTabsKeeper(database: database)
        store = TabStore(session: TabSession(windows: []), now: now)
        // A fresh store has one empty window no scene asked for; claims replace it.
        unclaimedPlaceholder = store.windows.first?.id
        wireStore()
        wirePrivateTabs()
    }

    /// The private tabs kept for the next launch (`PrivateTabsKeeper`).
    let privateTabs: PrivateTabsKeeper
    /// Private tabs came back from the last launch (the lock closes over them).
    var onPrivateTabsRestored: (() -> Void)?

    /// The empty window a fresh in-memory store starts with, until a scene claims its own.
    private var unclaimedPlaceholder: WindowID?

    // MARK: Windows

    /// The window a connecting scene shows, given the window it showed last time. `isNew`: the
    /// scene was asked for as a new window ("Open in New Window"), which never takes a saved one.
    func claim(saved: WindowID?, isNew: Bool = false) -> WindowID {
        let id: WindowID
        if !isLoaded {
            id = saved ?? WindowID()
            store.addWindow(id: id)
            if saved == nil, !isNew { unbound.append(id) }
            dropPlaceholder(keeping: id)
        } else if let saved, store.window(saved) != nil, !claimed.contains(saved) {
            id = saved
        } else if saved == nil, !isNew, claimed.isEmpty, let first = firstFreeWindow() {
            id = first
        } else {
            id = store.addWindow(id: saved.flatMap { claimed.contains($0) ? nil : $0 } ?? WindowID())
        }
        claimed.insert(id)
        if isLoaded { adoptOrphans(into: id) }
        return id
    }

    /// The first window no scene shows and no other open scene session names (that session will
    /// come back to it).
    private func firstFreeWindow(in windows: [WindowID]? = nil) -> WindowID? {
        let named = sessionWindowIDs?() ?? []
        return (windows ?? store.windows.map(\.id)).first { !claimed.contains($0) && !named.contains($0) }
    }

    /// The scene left (disconnected); its window stays for when it comes back.
    func release(_ window: WindowID) {
        claimed.remove(resolved(window))
    }

    /// The system discarded these windows' scenes: the user closed them for good, or removed the
    /// app from the app switcher. While another window remains, their tabs become a recently
    /// closed batch each, as a closed Safari window's do. When none would remain (the app was
    /// swiped away), they stay: the next scene takes the first and the rest join it, so quitting
    /// the app never closes tabs.
    public func discard(_ windows: [WindowID]) {
        guard isLoaded else {
            discardedBeforeLoad.formUnion(windows)
            return
        }
        closeDiscarded(Set(windows.map(resolved)))
    }

    private func closeDiscarded(_ windows: Set<WindowID>) {
        let named = sessionWindowIDs?() ?? []
        let remaining = claimed.union(named).subtracting(windows)
        guard !remaining.isEmpty else { return }
        var changed = false
        for window in windows where !claimed.contains(window) && store.window(window) != nil {
            store.closeWindow(window)
            closedWindows.insert(window)
            changed = true
        }
        guard changed else { return }
        didChange(from: nil)
        // A closed window's private tabs went with it: the kept ones follow.
        privateTabs.scheduleSave()
    }

    /// Windows closed for good in this launch: private tabs kept for them stay closed.
    private var closedWindows: Set<WindowID> = []

    /// The window `window` became at load (a scene that connected before it).
    func resolved(_ window: WindowID) -> WindowID {
        remapped[window] ?? window
    }

    /// Whether `window` had tabs opened in it before the saved session was in.
    func hadTabsBeforeLoad(_ window: WindowID) -> Bool {
        openedBeforeLoad.contains(resolved(window))
    }

    /// The windows connected scenes show, in the store's order.
    var claimedWindows: [WindowID] {
        store.windows.map(\.id).filter(claimed.contains)
    }

    // MARK: Loading

    /// Writes what is waiting, once the saved session is in: until then the store has no writer,
    /// and tabs opened before it are written by the load. Call when the app moves to the
    /// background. The read starts here when nothing has started it yet (the app left before the
    /// session's start), or starts again when the last one failed. Before the session is in, every
    /// call waits for one shared write that follows the read (each caller in its own background
    /// task), so leaving again adds no second write. A caller whose task is cancelled (its
    /// background time ran out: `BrowserSession.saveTabs`) stops waiting at once, before or after
    /// the read; the write still goes.
    func flush() async {
        guard isLoaded else {
            if flushAfterLoad == nil {
                flushAfterLoad = Task {
                    await load()
                    await store.flush()
                    flushAfterLoad = nil
                    let waiting = writeWaiters
                    writeWaiters = []
                    for waiter in waiting { waiter.resume() }
                    onFlushWaitersChange()
                }
            }
            let waiter = WaitOnce()
            writeWaiters.append(waiter)
            onFlushWaitersChange()
            await withTaskCancellationHandler {
                await withCheckedContinuation { waiter.set($0) }
            } onCancel: {
                waiter.resume()
            }
            writeWaiters.removeAll { $0 === waiter }
            onFlushWaitersChange()
            return
        }
        // One task for the write, as `waitUnlessCancelled` makes; kept so a later look can wait
        // for it (AppTabsLoadTests).
        let waiter = WaitOnce()
        lastWrite = Task { [store] in
            await store.flush()
            waiter.resume()
        }
        onWriteStart()
        await withTaskCancellationHandler {
            await withCheckedContinuation { waiter.set($0) }
        } onCancel: {
            waiter.resume()
        }
    }

    /// Reads the saved session, off the main thread, and puts it in the store with every tab
    /// opened meanwhile. Calls during a read wait for it; calls once the session is in return at
    /// once. After a read that failed (or a database that did not open) the next call reads again:
    /// the app coming back to the foreground (`retryLoad`) or leaving (`flush`).
    func load() async {
        if let loading { return await loading.value }
        guard !isLoaded else { return }
        let isRetry = isLoadDone
        let task = Task {
            await performLoad(isRetry: isRetry)
            isLoadDone = true
            loading = nil
            // The windows whose restore ended without the session take it now.
            if isRetry, isLoaded {
                for engine in engines.compactMap(\.engine) { engine.sessionLoadedLate() }
            }
        }
        loading = task
        await task.value
    }

    /// Reads the saved session again when the last read failed. Call when the app comes back to
    /// the foreground: the tabs opened since launch join the session and are written, so none
    /// lives in memory only for longer than a trip to the background.
    /// The profiles whose data is still to go, once each: deleted while the session was unread,
    /// and the session is in now. The caller removes their data after checking the deletion is
    /// written, as a deletion does (`BrowserViewController.finishProfileDeletion`).
    func takeProfileDeletionsToFinish() -> Set<ProfileID> {
        guard isLoaded else { return [] }
        defer { profileDeletionsToFinish = [] }
        return profileDeletionsToFinish
    }

    /// Returns whether the session is in now and was not before.
    @discardableResult
    func retryLoad() async -> Bool {
        guard isLoadDone, !isLoaded else { return false }
        await load()
        return isLoaded
    }

    /// `isRetry`: an earlier read failed, so each scene has saved its in-memory window's id with
    /// itself (`SceneDelegate`, on leaving) and the app may be ended before it saves again. A
    /// saved window such a window takes then takes its id, not the other way round, so the scene's
    /// record stays right.
    private func performLoad(isRetry: Bool = false) async {
        guard let database = await database() else { return }
        #if DEBUG
        // `-PlainTestTabSessionReadFails` (Debug builds): the launch's first read fails, as a
        // database that cannot be read does; a later read (back to the foreground) works.
        if !isRetry, ProcessInfo.processInfo.arguments.contains("-PlainTestTabSessionReadFails") {
            if FixedChoices.privateTabsSurviveRelaunch { privateTabs.load() }
            return
        }
        #endif
        // A read that failed leaves the saved session alone: a write would replace it with what
        // the store holds, losing every saved tab it never got. The store keeps this launch's tabs
        // until the session is read again (`retryLoad`, `flush`): they join it then and are
        // written. Private tabs are kept apart and still come back.
        guard let saved = try? await database.loadTabSession() else {
            if FixedChoices.privateTabsSurviveRelaunch { privateTabs.load() }
            return
        }
        areProfilesKnown = true
        let current = store
        var session = saved
        var remapped: [WindowID: WindowID] = [:]
        // Saved windows that took an in-memory window's id (`isRetry`).
        var renamed: [WindowID: WindowID] = [:]
        // Windows another open scene session names wait for that session.
        var taken = sessionWindowIDs?() ?? []
        // Windows that connected with a saved id keep theirs.
        for window in current.windows where session.windows.contains(where: { $0.id == window.id }) {
            taken.insert(window.id)
        }
        for window in current.windows {
            // Regular tabs of any profile (a profile switched to meanwhile keeps its own).
            let hasTabs = !window.tabIDs.isEmpty
            var target = session.windows.firstIndex { $0.id == window.id }
            if target == nil, unbound.contains(window.id) {
                // A new scene takes the first saved window no other scene has.
                target = session.windows.firstIndex { !taken.contains($0.id) }
            }
            if let target {
                var id = session.windows[target].id
                taken.insert(id)
                if isRetry, id != window.id {
                    renamed[id] = window.id
                    session.windows[target].id = window.id
                    id = window.id
                    // Under its new id too: no other window takes it again.
                    taken.insert(id)
                }
                if id != window.id { remapped[window.id] = id }
                if hasTabs {
                    // The user's tabs join the saved window and stay on screen.
                    session.windows[target].tabIDs += window.tabIDs
                    session.windows[target].panes = window.panes
                    session.windows[target].focusedPane = window.focusedPane
                    session.windows[target].splits += window.splits
                    session.windows[target].profileID = window.profileID
                    openedBeforeLoad.insert(id)
                }
            } else {
                session.windows.append(WindowSession(
                    id: window.id, tabIDs: window.tabIDs, panes: window.panes, focusedPane: window.focusedPane,
                    profileID: window.profileID, splits: window.splits
                ))
                // An in-memory window's own: no other window takes it.
                taken.insert(window.id)
                if hasTabs { openedBeforeLoad.insert(window.id) }
            }
        }
        session.tabs += current.session.tabs
        // Saved tabs closed in a window that took another id reopen there.
        if !renamed.isEmpty {
            for batch in session.recentlyClosed.indices {
                for index in session.recentlyClosed[batch].tabs.indices {
                    let window = session.recentlyClosed[batch].tabs[index].windowID
                    session.recentlyClosed[batch].tabs[index].windowID = renamed[window] ?? window
                }
            }
        }
        // Tabs closed before the read (after a failed one, a whole stretch of use) stay reopenable
        // in the window they closed in, and a profile made meanwhile keeps its tabs.
        let before = current.session
        session.recentlyClosed += before.recentlyClosed.map { batch in
            var batch = batch
            for index in batch.tabs.indices {
                batch.tabs[index].windowID = remapped[batch.tabs[index].windowID] ?? batch.tabs[index].windowID
            }
            return batch
        }
        let madeProfiles = before.profiles.filter { profile in !session.profiles.contains { $0.id == profile.id } }
        session.profiles += madeProfiles
        // A profile named meanwhile (renamed here, or by iCloud sync) keeps that name: it is newer
        // than the saved one, written by an earlier launch.
        var renamedProfiles = false
        for profile in before.profiles where current.namedProfileIDs.contains(profile.id) {
            guard let index = session.profiles.firstIndex(where: { $0.id == profile.id }),
                  session.profiles[index].name != profile.name else { continue }
            session.profiles[index].name = profile.name
            renamedProfiles = true
        }
        self.remapped = remapped
        savedWindowIDs = renamed
        claimed = Set(claimed.map { remapped[$0] ?? $0 })
        let loaded = TabStore(session: session, persistence: database.tabSession, now: now)
        store = loaded
        wireStore()
        // A saved profile deleted meanwhile (here, or by iCloud sync) goes, with its saved and
        // archived tabs, as it would have with the session in (writes).
        for profile in current.deletedProfileIDs where loaded.profile(profile) != nil {
            loaded.deleteProfile(profile)
        }
        profileDeletionsToFinish = current.deletedProfileIDs
        // A profile made meanwhile with a saved one's name gets a numbered name, as a synced one
        // does (writes when it renames).
        if !madeProfiles.isEmpty || renamedProfiles { loaded.applyRemoteProfiles([]) }
        // Empty tabs come back like any tab (state rules, principle 7).
        // Private tabs opened before the session loaded stay (the store never saves them), with
        // their splits.
        // Those the private file brought back while the session was unread go to the window that
        // took their saved one, while no window has made their engine tab (it stays with its
        // web view and history).
        let homes = privateHomes.filter { id, _ in
            privateTabs.holdsRestoration(for: id) && !engines.contains { $0.engine?.privateHistory(of: id) != nil }
        }.mapValues { renamed[$0] ?? $0 }
        privateHomes = [:]
        for window in current.windows {
            loaded.adoptPrivateTabs(of: window.id, from: current, into: remapped[window.id] ?? window.id, homes: homes)
        }
        // A list's fallback tab (the empty tab Plain made, docs/state-rules.md) stays one, and an
        // empty half stays one (and only those: an empty tab the user paired is not).
        for id in current.fallbackTabIDs { loaded.markFallback(id) }
        loaded.keepEmptyHalves(of: current)
        isLoaded = true
        unbound = []
        if !discardedBeforeLoad.isEmpty {
            // By the ids they have now: a window that took a saved one at load closes that one.
            let discarded = Set(discardedBeforeLoad.map { remapped[$0] ?? $0 })
            discardedBeforeLoad = []
            closeDiscarded(discarded)
        }
        if let first = claimedWindows.first { adoptOrphans(into: first) }
        // Tabs opened (or closed, or a profile made) before the load are in the store now; written
        // at once, since no change may follow (the app left, or ended, right after them).
        if !openedBeforeLoad.isEmpty || !before.recentlyClosed.isEmpty || !madeProfiles.isEmpty || renamedProfiles
            || !renamed.isEmpty {
            store.save()
        }
        // Off the session's critical path: nothing on screen waits for the private tabs.
        if FixedChoices.privateTabsSurviveRelaunch { privateTabs.load() }
        // Private tabs read while the session was unread are kept under their saved windows' old
        // ids: written again under the ids those windows have now, and where they went.
        if !renamed.isEmpty || !homes.isEmpty { privateTabs.scheduleSave() }
    }

    private func wirePrivateTabs() {
        privateTabs.snapshot = { [weak self] savedState in
            guard let self else { return [] }
            return store.windows.map { window in
                let tabs: [SavedPrivateTab] = store.tabs(in: window.id, private: true).compactMap { entry in
                    guard let url = entry.url else { return nil }
                    // The window's engine tab knows its history now; a tab never shown since the
                    // launch keeps the history it came back with.
                    let state = engines.lazy.compactMap { $0.engine?.privateHistory(of: entry.id) }.first ?? savedState(entry.id)
                    return SavedPrivateTab(
                        id: entry.id, url: url, title: entry.title, createdAt: entry.createdAt,
                        lastActiveAt: entry.lastActiveAt, interactionState: state
                    )
                }
                // Private splits come back as splits, as regular ones do; one whose half has no
                // page comes back as the other tab alone.
                let kept = Set(tabs.map(\.id))
                let splits = window.splits.filter { $0.tabs.count == 2 && $0.tabs.allSatisfy(kept.contains) }
                return SavedPrivateWindow(id: window.id, tabs: tabs, splits: splits)
            }
        }
        privateTabs.restore = { [weak self] windows in
            guard let self, let fallback = claimedWindows.first ?? store.windows.first?.id else { return }
            // A window closed for good took its private tabs with it; one merged into another
            // (no scene names it any more) gives them to the first window, as its regular tabs.
            for saved in windows {
                // A saved window that took a scene's id at a late load goes by that id.
                var window = saved
                window.id = savedWindowIDs[saved.id] ?? saved.id
                guard !closedWindows.contains(window.id) else { continue }
                let entries = window.tabs.map {
                    TabEntry(
                        id: $0.id, url: $0.url, title: $0.title, isPrivate: true, createdAt: $0.createdAt,
                        lastActiveAt: $0.lastActiveAt
                    )
                }
                let target = store.window(window.id) != nil ? window.id : fallback
                store.restorePrivateTabs(entries, in: target)
                // The session is unread (the read failed): its window may still come.
                if !isLoaded, target != window.id {
                    for entry in entries where store.windowID(of: entry.id) == target { privateHomes[entry.id] = window.id }
                }
                for split in window.splits ?? [] where split.tabs.count == 2 {
                    store.pair(split.tabs[0], split.tabs[1], focused: split.focused, in: target, show: false)
                }
            }
            didChange(from: nil)
            onPrivateTabsRestored?()
        }
    }

    /// Windows no open scene names and no scene shows join `target`.
    private func adoptOrphans(into target: WindowID) {
        guard let named = sessionWindowIDs?() else { return }
        for window in store.windows.map(\.id) where window != target && !claimed.contains(window) && !named.contains(window) {
            store.mergeWindow(window, into: target)
        }
    }

    private func dropPlaceholder(keeping id: WindowID) {
        guard let placeholder = unclaimedPlaceholder, placeholder != id else { return }
        unclaimedPlaceholder = nil
        if store.tabs(in: placeholder).isEmpty, store.tabs(in: placeholder, private: true).isEmpty {
            store.mergeWindow(placeholder, into: id)
        }
    }

    // MARK: Engines

    /// `engine` shows a window: it hears about changes other windows make (`didChange`).
    func register(_ engine: EngineTabs) {
        engines.removeAll { $0.engine == nil }
        engines.append(WeakEngine(engine: engine))
    }

    /// The store changed in a way that may reach other windows (archive, reopen, a window closed):
    /// every other window drops engine tabs that left the store and refreshes its lists.
    func didChange(from source: EngineTabs?) {
        for box in engines {
            guard let engine = box.engine, engine !== source else { continue }
            engine.storeChangedElsewhere()
        }
    }

    /// `source` changed only the archive (a prune): the other windows count it again, and their
    /// open archive lists follow (`EngineTabs.archiveChangedElsewhere`).
    func archiveDidChange(from source: EngineTabs) {
        for box in engines {
            guard let engine = box.engine, engine !== source else { continue }
            engine.archiveChangedElsewhere()
        }
    }

    /// "Switch to Tab" from another window's address bar: the window that holds `id` shows it,
    /// through its own guarded path (`EngineTabs.onShowRequest`). Without a live window for it (a
    /// scene the system disconnected) the store selects it, so the window opens on it when its
    /// scene connects again. Returns false when neither could show it.
    @discardableResult
    func requestShow(_ id: TabID) -> Bool {
        guard let window = store.windowID(of: id) else { return false }
        if let engine = engines.lazy.compactMap(\.engine).first(where: { $0.windowID == window }),
           let show = engine.onShowRequest {
            return show(id)
        }
        store.select(id)
        return store.selectedTabID(in: window) == id
    }

    /// A tab's address or title changed in `source`'s window: the other windows' searches of
    /// open tabs follow (`EngineTabs.pagesChangedElsewhere`, coalesced per window).
    func pageChanged(from source: EngineTabs) {
        guard engines.count > 1 else { return }
        for box in engines {
            guard let engine = box.engine, engine !== source else { continue }
            engine.pagesChangedElsewhere()
        }
    }

    /// Profiles made or renamed on another device (iCloud sync): the store takes them, and every
    /// window's lists and switcher follow.
    public func applyRemoteProfiles(_ profiles: [Profile]) {
        guard store.applyRemoteProfiles(profiles) else { return }
        didChange(from: nil)
    }

    /// A window deleted `profile`: every other window drops its tabs and store.
    func profileDeleted(_ profile: ProfileID, from source: EngineTabs) {
        for box in engines {
            guard let engine = box.engine, engine !== source else { continue }
            engine.profileDeletedElsewhere(profile)
        }
    }

    /// Any window's private tab shows an address with no page yet (`PrivateLock`).
    var showsPrivateAddress: Bool { engines.contains { $0.engine?.showsPrivateAddress == true } }

    /// Any window's private tab plays media (`PrivateLock`).
    var playsPrivateMedia: Bool { engines.contains { $0.engine?.playsPrivateMedia == true } }

    func refreshPrivateMedia() async {
        for engine in engines.compactMap(\.engine) { await engine.refreshPrivateMedia() }
    }

    /// "Must this tab stay open?": any window's engine tab that is busy (media, downloads).
    private func wireStore() {
        store.isTabInUse = { [weak self] id in
            self?.engines.contains { $0.engine?.isBusy(id) == true } ?? false
        }
        store.isLoadWaiting = { [weak self] id in
            self?.engines.contains { $0.engine?.isLoadWaiting(id) == true } ?? false
        }
        store.holdsContent = { [weak self] id in
            self?.engines.contains { $0.engine?.holdsContent(id) == true } ?? false
        }
    }

    private struct WeakEngine {
        weak var engine: EngineTabs?
    }
}
/// Runs `work` in a task of its own and waits for it, unless the caller's task is cancelled
/// first: then the wait ends at once and `work` goes on (a save whose background time ran out,
/// `BrowserSession.saveTabs`, while a write is slow).
func waitUnlessCancelled(_ work: @escaping @MainActor () async -> Void) async {
    let waiter = WaitOnce()
    Task {
        await work()
        waiter.resume()
    }
    await withTaskCancellationHandler {
        await withCheckedContinuation { waiter.set($0) }
    } onCancel: {
        waiter.resume()
    }
}

/// Resumes a wait once: the first of the write ending and the waiter's cancellation (`flush`).
nonisolated final class WaitOnce: Sendable {
    private let state = Mutex<(continuation: CheckedContinuation<Void, Never>?, isDone: Bool)>((nil, false))

    /// The waiter's continuation; resumed at once when `resume` came first.
    func set(_ continuation: CheckedContinuation<Void, Never>) {
        let isDone = state.withLock { state -> Bool in
            if !state.isDone { state.continuation = continuation }
            return state.isDone
        }
        if isDone { continuation.resume() }
    }

    func resume() {
        let continuation = state.withLock { state -> CheckedContinuation<Void, Never>? in
            defer { state = (nil, true) }
            return state.continuation
        }
        continuation?.resume()
    }
}
#endif
