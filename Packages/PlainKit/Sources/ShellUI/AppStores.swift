#if canImport(UIKit)
import BrowserCore
import ContentBlocking
import DesignSystem
import Foundation
import Storage
import UIKit
import WebEngine

/// What every window of the app shares (per-window browser state with app-wide stores,
/// docs/plan.md, section 6): the tabs in every window, the per-site choices (desktop or mobile,
/// zoom, dark pages, cookie banners, pop-ups, blocking off) and the content blocker. The app makes one;
/// each scene's `BrowserSession` uses it, so a choice made in one window holds in the others and
/// two windows never write over each other's tabs.
///
/// Each store loads once, off the main thread, for the first window that starts.
public final class AppStores {
    public let tabs: AppTabs
    let contentModes: StorageSiteContentModeStore
    let pageZooms: StorageSitePageZoomStore
    let darkPages: StoragePageAppearanceStore
    let cookieBannerSites: StorageSiteCookieBannersStore
    let popupSites: StorageSitePopupStore
    let hiddenItems: StorageHiddenItemsStore
    let blocker: ContentBlocker
    /// Every window's downloads: one list, kept across launches in the database.
    let downloads: DownloadCoordinator
    /// Each profile's history database (Personal's is the main one), opened once for every window.
    public let profileData: ProfileDatabases
    /// The private tabs' lock: one for the app, as the private tabs are (`PrivateLock`).
    public let privateLock = PrivateLock()
    /// Saved addresses and cards (the Keychain; in memory in an isolated test run).
    public let autoFill: any AutoFillStoring = KeychainAutoFillStore.make()
    /// Frees the open databases' memory on a memory warning and on entering the background.
    private let memoryRelease: DatabaseMemoryRelease
    private var loading: Task<Bool, Never>?
    private var preparingBlocker: Task<Void, Never>?
    private var didPruneFiles = false

    /// - Parameter profileData: where profiles other than Personal keep their history (the app
    ///   decides it from the test isolation: in memory for an isolated in-memory run).
    ///   `now`: the tabs' clock (`AppTabs`).
    public init(
        database: @escaping DatabaseProvider, profileData: ProfileDataLocation, now: @escaping @Sendable () -> Date = { Date() }
    ) {
        tabs = AppTabs(database: database, now: now)
        let profileDatabases = ProfileDatabases(main: database, location: profileData)
        self.profileData = profileDatabases
        contentModes = StorageSiteContentModeStore(database: database)
        pageZooms = StorageSitePageZoomStore(database: database)
        darkPages = StoragePageAppearanceStore(database: database)
        cookieBannerSites = StorageSiteCookieBannersStore(database: database)
        popupSites = StorageSitePopupStore(database: database)
        hiddenItems = StorageHiddenItemsStore(database: database)
        blocker = ContentBlocker(allowListStore: StorageSiteAllowListStore(database: database))
        // The pool decides the folders, each through TestIsolation (scripts/lib/check-isolation.zsh).
        let folders = WebViewPool.downloadFolders()
        downloads = DownloadCoordinator(
            directory: folders.directory, stagingDirectory: folders.staging, store: StorageDownloadStore(database: database)
        )
        #if DEBUG
        // UI tests: PassKit reads only passes Apple's certificates signed, so a stand-in reads the
        // test server's unsigned passes by their structure (`WalletPassReader.standIn`).
        if ProcessInfo.processInfo.arguments.contains("-PlainTestWalletPasses") { downloads.walletPasses = .standIn }
        #endif
        // Storage never sees UIKit: the app tells every open database when to free its memory.
        memoryRelease = DatabaseMemoryRelease(
            events: [UIApplication.didReceiveMemoryWarningNotification, UIApplication.didEnterBackgroundNotification]
        ) { await profileDatabases.releaseMemory() }
        // A private tab with a page is what the lock hides; empty private tabs have nothing to.
        // A first load on its way or a failed one counts: its address shows.
        privateLock.hasPrivatePages = { [tabs] in
            tabs.store.tabs.values.contains { $0.isPrivate && $0.url != nil } || tabs.showsPrivateAddress
        }
        privateLock.privateMediaPlays = { [tabs] in tabs.playsPrivateMedia }
        privateLock.refreshPrivateMedia = { [tabs] in await tabs.refreshPrivateMedia() }
        // Private tabs from the last launch come back locked (when the device can lock them).
        tabs.onPrivateTabsRestored = { [privateLock] in privateLock.lockRestoredTabs() }
    }

    /// Loads the per-site choices once; later windows wait for the same load. Returns whether Dark
    /// Pages' policy changed from its launch copy (the pools then update their pages).
    func loadSiteChoices() async -> Bool {
        if let loading { return await loading.value }
        let task = Task { [contentModes, pageZooms, darkPages, cookieBannerSites, popupSites, hiddenItems] in
            async let modes: Void = contentModes.load()
            async let zooms: Void = pageZooms.load()
            async let darkSites = darkPages.load()
            async let cookieSites: Void = cookieBannerSites.load()
            async let hidden: Void = hiddenItems.load()
            async let popups: Void = popupSites.load()
            _ = await (modes, zooms, cookieSites, hidden, popups)
            return await darkSites
        }
        loading = task
        return await task.value
    }

    /// Compiles or looks up the rule lists once, in the background: about 1 ms when compiled, a
    /// first launch compiles them for several seconds while pages load without them.
    func prepareBlocker() {
        guard preparingBlocker == nil else { return }
        // After the priority list, each compile waits for a quiet main thread: WebKit parses the
        // list there for a few frames.
        blocker.compileGate = {
            await MainThreadQuiet.wait(
                afterTouch: FixedChoices.mainThreadQuietAfterTouch, longest: FixedChoices.mainThreadQuietLongestWait)
        }
        preparingBlocker = Task { [blocker] in _ = await blocker.prepare() }
    }

    /// Whether the files of gone tabs were already pruned in this process (once is enough: the
    /// tab store is the app's).
    func claimFilePruning() -> Bool {
        guard !didPruneFiles else { return false }
        didPruneFiles = true
        return true
    }

    /// Whether the data of deleted profiles was already swept in this process: once the profile
    /// list is known (at launch, or when a failed read of the session works later).
    func claimProfileSweep() -> Bool {
        guard !didSweepProfiles else { return false }
        didSweepProfiles = true
        return true
    }
    private var didSweepProfiles = false
}
#endif
