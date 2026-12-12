import BrowserCore
import ContentBlocking
import Foundation
import PerfSignposts
import Storage
import WebEngine

// The per-site choices Plain remembers (docs/privacy.md): desktop or mobile, zoom, page
// appearance, hidden items and cookie banners off, each in memory over a table in Storage. Not
// UIKit-only, so `swift test` runs their tests on macOS; their engine conformances are in
// SiteStores.swift.

/// The app's database, once it has opened off the main thread. Every store below works before
/// then: reads wait for it, and the content mode map fills when it arrives.
public typealias DatabaseProvider = @Sendable () async -> AppDatabase?

/// A store's writes of a person's choices, one after another in the order they were made. A
/// write that fails (a full disk, an I/O error, a lock held past its wait) is kept with every
/// write after it, and they go again in order after a rest, with the next change, or at
/// `finished()`: a choice is never left only in memory while the database can take writes.
final class ChoiceWrites {
    private var waiting: [(site: StaticString, run: @Sendable () async throws -> Void)] = []
    private var lastWrite: Task<Void, Never>?
    private var retryScheduled = false
    /// The first waiting write is on its way now.
    private var running = false
    /// A clear came while the write on its way ran: if it fails, it is dropped, not retried.
    private var clearedWhileRunning = false

    func add(_ site: StaticString, _ run: @escaping @Sendable () async throws -> Void) {
        waiting.append((site, run))
        drain()
    }

    /// Clear History and Data deleted the stored choices: the writes still waiting are dropped
    /// (one that failed would otherwise land after the clear and bring a choice back), and `run`
    /// goes behind the one on its way, if any.
    func clear(_ site: StaticString, _ run: @escaping @Sendable () async throws -> Void) {
        waiting = running ? Array(waiting.prefix(1)) : []
        if running { clearedWhileRunning = true }
        add(site, run)
    }

    /// Tests: every write so far has reached Storage, or failed again.
    func finished() async {
        drain()
        await lastWrite?.value
    }

    private func drain() {
        let previous = lastWrite
        lastWrite = Task {
            await previous?.value
            while let next = self.waiting.first {
                self.running = true
                self.clearedWhileRunning = false
                do {
                    try await next.run()
                } catch {
                    self.running = false
                    WriteFailures.note(next.site, error)
                    // Cleared meanwhile: what it wrote is gone with the rest, so it is not tried
                    // again, and the clear behind it goes now.
                    if self.clearedWhileRunning {
                        self.clearedWhileRunning = false
                        self.waiting.removeFirst()
                        continue
                    }
                    self.retryLater()
                    return
                }
                self.running = false
                self.waiting.removeFirst()
            }
        }
    }

    private func retryLater() {
        guard !retryScheduled else { return }
        retryScheduled = true
        Task {
            try? await Task.sleep(for: FixedChoices.storeWriteRetryDelay)
            self.retryScheduled = false
            self.drain()
        }
    }
}

/// Runs `reset` on the main thread each time Clear History and Data has deleted the stored site
/// choices (`LiveBrowsingDataClearer.siteSettingsCleared`, posted in `notices`). The stores live as
/// long as the app. The app's clearer and stores share `.default`; a test gives its clearer and its
/// stores a center of their own, so its clear never empties another test's stores.
@discardableResult
func onSiteSettingsCleared(
    in notices: NotificationCenter = .default, _ reset: @escaping @MainActor () -> Void
) -> any NSObjectProtocol {
    notices.addObserver(
        forName: LiveBrowsingDataClearer.siteSettingsCleared, object: nil, queue: .main
    ) { _ in
        MainActor.assumeIsolated { reset() }
    }
}

/// Desktop or mobile per site. The engine asks on every navigation start, so answers come from an
/// in-memory map, loaded once from Storage after launch; changes go to the map at once and to
/// Storage behind it, in order.
final class StorageSiteContentModeStore {
    private var modes: [String: ContentMode] = [:]
    /// Choices made before the stored map arrived, applied on top of it.
    private var editsBeforeLoad: [String: ContentMode?] = [:]
    private var isLoaded = false
    private let reads = LaunchRead("siteChoices.readContentModes")
    private let writes = ChoiceWrites()
    /// Tests: the writes queued so far have reached Storage.
    func writesFinished() async { await writes.finished() }
    private let database: DatabaseProvider

    init(database: @escaping DatabaseProvider, notices: NotificationCenter = .default) {
        self.database = database
        onSiteSettingsCleared(in: notices) { [weak self] in self?.removeAll() }
    }

    /// Clear History and Data: every site follows the automatic choice again. The rows go again
    /// behind the write on its way, and writes still waiting are dropped, so none lands after the
    /// clear; a load still under way is not kept.
    func removeAll() {
        modes = [:]
        editsBeforeLoad = [:]
        isLoaded = true
        let database = database
        writes.clear("siteChoices.clearContentModes") { try await database()?.clearSiteSettings([.contentModes]) }
    }

    /// Reads the stored choices off the main thread. Call once, after the first frame. A failed
    /// read leaves the store unloaded and goes again (`LaunchRead`).
    func load() async {
        await reads.run { [weak self] in try await self?.read() }
    }

    /// Tests: a launch read that failed has gone again.
    func readsFinished() async { await reads.finished() }

    private func read() async throws {
        guard !isLoaded, let database = await database() else { return }
        let stored = try await database.siteContentModes()
        guard !isLoaded else { return }
        modes = stored.compactMapValues(ContentMode.init(rawValue:))
        for (site, mode) in editsBeforeLoad { modes[site] = mode }
        editsBeforeLoad = [:]
        isLoaded = true
    }

    func contentMode(forSite site: String) -> ContentMode? {
        modes[site]
    }

    func setContentMode(_ mode: ContentMode?, forSite site: String) {
        modes[site] = mode
        if !isLoaded { editsBeforeLoad[site] = mode }
        let database = database
        writes.add("siteChoices.contentMode") { try await database()?.setSiteContentMode(mode?.rawValue, forSite: site) }
    }
}

/// Page zoom per site. The engine reads it at every page commit, so answers come from an in-memory
/// map loaded once from Storage after launch; changes go to the map at once and to Storage behind
/// it, in order. Private tabs never reach it (the pool keeps their zooms in memory).
final class StorageSitePageZoomStore {
    private var zooms: [String: Double] = [:]
    /// Choices made before the stored map arrived, applied on top of it.
    private var editsBeforeLoad: [String: Double?] = [:]
    private var isLoaded = false
    private let reads = LaunchRead("siteChoices.readZooms")
    private let writes = ChoiceWrites()
    /// Tests: the writes queued so far have reached Storage.
    func writesFinished() async { await writes.finished() }
    private let database: DatabaseProvider

    init(database: @escaping DatabaseProvider, notices: NotificationCenter = .default) {
        self.database = database
        onSiteSettingsCleared(in: notices) { [weak self] in self?.removeAll() }
    }

    /// Clear History and Data: every site is back at 100% from its next page (as
    /// `StorageSiteContentModeStore.removeAll`).
    func removeAll() {
        zooms = [:]
        editsBeforeLoad = [:]
        isLoaded = true
        let database = database
        writes.clear("siteChoices.clearZooms") { try await database()?.clearSiteSettings([.pageZooms]) }
    }

    /// Reads the stored zooms off the main thread. Call once, after the first frame. A failed read
    /// leaves the store unloaded and goes again (`LaunchRead`).
    func load() async {
        await reads.run { [weak self] in try await self?.read() }
    }

    /// Tests: a launch read that failed has gone again.
    func readsFinished() async { await reads.finished() }

    private func read() async throws {
        guard !isLoaded, let database = await database() else { return }
        let stored = try await database.sitePageZooms()
        guard !isLoaded else { return }
        zooms = stored
        for (site, zoom) in editsBeforeLoad { zooms[site] = zoom }
        editsBeforeLoad = [:]
        isLoaded = true
    }

    func pageZoom(forSite site: String) -> Double? {
        zooms[site]
    }

    func setPageZoom(_ zoom: Double?, forSite site: String) {
        zooms[site] = zoom
        if !isLoaded { editsBeforeLoad[site] = .some(zoom) }
        let database = database
        writes.add("siteChoices.zoom") { try await database()?.setSitePageZoom(zoom, forSite: site) }
    }
}

/// The default page appearance and each site's own: the one owner of the policy the engine
/// builds each page's script from and the pool colors each web view by (docs/decisions.md, "Page
/// appearance").
///
/// The engine needs the whole policy at document start, before the database opens, so the last
/// one is kept as a launch copy in user defaults (`TestIsolation.defaults`) and read as the app
/// starts: a restored tab never shows a site differently from what the user chose. Storage stays
/// the store of record: the default is a setting (`BrowserSettings.pageAppearance`, given here by
/// the shell as it is read or saved), the sites' choices a table, read once after the first frame
/// to reconcile. Changes go to memory and the copy at once, to Storage behind them in order; a
/// choice made before the stored list arrived wins over it. Private tabs never reach it (the pool
/// keeps theirs in memory). Every window's pool follows it (`observe`).
final class StoragePageAppearanceStore {
    static let launchKey = "PlainPageAppearance"
    private(set) var choices: PageAppearanceChoices
    /// Choices made before the stored list arrived, applied on top of it.
    private var editsBeforeLoad: [String: PageAppearance?] = [:]
    private var isLoaded = false
    private let reads = LaunchRead("siteChoices.readAppearances")
    private let writes = ChoiceWrites()
    /// Tests: the writes queued so far have reached Storage.
    func writesFinished() async { await writes.finished() }
    private let database: DatabaseProvider
    private let defaults: UserDefaults
    private var observers: [() -> Void] = []

    init(
        database: @escaping DatabaseProvider, defaults: UserDefaults = TestIsolation.defaults,
        notices: NotificationCenter = .default
    ) {
        self.database = database
        self.defaults = defaults
        choices = Self.launchCopy(defaults.dictionary(forKey: Self.launchKey))
        onSiteSettingsCleared(in: notices) { [weak self] in self?.removeAllSites() }
    }

    /// Clear History and Data: every site follows the default again (the default is a setting and
    /// stays). The pools follow at once; the rows go again behind the write on its way (`ChoiceWrites.clear`).
    func removeAllSites() {
        editsBeforeLoad = [:]
        isLoaded = true
        _ = replace(with: PageAppearanceChoices(defaultAppearance: choices.defaultAppearance, sites: [:]))
        let database = database
        writes.clear("siteChoices.clearAppearances") { try await database()?.clearSiteSettings([.pageAppearances]) }
    }

    /// `observer` runs on the main thread after every change of the policy (each window's pool
    /// recolors its pages and rebuilds its scripts).
    func observe(_ observer: @escaping () -> Void) {
        observers.append(observer)
    }

    /// Reads the stored site choices off the main thread. Call once, after the first frame.
    /// Returns whether the policy changed, so the pools can update their pages (a read that works
    /// on a later try tells them through `observe`).
    func load() async -> Bool {
        var changed = false
        await reads.run { [weak self] in changed = try await self?.read() ?? false }
        return changed
    }

    /// Tests: a launch read that failed has gone again.
    func readsFinished() async { await reads.finished() }

    /// A failed read keeps the launch copy and the store unloaded, and goes again (`LaunchRead`):
    /// an empty list would show sites otherwise than the user chose.
    private func read() async throws -> Bool {
        guard !isLoaded, let database = await database() else { return false }
        let stored = try await database.sitePageAppearances()
        guard !isLoaded else { return false }
        var loaded = PageAppearanceChoices(defaultAppearance: choices.defaultAppearance, sites: stored)
        for (site, appearance) in editsBeforeLoad { loaded.sites[site] = appearance }
        editsBeforeLoad = [:]
        isLoaded = true
        return replace(with: loaded)
    }

    func setAppearance(_ appearance: PageAppearance?, forSite site: String) {
        var next = choices
        next.sites[site] = appearance
        if !isLoaded { editsBeforeLoad[site] = .some(appearance) }
        // Every window follows; the acting pool also awaits its own pages for the crossfade.
        _ = replace(with: next)
        let database = database
        writes.add("siteChoices.appearance") { try await database()?.setPageAppearance(appearance, forSite: site) }
    }

    /// The default, from the settings in effect (read at launch, or saved). Returns whether it
    /// changed; the observers have run by then.
    @discardableResult
    func setDefault(_ appearance: PageAppearance?) -> Bool {
        var next = choices
        next.defaultAppearance = appearance
        return replace(with: next)
    }

    /// Puts `next` in effect, keeps the launch copy and tells the observers, when it changed.
    private func replace(with next: PageAppearanceChoices) -> Bool {
        guard next != choices else { return false }
        choices = next
        defaults.set(Self.launchCopy(next), forKey: Self.launchKey)
        for observer in observers { observer() }
        return true
    }

    /// The launch copy as plain property-list values (no coding on the main thread).
    private static func launchCopy(_ choices: PageAppearanceChoices) -> [String: Any] {
        ["default": choices.defaultAppearance?.rawValue ?? "", "sites": choices.sites.mapValues(\.rawValue)]
    }

    private static func launchCopy(_ stored: [String: Any]?) -> PageAppearanceChoices {
        guard let stored else { return PageAppearanceChoices(defaultAppearance: FixedChoices.defaultPageAppearance) }
        let sites = (stored["sites"] as? [String: String] ?? [:]).compactMapValues(PageAppearance.init(rawValue:))
        return PageAppearanceChoices(
            defaultAppearance: (stored["default"] as? String).flatMap(PageAppearance.init(rawValue:)), sites: sites
        )
    }
}

/// The items hidden per site (Hide Distracting Items). Every page's start script is built from
/// them, so they answer from memory, complete at launch: a launch copy in user defaults
/// (`TestIsolation.defaults`) is read as the app starts, so a restored tab never shows a hidden
/// item for a moment. Storage is the store of record, read once after the first frame; changes go
/// to memory and the copy at once, to Storage behind them in order; a change made before the
/// stored list arrived wins over it. Private tabs never reach it (the pool keeps theirs in
/// memory). Every window's pool follows it (`observe`).
final class StorageHiddenItemsStore {
    static let launchKey = "PlainHiddenItems"
    private(set) var choices: HiddenItemsChoices
    /// Lists set before the stored ones arrived, applied on top of them.
    private var editsBeforeLoad: [String: [String]] = [:]
    private var isLoaded = false
    private let reads = LaunchRead("siteChoices.readHiddenItems")
    private let writes = ChoiceWrites()
    /// Tests: the writes queued so far have reached Storage.
    func writesFinished() async { await writes.finished() }
    private let database: DatabaseProvider
    private let defaults: UserDefaults
    private var observers: [() -> Void] = []

    init(
        database: @escaping DatabaseProvider, defaults: UserDefaults = TestIsolation.defaults,
        notices: NotificationCenter = .default
    ) {
        self.database = database
        self.defaults = defaults
        choices = Self.launchCopy(defaults.dictionary(forKey: Self.launchKey))
        onSiteSettingsCleared(in: notices) { [weak self] in self?.removeAll() }
    }

    /// `observer` runs on the main thread after every change (each window's pool rebuilds its
    /// scripts and tells its open pages).
    func observe(_ observer: @escaping () -> Void) {
        observers.append(observer)
    }

    /// Clear History and Data: every site shows everything again; the rows go again behind the
    /// write on its way (`ChoiceWrites.clear`).
    func removeAll() {
        editsBeforeLoad = [:]
        isLoaded = true
        replace(with: HiddenItemsChoices())
        let database = database
        writes.clear("siteChoices.clearHiddenItems") { try await database()?.clearSiteSettings([.hiddenItems]) }
    }

    /// Reads the stored lists off the main thread. Call once, after the first frame.
    func load() async {
        await reads.run { [weak self] in try await self?.read() }
    }

    /// Tests: a launch read that failed has gone again.
    func readsFinished() async { await reads.finished() }

    /// A failed read keeps the launch copy and the store unloaded, and goes again (`LaunchRead`).
    private func read() async throws {
        guard !isLoaded, let database = await database() else { return }
        let stored = try await database.siteHiddenItems()
        guard !isLoaded else { return }
        let order = stored.sorted { $0.value.changed < $1.value.changed }.map(\.key)
        var loaded = HiddenItemsChoices(sites: stored.mapValues(\.selectors), order: order)
        for (site, selectors) in editsBeforeLoad { loaded.set(selectors, forSite: site) }
        editsBeforeLoad = [:]
        isLoaded = true
        replace(with: loaded)
    }

    func setItems(_ selectors: [String], forSite site: String) {
        var next = choices
        next.set(selectors, forSite: site)
        if !isLoaded { editsBeforeLoad[site] = selectors }
        let evicted = Set(choices.sites.keys).subtracting(next.sites.keys).subtracting([site])
        let kept = next.sites[site] ?? []
        replace(with: next)
        let database = database
        let now = Date().timeIntervalSince1970
        writes.add("siteChoices.hiddenItems") { try await database()?.setSiteHiddenItems(kept, forSite: site, changed: now) }
        // Sites the total cap let go of (`FixedChoices.hiddenItemsTotalLimit`).
        for gone in evicted {
            writes.add("siteChoices.evictHiddenItems") { try await database()?.setSiteHiddenItems([], forSite: gone, changed: now) }
        }
    }

    /// Puts `next` in effect, keeps the launch copy and tells the observers, when it changed.
    private func replace(with next: HiddenItemsChoices) {
        guard next != choices else { return }
        choices = next
        defaults.set(["sites": next.sites, "order": next.order] as [String: Any], forKey: Self.launchKey)
        for observer in observers { observer() }
    }

    private static func launchCopy(_ stored: [String: Any]?) -> HiddenItemsChoices {
        guard let stored, let sites = stored["sites"] as? [String: [String]] else { return HiddenItemsChoices() }
        return HiddenItemsChoices(sites: sites, order: stored["order"] as? [String] ?? [])
    }
}

/// The sites the user let open pop-ups by themselves (Site Settings' Pop-ups, the notice's Allow
/// Pop-ups). A refused pop-up is judged from memory, loaded once from Storage after launch;
/// changes go to memory at once and to Storage behind it, in order, a failed write going again
/// until it lands (`ChoiceWrites`). Private tabs never reach it (the pool keeps theirs in memory).
final class StorageSitePopupStore {
    private(set) var allowedSites: Set<String> = []
    /// Choices made before the stored list arrived, applied on top of it.
    private var editsBeforeLoad: [String: Bool] = [:]
    private var isLoaded = false
    private let reads = LaunchRead("siteChoices.readPopups")
    private let writes = ChoiceWrites()
    /// Tests: the writes queued so far have reached Storage.
    func writesFinished() async { await writes.finished() }
    private let database: DatabaseProvider

    init(database: @escaping DatabaseProvider, notices: NotificationCenter = .default) {
        self.database = database
        onSiteSettingsCleared(in: notices) { [weak self] in self?.removeAll() }
    }

    /// Clear History and Data: no site opens pop-ups by itself again. The clear stored the empty
    /// list already (`LiveBrowsingDataClearer`); it goes again behind the write on its way, and
    /// writes still waiting are dropped, so none lands after the clear.
    func removeAll() {
        allowedSites = []
        editsBeforeLoad = [:]
        isLoaded = true
        let database = database
        writes.clear("siteChoices.clearPopups") { try await database()?.savePopupsAllowedSites([]) }
    }

    /// Reads the stored list off the main thread. Call once, after the first frame. A read that
    /// fails leaves the store unloaded (the choices made meanwhile wait in `editsBeforeLoad`), so
    /// a later write reads again before it stores the whole list: a failed read never stands for
    /// an empty one. It goes again on its own too (`LaunchRead`).
    func load() async {
        await reads.run { [weak self] in try await self?.read() }
    }

    /// Tests: a launch read that failed has gone again.
    func readsFinished() async { await reads.finished() }

    private func read() async throws {
        guard !isLoaded, let database = await database() else { return }
        let stored = try await database.popupsAllowedSites()
        guard !isLoaded else { return }
        var sites = stored
        for (site, allowed) in editsBeforeLoad {
            if allowed { sites.insert(site) } else { sites.remove(site) }
        }
        editsBeforeLoad = [:]
        isLoaded = true
        allowedSites = sites
    }

    func popupsAllowed(forSite site: String) -> Bool {
        allowedSites.contains(site)
    }

    func setPopupsAllowed(_ allowed: Bool, forSite site: String) {
        if allowed { allowedSites.insert(site) } else { allowedSites.remove(site) }
        if !isLoaded { editsBeforeLoad[site] = allowed }
        let database = database
        // The whole list as it is when the write runs: written in order, the last write carries
        // the last choice. It throws (and `ChoiceWrites` tries again) while the stored list can't
        // be read or the database isn't there, rather than store a list missing what was saved.
        writes.add("siteChoices.popups") { [weak self] in
            guard let self else { return }
            let sites = try await self.sitesToWrite()
            guard let database = await database() else { throw StoreUnavailable() }
            try await database.savePopupsAllowedSites(sites)
        }
    }

    private struct StoreUnavailable: Error {}

    /// The list a queued write stores: the one in memory, once the stored one is in it.
    private func sitesToWrite() async throws -> Set<String> {
        if !isLoaded { await load() }
        guard isLoaded else { throw StoreUnavailable() }
        return allowedSites
    }
}

/// The sites where cookie banner handling is off. Every page's first message is answered from
/// memory, loaded once from Storage after launch; changes go to memory at once and to Storage
/// behind it, in order. Private tabs never reach it (`CookieBanners` keeps theirs in memory).
final class StorageSiteCookieBannersStore: SiteCookieBannersStore {
    private(set) var offSites: Set<String> = []
    /// Choices made before the stored list arrived, applied on top of it.
    private var editsBeforeLoad: [String: Bool] = [:]
    private var isLoaded = false
    private let reads = LaunchRead("siteChoices.readCookieBanners")
    private var loadListeners: [@MainActor () -> Void] = []
    private let writes = ChoiceWrites()
    /// Tests: the writes queued so far have reached Storage.
    func writesFinished() async { await writes.finished() }
    private let database: DatabaseProvider

    init(database: @escaping DatabaseProvider, notices: NotificationCenter = .default) {
        self.database = database
        onSiteSettingsCleared(in: notices) { [weak self] in self?.removeAll() }
    }

    /// Clear History and Data: banners are answered on every site again (as
    /// `StorageSiteContentModeStore.removeAll`). Private tabs read through it.
    func removeAll() {
        offSites = []
        editsBeforeLoad = [:]
        isLoaded = true
        let database = database
        writes.clear("siteChoices.clearCookieBanners") { try await database()?.clearSiteSettings([.cookieBannersOff]) }
    }

    /// Reads the stored list off the main thread. Call once, after the first frame. A failed read
    /// leaves the store unloaded and goes again (`LaunchRead`).
    func load() async {
        await reads.run { [weak self] in try await self?.read() }
    }

    /// Tests: a launch read that failed has gone again.
    func readsFinished() async { await reads.finished() }

    private func read() async throws {
        guard !isLoaded, let database = await database() else { return }
        let stored = try await database.cookieBannersOffSites()
        guard !isLoaded else { return }
        var sites = stored
        for (site, off) in editsBeforeLoad {
            if off { sites.insert(site) } else { sites.remove(site) }
        }
        editsBeforeLoad = [:]
        isLoaded = true
        offSites = sites
        for listener in loadListeners { listener() }
    }

    /// Runs `listener` each time the stored list arrives: at launch, or later when a failed read
    /// went again. Private tabs' layer reads through the list and must see it (`CookieBanners`).
    func whenLoaded(_ listener: @escaping @MainActor () -> Void) {
        loadListeners.append(listener)
    }

    func setCookieBannersOff(_ off: Bool, forSite site: String) {
        if off { offSites.insert(site) } else { offSites.remove(site) }
        if !isLoaded { editsBeforeLoad[site] = off }
        let database = database
        writes.add("siteChoices.cookieBanners") { try await database()?.setCookieBannersOff(off, forSite: site) }
    }
}
