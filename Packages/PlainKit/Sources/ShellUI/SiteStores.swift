#if canImport(UIKit)
import BrowserCore
import ContentBlocking
import Foundation
import Reader
import Storage
import Synchronization
import WebEngine
import WebKit

// Adapters between the engine-layer seams (WebEngine, ContentBlocking, Reader) and Storage. They
// live in the shell because it is the one layer that sees both sides: Storage never imports the
// engine, and engine targets never import each other.

/// The app's database, once it has opened off the main thread. Every store below works before
/// then: reads wait for it, and the content mode map fills when it arrives.
public typealias DatabaseProvider = @Sendable () async -> AppDatabase?

/// Runs `reset` on the main thread each time Clear History and Data has deleted the stored site
/// choices (`LiveBrowsingDataClearer.siteSettingsCleared`). The stores live as long as the app.
@discardableResult
func onSiteSettingsCleared(_ reset: @escaping @MainActor () -> Void) -> any NSObjectProtocol {
    NotificationCenter.default.addObserver(
        forName: LiveBrowsingDataClearer.siteSettingsCleared, object: nil, queue: .main
    ) { _ in
        MainActor.assumeIsolated { reset() }
    }
}

/// Permission answers (camera, microphone, location, motion) remembered per site in Storage.
nonisolated final class StorageSitePermissionStore: SitePermissionStore {
    private let provider: DatabaseProvider
    /// The database once a read or write reached it, so `clearMark` answers at once. A site asks
    /// only after its answers were read, so by any prompt it is here.
    private let opened = Mutex<AppDatabase?>(nil)

    init(database: @escaping DatabaseProvider) {
        provider = database
    }

    private func database() async -> AppDatabase? {
        if let database = opened.withLock({ $0 }) { return database }
        let database = await provider()
        opened.withLock { $0 = database }
        return database
    }

    func isAllowed(_ permission: SitePermission, forSite site: String) async -> Bool? {
        guard let database = await database() else { return nil }
        return try? await database.sitePermission(permission.rawValue, forSite: site)
    }

    func setAllowed(_ allowed: Bool, _ permission: SitePermission, forSite site: String) async {
        await setAllowed(allowed, [permission], forSite: site, ifNotClearedSince: nil)
    }

    func clearMark() -> Int? {
        opened.withLock { $0 }?.sitePermissionClears
    }

    func setAllowed(_ allowed: Bool, _ permissions: [SitePermission], forSite site: String, ifNotClearedSince mark: Int?) async {
        guard let database = await database() else { return }
        try? await database.setSitePermissions(
            allowed, permissions.map(\.rawValue), forSite: site, ifNotClearedSince: mark
        )
    }

    func answers(forSite site: String) async -> [SitePermission: Bool] {
        guard let database = await database(), let stored = try? await database.sitePermissions(forSite: site) else {
            return [:]
        }
        var answers: [SitePermission: Bool] = [:]
        for (name, allowed) in stored {
            if let permission = SitePermission(rawValue: name) { answers[permission] = allowed }
        }
        return answers
    }
}

/// Desktop or mobile per site. The engine asks on every navigation start, so answers come from an
/// in-memory map, loaded once from Storage after launch; changes go to the map at once and to
/// Storage behind it, in order.
final class StorageSiteContentModeStore: SiteContentModeStore {
    private var modes: [String: ContentMode] = [:]
    /// Choices made before the stored map arrived, applied on top of it.
    private var editsBeforeLoad: [String: ContentMode?] = [:]
    private var isLoaded = false
    private var lastWrite: Task<Void, Never>?
    private let database: DatabaseProvider

    init(database: @escaping DatabaseProvider) {
        self.database = database
        onSiteSettingsCleared { [weak self] in self?.removeAll() }
    }

    /// Clear History and Data: every site follows the automatic choice again. The rows go again
    /// behind any write still queued, so none lands after the clear; a load still under way is
    /// not kept.
    func removeAll() {
        modes = [:]
        editsBeforeLoad = [:]
        isLoaded = true
        let previous = lastWrite
        let database = database
        lastWrite = Task {
            await previous?.value
            try? await database()?.clearSiteSettings([.contentModes])
        }
    }

    /// Reads the stored choices off the main thread. Call once, after the first frame.
    func load() async {
        guard !isLoaded, let database = await database() else { return }
        let stored = (try? await database.siteContentModes()) ?? [:]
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
        let previous = lastWrite
        let database = database
        lastWrite = Task {
            await previous?.value
            try? await database()?.setSiteContentMode(mode?.rawValue, forSite: site)
        }
    }
}

/// Page zoom per site. The engine reads it at every page commit, so answers come from an in-memory
/// map loaded once from Storage after launch; changes go to the map at once and to Storage behind
/// it, in order. Private tabs never reach it (the pool keeps their zooms in memory).
final class StorageSitePageZoomStore: SitePageZoomStore {
    private var zooms: [String: Double] = [:]
    /// Choices made before the stored map arrived, applied on top of it.
    private var editsBeforeLoad: [String: Double?] = [:]
    private var isLoaded = false
    private var lastWrite: Task<Void, Never>?
    private let database: DatabaseProvider

    init(database: @escaping DatabaseProvider) {
        self.database = database
        onSiteSettingsCleared { [weak self] in self?.removeAll() }
    }

    /// Clear History and Data: every site is back at 100% from its next page (as
    /// `StorageSiteContentModeStore.removeAll`).
    func removeAll() {
        zooms = [:]
        editsBeforeLoad = [:]
        isLoaded = true
        let previous = lastWrite
        let database = database
        lastWrite = Task {
            await previous?.value
            try? await database()?.clearSiteSettings([.pageZooms])
        }
    }

    /// Reads the stored zooms off the main thread. Call once, after the first frame.
    func load() async {
        guard !isLoaded, let database = await database() else { return }
        let stored = (try? await database.sitePageZooms()) ?? [:]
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
        let previous = lastWrite
        let database = database
        lastWrite = Task {
            await previous?.value
            try? await database()?.setSitePageZoom(zoom, forSite: site)
        }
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
final class StoragePageAppearanceStore: PageAppearanceStore {
    static let launchKey = "PlainPageAppearance"
    private(set) var choices: PageAppearanceChoices
    /// Choices made before the stored list arrived, applied on top of it.
    private var editsBeforeLoad: [String: PageAppearance?] = [:]
    private var isLoaded = false
    private var lastWrite: Task<Void, Never>?
    private let database: DatabaseProvider
    private let defaults: UserDefaults
    private var observers: [() -> Void] = []

    init(database: @escaping DatabaseProvider, defaults: UserDefaults = TestIsolation.defaults) {
        self.database = database
        self.defaults = defaults
        choices = Self.launchCopy(defaults.dictionary(forKey: Self.launchKey))
        onSiteSettingsCleared { [weak self] in self?.removeAllSites() }
    }

    /// Clear History and Data: every site follows the default again (the default is a setting and
    /// stays). The pools follow at once; the rows go again behind any write still queued.
    func removeAllSites() {
        editsBeforeLoad = [:]
        isLoaded = true
        _ = replace(with: PageAppearanceChoices(defaultAppearance: choices.defaultAppearance, sites: [:]))
        let previous = lastWrite
        let database = database
        lastWrite = Task {
            await previous?.value
            try? await database()?.clearSiteSettings([.pageAppearances])
        }
    }

    /// `observer` runs on the main thread after every change of the policy (each window's pool
    /// recolors its pages and rebuilds its scripts).
    func observe(_ observer: @escaping () -> Void) {
        observers.append(observer)
    }

    /// Reads the stored site choices off the main thread. Call once, after the first frame.
    /// Returns whether the policy changed, so the pools can update their pages.
    func load() async -> Bool {
        guard !isLoaded, let database = await database() else { return false }
        // A failed read keeps the launch copy (and the next launch reads again): an empty list
        // would show sites otherwise than the user chose.
        guard let stored = try? await database.sitePageAppearances(), !isLoaded else { return false }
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
        let previous = lastWrite
        let database = database
        lastWrite = Task {
            await previous?.value
            try? await database()?.setPageAppearance(appearance, forSite: site)
        }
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
final class StorageHiddenItemsStore: HiddenItemsStore {
    static let launchKey = "PlainHiddenItems"
    private(set) var choices: HiddenItemsChoices
    /// Lists set before the stored ones arrived, applied on top of them.
    private var editsBeforeLoad: [String: [String]] = [:]
    private var isLoaded = false
    private var lastWrite: Task<Void, Never>?
    private let database: DatabaseProvider
    private let defaults: UserDefaults
    private var observers: [() -> Void] = []

    init(database: @escaping DatabaseProvider, defaults: UserDefaults = TestIsolation.defaults) {
        self.database = database
        self.defaults = defaults
        choices = Self.launchCopy(defaults.dictionary(forKey: Self.launchKey))
        onSiteSettingsCleared { [weak self] in self?.removeAll() }
    }

    /// `observer` runs on the main thread after every change (each window's pool rebuilds its
    /// scripts and tells its open pages).
    func observe(_ observer: @escaping () -> Void) {
        observers.append(observer)
    }

    /// Clear History and Data: every site shows everything again; the rows go again behind any
    /// write still queued.
    func removeAll() {
        editsBeforeLoad = [:]
        isLoaded = true
        replace(with: HiddenItemsChoices())
        let previous = lastWrite
        let database = database
        lastWrite = Task {
            await previous?.value
            try? await database()?.clearSiteSettings([.hiddenItems])
        }
    }

    /// Reads the stored lists off the main thread. Call once, after the first frame.
    func load() async {
        guard !isLoaded, let database = await database() else { return }
        // A failed read keeps the launch copy (and the next launch reads again).
        guard let stored = try? await database.siteHiddenItems(), !isLoaded else { return }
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
        let previous = lastWrite
        let database = database
        let now = Date().timeIntervalSince1970
        lastWrite = Task {
            await previous?.value
            try? await database()?.setSiteHiddenItems(kept, forSite: site, changed: now)
            // Sites the total cap let go of (`FixedChoices.hiddenItemsTotalLimit`).
            for gone in evicted { try? await database()?.setSiteHiddenItems([], forSite: gone, changed: now) }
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

/// The sites where cookie banner handling is off. Every page's first message is answered from
/// memory, loaded once from Storage after launch; changes go to memory at once and to Storage
/// behind it, in order. Private tabs never reach it (`CookieBanners` keeps theirs in memory).
final class StorageSiteCookieBannersStore: SiteCookieBannersStore {
    private(set) var offSites: Set<String> = []
    /// Choices made before the stored list arrived, applied on top of it.
    private var editsBeforeLoad: [String: Bool] = [:]
    private var isLoaded = false
    private var lastWrite: Task<Void, Never>?
    private let database: DatabaseProvider

    init(database: @escaping DatabaseProvider) {
        self.database = database
        onSiteSettingsCleared { [weak self] in self?.removeAll() }
    }

    /// Clear History and Data: banners are answered on every site again (as
    /// `StorageSiteContentModeStore.removeAll`). Private tabs read through it.
    func removeAll() {
        offSites = []
        editsBeforeLoad = [:]
        isLoaded = true
        let previous = lastWrite
        let database = database
        lastWrite = Task {
            await previous?.value
            try? await database()?.clearSiteSettings([.cookieBannersOff])
        }
    }

    /// Reads the stored list off the main thread. Call once, after the first frame.
    func load() async {
        guard !isLoaded, let database = await database() else { return }
        let stored = (try? await database.cookieBannersOffSites()) ?? []
        guard !isLoaded else { return }
        var sites = stored
        for (site, off) in editsBeforeLoad {
            if off { sites.insert(site) } else { sites.remove(site) }
        }
        editsBeforeLoad = [:]
        isLoaded = true
        offSites = sites
    }

    func setCookieBannersOff(_ off: Bool, forSite site: String) {
        if off { offSites.insert(site) } else { offSites.remove(site) }
        if !isLoaded { editsBeforeLoad[site] = off }
        let previous = lastWrite
        let database = database
        lastWrite = Task {
            await previous?.value
            try? await database()?.setCookieBannersOff(off, forSite: site)
        }
    }
}

/// `CookieBanners` already has `PageScripts`' one method.
extension CookieBanners: PageScripts {}

/// The shell's page scripts, in order: Reader's check, then cookie banners.
final class ShellPageScripts: PageScripts {
    let parts: [any PageScripts]

    init(_ parts: [any PageScripts]) {
        self.parts = parts
    }

    func install(in controller: WKUserContentController) {
        for part in parts { part.install(in: controller) }
    }
}

/// The sites where blocking is off, in Storage.
nonisolated struct StorageSiteAllowListStore: SiteAllowListStore {
    let database: DatabaseProvider

    func loadAllowedSites() async throws -> Set<String> {
        guard let database = await database() else { return [] }
        return try await database.blockingAllowList()
    }

    func saveAllowedSites(_ sites: Set<String>) async throws {
        guard let database = await database() else { return }
        try await database.saveBlockingAllowList(sites)
    }

    func loadOpenedPages() async throws -> Set<String> {
        guard let database = await database() else { return [] }
        return try await database.openedBlockedPages()
    }

    func saveOpenedPages(_ sites: Set<String>) async throws {
        guard let database = await database() else { return }
        try await database.saveOpenedBlockedPages(sites)
    }
}

/// `ContentBlocker` already has `UserContentRules`' two methods.
extension ContentBlocker: UserContentRules {}

/// Content blocking for one window's pool. The pool's seam (`UserContentRules`) carries a
/// controller, a page and whether the web view is private (its blocking choice is then the
/// private session's); this adds whether Cookie Banner Blocking is off for the page (the cookie
/// lists stay out). The session sets that question once its cookie banners exist.
final class SessionContentRules: UserContentRules {
    let blocker: ContentBlocker
    /// Whether Cookie Banner Blocking is off for the page (private: the private session's choice).
    var cookieBannersOff: (URL?, _ isPrivate: Bool) -> Bool = { _, _ in false }

    init(blocker: ContentBlocker) {
        self.blocker = blocker
    }

    func apply(to controller: WKUserContentController, forMainFrameURL mainFrameURL: URL?, isPrivate: Bool) {
        // No page yet (a new web view): every list applies.
        blocker.apply(
            to: controller, forMainFrameURL: mainFrameURL, isPrivate: isPrivate,
            cookieBannersOff: mainFrameURL != nil && cookieBannersOff(mainFrameURL, isPrivate)
        )
    }

    func release(_ controller: WKUserContentController) {
        blocker.release(controller)
    }

    // The Privacy Report: forwarded, or the protocol's defaults would turn it off.
    func countingToken(for controller: WKUserContentController) -> Int? {
        blocker.countingToken(for: controller)
    }

    var trackerJudge: (any TrackerJudging)? { blocker.trackerJudge }
}

/// Adds Reader's readerable check to every tab's controller. The check's source is read off the
/// main thread after launch; controllers made before that (the warm web view) get it when it is
/// ready, from their next page on.
final class ReaderPageScripts: PageScripts {
    let extractor: ReaderExtractor
    private let waiting = NSHashTable<WKUserContentController>.weakObjects()

    init(extractor: ReaderExtractor) {
        self.extractor = extractor
    }

    func install(in controller: WKUserContentController) {
        if !extractor.installPrepared(in: controller) { waiting.add(controller) }
    }

    /// Reads the check, then installs it in every controller made while it was being read.
    func prepare() async {
        guard (try? await extractor.prepare()) != nil else { return }
        for controller in waiting.allObjects { extractor.installPrepared(in: controller) }
        waiting.removeAllObjects()
    }
}
#endif
