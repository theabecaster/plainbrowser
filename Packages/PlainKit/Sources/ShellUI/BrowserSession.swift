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

/// The engine side of one browser window: the web view pool, reader mode and the window's view of the tab list. What all windows share lives in
/// `AppStores`. Nothing here touches the disk or WebKit's processes at init; `start()` runs after the first frame.
public final class BrowserSession {
    public let pool: WebViewPool
    let tabs: EngineTabs
    let stores: AppStores
    var blocker: ContentBlocker { stores.blocker }
    let reader = ReaderExtractor()
    let cookieBanners: CookieBanners
    /// A stand-in in UI tests.
    let translator: any PageTranslator
    let summaries: SummaryService
    /// docs/decisions.md, "Short tab titles".
    let shortTitles: ShortTitles
    private let readerScripts: ReaderPageScripts
    /// The app's, so two windows never open the same files twice.
    public var profileData: ProfileDatabases { stores.profileData }
    private var started = false
    private var siteSettingsObserver: (any NSObjectProtocol)?
    /// The last private tab closed.
    var privateSessionDidEnd: (() -> Void)?

    /// - Parameters:
    ///   - tabStates: nil keeps each tab's history, scroll and sessionStorage in memory only.
    ///   - windowID: from `UISceneSession.userInfo`, so each scene comes back to its own tabs; nil for a new scene.
    ///   - isNewWindow: the scene was asked for as a new window: it starts empty.
    ///   - thumbnailDirectory: nil for Caches/Thumbnails. A test store passes its own, since launch prunes thumbnails no tab in the database
    ///     names.
    ///   - profileData: nil keeps the other profiles' history in memory.
    public init(
        database: @escaping DatabaseProvider, stores: AppStores, tabStates: TabStateStore?, windowID: UUID? = nil,
        isNewWindow: Bool = false, thumbnailDirectory: URL? = nil
    ) {
        self.stores = stores
        readerScripts = ReaderPageScripts(extractor: reader)
        let cookieBanners = CookieBanners(store: stores.cookieBannerSites)
        self.cookieBanners = cookieBanners
        // A launch read that failed may work later: private tabs read the list it brought.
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
            iconDatabases: { [profileData = stores.profileData] profile in await profileData.database(for: profile) }
        )
        pool.privateTabsAreLocked = { [privateLock = stores.privateLock] in privateLock.isLocked }
        summaries = SummaryService(pool: pool)
        shortTitles = ShortTitles(writer: Self.shortTitleWriter())
        tabs = EngineTabs(
            pool: pool, app: stores.tabs, database: database, tabStates: tabStates, windowID: windowID,
            isNewWindow: isNewWindow
        )
        // The choices below are the app's: a change in any window reaches this window's pages too.
        stores.darkPages.observe { [weak pool] in
            guard let pool else { return }
            Task { await pool.darkPagesChoicesDidChange() }
        }
        stores.hiddenItems.observe { [weak pool] in pool?.hiddenItemsChoicesDidChange() }
        // The cookie lists follow the page's cookie banner choice.
        contentRules.cookieBannersOff = { [cookieBanners] url, isPrivate in
            cookieBanners.isOff(for: url, isPrivate: isPrivate)
        }
        tabs.privateSessionDidEnd = { [cookieBanners, weak self] in
            cookieBanners.endPrivateSession()
            if let self, !self.tabs.store.tabs.values.contains(where: \.isPrivate) {
                self.stores.blocker.endPrivateSession()
                self.stores.downloads.endPrivateSession()
            }
            self?.shortTitles.removePrivate()
            self?.privateSessionDidEnd?()
        }
        // Clear History and Data. The app's store empties the regular cookie banner choices itself.
        siteSettingsObserver = onSiteSettingsCleared { [cookieBanners, weak self] in
            self?.stores.blocker.removeAllSiteChoices()
            cookieBanners.endPrivateSession()
            self?.pool.siteSettingsWereCleared()
            // The files stay in Files.
            self?.stores.downloads.forgetEnded()
            // Made from pages' titles.
            self?.shortTitles.removeAll()
        }
    }

    /// UI tests and captures use the rules only, so a screenshot never depends on the Mac's model.
    private static func shortTitleWriter() -> (any ShortTitleWriter)? {
        #if DEBUG
        if TestIsolation.mode != .off || ProcessInfo.processInfo.arguments.contains("-PlainTestSummaries") { return nil }
        #endif
        return FoundationTitleWriter()
    }

    isolated deinit {
        if let siteSettingsObserver { NotificationCenter.default.removeObserver(siteSettingsObserver) }
    }

    /// Keep it with the scene (`UISceneSession.userInfo`); it is final once the saved tabs are in.
    public var windowID: UUID { tabs.windowID }

    /// After the first frame: warms the first web view, then loads everything else off the main thread. Returns the last session's selected tab
    /// when there is one and the user has not opened a page meanwhile; other saved tabs get a web view when opened.
    func start() async -> Tab? {
        guard !started else { return nil }
        started = true
        pool.warmUp()
        summaries.start()
        async let darkSites = stores.loadSiteChoices()
        async let scripts: Void = prepareReaderCheck()
        async let cookieEngine: Void = cookieBanners.prepare()
        // A first launch compiles for several seconds, and pages load without the lists.
        stores.prepareBlocker()
        async let downloads: Void = stores.downloads.load()
        let restored = await tabs.restoreSession()
        let anyDarkSites = await darkSites
        _ = await (scripts, cookieEngine, downloads)
        cookieBanners.storedSitesDidLoad()
        // Every pool was already told of a change from the launch copy.
        _ = anyDarkSites
        // Files of tabs gone for good, and the data of profiles whose deletion the app could not finish. Once per app.
        if stores.claimFilePruning() {
            // A read that works later (`retrySessionRead`) finishes its own deletions.
            let areProfilesKnown = tabs.areProfilesKnown
            Task(priority: .background) { [tabs, profileData] in
                await tabs.pruneFiles()
                guard areProfilesKnown else { return }
                await Self.removeDeletedProfilesData(tabs: tabs, profileData: profileData)
            }
        }
        // A restored page loads only with its rules attached. An update keeps the previous lists attached while it compiles.
        if restored != nil {
            let wait = Signposts.signposter.beginInterval(Signposts.contentBlockingFirstRules)
            await stores.blocker.firstRulesAttached()
            Signposts.signposter.endInterval(Signposts.contentBlockingFirstRules, wait)
        }
        return restored
    }

    /// Also asks the pages that loaded while it was being read: they would never report.
    private func prepareReaderCheck() async {
        await readerScripts.prepare()
        for page in pool.liveWebViews { reader.checkLoadedPage(in: page) }
    }

    /// Its window stays in the app's tabs for when it comes back.
    public func sceneDidDisconnect() {
        tabs.releaseWindow()
    }

    /// Writes the tab list and the private tabs now, in a background task of its own: the write may wait for the saved session's first read
    /// (`AppTabs.flush`), longer than the pool's task lasts. When the system's time runs out first, the write goes once the read is in.
    public func saveTabs() async {
        let save = Task {
            tabs.pruneArchive()
            await tabs.flush()
            await tabs.app.privateTabs.saveNow()
        }
        let background = BackgroundWork.begin("Plain.saveTabList") { save.cancel() }
        defer { background?.end() }
        await save.value
    }

    /// Back in the foreground: a saved session whose first read failed is read again, and tabs opened since launch join it. `loaded` runs once a read
    /// here brings it in.
    public func retrySessionRead(loaded: @escaping @MainActor () -> Void) {
        Task {
            if await tabs.app.retryLoad() { loaded() }
        }
    }

    /// A profile keeps its data while the database still lists it: a relaunch brings it back whole. The live list is read when each cleanup
    /// decides, never a snapshot from before.
    static func removeDeletedProfilesData(
        tabs: EngineTabs, profileData: ProfileDatabases,
        websiteData: ([ProfileID]) async -> Void = { await AppWebsiteData.removeLeftoverProfileData(keeping: $0) }
    ) async {
        guard let saved = await tabs.savedProfileIDs() else { return }
        let keeping = { Array(saved.union(tabs.profiles.map(\.id))) }
        await profileData.removeLeftovers(keeping: keeping)
        await websiteData(keeping())
    }

    /// In a private tab: the private session's choice.
    func isBlockingEnabled(for url: URL?, isPrivate: Bool = false) -> Bool {
        stores.blocker.isBlockingEnabled(for: url, isPrivate: isPrivate)
    }
}
#endif
