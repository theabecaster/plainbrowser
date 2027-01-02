#if canImport(UIKit)
import BrowserCore
import ContentBlocking
import DesignSystem
import Foundation
import Storage
import UIKit
import WebEngine

/// What every window of the app shares. The app makes one; each scene's `BrowserSession` uses it, so two windows never write over each
/// other's tabs. Each store loads once, off the main thread, for the first window that starts.
public final class AppStores {
    public let tabs: AppTabs
    let contentModes: StorageSiteContentModeStore
    let pageZooms: StorageSitePageZoomStore
    let darkPages: StoragePageAppearanceStore
    let cookieBannerSites: StorageSiteCookieBannersStore
    let popupSites: StorageSitePopupStore
    let hiddenItems: StorageHiddenItemsStore
    let blocker: ContentBlocker
    let downloads: DownloadCoordinator
    /// Opened once for every window.
    public let profileData: ProfileDatabases
    public let privateLock = PrivateLock()
    /// The Keychain; in memory in an isolated test run.
    public let autoFill: any AutoFillStoring = KeychainAutoFillStore.make()
    private let memoryRelease: DatabaseMemoryRelease
    private var loading: Task<Bool, Never>?
    private var preparingBlocker: Task<Void, Never>?
    private var didPruneFiles = false

    /// - Parameter profileData: where profiles other than Personal keep their history (in memory for an isolated in-memory run). `now`: the
    ///   tabs' clock (`AppTabs`).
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
        // Each through TestIsolation (scripts/lib/check-isolation.zsh).
        let folders = WebViewPool.downloadFolders()
        downloads = DownloadCoordinator(
            directory: folders.directory, stagingDirectory: folders.staging, store: StorageDownloadStore(database: database)
        )
        #if DEBUG
        // UI tests: PassKit reads only passes Apple's certificates signed.
        if ProcessInfo.processInfo.arguments.contains("-PlainTestWalletPasses") { downloads.walletPasses = .standIn }
        #endif
        memoryRelease = DatabaseMemoryRelease(
            events: [UIApplication.didReceiveMemoryWarningNotification, UIApplication.didEnterBackgroundNotification]
        ) { await profileDatabases.releaseMemory() }
        // A first load on its way or a failed one counts: its address shows.
        privateLock.hasPrivatePages = { [tabs] in
            tabs.store.tabs.values.contains { $0.isPrivate && $0.url != nil } || tabs.showsPrivateAddress
        }
        privateLock.privateMediaPlays = { [tabs] in tabs.playsPrivateMedia }
        privateLock.refreshPrivateMedia = { [tabs] in await tabs.refreshPrivateMedia() }
        privateLock.lockChanged = { [downloads] in downloads.hidesPrivate = $0 }
        tabs.onPrivateTabsRestored = { [privateLock] in privateLock.lockRestoredTabs() }
    }

    /// Once; later windows wait for the same load. True when Dark Pages' policy changed from its launch copy (the pools then update their pages).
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

    /// Once, in the background. A first launch compiles for several seconds while pages load without the lists.
    func prepareBlocker() {
        guard preparingBlocker == nil else { return }
        // After the priority list, each compile waits for a quiet main thread: WebKit parses the list there.
        blocker.compileGate = {
            await MainThreadQuiet.wait(
                afterTouch: FixedChoices.mainThreadQuietAfterTouch, longest: FixedChoices.mainThreadQuietLongestWait)
        }
        preparingBlocker = Task { [blocker] in _ = await blocker.prepare() }
    }

    /// Once per process is enough: the tab store is the app's.
    func claimFilePruning() -> Bool {
        guard !didPruneFiles else { return false }
        didPruneFiles = true
        return true
    }
}
#endif
