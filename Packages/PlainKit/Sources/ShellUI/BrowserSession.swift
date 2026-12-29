#if canImport(UIKit)
import BrowserCore
import ContentBlocking
import Foundation
import Intelligence
import PerfSignposts
import Reader
import Storage
import UIKit
import WebEngine

/// The engine side of one browser window, wired once: the web view pool, reader mode and the
/// window's view of the tab list. The app makes one per scene and hands it to
/// `BrowserViewController`. What all windows share (the tabs of every window, the per-site
/// choices, content blocking) lives in the app's `AppStores`.
///
/// Nothing here touches the disk or WebKit's processes at init. `start()` runs after the first
/// frame: warm-up, rule lists, the reader check and the last session's tab.
public final class BrowserSession {
    public let pool: WebViewPool
    let tabs: EngineTabs
    let stores: AppStores
    var blocker: ContentBlocker { stores.blocker }
    let reader = ReaderExtractor()
    let cookieBanners: CookieBanners
    /// Translate Page's engine (Apple's Translation framework; a stand-in in UI tests).
    let translator: any PageTranslator
    /// Browse for Me and Summarize Page: Apple's on-device model and the hidden pages.
    let summaries: SummaryService
    /// Short forms of titles the tab lists cut (docs/decisions.md, "Short tab titles").
    let shortTitles: ShortTitles
    private let readerScripts: ReaderPageScripts
    /// Each profile's history database (Personal's is the main one): the app's, so two windows
    /// never open the same files twice.
    public var profileData: ProfileDatabases { stores.profileData }
    private var started = false
    private var siteSettingsObserver: (any NSObjectProtocol)?
    /// The last private tab closed: the shell drops what it kept for the private session.
    var privateSessionDidEnd: (() -> Void)?

    /// - Parameters:
    ///   - database: the app's database once it has opened off the main thread.
    ///   - stores: what every window shares: the tabs, the per-site choices, content blocking.
    ///   - tabStates: where each tab's history, scroll and sessionStorage are saved for relaunch;
    ///     nil keeps them in memory only.
    ///   - windowID: the window this scene showed last time (`UISceneSession.userInfo`), so each
    ///     scene comes back to its own tabs and panes; nil for a new scene.
    ///   - isNewWindow: the scene was asked for as a new window: it gets an empty window of its own.
    ///   - thumbnailDirectory: where tab thumbnails live; nil for Caches/Thumbnails. A test store
    ///     passes its own, since launch prunes thumbnails no tab in the database names.
    ///   - profileData: where profiles other than Personal keep their history; nil keeps it in
    ///     memory.
    public init(
        database: @escaping DatabaseProvider, stores: AppStores, tabStates: TabStateStore?, windowID: UUID? = nil,
        isNewWindow: Bool = false, thumbnailDirectory: URL? = nil
    ) {
        self.stores = stores
        readerScripts = ReaderPageScripts(extractor: reader)
        let cookieBanners = CookieBanners(store: stores.cookieBannerSites)
        self.cookieBanners = cookieBanners
        // A launch read that failed and went again later: private tabs read the list it brought.
        stores.cookieBannerSites.whenLoaded { [weak cookieBanners] in cookieBanners?.storedSitesDidLoad() }
        #if DEBUG
        translator = ProcessInfo.processInfo.arguments.contains("-PlainTestTranslator")
            ? TestPageTranslator() : AppleTranslator()
        #else
        translator = AppleTranslator()
        #endif
        let contentRules = SessionContentRules(blocker: stores.blocker)
        pool = WebViewPool(
            tabStates: tabStates,
            permissionStore: StorageSitePermissionStore(database: database),
            contentModes: stores.contentModes,
            contentRules: contentRules,
            pageScripts: ShellPageScripts([readerScripts, cookieBanners]),
            thumbnailDirectory: thumbnailDirectory,
            downloads: stores.downloads,
            pageZooms: stores.pageZooms,
            popups: stores.popupSites,
            darkPages: stores.darkPages,
            hiddenItems: stores.hiddenItems,
            translator: translator,
            // Each profile's icons in its own database (Personal's is the main one).
            iconDatabases: { [profileData = stores.profileData] profile in await profileData.database(for: profile) }
        )
        pool.privateTabsAreLocked = { [privateLock = stores.privateLock] in privateLock.isLocked }
        summaries = SummaryService(pool: pool)
        shortTitles = ShortTitles(writer: Self.shortTitleWriter())
        tabs = EngineTabs(
            pool: pool, app: stores.tabs, database: database, tabStates: tabStates, windowID: windowID,
            isNewWindow: isNewWindow
        )
        // Dark Pages' policy is the app's: a change made in any window (or read at launch) reaches
        // this window's pages too.
        stores.darkPages.observe { [weak pool] in
            guard let pool else { return }
            Task { await pool.darkPagesChoicesDidChange() }
        }
        // Hidden items are the app's too: a pick kept in any window (or read at launch) reaches
        // this window's pages.
        stores.hiddenItems.observe { [weak pool] in pool?.hiddenItemsChoicesDidChange() }
        // The page's cookie banner choice: the cookie lists follow it.
        contentRules.cookieBannersOff = { [cookieBanners] url, isPrivate in
            cookieBanners.isOff(for: url, isPrivate: isPrivate)
        }
        tabs.privateSessionDidEnd = { [cookieBanners, weak self] in
            cookieBanners.endPrivateSession()
            // The blocker is the app's: its private choices go with the app's last private tab.
            if let self, !self.tabs.store.tabs.values.contains(where: \.isPrivate) {
                self.stores.blocker.endPrivateSession()
                // Private downloads are listed only while the private session lasts.
                self.stores.downloads.endPrivateSession()
            }
            self?.shortTitles.removePrivate()
            self?.privateSessionDidEnd?()
        }
        // Clear History and Data: blocking is back on every site, and cookie banners' private
        // choices go too (the regular ones are the app's store's, which empties itself). The
        // pool forgets the answers it remembered and the private session's own choices.
        siteSettingsObserver = onSiteSettingsCleared { [cookieBanners, weak self] in
            self?.stores.blocker.removeAllSiteChoices()
            cookieBanners.endPrivateSession()
            self?.pool.siteSettingsWereCleared()
            // The Downloads list is history too: its rows go, the files stay in Files.
            self?.stores.downloads.forgetEnded()
            // Short titles are made from pages' titles: they go with history.
            self?.shortTitles.removeAll()
        }
    }

    /// Apple's model for short titles. UI tests and captures use the rules only, so a screenshot
    /// never depends on the Mac's model the simulator would run.
    private static func shortTitleWriter() -> (any ShortTitleWriter)? {
        #if DEBUG
        if TestIsolation.mode != .off || ProcessInfo.processInfo.arguments.contains("-PlainTestSummaries") { return nil }
        #endif
        return FoundationTitleWriter()
    }

    isolated deinit {
        if let siteSettingsObserver { NotificationCenter.default.removeObserver(siteSettingsObserver) }
    }

    /// The window this scene shows. Keep it with the scene (`UISceneSession.userInfo`) so the next
    /// launch gives the scene the same tabs; it is final once the saved tabs are in.
    public var windowID: UUID { tabs.windowID }

    /// After the first frame: warms the first web view at once, then loads the per-site choices,
    /// the reader check, the rule lists and the saved tabs off the main thread (each shared load
    /// once per app). Returns the last session's selected tab when there is one and the user has
    /// not opened a page meanwhile; every other saved tab is in the list without a web view until
    /// it is opened.
    func start() async -> Tab? {
        guard !started else { return nil }
        started = true
        pool.warmUp()
        summaries.start()
        async let darkSites = stores.loadSiteChoices()
        async let scripts: Void = prepareReaderCheck()
        async let cookieEngine: Void = cookieBanners.prepare()
        // Lookups take about 1 ms when the lists are compiled; a first launch compiles them in the
        // background for several seconds, and pages load meanwhile without them.
        stores.prepareBlocker()
        // The kept Downloads list, read once for the app, beside the session's restore.
        async let downloads: Void = stores.downloads.load()
        let restored = await tabs.restoreSession()
        let anyDarkSites = await darkSites
        _ = await (scripts, cookieEngine, downloads)
        cookieBanners.storedSitesDidLoad()
        // The stored policy differed from the launch copy: the observers already told every pool.
        _ = anyDarkSites
        // Files of tabs gone for good, at background priority once launch has settled, and the data
        // of a profile whose deletion the app could not finish; once per app, since the tab list
        // and the profiles are the app's.
        if stores.claimFilePruning() {
            // Only after a launch whose read worked: a read that works later (`retrySessionRead`)
            // finishes its own deletions.
            let areProfilesKnown = tabs.areProfilesKnown
            Task(priority: .background) { [tabs, profileData] in
                await tabs.pruneFiles()
                guard areProfilesKnown else { return }
                await Self.removeDeletedProfilesData(tabs: tabs, profileData: profileData)
            }
        }
        // A restored page loads only with its rules attached: lookups of compiled lists take
        // about 1 ms, and an update keeps the previous lists attached while it compiles.
        if restored != nil {
            let wait = Signposts.signposter.beginInterval(Signposts.contentBlockingFirstRules)
            await stores.blocker.firstRulesAttached()
            Signposts.signposter.endInterval(Signposts.contentBlockingFirstRules, wait)
        }
        return restored
    }

    /// The reader check, for the pages to come and for those that loaded while it was being read
    /// (a link opened at launch): they would never report, and Reader would wait for them.
    private func prepareReaderCheck() async {
        await readerScripts.prepare()
        for page in pool.liveWebViews { reader.checkLoadedPage(in: page) }
    }

    /// The scene disconnected: its window stays in the app's tabs for when it comes back.
    public func sceneDidDisconnect() {
        tabs.releaseWindow()
    }

    /// Writes the tab list now, with archived tabs past their 30 days cleared, and the private
    /// tabs kept for the next launch. The pool saves each regular tab's page state on its own
    /// when the app resigns active. Runs in a background task of its own: the write may wait for
    /// the saved session's first read (`AppTabs.flush`), longer than the pool's task lasts. When
    /// the system's time runs out first, the wait stops (the write still goes once the read is
    /// in); nothing half-written is left either way.
    public func saveTabs() async {
        let save = Task {
            tabs.pruneArchive()
            await tabs.flush()
            // The private tabs with their history as they are now, for the next launch.
            await tabs.app.privateTabs.saveNow()
        }
        let background = BackgroundWork.begin("Plain.saveTabList") { save.cancel() }
        defer { background?.end() }
        await save.value
    }

    /// Back in the foreground: a saved session whose first read failed is read again, and the
    /// tabs opened since launch join it and are written (`AppTabs.retryLoad`). The read runs off
    /// the main thread; nothing waits for it. `loaded` runs once a read here brings it in.
    public func retrySessionRead(loaded: @escaping @MainActor () -> Void) {
        Task {
            if await tabs.app.retryLoad() { loaded() }
        }
    }

    /// Deletes the data of profiles gone from the list (a deletion the app could not finish). A
    /// profile keeps its data while the database still lists it (a deletion not yet written: a
    /// relaunch brings it back whole). The live list is read when each cleanup decides, never a
    /// snapshot from before.
    static func removeDeletedProfilesData(
        tabs: EngineTabs, profileData: ProfileDatabases,
        websiteData: ([ProfileID]) async -> Void = { await AppWebsiteData.removeLeftoverProfileData(keeping: $0) }
    ) async {
        guard let saved = await tabs.savedProfileIDs() else { return }
        let keeping = { Array(saved.union(tabs.profiles.map(\.id))) }
        await profileData.removeLeftovers(keeping: keeping)
        await websiteData(keeping())
    }

    /// Whether blocking is on for `url`'s site (in a private tab: the private session's choice).
    func isBlockingEnabled(for url: URL?, isPrivate: Bool = false) -> Bool {
        stores.blocker.isBlockingEnabled(for: url, isPrivate: isPrivate)
    }
}
#endif
