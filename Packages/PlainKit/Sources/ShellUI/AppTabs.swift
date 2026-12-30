#if canImport(UIKit)
import BrowserCore
import Foundation
import Storage
import Synchronization

/// The app's tabs across all its windows: one `TabStore` for every scene, so two windows never save over each other's tabs.
///
/// The saved session is read once, off the main thread (`load()`). A window that connects before that works on a store in
/// memory; its tabs join the saved window it maps to once the session is in.
///
/// Which window a scene shows (`claim`):
/// - its saved window, when the store has it and no other scene shows it;
/// - with no saved window: the first window no scene shows, when it is the only scene, else a new empty window;
/// - a saved window the store no longer has: a new window with that id.
/// Windows no open scene names any more join the first scene's window, so no tab is left where no window shows it.
public final class AppTabs {
    public private(set) var store: TabStore
    private let database: DatabaseProvider
    private var loading: Task<Void, Never>?
    /// A read has ended, with the session in or without.
    private var isLoadDone = false
    /// The write that follows `loading`, which every save on leaving before it ends waits for (`flush`).
    private(set) var flushAfterLoad: Task<Void, Never>?
    private var writeWaiters: [WaitOnce] = []
    /// For AppTabsLoadTests, as the callbacks below.
    var flushWaiters: Int { writeWaiters.count }
    var onFlushWaitersChange: () -> Void = {}
    /// The last write a save started once the session was in. It goes on when the save stops waiting for it.
    private(set) var lastWrite: Task<Void, Never>?
    var onWriteStart: () -> Void = {}
    private(set) var isLoaded = false
    /// The saved profile list was read (not a failed read standing in as empty), so data of profiles missing from it really
    /// belongs to deleted ones.
    private(set) var areProfilesKnown = false
    private var claimed: Set<WindowID> = []
    /// Windows claimed before the load without a saved id: each takes a saved window at load.
    private var unbound: [WindowID] = []
    /// A window claimed before the load that became a saved one.
    private var remapped: [WindowID: WindowID] = [:]
    /// Saved windows that took a scene's window id at a late load: the private tabs file still names them by their saved id.
    private var savedWindowIDs: [WindowID: WindowID] = [:]
    /// Private tabs that came back while the session was unread, by the saved window they belong to: at the late load each goes
    /// there, unless the user had it on screen or in a split.
    private var privateHomes: [TabID: WindowID] = [:]
    /// Windows that had tabs opened in them before the load: their own tabs stay on screen.
    private var openedBeforeLoad: Set<WindowID> = []
    /// Windows whose scene the system discarded before the load: closed once it is in.
    private var discardedBeforeLoad: Set<WindowID> = []
    /// Profiles deleted while the session was unread: their data goes once the late read has written the deletion.
    private var profileDeletionsToFinish: Set<ProfileID> = []
    private var engines: [WeakEngine] = []
    /// The window ids every open scene session names; windows outside it are orphans. Nil: none are.
    public var sessionWindowIDs: (() -> Set<WindowID>)?

    private let now: @Sendable () -> Date

    /// - Parameter now: the tabs' clock; UI tests run it ahead (`-PlainAwayOffset`) to reach an archive pass.
    public init(database: @escaping DatabaseProvider, now: @escaping @Sendable () -> Date = { Date() }) {
        self.database = database
        self.now = now
        privateTabs = PrivateTabsKeeper(database: database)
        store = TabStore(session: TabSession(windows: []), now: now)
        unclaimedPlaceholder = store.windows.first?.id
        wireStore()
        wirePrivateTabs()
    }

    /// The private tabs kept for the next launch (`PrivateTabsKeeper`).
    let privateTabs: PrivateTabsKeeper
    var onPrivateTabsRestored: (() -> Void)?

    /// The empty window a fresh in-memory store starts with, until a scene claims its own.
    private var unclaimedPlaceholder: WindowID?

    // MARK: Windows

    /// `isNew`: the scene was asked for as a new window, which never takes a saved one.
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

    /// The first window no scene shows and no other open scene session names.
    private func firstFreeWindow(in windows: [WindowID]? = nil) -> WindowID? {
        let named = sessionWindowIDs?() ?? []
        return (windows ?? store.windows.map(\.id)).first { !claimed.contains($0) && !named.contains($0) }
    }

    func release(_ window: WindowID) {
        claimed.remove(resolved(window))
    }

    /// The user closed these windows for good, or removed the app from the app switcher. While another window remains, their
    /// tabs become a recently closed batch each. When none would remain, they stay: quitting the app never closes tabs.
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
        privateTabs.scheduleSave()
    }

    /// Windows closed for good in this launch: private tabs kept for them stay closed.
    private var closedWindows: Set<WindowID> = []

    func resolved(_ window: WindowID) -> WindowID {
        remapped[window] ?? window
    }

    func hadTabsBeforeLoad(_ window: WindowID) -> Bool {
        openedBeforeLoad.contains(resolved(window))
    }

    var claimedWindows: [WindowID] {
        store.windows.map(\.id).filter(claimed.contains)
    }

    // MARK: Loading

    /// Writes what is waiting, once the saved session is in; starts the read when nothing has, or when the last one failed. Call
    /// when the app moves to the background. Before the session is in, every call waits for one shared write that follows the
    /// read. A caller whose task is cancelled (its background time ran out) stops waiting at once; the write still goes.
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
        // Kept so a later look can wait for it (AppTabsLoadTests).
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

    /// Reads the saved session and puts it in the store with every tab opened meanwhile. Calls during a read wait for it; after
    /// a read that failed the next call reads again (`retryLoad`, `flush`).
    func load() async {
        if let loading { return await loading.value }
        guard !isLoaded else { return }
        let isRetry = isLoadDone
        let task = Task {
            await performLoad(isRetry: isRetry)
            isLoadDone = true
            loading = nil
            if isRetry, isLoaded {
                for engine in engines.compactMap(\.engine) { engine.sessionLoadedLate() }
            }
        }
        loading = task
        await task.value
    }

    /// The profiles whose data is still to go: deleted while the session was unread. The caller removes their data after
    /// checking the deletion is written (`BrowserViewController.finishProfileDeletion`).
    func takeProfileDeletionsToFinish() -> Set<ProfileID> {
        guard isLoaded else { return [] }
        defer { profileDeletionsToFinish = [] }
        return profileDeletionsToFinish
    }

    /// Reads the saved session again when the last read failed. Call when the app comes back to the foreground, so no tab lives
    /// in memory only for longer than that. Returns whether the session is in now and was not before.
    @discardableResult
    func retryLoad() async -> Bool {
        guard isLoadDone, !isLoaded else { return false }
        await load()
        return isLoaded
    }

    /// `isRetry`: an earlier read failed, so each scene has saved its in-memory window's id with itself and the app may be ended
    /// before it saves again. A saved window such a window takes then takes its id, not the other way round.
    private func performLoad(isRetry: Bool = false) async {
        guard let database = await database() else { return }
        #if DEBUG
        // `-PlainTestTabSessionReadFails` (Debug builds): the launch's first read fails; a later one works.
        if !isRetry, ProcessInfo.processInfo.arguments.contains("-PlainTestTabSessionReadFails") {
            if FixedChoices.privateTabsSurviveRelaunch { privateTabs.load() }
            return
        }
        #endif
        // A read that failed leaves the saved session alone: a write would replace it with what the store holds, losing every
        // saved tab it never got.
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
        // Tabs closed before the read stay reopenable in the window they closed in, and a profile made meanwhile keeps its
        // tabs.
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
        // A profile named meanwhile keeps that name: it is newer than the saved one.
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
        // A saved profile deleted meanwhile goes, with its saved and archived tabs.
        for profile in current.deletedProfileIDs where loaded.profile(profile) != nil {
            loaded.deleteProfile(profile)
        }
        profileDeletionsToFinish = current.deletedProfileIDs
        // A profile made meanwhile with a saved one's name gets a numbered name.
        if !madeProfiles.isEmpty || renamedProfiles { loaded.applyRemoteProfiles([]) }
        // Private tabs opened before the session loaded stay (the store never saves them). Those the private file brought back
        // go to the window that took their saved one, unless a window has made their engine tab (it stays with its web view
        // and history).
        let homes = privateHomes.filter { id, _ in
            privateTabs.holdsRestoration(for: id) && !engines.contains { $0.engine?.privateHistory(of: id) != nil }
        }.mapValues { renamed[$0] ?? $0 }
        privateHomes = [:]
        for window in current.windows {
            loaded.adoptPrivateTabs(of: window.id, from: current, into: remapped[window.id] ?? window.id, homes: homes)
        }
        // A list's fallback tab (docs/state-rules.md) stays one, and an empty half stays one.
        for id in current.fallbackTabIDs { loaded.markFallback(id) }
        loaded.keepEmptyHalves(of: current)
        isLoaded = true
        unbound = []
        if !discardedBeforeLoad.isEmpty {
            let discarded = Set(discardedBeforeLoad.map { remapped[$0] ?? $0 })
            discardedBeforeLoad = []
            closeDiscarded(discarded)
        }
        if let first = claimedWindows.first { adoptOrphans(into: first) }
        if !openedBeforeLoad.isEmpty || !before.recentlyClosed.isEmpty || !madeProfiles.isEmpty || renamedProfiles
            || !renamed.isEmpty {
            store.save()
        }
        // Off the session's critical path: nothing on screen waits for the private tabs.
        if FixedChoices.privateTabsSurviveRelaunch { privateTabs.load() }
        // Private tabs read while the session was unread are kept under their saved windows' old ids.
        if !renamed.isEmpty || !homes.isEmpty { privateTabs.scheduleSave() }
    }

    private func wirePrivateTabs() {
        privateTabs.snapshot = { [weak self] savedState in
            guard let self else { return [] }
            return store.windows.map { window in
                let tabs: [SavedPrivateTab] = store.tabs(in: window.id, private: true).compactMap { entry in
                    guard let url = entry.url else { return nil }
                    // A tab never shown since the launch keeps the history it came back with.
                    let state = engines.lazy.compactMap { $0.engine?.privateHistory(of: entry.id) }.first ?? savedState(entry.id)
                    return SavedPrivateTab(
                        id: entry.id, url: url, title: entry.title, createdAt: entry.createdAt,
                        lastActiveAt: entry.lastActiveAt, interactionState: state
                    )
                }
                // A split whose half has no page comes back as the other tab alone.
                let kept = Set(tabs.map(\.id))
                let splits = window.splits.filter { $0.tabs.count == 2 && $0.tabs.allSatisfy(kept.contains) }
                return SavedPrivateWindow(id: window.id, tabs: tabs, splits: splits)
            }
        }
        privateTabs.restore = { [weak self] windows in
            guard let self, let fallback = claimedWindows.first ?? store.windows.first?.id else { return }
            // A window closed for good took its private tabs with it; one merged into another gives them to the first window.
            for saved in windows {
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

    func register(_ engine: EngineTabs) {
        engines.removeAll { $0.engine == nil }
        engines.append(WeakEngine(engine: engine))
    }

    /// The store changed in a way that may reach other windows: every other window drops engine tabs that left the store and
    /// refreshes its lists.
    func didChange(from source: EngineTabs?) {
        for box in engines {
            guard let engine = box.engine, engine !== source else { continue }
            engine.storeChangedElsewhere()
        }
    }

    /// `source` changed only the archive (a prune).
    func archiveDidChange(from source: EngineTabs) {
        for box in engines {
            guard let engine = box.engine, engine !== source else { continue }
            engine.archiveChangedElsewhere()
        }
    }

    /// "Switch to Tab" from another window's address bar: the window that holds `id` shows it (`EngineTabs.onShowRequest`).
    /// Without a live window for it the store selects it. False when neither could show it.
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

    /// A tab's address or title changed in `source`'s window: the other windows' searches of open tabs follow.
    func pageChanged(from source: EngineTabs) {
        guard engines.count > 1 else { return }
        for box in engines {
            guard let engine = box.engine, engine !== source else { continue }
            engine.pagesChangedElsewhere()
        }
    }

    /// Profiles made or renamed on another device (iCloud sync).
    public func applyRemoteProfiles(_ profiles: [Profile]) {
        guard store.applyRemoteProfiles(profiles) else { return }
        didChange(from: nil)
    }

    func profileDeleted(_ profile: ProfileID, from source: EngineTabs) {
        for box in engines {
            guard let engine = box.engine, engine !== source else { continue }
            engine.profileDeletedElsewhere(profile)
        }
    }

    var showsPrivateAddress: Bool { engines.contains { $0.engine?.showsPrivateAddress == true } }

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
/// Runs `work` in a task of its own and waits for it, unless the caller's task is cancelled first: then `work` goes on.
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

/// Resumes a wait once: the first of the write ending and the waiter's cancellation.
nonisolated final class WaitOnce: Sendable {
    private let state = Mutex<(continuation: CheckedContinuation<Void, Never>?, isDone: Bool)>((nil, false))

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
