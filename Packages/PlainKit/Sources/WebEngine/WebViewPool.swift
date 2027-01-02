#if canImport(UIKit)
import BrowserCore
import os
import PerfSignposts
import Storage
import UIKit
import WebKit

/// Owns every `WKWebView` the app shows. The shell asks the pool for tabs and puts them on screen
/// with `attach(_:to:)`; it never creates, keeps or configures a web view itself.
///
/// Tabs move between three tiers:
/// - **Live:** attached (on screen).
/// - **Suspended:** detached but keeping its web view, up to `EngineChoices.maxWebViews` in all,
///   most recently used first. WebKit suspends a page as soon as it leaves the window
///   (`inactiveSchedulingPolicy` lives on a `WKPreferences` that every copied configuration shares,
///   so it can't be set per tab).
/// - **Discarded:** the rest. Only `interactionState` and sessionStorage stay, in memory and in
///   Storage's `TabStateStore`. A memory warning discards every tab that is not on screen. Busy
///   tabs (media, fullscreen, capture, downloads) are never discarded.
///
/// State is saved for relaunch after every main-frame load (debounced) and for every tab when the
/// app resigns active, not only on discard.
public final class WebViewPool {
    /// Without a host, popups are refused, dialogs dismissed and permissions denied.
    public weak var host: (any EngineHost)?
    /// While they are locked, nothing Plain starts by itself asks a site for one.
    public var privateTabsAreLocked: () -> Bool = { false }
    /// The child tab being handed to the host, when a link the person tapped opened it.
    private var childByLinkTap: UUID?

    /// While the host takes a new child tab: whether a link the person tapped opened it
    /// (`target=_blank`), rather than a script's `window.open`.
    public func openedByLinkTap(_ tab: Tab) -> Bool { childByLinkTap == tab.id }
    /// Called before hidden tabs are discarded: the shell drops what it keeps for them (swipe
    /// previews).
    public var onMemoryWarning: (() -> Void)?
    /// Page loads a tap on a link or form started (`noteTappedNavigation`).
    public internal(set) var tappedNavigations = 0
    /// Back and Forward in a page on screen, never a restore: a mention row's tap waiting meanwhile
    /// gives way to them.
    public internal(set) var historyNavigations = 0

    /// The size of a page pane when the tab is not attached. Desktop or mobile is decided from it
    /// when a navigation starts; a page on screen follows a later size change only through
    /// `panesDidChange()`.
    public var defaultPaneSize = CGSize(width: 390, height: 844)

    /// The app's light or dark colors as the window shows them. Every web view gets it, so
    /// `prefers-color-scheme` is right for pages that load off screen and for the first frame of a
    /// tab coming on screen. `.unspecified` leaves every web view to its window.
    public var interfaceStyle: UIUserInterfaceStyle = .unspecified {
        didSet {
            guard interfaceStyle != oldValue else { return }
            for slot in slots.values where applyInterfaceStyle(to: slot.webView, site: NavigationRules.siteKey(for: slot.tab?.url), isPrivate: slot.tab?.isPrivate ?? false) {
                slot.appearanceChangedWhileShown()
            }
            if let warm { applyInterfaceStyle(to: warm.webView) }
        }
    }

    /// A trait override, not `overrideUserInterfaceStyle`: a web view outside a window resolves
    /// only overrides set this way.
    ///
    /// A site whose page appearance is Dark or Light gets that style instead, on its web view
    /// alone.
    @discardableResult
    func applyInterfaceStyle(to webView: WKWebView, site: String? = nil, isPrivate: Bool = false) -> Bool {
        let style = pageStyle(site: site, isPrivate: isPrivate)
        if style == .unspecified {
            guard webView.traitOverrides.contains(UITraitUserInterfaceStyle.self) else { return false }
            webView.traitOverrides.remove(UITraitUserInterfaceStyle.self)
        } else if webView.traitOverrides.contains(UITraitUserInterfaceStyle.self), webView.traitOverrides.userInterfaceStyle == style {
            return false
        } else {
            webView.traitOverrides.userInterfaceStyle = style
        }
        webView.updateTraitsIfNeeded()
        return true
    }

    /// Dark or Light by the site's page appearance, otherwise the colors Plain shows.
    private func pageStyle(site: String?, isPrivate: Bool) -> UIUserInterfaceStyle {
        guard let site else { return interfaceStyle }
        switch pageAppearanceChoices(isPrivate: isPrivate).appearance(for: site) {
        case .dark: return .dark
        case .light: return .light
        case .off: return interfaceStyle
        }
    }

    private func applyBaseInterfaceStyle(to webView: WKWebView) {
        if interfaceStyle == .unspecified {
            webView.traitOverrides.remove(UITraitUserInterfaceStyle.self)
        } else {
            webView.traitOverrides.userInterfaceStyle = interfaceStyle
        }
        webView.updateTraitsIfNeeded()
    }

    public let downloads: DownloadCoordinator
    public let thumbnails: ThumbnailService
    public let favicons: FaviconService

    /// Made when the first web view is: WebKit's preferences and the data store cost the launch's
    /// first frame several ms otherwise.
    private lazy var baseConfiguration = Self.makeBaseConfiguration(dataStore: dataStore)
    private let tabStates: TabStateStore?
    private let permissionStore: any SitePermissionStore
    private let contentModes: any SiteContentModeStore
    /// Without a site's own choice (`EngineChoices.widePanesGetDesktopSites(on:)`).
    let widePanesGetDesktop: Bool
    private let pageZooms: any SitePageZoomStore
    private let popupStore: any SitePopupStore
    private let darkPages: any PageAppearanceStore
    let hiddenItems: any HiddenItemsStore
    /// For the private session only.
    private var privateHiddenItemsStore: LayeredHiddenItemsStore?
    /// Per kind of tab (regular, private), with the choices it was built from.
    private var hiddenItemsScripts: [Bool: (choices: HiddenItemsChoices, script: WKUserScript)] = [:]
    /// How long items Show Hidden Items brings back take to fade in (the shell gives
    /// `Motion.crossfadeDuration`).
    public var hiddenItemsReturnFade: TimeInterval = 0.2
    /// The choices the pages were last told, per kind of tab.
    var appliedHiddenItems: [Bool: HiddenItemsChoices] = [:]
    let contentRules: (any UserContentRules)?
    private let pageScripts: (any PageScripts)?
    /// From the shell. Without one, pages are never offered translation.
    let translator: (any PageTranslator)?
    /// A translation failed after it started: the page is back to its own text.
    public var onTranslationFailed: ((Tab) -> Void)?
    /// A field in one of the tab's frames took the keys (true) or lost them.
    public var onFieldFocus: ((Tab, Bool) -> Void)?
    /// The tab is about to have another page: its answer is in, after every redirect, or it commits
    /// (true). Called before anything of it is drawn.
    public var onPageArriving: ((Tab, Bool) -> Void)?
    /// The process that draws the tab's page ended. Called before the pool loads the page again.
    public var onPageLost: ((Tab) -> Void)?
    /// False without the web-browser entitlement (Plain Dev): pages then get `SignInScripts`'
    /// passkey fallback.
    let passkeysEnabled: Bool
    /// Made once per pool: their event name is random.
    private let signInScripts: SignInScripts?
    /// Sites already told that passkeys can't work, this launch: one toast per site. Private tabs
    /// keep theirs apart and drop them with the private session.
    private var passkeyNoticeSites: Set<String> = []
    private var privatePasskeyNoticeSites: Set<String> = []
    /// Personal's, made on first use (the warm-up), not in the launch's first frame.
    lazy var dataStore: WKWebsiteDataStore = makeDataStore()
    private let makeDataStore: () -> WKWebsiteDataStore
    /// Where Copy Link and Copy Image write. Tests use a private one: reading the general
    /// pasteboard needs the user's permission. Asked for at the first copy: opening one waits for
    /// the system's pasteboard service, and the pool is made before the first frame.
    lazy var pasteboard = UIPasteboard.plain
    let trustExceptions = ServerTrustExceptions()

    private var slots: [UUID: Slot] = [:]
    /// Desktop or mobile checks after a pane changes size.
    let modeChecks = ContentModeCoordinator()
    /// One non-persistent store shared by every private tab, dropped by `endPrivateSession()`, so
    /// the next private tab starts with no cookies or storage.
    private var privateDataStore: WKWebsiteDataStore?
    /// Every profile's store but Personal's (`dataStore`). Tests pass throwaway stores.
    private let profileStore: (ProfileID) -> WKWebsiteDataStore
    private let sessionCookies: (WKWebsiteDataStore) -> SessionCookieKeeper?
    /// Made with each profile's first web view this launch.
    private var profileStores: [ProfileID: WKWebsiteDataStore] = [:]
    /// For the private session only.
    private var privateSiteChoices: SiteChoices?
    /// For the private session only.
    private var privatePageAppearanceStore: LayeredPageAppearanceStore?
    /// `navigation` is its empty warm-up page's, nil once that page has loaded or failed
    /// (`Slot.warmUpNavigation`).
    private var warm: (webView: WKWebView, controller: WKUserContentController, navigation: WKNavigation?)?
    /// A rewarm is waiting for the app to be idle.
    private var rewarmScheduled = false
    /// A rewarm scheduled before the latest memory warning never runs.
    private var memoryWarnings = 0
    /// Between `keyboardWill…` and `keyboardDid…`.
    public private(set) var isKeyboardMoving = false
    /// Hidden web views lent out (`makeHiddenWebView`), with their controllers, so their content
    /// rules are released when they are.
    var hiddenWebViews: [ObjectIdentifier: WKUserContentController] = [:]
    private var useClock: UInt64 = 0
    /// Tests on a loaded simulator raise it: a cap that runs out leaves the menu without image
    /// items.
    var pressedElementTimeout = EngineChoices.pressedElementTimeout
    /// A test holds it still, so a burst is one burst however slowly a loaded simulator delivers
    /// its asks.
    var popupClock: () -> ContinuousClock.Instant = { .now }
    private var popupLimiter = RateLimiter(limit: EngineChoices.popupLimit, window: EngineChoices.popupWindow)
    private var dialogLimiter = RateLimiter(limit: EngineChoices.dialogLimit, window: EngineChoices.dialogWindow)
    var externalLimiter = RateLimiter(
        limit: EngineChoices.externalAppLimit, window: EngineChoices.externalAppWindow
    )
    private var crashLimiter = RateLimiter(limit: EngineChoices.crashReloadLimit, window: EngineChoices.crashWindow)
    /// Tests lengthen or shorten it.
    var heldPageSettleTimeout = EngineChoices.heldPageSettleTimeout
    /// State-file writes and deletes run in the order they were issued, so an older write never
    /// lands after a newer one or after the tab was closed.
    private var stateWrites: Task<Void, Never>?
    /// The open permission question of each site and session: one at a time, so an answer never
    /// lands over another one's.
    private var pendingPermissionAsks: [String: Task<PermissionAnswer, Never>] = [:]
    /// Bumped when a permission question ends, so answers read before it are read again.
    private var endedPermissionAsks = 0
    /// How many questions ended with no tap on them, by the keys of `pendingPermissionAsks`.
    private var unansweredPermissionAsks: [String: Int] = [:]
    private var lifecycleObservers: [any NSObjectProtocol] = []
    /// Read after the first frame and on each return to the app.
    public let systemAccess = SystemAccessMonitor()
    /// The switched-off features whose requests pages are watched for; empty while everything is
    /// on, so pages get no script of Plain's in their world.
    private(set) var accessWatch: Set<SystemFeature> = []
    private var systemAccessStarted = false
    /// Remembered permission answers per site.
    private var siteAnswers: [String: [SitePermission: Bool]] = [:]
    /// Permissions each site asked for while iOS had them off for Plain, so Site Settings can show
    /// their row. In memory only: nothing was answered.
    private var askedWhileOff: [String: Set<SitePermission>] = [:]
    /// Bumped when the private session ends, so a private read still on its way is dropped.
    private var privateSessionGeneration = 0
    /// Bumped when Clear History and Data deleted the stored site choices, so a read still on its
    /// way is dropped (it may have read rows that are gone now).
    private var siteSettingsGeneration = 0
    /// False while the app is in the background or inactive. Tests never leave the active state.
    private(set) var isAppActive = true
    /// Presses a page dispatched itself count (tests only, `UserScripts.trustCheck`).
    let allowsSyntheticPresses: Bool
    /// Whether a loopback page over plain HTTP counts as secure for cards: the local server of a
    /// test run only. Everywhere else cards need HTTPS.
    var autoFillTrustsLoopback = AutoFillScripts.trustsLoopbackByArgument
    /// Typing a page dispatched itself counts as the user's: Debug builds only, where the tests
    /// type with `dispatchEvent`. Never in Release.
    private var autoFillAllowsSynthetic: Bool {
        #if DEBUG
        allowsSyntheticPresses
        #else
        false
        #endif
    }
    /// The official embeds' web views: at most `EmbedChoices.maxLive`, oldest first.
    var embeds: [EmbedEntry] = []
    /// Makes the view a tab's post frame shows: the shell's, set once.
    public var makePostFrameSurface: ((PostFrame) -> any PostFrameSurface)?
    /// A tab's post frame became its page, or stopped being it: the shell keeps it for a relaunch.
    public var postFrameDidChange: ((Tab) -> Void)?
    /// Post frames kept from the last launch, for tabs that have no web view yet
    /// (`restorePostFrames`).
    var savedPostFrames: [UUID: SavedPostFrame] = [:]

    /// - Parameters:
    ///   - dataStore: Personal's store. A private-tabs pool passes `.nonPersistent()`.
    ///   - tabStates: where discarded tabs' state is written; nil keeps it in memory only.
    ///   - thumbnailDirectory: defaults to Caches/Thumbnails, or a temporary folder in an isolated
    ///     test run (its pruning must never reach the user's).
    ///   - downloadDirectory: used when `downloads` is nil. Defaults to Documents/Downloads, or a
    ///     temporary folder in an isolated test run.
    ///   - downloads: the app's one coordinator, shared by every window's pool, so each window's
    ///     Downloads lists the same files; nil makes one for this pool.
    ///   - iconDatabases: where each profile's site icons are stored; nil keeps icons in memory
    ///     only.
    ///   - iconNotices: where Clear History and Data posts the site icons' pair: `.default` in the
    ///     app, a test's own center.
    ///   - allowsSyntheticPresses: whether presses a page dispatched itself count for the link
    ///     menu. Nil reads the launch argument (off outside UI tests).
    ///   - sessionCookies: the keeper whose check every load in that store waits for; nil for a
    ///     store without one (private).
    public init(
        dataStore: @autoclosure @escaping () -> WKWebsiteDataStore = AppWebsiteData.store,
        profileStore: @escaping (ProfileID) -> WKWebsiteDataStore = { AppWebsiteData.store(forProfile: $0) },
        tabStates: TabStateStore? = nil,
        permissionStore: any SitePermissionStore = InMemorySitePermissionStore(),
        contentModes: any SiteContentModeStore = InMemorySiteContentModeStore(),
        contentRules: (any UserContentRules)? = nil,
        pageScripts: (any PageScripts)? = nil,
        thumbnailDirectory: URL? = nil,
        downloadDirectory: URL? = nil,
        downloads: DownloadCoordinator? = nil,
        pageZooms: any SitePageZoomStore = InMemorySitePageZoomStore(),
        popups: any SitePopupStore = InMemorySitePopupStore(),
        passkeysEnabled: Bool = FixedChoices.passkeysEnabled && WebBrowserEntitlement.isPresent,
        darkPages: any PageAppearanceStore = InMemoryPageAppearanceStore(),
        hiddenItems: any HiddenItemsStore = InMemoryHiddenItemsStore(),
        translator: (any PageTranslator)? = nil,
        iconDatabases: FaviconService.Databases? = nil,
        iconNotices: NotificationCenter = .default,
        allowsSyntheticPresses: Bool? = nil,
        widePanesGetDesktop: Bool = EngineChoices.widePanesGetDesktopSites(on: UIDevice.current.userInterfaceIdiom),
        sessionCookies: @escaping (WKWebsiteDataStore) -> SessionCookieKeeper? = { AppWebsiteData.sessionCookies(for: $0) }
    ) {
        self.widePanesGetDesktop = widePanesGetDesktop
        self.sessionCookies = sessionCookies
        self.allowsSyntheticPresses = allowsSyntheticPresses ?? UserScripts.allowsSyntheticPresses
        favicons = FaviconService(databases: iconDatabases, notices: iconNotices)
        self.translator = translator
        self.passkeysEnabled = passkeysEnabled
        signInScripts = passkeysEnabled ? nil : SignInScripts()
        makeDataStore = dataStore
        self.profileStore = profileStore
        self.tabStates = tabStates
        self.permissionStore = permissionStore
        self.contentModes = contentModes
        self.pageZooms = pageZooms
        popupStore = popups
        self.darkPages = darkPages
        self.hiddenItems = hiddenItems
        // What the first pages get (the launch copy): a later change is told against it.
        appliedHiddenItems = [false: hiddenItems.choices, true: hiddenItems.choices]
        self.contentRules = contentRules
        self.pageScripts = pageScripts
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        thumbnails = ThumbnailService(
            directory: thumbnailDirectory ?? TestIsolation.folder("Thumbnails") ?? caches.appending(path: "Thumbnails")
        )
        if let downloads {
            self.downloads = downloads
        } else if let downloadDirectory {
            self.downloads = DownloadCoordinator(directory: downloadDirectory)
        } else {
            let folders = Self.downloadFolders()
            self.downloads = DownloadCoordinator(directory: folders.directory, stagingDirectory: folders.staging)
        }
        let center = NotificationCenter.default
        let observe: (Notification.Name, @escaping @Sendable @MainActor (WebViewPool) -> Void) -> any NSObjectProtocol = { name, act in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { act(self) } }
            }
        }
        lifecycleObservers = [
            observe(UIApplication.didReceiveMemoryWarningNotification) { $0.handleMemoryWarning() },
            observe(UIApplication.willResignActiveNotification) { $0.applicationWillResignActive() },
            observe(UIApplication.didBecomeActiveNotification) { $0.applicationDidBecomeActive() },
            // A rewarm waits out the keyboard's rise or fall (`rewarm`).
            observe(UIResponder.keyboardWillShowNotification) { $0.isKeyboardMoving = true },
            observe(UIResponder.keyboardWillHideNotification) { $0.isKeyboardMoving = true },
            observe(UIResponder.keyboardDidShowNotification) { $0.isKeyboardMoving = false },
            observe(UIResponder.keyboardDidHideNotification) { $0.isKeyboardMoving = false },
        ]
    }

    /// Documents/Downloads (visible in Files) and its staging folder in Caches, each a test run's
    /// own in an isolated run, so a test never writes into the user's Downloads.
    public static func downloadFolders() -> (directory: URL, staging: URL) {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return (
            TestIsolation.folder(EngineChoices.downloadsFolderName)
                ?? documents.appending(path: EngineChoices.downloadsFolderName, directoryHint: .isDirectory),
            TestIsolation.folder(EngineChoices.partialDownloadsFolderName)
                ?? caches.appending(path: EngineChoices.partialDownloadsFolderName, directoryHint: .isDirectory)
        )
    }

    isolated deinit {
        lifecycleObservers.forEach { NotificationCenter.default.removeObserver($0) }
        // A redirect hop still waiting for the app check is cancelled now, while its web view is
        // still there (as in `tearDown`).
        for (id, slot) in slots {
            endAppLinkWindow(slot)
            PageAudio.setHeard(false, by: id)
        }
    }

    // MARK: - Configuration

    private static func makeBaseConfiguration(dataStore: WKWebsiteDataStore) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.applicationNameForUserAgent = EngineChoices.applicationNameForUserAgent
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = true
        configuration.allowsAirPlayForMediaPlayback = true
        // Muted video autoplays, sound waits for a tap.
        configuration.mediaTypesRequiringUserActionForPlayback = .audio
        // Pinch zoom works on every page.
        configuration.ignoresViewportScaleLimits = true
        configuration.dataDetectorTypes = EngineChoices.dataDetectorTypes
        // Since iOS 26 every WKWebView runs Screen Time's webpage controller itself (usage, and the
        // blocking view of a parent's limit). A second `STWebpageController` of Plain's would count
        // each visit twice and stack two covers. The default, stated: the cover stays.
        configuration.showsSystemScreenTimeBlockingView = true

        let preferences = configuration.preferences
        // Only off the iPhone: there sites' players fall back to the video's own fullscreen, the
        // native player (EngineChoices.allowsElementFullscreen).
        preferences.isElementFullscreenEnabled = EngineChoices.allowsElementFullscreen(on: UIDevice.current.userInterfaceIdiom)
        // WebKit then asks `createWebViewWith` only for popups a user gesture opened.
        preferences.javaScriptCanOpenWindowsAutomatically = false
        preferences.isFraudulentWebsiteWarningEnabled = true

        let page = configuration.defaultWebpagePreferences!
        page.preferredHTTPSNavigationPolicy = .automaticFallbackToHTTP
        // `.maximizeCompatibility` turns the JIT off.
        page.securityRestrictionMode = .none
        return configuration
    }

    /// Every web view gets its own `WKUserContentController`, so per-site content-blocking changes
    /// stay in one tab.
    private func makeConfiguration(
        isPrivate: Bool = false, profile: ProfileID = Profile.defaultID
    ) -> (WKWebViewConfiguration, WKUserContentController) {
        let configuration = baseConfiguration.copy() as! WKWebViewConfiguration
        useStore(of: isPrivate, profile: profile, in: configuration)
        let controller = makeController(isPrivate: isPrivate)
        configuration.userContentController = controller
        return (configuration, controller)
    }

    private func makeController(isPrivate: Bool) -> WKUserContentController {
        let controller = WKUserContentController()
        installScripts(in: controller, isPrivate: isPrivate)
        return controller
    }

    private func installScripts(in controller: WKUserContentController, isPrivate: Bool) {
        controller.addUserScript(UserScripts.preconnect)
        // Its handler is added by the tab's `Slot`.
        controller.addUserScript(PopupWatch.script)
        UserScripts.pressScripts(allowsSynthetic: allowsSyntheticPresses).forEach(controller.addUserScript)
        // Its message handler is added by the tab's `Slot`, like dark pages'.
        controller.addUserScript(UserScripts.media)
        if let signInScripts {
            controller.addUserScript(signInScripts.passkeyFallback)
            controller.addUserScript(signInScripts.passkeyRelay)
        }
        // A private tab's script has no part that reports a sent form.
        controller.addUserScript(AutoFillScripts.script(
            captures: FixedChoices.autoFillSavesInPrivate || !isPrivate, allowsSynthetic: autoFillAllowsSynthetic
        ))
        pageScripts?.install(in: controller)
        controller.addUserScript(darkPagesScript(isPrivate: isPrivate))
        controller.addUserScript(DarkPages.frameScript)
        controller.addUserScript(hiddenItemsScript(isPrivate: isPrivate))
        if translator != nil {
            controller.addUserScript(isPrivate ? PageTranslation.privateLanguageScript : PageTranslation.languageScript)
        }
        if !accessWatch.isEmpty { controller.addUserScript(AccessRequestWatch.script) }
        // Its message handler is added by the tab's `Slot`.
        if contentRules?.trackerJudge != nil { controller.addUserScript(UserScripts.blockedLoads) }
    }

    /// Built once per change of the choices.
    private func darkPagesScript(isPrivate: Bool) -> WKUserScript {
        let choices = pageAppearanceChoices(isPrivate: isPrivate)
        if let cached = darkPagesScripts[isPrivate], cached.choices == choices { return cached.script }
        let script = DarkPages.userScript(choices: choices)
        darkPagesScripts[isPrivate] = (choices, script)
        return script
    }

    /// Private tabs: the session's own site choices over the regular ones.
    public func pageAppearanceChoices(isPrivate: Bool) -> PageAppearanceChoices {
        (isPrivate ? privatePageAppearance() : darkPages).choices
    }

    /// The engine for a same-origin frame that asked for it (`DarkPages.frameScript`).
    func darkPagesSource(isPrivate: Bool) -> String {
        darkPagesScript(isPrivate: isPrivate).source
    }

    /// Built once per change of the choices.
    func hiddenItemsScript(isPrivate: Bool) -> WKUserScript {
        let choices = hiddenItemsChoices(isPrivate: isPrivate)
        if let cached = hiddenItemsScripts[isPrivate], cached.choices == choices { return cached.script }
        let script = HiddenItems.userScript(choices: choices)
        hiddenItemsScripts[isPrivate] = (choices, script)
        return script
    }

    /// Private tabs: the session's own lists over the regular ones.
    public func hiddenItemsChoices(isPrivate: Bool) -> HiddenItemsChoices {
        (isPrivate ? privateHiddenItems() : hiddenItems).choices
    }

    /// The app's store, or the private session's.
    func hiddenItemsStore(isPrivate: Bool) -> any HiddenItemsStore {
        isPrivate ? privateHiddenItems() : hiddenItems
    }

    private func privateHiddenItems() -> any HiddenItemsStore {
        if let privateHiddenItemsStore { return privateHiddenItemsStore }
        let store = LayeredHiddenItemsStore(base: hiddenItems)
        privateHiddenItemsStore = store
        return store
    }

    /// WebKit removes user scripts only all at once: every other script goes back as it was.
    func rebuildHiddenItemsScripts() {
        hiddenItemsScripts = [:]
        var controllers: [(WKUserContentController, Bool)] = slots.values.map { ($0.controller, $0.tab?.isPrivate ?? false) }
        if let warm { controllers.append((warm.controller, false)) }
        for (controller, isPrivate) in controllers {
            let others = controller.userScripts.filter { !HiddenItems.isHiddenItemsScript($0) }
            controller.removeAllUserScripts()
            others.forEach(controller.addUserScript)
            controller.addUserScript(hiddenItemsScript(isPrivate: isPrivate))
        }
    }

    var tabWebViews: [(tab: Tab, webView: WKWebView)] {
        slots.values.compactMap { slot in slot.tab.map { ($0, slot.webView) } }
    }

    /// For a pick that must not outlive the private session.
    var privateSessionMark: Int { privateSessionGeneration }
    /// For a pick that must not outlive Clear History and Data.
    var siteSettingsMark: Int { siteSettingsGeneration }

    /// Per kind of tab (regular, private), with the choices it was built from.
    private var darkPagesScripts: [Bool: (choices: PageAppearanceChoices, script: WKUserScript)] = [:]

    /// Bumped by every change of the choices; each web view remembers the one its page was told
    /// (`Slot.darkPagesRevision`), so a tab off screen catches up as it comes on screen.
    private var darkPagesRevision = 0

    /// Every web view's next page gets the new choices, and the pages on screen take them now,
    /// without a reload. Returns once those have drawn the change (for the crossfade).
    @discardableResult
    public func darkPagesChoicesDidChange() async -> Bool {
        // Every window's pool hears every change, and the acting pool asks too: a policy already
        // applied is not applied twice.
        let current = [false: pageAppearanceChoices(isPrivate: false), true: pageAppearanceChoices(isPrivate: true)]
        if current != appliedPageAppearanceChoices {
            for slot in slots.values {
                let site = NavigationRules.siteKey(for: slot.tab?.url), isPrivate = slot.tab?.isPrivate ?? false
                applyInterfaceStyle(to: slot.webView, site: site, isPrivate: isPrivate)
                if let site, let before = appliedPageAppearanceChoices[isPrivate], let after = current[isPrivate],
                   before.appearance(for: site) != after.appearance(for: site) {
                    slot.appearanceChangedWhileShown()
                }
            }
            appliedPageAppearanceChoices = current
            rebuildDarkPagesScripts()
            darkPagesRevision += 1
            // Every pane on screen at once, each answering for itself; a caller that comes later
            // for the same choices waits for these same answers.
            let updates = slots.values.filter { $0.container != nil }.map { slot in
                Task { await self.applyDarkPagesChoice(to: slot, waiting: true) != nil }
            }
            darkPagesApplying = Task {
                var answered = true
                for update in updates {
                    if await !update.value { answered = false }
                }
                return answered
            }
        }
        return await darkPagesApplying?.value ?? true
    }

    /// The choices the scripts were last built from, per kind of tab.
    private var appliedPageAppearanceChoices: [Bool: PageAppearanceChoices] = [:]
    /// The pages on screen taking the newest choices, until they answered.
    private var darkPagesApplying: Task<Bool, Never>?

    private func rebuildDarkPagesScripts() {
        darkPagesScripts = [:]
        var controllers: [(WKUserContentController, Bool)] = slots.values.map { ($0.controller, $0.tab?.isPrivate ?? false) }
        if let warm { controllers.append((warm.controller, false)) }
        // WebKit removes user scripts only all at once: keep every other script (the shell's page
        // scripts registered message handlers that must not be added twice) and swap ours.
        for (controller, isPrivate) in controllers {
            let others = controller.userScripts.filter { !DarkPages.isDarkPagesScript($0) }
            controller.removeAllUserScripts()
            others.forEach(controller.addUserScript)
            controller.addUserScript(darkPagesScript(isPrivate: isPrivate))
        }
    }

    /// `waiting`: answers once the page drew the change, with its document's token (nil without an
    /// engine or a site).
    @discardableResult
    private func applyDarkPagesChoice(to slot: Slot, waiting: Bool) async -> String? {
        slot.darkPagesRevision = darkPagesRevision
        guard let tab = slot.tab, let site = NavigationRules.siteKey(for: tab.url) else { return nil }
        let choices = pageAppearanceChoices(isPrivate: tab.isPrivate)
        let appearance = choices.appearance(for: site), isOwn = choices.hasOwnChoice(site)
        guard waiting else {
            slot.webView.evaluateJavaScript(
                DarkPages.setChoiceSource(appearance, isOwn: isOwn), in: nil, in: UserScripts.world
            ) { _ in }
            return nil
        }
        let result = try? await slot.webView.callAsyncJavaScript(
            DarkPages.setChoiceBody(appearance, isOwn: isOwn), arguments: [:], in: nil, contentWorld: UserScripts.world
        )
        // An answer from the page this tab shows now, not one that went away meanwhile.
        guard let document = result as? String, slot.tab?.darkPagesDocument == document else { return nil }
        return document
    }

    /// A tab coming on screen catches up with changes made while it was off screen.
    private func catchUpDarkPages(_ slot: Slot) {
        guard slot.darkPagesRevision != darkPagesRevision else { return }
        Task { await applyDarkPagesChoice(to: slot, waiting: false) }
    }

    private func makeWebView(configuration: WKWebViewConfiguration, controller: WKUserContentController, isPrivate: Bool) -> WKWebView {
        let webView = WKWebView(frame: .zero, configuration: configuration)
        #if DEBUG
        webView.isInspectable = true
        #endif
        applyBaseInterfaceStyle(to: webView)
        webView.allowsBackForwardNavigationGestures = true
        webView.isFindInteractionEnabled = true
        #if DEBUG
        if TestIsolation.disablesMenuDrag { Self.disableDrag(of: webView) }
        #endif
        contentRules?.apply(to: controller, forMainFrameURL: nil, isPrivate: isPrivate)
        return webView
    }

    #if DEBUG
    /// Isolated UI tests only: a link's long press opens its menu without a drag lift under it.
    /// `_dragInteractionPolicy` is WebKit SPI (`_WKDragInteractionPolicyAlwaysDisable` = 2); it
    /// never runs outside a test.
    private static func disableDrag(of webView: WKWebView) {
        let setter = NSSelectorFromString("_setDragInteractionPolicy:")
        guard let method = class_getInstanceMethod(WKWebView.self, setter) else { return }
        typealias SetPolicy = @convention(c) (AnyObject, Selector, UInt) -> Void
        unsafeBitCast(method_getImplementation(method), to: SetPolicy.self)(webView, setter, 2)
    }
    #endif

    /// For a link preview: no engine scripts but dark pages, no delegates. The caller applies and
    /// releases the content rules on the returned controller.
    func makePreviewWebView(isPrivate: Bool = false, profile: ProfileID = Profile.defaultID) -> (WKWebView, WKUserContentController) {
        let configuration = baseConfiguration.copy() as! WKWebViewConfiguration
        useStore(of: isPrivate, profile: profile, in: configuration)
        let controller = WKUserContentController()
        controller.addUserScript(darkPagesScript(isPrivate: isPrivate))
        controller.addUserScript(hiddenItemsScript(isPrivate: isPrivate))
        configuration.userContentController = controller
        // Nothing in a preview can be tapped: finding phone numbers there would be wasted work.
        configuration.dataDetectorTypes = []
        let webView = WKWebView(frame: .zero, configuration: configuration)
        applyBaseInterfaceStyle(to: webView)
        return (webView, controller)
    }

    // MARK: - Warm-up

    /// Creates one offscreen web view and starts its WebContent and Networking processes: the first
    /// web view costs 47–100+ ms, later ones 2–8 ms. Call it once the first frame is on screen,
    /// never before. The first tab that needs a web view gets this one.
    ///
    /// It loads an empty HTML string, which leaves no back/forward item, so Back never leads to a
    /// blank page.
    public func warmUp() {
        startSystemAccess()
        // Personal's saved session cookies go back now, before its first page loads.
        _ = cookieKeeper(isPrivate: false, profile: Profile.defaultID)
        guard warm == nil else { return }
        let state = Signposts.signposter.beginInterval(Signposts.webViewWarmUp)
        let (configuration, controller) = makeConfiguration()
        let webView = makeWebView(configuration: configuration, controller: controller, isPrivate: false)
        let navigation = webView.loadHTMLString("", baseURL: nil)
        warm = (webView, controller, navigation)
        Signposts.signposter.endInterval(Signposts.webViewWarmUp, state)
    }

    /// The warm web view was taken: another is made once the app is idle
    /// (`EngineChoices.rewarmDelay`), so the next tab that needs one finds it ready. Not in the
    /// background, and not after a memory warning dropped it (only a later take rewarms).
    private func scheduleRewarm() {
        guard !rewarmScheduled else { return }
        rewarmScheduled = true
        waitToRewarm(EngineChoices.rewarmDelay, generation: memoryWarnings, retries: 0)
    }

    private func waitToRewarm(_ delay: Duration, generation: Int, retries: Int) {
        Task { [weak self] in
            try? await Task.sleep(for: delay)
            RunLoop.main.perform(inModes: [.default]) { [weak self] in
                MainActor.assumeIsolated { self?.rewarm(generation: generation, retries: retries) }
            }
        }
    }

    /// A memory warning since the take (`generation` behind) cancels it; so does the app not being
    /// active. While the keyboard moves it waits a little more, at most
    /// `EngineChoices.rewarmRetries` times, should a keyboard notification never come.
    private func rewarm(generation: Int, retries: Int) {
        guard warm == nil, generation == memoryWarnings, UIApplication.shared.applicationState == .active else {
            rewarmScheduled = false
            return
        }
        if isKeyboardMoving, retries < EngineChoices.rewarmRetries {
            return waitToRewarm(EngineChoices.rewarmRetry, generation: generation, retries: retries + 1)
        }
        rewarmScheduled = false
        warmUp()
    }

    /// Takes the warmed web view, or makes a new one. Only Personal's tabs take the warm one: it
    /// uses Personal's data store. With it comes its warm-up page's navigation, if that page is
    /// still loading.
    private func takeWebView(isPrivate: Bool, profile: ProfileID) -> (WKWebView, WKUserContentController, WKNavigation?) {
        if !isPrivate, profile == Profile.defaultID, let warm {
            self.warm = nil
            scheduleRewarm()
            return (warm.webView, warm.controller, warm.webView.isLoading ? warm.navigation : nil)
        }
        let (configuration, controller) = makeConfiguration(isPrivate: isPrivate, profile: profile)
        return (makeWebView(configuration: configuration, controller: controller, isPrivate: isPrivate), controller, nil)
    }

    /// Where a pane keeps the web view of a page the app makes itself (the reader view): one per
    /// pane. The pool owns the view until the pane releases it (`releaseAuxiliaryWebView(in:)`).
    nonisolated public struct AuxiliarySlot: Hashable, Sendable {
        let id = UUID()
        public init() {}
    }

    private var auxiliaryViews: [AuxiliarySlot: WKWebView] = [:]

    /// For tests.
    var auxiliaryWebViewCount: Int { auxiliaryViews.count }

    /// A new web view in `slot`. It shares the tabs' data store and identity, loads what
    /// the page at `pageURL` may load, gets no page scripts or tab handler, and `configure` runs on
    /// its configuration first (custom schemes, JavaScript off). A view the slot still held is
    /// released first.
    public func auxiliaryWebView(
        in slot: AuxiliarySlot, pageURL: URL?, isPrivate: Bool = false, profile: ProfileID = Profile.defaultID,
        configure: (WKWebViewConfiguration) -> Void
    ) -> WKWebView {
        releaseAuxiliaryWebView(in: slot)
        let webView = makeAuxiliaryWebView(isPrivate: isPrivate, profile: profile, configure: configure)
        contentRules?.applyLoadRules(to: webView.configuration.userContentController, forMainFrameURL: pageURL, isPrivate: isPrivate)
        auxiliaryViews[slot] = webView
        return webView
    }

    /// Also stops its load and takes its content rules. Taking the view off screen is the pane's.
    public func releaseAuxiliaryWebView(in slot: AuxiliarySlot) {
        guard let webView = auxiliaryViews.removeValue(forKey: slot) else { return }
        webView.stopLoading()
        contentRules?.release(webView.configuration.userContentController)
    }

    private func makeAuxiliaryWebView(
        isPrivate: Bool, profile: ProfileID, configure: (WKWebViewConfiguration) -> Void
    ) -> WKWebView {
        let configuration = baseConfiguration.copy() as! WKWebViewConfiguration
        useStore(of: isPrivate, profile: profile, in: configuration)
        configuration.userContentController = WKUserContentController()
        configure(configuration)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        #if DEBUG
        webView.isInspectable = true
        #endif
        return webView
    }

    /// For engine-layer helpers that run scripts in the tab's page. Pass it straight to the helper:
    /// never keep it, add it to a view or change it. Nil when the tab has no web view (discarded).
    public func webView(for tab: Tab) -> WKWebView? {
        slots[tab.id]?.webView
    }

    /// Under the same rule as `webView(for:)`. None is made or woken.
    public var liveWebViews: [WKWebView] { slots.values.map(\.webView) }

    // MARK: - Tabs

    /// Without a web view until it is attached or loads something. `restoring` brings back a tab
    /// from a previous launch on first attach.
    public func makeTab(
        id: UUID = UUID(), restoring state: TabRestorationState? = nil, isPrivate: Bool = false,
        profile: ProfileID = Profile.defaultID
    ) -> Tab {
        Tab(id: id, openerID: nil, isPrivate: isPrivate, profileID: profile, pool: self, restoring: state)
    }

    /// A regular tab that is in no list: the post viewer's page. Nothing of it is written to disk;
    /// `adoptDetached` makes it an ordinary tab.
    public func makeDetachedTab(profile: ProfileID = Profile.defaultID) -> Tab {
        let tab = makeTab(profile: profile)
        tab.isDetached = true
        return tab
    }

    /// The detached tab is a listed tab from here on, saved like any other.
    public func adoptDetached(_ tab: Tab) {
        guard tab.isDetached else { return }
        tab.isDetached = false
        if let slot = slots[tab.id] { scheduleSave(slot) }
    }

    /// A tab saved earlier (a relaunch, Reopen Closed Tab, the archive) that shows `url` and
    /// `title` until it is opened. The rest comes from its state file in `tabStates`, read off the
    /// main thread when it first gets a web view; without a readable file, `url` loads.
    public func makeSavedTab(id: UUID, url: URL?, title: String, profile: ProfileID = Profile.defaultID) -> Tab {
        let state = TabRestorationState(url: url, title: title, interactionState: nil, sessionStorage: nil)
        let tab = Tab(id: id, openerID: nil, profileID: profile, pool: self, restoring: state)
        tab.readsSavedState = tabStates != nil
        return tab
    }

    /// A private tab's back/forward list and scroll now, for the private tabs a relaunch brings
    /// back (docs/decisions.md, "Private tabs come back, locked"). UI-process data: reading it
    /// wakes nothing. Nil before it has any.
    public func interactionState(ofPrivate tab: Tab) -> Data? {
        guard tab.isPrivate else { return nil }
        if let slot = slots[tab.id] {
            return slot.pendingRestore?.interactionState
                ?? currentState(of: slot, tab: tab, sessionStorage: nil).interactionState
        }
        return tab.restoration?.interactionState
    }

    /// Puts `tab`'s page into `container`, filling it, and makes it live. Moving an attached tab to
    /// another container (the other Duo pane) re-parents the same web view without a reload.
    public func attach(_ tab: Tab, to container: UIView) {
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.tabAttach, id: signposter.makeSignpostID())
        let slot = ensureSlot(for: tab)
        slot.isDiscarding = false
        slot.container = container
        slot.lastUse = tick()
        let webView = slot.webView
        if slot.holdsKeysHidden {
            // Back before its keys moved on (a switch and back in one turn): shown again, on top of
            // its container.
            slot.holdsKeysHidden = false
            webView.isHidden = false
            if webView.superview === container { container.bringSubviewToFront(webView) }
        }
        if webView.superview !== container {
            WebViewPool.contentModeLogger.notice("web view attach: \(Int(container.bounds.width))x\(Int(container.bounds.height))")
            cancelSwitch(slot)
            webView.frame = container.bounds
            webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.addSubview(webView)
        }
        catchUpDarkPages(slot)
        if tab.showsPostFrame {
            // The frame is the page: its own web view loads nothing.
            slot.needsReload = false
            placePostFrame(of: tab, in: container)
        } else if slot.needsReload, isAppActive {
            slot.needsReload = false
            let skipsReload = slot.noCrashReload
            slot.noCrashReload = false
            afterCookies(of: slot) { [weak self, weak slot] lost in
                if let self, let slot { self.reloadAfterCrash(slot, tab: tab, restoringSessionStorage: lost, skipsReload: skipsReload) }
            }
        } else if webView.url == nil, !webView.isLoading, slot.isReady, let url = tab.url {
            // The WebContent process died while hidden and WebKit never told us. A form's result
            // waits for the user's reload instead: its address alone would replace it.
            if tab.isFormResult || slot.holdsForm {
                slot.holdsForm = true
                tab.set(\.isAwaitingResubmit, true)
            } else {
                webView.load(URLRequest(url: url))
            }
        }
        enforceTiers()
        // A tab coming on screen in the other mode (a background tab after a fold) switches too.
        scheduleContentModeCheck(after: FixedChoices.contentModeAttachDelay)
        signposter.endInterval(Signposts.tabAttach, interval)
    }

    /// Takes the web views `detach(_:keepingKeys:)` left hidden out of the window, once the keys
    /// have moved on. One still holding them (nothing took them) gives them up here.
    public func releaseKeyHolders() {
        for slot in slots.values where slot.holdsKeysHidden {
            slot.holdsKeysHidden = false
            slot.webView.isHidden = false
            if slot.container == nil { slot.webView.removeFromSuperview() }
        }
    }

    /// `view` is inside a web view `detach(_:keepingKeys:)` left hidden: the page that left still
    /// holds the keys.
    public func isHiddenKeyHolder(_ view: UIView) -> Bool {
        slots.values.contains { $0.holdsKeysHidden && view.isDescendant(of: $0.webView) }
    }

    /// `tab`'s web view moved to another parent of the same size (two panes trading places): WebKit
    /// tells accessibility where the page is only when the web view's own geometry changes, so
    /// VoiceOver would find the page where it was. A half-point change of its height and back, in
    /// one layout pass, makes WebKit tell it again without a reflow. Call once the move has laid
    /// out.
    public func webViewDidMove(_ tab: Tab) {
        guard let webView = slots[tab.id]?.webView, webView.superview != nil else { return }
        let frame = webView.frame
        webView.frame = frame.insetBy(dx: 0, dy: 0.5)
        webView.layoutIfNeeded()
        webView.frame = frame
    }

    /// Takes `tab` off screen: stores a thumbnail and applies the tier limits.
    /// - Parameter keepingKeys: the page holds the keys (a hardware keyboard). Its web view only
    ///   hides, still in the window, until the shell has passed the keys straight to their next
    ///   holder, then `releaseKeyHolders`. Taken out of the window it would give them up on the
    ///   spot, a WebKit and keyboard round trip of about 30 ms, and the next page would pay as much
    ///   again.
    public func detach(_ tab: Tab, keepingKeys: Bool = false) {
        guard let slot = slots[tab.id], slot.container != nil else { return }
        captureThumbnail(of: slot, for: tab)
        restPostFrame(of: tab)
        endReveal(slot)
        WebViewPool.contentModeLogger.notice("web view detach")
        cancelSwitch(slot)
        if keepingKeys, slot.webView.window != nil {
            slot.webView.isHidden = true
            slot.holdsKeysHidden = true
        } else {
            slot.webView.removeFromSuperview()
        }
        slot.container = nil
        // Protected until WebKit says whether media is playing; then the limits apply again.
        slot.media = .unknown
        Task { [weak self, weak slot] in
            await slot?.refreshMediaPlayback()
            self?.enforceTiers()
        }
        scheduleSave(slot)
        enforceTiers()
    }

    /// Releases everything the pool holds for `tab`: web view, thumbnail and saved state.
    ///
    /// - Parameter keepingSavedState: keeps the tab's state file and thumbnail on disk, with its
    ///   latest history and scroll written first, for `makeSavedTab`. Storage deletes the file once
    ///   no row names the tab. Private tabs keep nothing.
    public func close(_ tab: Tab, keepingSavedState: Bool = false) {
        let keep = keepingSavedState && !tab.isPrivate && tabStates != nil
        // Closed before a capture of the page it went on to was stored.
        let hasOldPicture = tab.thumbnailPage?.isOther(than: tab.shownPage) == true
        tab.appLinkHold = nil
        dropAskedLoad(in: tab)
        restPostFrame(of: tab)
        if let slot = slots.removeValue(forKey: tab.id) {
            endReveal(slot)
            // A saved file still being read holds more than the web view does: leave it as it is.
            if keep, !tab.readsSavedState, let tabStates {
                write(currentState(of: slot, tab: tab, sessionStorage: nil), for: tab.id, to: tabStates)
            }
            tearDown(slot)
        }
        tab.restoration = nil
        tab.tier = .discarded
        tab.pool = nil
        if keep, !hasOldPicture {
            thumbnails.forget(tab.id)
        } else {
            thumbnails.remove(tab.id)
        }
        popupLimiter.reset(tab.id)
        dialogLimiter.reset(tab.id)
        externalLimiter.reset(tab.id)
        crashLimiter.reset(tab.id)
        if !keep, !tab.isPrivate, let tabStates {
            let id = tab.id
            enqueueStateWork { await tabStates.delete([id]) }
        }
        enforceTiers()
    }

    /// Drops the private data store and the per-site answers given in private tabs. Call it after
    /// closing the last private tab.
    public func endPrivateSession() {
        guard let store = privateDataStore else { return }
        privateDataStore = nil
        privateSiteChoices = nil
        privatePasskeyNoticeSites = []
        privatePageAppearanceStore = nil
        privateHiddenItemsStore = nil
        hiddenItemsScripts[true] = nil
        appliedHiddenItems[true] = hiddenItems.choices
        siteAnswers = siteAnswers.filter { !$0.key.hasPrefix(Self.privateAnswersPrefix) }
        askedWhileOff = askedWhileOff.filter { !$0.key.hasPrefix(Self.privateAnswersPrefix) }
        unansweredPermissionAsks = unansweredPermissionAsks.filter { !$0.key.hasPrefix(Self.privateAnswersPrefix) }
        privateSessionGeneration += 1
        darkPagesScripts[true] = nil
        favicons.endPrivateSession()
        Task { await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) }
    }

    /// Clear History and Data has deleted every site's stored choices: the pool forgets the
    /// permission answers it remembered (and any read still on its way) and the private session's
    /// own choices. The private session itself (its tabs and website data) goes on.
    public func siteSettingsWereCleared() {
        siteAnswers = [:]
        siteSettingsGeneration += 1
        privateSiteChoices = nil
        privatePageAppearanceStore = nil
        privateHiddenItemsStore = nil
        hiddenItemsChoicesDidChange()
        Task { await darkPagesChoicesDidChange() }
    }

    /// A picture of the attached tab's page at `width` points, for a full-screen preview. The
    /// snapshot starts at once, so call it before taking the tab off screen. `completion` gets nil
    /// when the tab is not on screen or the page does not answer within `timeout`.
    public func snapshot(
        of tab: Tab, width: CGFloat, timeout: Duration = EngineChoices.webKitReplyTimeout,
        completion: @escaping (UIImage?) -> Void
    ) {
        // A post frame is the tab's page: its view (Plain's header over the embed) is the picture.
        if tab.showsPostFrame { return completion(postFrameSnapshot(of: tab, width: width)) }
        // Not a page Screen Time covers: the snapshot would draw it without the cover.
        guard let slot = slots[tab.id], slot.container != nil, slot.webView.url != nil, width > 0,
              !slot.webView.isBlockedByScreenTime else {
            return completion(nil)
        }
        let webView = slot.webView
        let configuration = WKSnapshotConfiguration()
        // WebKit multiplies `snapshotWidth` by the screen scale.
        let scale = max(1, webView.traitCollection.displayScale)
        configuration.snapshotWidth = NSNumber(value: Double(width * EngineChoices.swipeSnapshotPixelsPerPoint / scale))
        configuration.afterScreenUpdates = false
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.tabSnapshot, id: signposter.makeSignpostID(), "full")
        callWithWebKitTimeout(fallback: nil, timeout: timeout) { done in
            webView.takeSnapshot(with: configuration) { image, _ in done(image) }
        } completion: { (image: UIImage?) in
            signposter.endInterval(Signposts.tabSnapshot, interval)
            // The limit may have started while the snapshot ran.
            completion(webView.isBlockedByScreenTime ? nil : image)
        }
    }

    /// For example before the gallery opens over the tab.
    public func captureThumbnail(of tab: Tab) {
        guard let slot = slots[tab.id], slot.container != nil else { return }
        captureThumbnail(of: slot, for: tab)
    }

    /// A snapshot draws the page under Screen Time's cover, so a page a parent's limit blocks gets
    /// no thumbnail, and loses the one it had.
    private func captureThumbnail(of slot: Slot, for tab: Tab) {
        // A page in no list has no card to picture.
        guard !tab.isDetached else { return }
        // Under a post frame the tab's own web view is not what the tab shows.
        if slot.webView.isBlockedByScreenTime || tab.showsPostFrame {
            thumbnails.drop(for: tab)
        } else {
            thumbnails.capture(slot.webView, for: tab, isCovered: slot.ground != nil)
        }
    }

    /// A parent's Screen Time limit covers the tab's page now. Features that read or show the
    /// page's content outside the web view (Reader, summaries, Find, the side pane) offer nothing
    /// for it.
    public func isBlockedByScreenTime(_ tab: Tab) -> Bool {
        slots[tab.id]?.webView.isBlockedByScreenTime ?? false
    }

    /// Decoded off the main thread and prepared for display.
    public func thumbnail(for tab: Tab) async -> UIImage? {
        await thumbnails.thumbnail(for: tab.id)
    }

    /// How much of the top of the tab's web view a bar covers: thumbnails leave it out, so the
    /// gallery's zoom does too. Zero without a web view.
    public func obscuredTop(for tab: Tab) -> CGFloat {
        slots[tab.id]?.webView.obscuredContentInsets.top ?? 0
    }

    /// For the collapsing toolbar's scroll delegate. Nil when the tab has no web view.
    public func scrollView(for tab: Tab) -> UIScrollView? {
        slots[tab.id]?.webView.scrollView
    }

    /// Sets the insets the toolbar covers. A change of `obscured` moves WebKit's fixed and sticky
    /// layers in the same commit, without a relayout while the viewport insets stay.
    public func setInsets(
        for tab: Tab, obscured: UIEdgeInsets, minimumViewport: UIEdgeInsets, maximumViewport: UIEdgeInsets
    ) {
        guard let webView = slots[tab.id]?.webView else { return }
        if webView.obscuredContentInsets != obscured { webView.obscuredContentInsets = obscured }
        webView.scrollView.followObscuredSides(of: obscured)
        if webView.minimumViewportInset != minimumViewport || webView.maximumViewportInset != maximumViewport {
            webView.setMinimumViewportInset(minimumViewport, maximumViewportInset: maximumViewport)
        }
        if tab.showsPostFrame { tab.postFrame?.surface?.setObscured(obscured) }
    }

    /// Only the top of the obscured insets (the top bar's band, every frame of its motion): the
    /// viewport insets and the scroll view stay as they are.
    public func setObscuredTop(_ top: CGFloat, for tab: Tab) {
        guard let webView = slots[tab.id]?.webView, webView.obscuredContentInsets.top != top else { return }
        webView.obscuredContentInsets.top = top
        if tab.showsPostFrame { tab.postFrame?.surface?.setObscured(webView.obscuredContentInsets) }
    }

    /// Discards every tab that is not on screen.
    public func handleMemoryWarning() {
        warm = nil
        memoryWarnings += 1
        onMemoryWarning?()
        thumbnails.dropMemoryCache()
        favicons.dropMemoryCache()
        // No sessionStorage fetch: it would wake every suspended process at the worst moment.
        for slot in slots.values where slot.container == nil && !slot.isBusy(in: self) {
            discard(slot, fetchingSessionStorage: false)
        }
    }

    /// Runs on `willResignActive` inside a background task, so a kill in the background loses
    /// nothing.
    public func saveAllTabs() async {
        let background = BackgroundWork.begin("Plain.saveTabs")
        defer { background?.end() }
        for slot in slots.values where slot.tab?.isPrivate == false && slot.tab?.isDetached == false {
            slot.pendingSave?.cancel()
            await save(slot, fetchingSessionStorage: true)
        }
        await stateWrites?.value
    }

    func applicationWillResignActive() {
        isAppActive = false
        Task { await saveAllTabs() }
    }

    func applicationDidBecomeActive() {
        isAppActive = true
        // Visible pages whose process died while the app was in the background.
        for slot in slots.values where slot.needsReload && slot.container != nil {
            slot.needsReload = false
            let skipsReload = slot.noCrashReload
            slot.noCrashReload = false
            // After the session cookies are back: the network process may have ended with the page's.
            afterCookies(of: slot) { [weak self, weak slot] lost in
                if let self, let slot, let tab = slot.tab {
                    self.reloadAfterCrash(slot, tab: tab, restoringSessionStorage: lost, skipsReload: skipsReload)
                }
            }
        }
    }

    /// How many times a kept page (`Slot.committed`) was read from its web view, for tests.
    var keptStateReads = 0

    /// For tests and debugging.
    var liveWebViewCount: Int { slots.count }

    // MARK: - Sign-in

    /// Tells the shell until it has told the user once for the site this launch. The site is the
    /// tab's page, also when the request came from one of its frames: that is the site the user is
    /// signing in to.
    func passkeyRequestFailed(in tab: Tab) {
        guard !passkeysEnabled, let site = NavigationRules.siteKey(for: tab.url) else { return }
        let told = tab.isPrivate ? privatePasskeyNoticeSites.contains(site) : passkeyNoticeSites.contains(site)
        guard !told else {
            Signposts.signposter.emitEvent(Signposts.passkeyUnavailable, "already told")
            return
        }
        let shown = host?.tab(tab, couldNotUsePasskeysOn: site) ?? false
        Signposts.signposter.emitEvent(Signposts.passkeyUnavailable, "\(shown ? "told" : "not shown", privacy: .public)")
        guard shown else { return }
        if tab.isPrivate {
            privatePasskeyNoticeSites.insert(site)
        } else {
            passkeyNoticeSites.insert(site)
        }
    }

    // MARK: - Commands from Tab

    func load(_ url: URL, in tab: Tab) {
        userNavigated(in: tab)
        // The user's own load in a tab whose saved file could not be read.
        if let slot = slots[tab.id], slot.savedStateUnreadable { slot.savedStateUserLoad = true }
        performAskedLoad(url, in: tab) { $0.load(URLRequest(url: url)) }
    }

    /// Runs a load Plain was asked for. In a tab with no address it may wait for the saved cookies
    /// or a restore (`Tab.askedURL`). The load is known by its own token, not by what the tab shows
    /// (a warm web view's empty page publishes an address of its own): a later load asked meanwhile
    /// replaces it, and Stop or a discard drops it.
    func performAskedLoad(_ url: URL, in tab: Tab, _ load: @escaping (WKWebView) -> Void) {
        var token: UUID?
        // A tab with no address, or one whose asked load still waits (the address it shows is the
        // warm web view's own).
        if tab.url == nil || tab.askedLoad != nil {
            let id = UUID()
            token = id
            tab.askedLoad = id
            tab.set(\.askedURL, url)
        }
        perform(in: tab) { [weak tab] webView in
            guard let token else {
                if let tab { tab.pool?.slot(for: tab)?.stop.newLoadAsked() }
                return load(webView)
            }
            guard let tab, tab.askedLoad == token else { return }
            tab.askedLoad = nil
            // WebKit publishes the load's address as it starts: it stands for the tab from here, in
            // the same turn.
            tab.pool?.slot(for: tab)?.stop.newLoadAsked()
            load(webView)
            tab.set(\.askedURL, nil)
        }
    }

    /// Stop on a tab whose asked load still waits: it never goes out, and the tab is empty again.
    func dropAskedLoad(in tab: Tab) {
        tab.askedLoad = nil
        tab.set(\.askedURL, nil)
    }

    func reload(_ tab: Tab) {
        guard tab.pool === self else { return }
        if tab.showsPostFrame { return reloadPostFrame(of: tab) }
        // A discarded tab's restore is its reload; a form's result's sends the form, as the user
        // asked, once (`performUserLoad`).
        guard slots[tab.id] != nil || tab.isFormResult || tab.isAwaitingResubmit else {
            // Its saved file, still to be read, may show a form's result: then this Reload is the
            // answer to the restore (`restore`).
            let slot = ensureSlot(for: tab)
            if tab.readsSavedState { slot.reloadAsked = true }
            enforceTiers()
            return
        }
        performUserLoad(in: tab) { [weak self] webView in
            if self?.loadHeldPage(of: tab, in: webView) == true { return true }
            if webView.url == nil, let url = tab.url {
                webView.load(URLRequest(url: url))
            } else {
                webView.reload()
            }
            return true
        }
    }

    /// `Tab.reloadAtTop`: the page's own address loaded again in place, revalidating what WebKit
    /// keeps. A load of the address on screen replaces its history entry and, unlike `reload()`,
    /// restores no scroll position: WebKit's reload puts the page back where its history entry last
    /// kept it, even after the page has come back to its top. An address with a fragment would be a
    /// same-document jump, and a form's result must resend its form: those reload as before. A
    /// discarded tab's restore is its reload.
    func reloadAtTop(_ tab: Tab) {
        if tab.showsPostFrame { return reload(tab) }
        // A tab still being restored may turn out to show a form's result: its Reload is the user's
        // answer to that restore (`performUserLoad`).
        guard tab.pool === self, let slot = slots[tab.id], !slot.isRestoring, !tab.isAwaitingResubmit, !tab.isFormResult else {
            return reload(tab)
        }
        perform(in: tab) { [weak slot] webView in
            slot?.stop.newLoadAsked()
            if let url = webView.url, url.fragment == nil, !url.isFileURL {
                webView.load(URLRequest(url: url, cachePolicy: .reloadRevalidatingCacheData))
            } else {
                webView.reload()
            }
        }
    }

    /// After any restore, so the restored page is the one asked for again.
    func reloadFromOrigin(_ tab: Tab) {
        guard tab.pool === self else { return }
        if tab.showsPostFrame { return reload(tab) }
        performUserLoad(in: tab) { [weak self] webView in
            if self?.loadHeldPage(of: tab, in: webView) == true { return true }
            if webView.url == nil, let url = tab.url {
                webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData))
            } else {
                webView.reloadFromOrigin()
            }
            return true
        }
    }

    /// Runs `work` on the tab's web view, creating and restoring it if the tab was discarded, and
    /// after any pending restore, so a command lands on top of the restored history.
    func perform(in tab: Tab, _ work: @escaping (WKWebView) -> Void) {
        guard tab.pool === self else { return }
        let isNew = slots[tab.id] == nil
        let slot = ensureSlot(for: tab)
        slot.whenRestored(work)
        if isNew { enforceTiers() }
    }

    /// `perform` for a load the user asked for (Reload, Back, Forward, a history pick); `work` says
    /// whether it started one. On a form's result that waits for the user (`Slot.holdsForm`) it is
    /// their OK, given when it runs: by then WebKit's own load of the restored page has been
    /// decided (`Slot.settlesHeldPage`), so the next one is this command's and goes, ending the
    /// hold. A command waiting behind a restore answers it: nothing is asked.
    func performUserLoad(in tab: Tab, _ work: @escaping (WKWebView) -> Bool) {
        guard tab.pool === self else { return }
        let isNew = slots[tab.id] == nil
        let slot = ensureSlot(for: tab)
        slot.userLoadsWaiting += 1
        slot.whenRestored { [weak slot, weak tab] webView in
            slot?.userLoadsWaiting -= 1
            // The user's own load in a tab whose saved file could not be read.
            if slot?.savedStateUnreadable == true { slot?.savedStateUserLoad = true }
            let held = slot?.holdsForm == true
            // Past the deadline with the page's own load still to come, no OK can be given.
            let granted = held && slot?.settlesHeldPage != true
            if granted { slot?.userFormLoads += 1 }
            if work(webView) {
                // Only now: a command that starts nothing leaves a Stop to finish its own way.
                if let slot, slot.stop.isShown {
                    slot.stop.newLoadAsked()
                    if let url = webView.url { tab?.set(\.url, url) }
                }
                if !held || granted { tab?.set(\.isAwaitingResubmit, false) }
            } else if granted, let slot, slot.userFormLoads > 0 {
                // Nothing started (a history pick whose entry is gone): its OK is taken back.
                slot.userFormLoads -= 1
            }
        }
        if isNew { enforceTiers() }
    }

    /// Restored history WebKit could not read leaves the warm web view's empty page, or nothing.
    private static func hasHeldPage(_ webView: WKWebView) -> Bool {
        webView.backForwardList.currentItem.map { NavigationRules.schemeKind(of: $0.url) == .web } ?? false
    }

    /// The user's reload of a held form result that never committed: WebKit's reload has no page to
    /// reload. Its history entry is loaded, which sends the form; with no entry, its address. False
    /// when the tab holds no such page.
    private func loadHeldPage(of tab: Tab, in webView: WKWebView) -> Bool {
        guard slots[tab.id]?.holdsForm == true else { return false }
        if Self.hasHeldPage(webView), webView.url == nil, let item = webView.backForwardList.currentItem {
            webView.go(to: item)
            return true
        }
        if !Self.hasHeldPage(webView), let url = tab.url {
            webView.load(URLRequest(url: url))
            return true
        }
        return false
    }

    func existingWebView(for tab: Tab) -> WKWebView? {
        slots[tab.id]?.webView
    }

    func isAttached(_ tab: Tab) -> Bool {
        slots[tab.id]?.container != nil
    }

    public func isOnScreen(_ tab: Tab) -> Bool {
        isAttached(tab)
    }

    /// Nil: the site follows the default. A private tab's choice lasts for its session only.
    /// Applies to the pages on screen at once, without a reload; returns once they drew it.
    @discardableResult
    func setPageAppearance(_ appearance: PageAppearance?, for tab: Tab, source: String = "menu") async -> Bool {
        guard tab.pool === self, let site = NavigationRules.siteKey(for: tab.url) else { return false }
        return await setPageAppearance(appearance, forSite: site, isPrivate: tab.isPrivate, source: source)
    }

    /// The same for a site named by the caller (an action that may run after the tab moved on).
    @discardableResult
    public func setPageAppearance(_ appearance: PageAppearance?, forSite site: String, isPrivate: Bool, source: String) async -> Bool {
        let store = isPrivate ? privatePageAppearance() : darkPages
        store.setAppearance(appearance, forSite: site)
        Signposts.signposter.emitEvent(
            Signposts.darkPagesToggle, "\(source, privacy: .public) \(appearance?.rawValue ?? "default", privacy: .public)"
        )
        // Private tabs read the regular choices too, so a regular change reaches them as well.
        return await darkPagesChoicesDidChange()
    }

    /// A page reports the choice its script holds. A page kept from before a change (the
    /// back-forward cache, or one that loaded while the change was on its way) gets the current
    /// one. Its colors then change in place, so `document` is marked
    /// (`Slot.appearanceChangedWhileShown`) once its load ends.
    func reconcileDarkPages(appearance: PageAppearance?, isOwn: Bool, document: String?, in tab: Tab) {
        guard let site = NavigationRules.siteKey(for: tab.url), let slot = slots[tab.id] else { return }
        let choices = pageAppearanceChoices(isPrivate: tab.isPrivate)
        let wanted = choices.appearance(for: site)
        guard wanted != appearance || choices.hasOwnChoice(site) != isOwn else { return }
        Task { await applyDarkPagesChoice(to: slot, waiting: false) }
        // Only a change of the appearance itself recolors the page (not one of who chose it).
        if wanted != appearance { slot.appearanceChangedOnReport(document: document) }
    }

    /// The page's address changed without a new document: a page Plain doesn't convert checks
    /// itself again, and so does a lightened one (it may now show a player or a map, which stays as
    /// made).
    func darkPagesAddressChanged(in slot: Slot) {
        guard let tab = slot.tab, tab.darkPages != .converted || tab.pageTheme == .light,
              tab.darkPages != .inactive || !tab.isLoading else { return }
        slot.webView.evaluateJavaScript(DarkPages.recheckSource, in: nil, in: UserScripts.world) { _ in }
    }

    func setContentModeOverride(_ mode: ContentMode?, for tab: Tab) {
        guard let site = NavigationRules.siteKey(for: tab.url) else { return }
        // A choice that matches what the pane would pick anyway is no override: the site follows
        // the pane again (Duo inner vs outer screen).
        let automatic = NavigationRules.contentMode(forPaneSize: paneSize(of: tab), widePanesGetDesktop: widePanesGetDesktop)
        siteChoices(for: tab).contentModes.setContentMode(mode == automatic ? nil : mode, forSite: site)
        reload(tab)
    }

    /// Remembered for the tab's site (100% forgets it). A discarded tab gets it when its page
    /// commits again.
    func setPageZoom(_ zoom: Double, for tab: Tab) {
        guard tab.pool === self else { return }
        if let site = NavigationRules.siteKey(for: tab.url) {
            siteChoices(for: tab).pageZooms.setPageZoom(zoom == PageZoom.actualSize ? nil : zoom, forSite: site)
        }
        tab.set(\.pageZoom, zoom)
        if let webView = slots[tab.id]?.webView, webView.pageZoom != zoom { webView.pageZoom = zoom }
        Signposts.signposter.emitEvent(Signposts.pageZoom, "\(PageZoom.percent(zoom))")
    }

    /// Applied when a main-frame page commits, so the first paint already has it. WebKit's
    /// `pageZoom` outlives navigations; this resets it on a site without a remembered zoom.
    func applyRememberedZoom(to webView: WKWebView, in tab: Tab) {
        let site = NavigationRules.siteKey(for: webView.url)
        let zooms = siteChoices(for: tab).pageZooms
        let zoom = site.flatMap(zooms.pageZoom(forSite:)).map(PageZoom.nearestStep(to:)) ?? PageZoom.actualSize
        if webView.pageZoom != zoom { webView.pageZoom = zoom }
        tab.set(\.pageZoom, zoom)
    }

    /// Only for a tab on screen.
    func beginFind(in tab: Tab) {
        guard let slot = slots[tab.id], slot.container != nil else { return }
        Signposts.signposter.emitEvent(Signposts.findOnPage)
        slot.webView.findInteraction?.presentFindNavigator(showingReplace: false)
    }

    /// Downloads `url` with the tab's cookies, as if the page had served it as an attachment.
    func startDownload(_ url: URL, from tab: Tab) {
        let isPrivate = tab.isPrivate
        let session = downloads.privateSession
        perform(in: tab) { [weak self, weak tab] webView in
            webView.startDownload(using: URLRequest(url: url)) { download in
                self?.downloads.adopt(download, from: tab, isPrivate: isPrivate, privateSession: session, in: self)
            }
        }
    }

    private func paneSize(of tab: Tab) -> CGSize {
        slots[tab.id]?.container?.bounds.size ?? defaultPaneSize
    }

    func restorationState(for tab: Tab) async -> TabRestorationState {
        guard let slot = slots[tab.id] else {
            return tab.restoration
                ?? TabRestorationState(url: tab.url, title: tab.title, interactionState: nil, sessionStorage: nil)
        }
        if let pending = slot.pendingRestore { return pending }
        let session = await fetchSessionStorage(slot.webView)
        return currentState(of: slot, tab: tab, sessionStorage: session)
    }

    /// The tab's state now. Read after any sessionStorage round trip to the WebContent process: by
    /// then its latest scroll position has reached the history item.
    ///
    /// While a main-frame navigation has not committed, this is the page the tab still shows
    /// (`Slot.committed`): `interactionState` then carries the navigation's address as WebKit's
    /// provisional URL, and a restore would load that address (or download that file again) instead
    /// of the page.
    private func currentState(of slot: Slot, tab: Tab, sessionStorage: Data?) -> TabRestorationState {
        if let pending = slot.pendingRestore { return pending }
        // Under a post frame the tab's address is the post's, whatever its web view does.
        let page = slot.hasProvisionalNavigation && !tab.showsPostFrame ? slot.committed : nil
        return TabRestorationState(
            url: page?.url ?? tab.url, title: tab.title,
            interactionState: page?.interactionState ?? slot.webView.interactionState as? Data,
            sessionStorage: sessionStorage ?? slot.lastSessionStorage, isFormResult: tab.isFormResult
        )
    }

    /// Nil after `EngineChoices.webKitReplyTimeout`: a frozen or killed WebContent process may
    /// never answer.
    private func fetchSessionStorage(_ webView: WKWebView) async -> Data? {
        guard webView.url != nil else { return nil }
        return await withWebKitTimeout(fallback: nil) { done in
            webView.fetchData(of: .sessionStorage) { data, _ in done(data) }
        }
    }

    // MARK: - Saving for relaunch

    /// Saves the tab a second after its last main-frame load or detach, so a burst of loads writes
    /// once. `interactionState` is UI-process data: reading it wakes nothing.
    ///
    /// A tab that is never saved (a private tab) has only its kept page read again, for a close or
    /// discard during its next navigation (`currentState`).
    func scheduleSave(_ slot: Slot) {
        guard let tab = slot.tab else { return }
        let saves = tabStates != nil && !tab.isPrivate && !tab.isDetached
        slot.pendingSave?.cancel()
        slot.pendingSave = Task { [weak self, weak slot] in
            try? await Task.sleep(for: EngineChoices.saveDebounce)
            guard !Task.isCancelled, let self, let slot else { return }
            if saves {
                await self.save(slot, fetchingSessionStorage: false)
            } else if !slot.isNavigationProvisional, !slot.webView.isLoading, slot.pendingRestore == nil {
                // Only while nothing loads: a navigation on its way would be in what is read.
                self.keepCommittedState(of: slot)
            }
        }
    }

    private func save(_ slot: Slot, fetchingSessionStorage: Bool) async {
        // A tab whose saved file is still being read must not overwrite it with less.
        guard let tabStates, let tab = slot.tab, slots[tab.id] === slot, !tab.isPrivate, !tab.isDetached, !tab.readsSavedState
        else { return }
        guard !defersSave(of: slot, tab: tab, to: tabStates, fetchingSessionStorage: fetchingSessionStorage) else { return }
        let session = fetchingSessionStorage ? await fetchSessionStorage(slot.webView) : nil
        // Closed or discarded meanwhile: a write now would bring its file back.
        guard slots[tab.id] === slot else { return }
        // A navigation may have started during the sessionStorage round trip.
        guard !defersSave(of: slot, tab: tab, to: tabStates, fetchingSessionStorage: fetchingSessionStorage) else { return }
        if let session { slot.lastSessionStorage = session }
        let state = currentState(of: slot, tab: tab, sessionStorage: session)
        // The page as saved: what a save during its next navigation finds already in the file.
        if slot.pendingRestore == nil {
            keepCommittedState(of: slot, interactionState: state.interactionState)
            slot.committedIsSaved = true
            // A navigation WebKit never reported the end of.
            tab.set(\.uncommittedFrom, nil)
        }
        write(state, for: tab.id, to: tabStates)
    }

    private func write(_ state: TabRestorationState, for id: UUID, to tabStates: TabStateStore) {
        enqueueStateWork {
            guard let data = try? await Self.encode(state) else { return }
            // Lost, the tab reopens with its previous saved history; the next change writes it again.
            do { try await tabStates.write(data, for: id) } catch { WriteFailures.note("tabs.restorationState", error) }
        }
    }

    /// A navigation that has not committed is never saved (`currentState`): the full save runs when
    /// it ends (`navigationLeftProvisional`). The app may be killed before that, so the page the
    /// tab still shows is written now, unless the file already holds it.
    private func defersSave(
        of slot: Slot, tab: Tab, to tabStates: TabStateStore, fetchingSessionStorage: Bool
    ) -> Bool {
        guard slot.hasProvisionalNavigation else { return false }
        // A save with sessionStorage (the app left the screen) is not replaced by one without.
        slot.skippedSaveFetchesSessionStorage = fetchingSessionStorage || slot.skippedSaveFetchesSessionStorage == true
        if slot.committed != nil, !slot.committedIsSaved, slot.pendingRestore == nil {
            slot.committedIsSaved = true
            write(currentState(of: slot, tab: tab, sessionStorage: nil), for: tab.id, to: tabStates)
        }
        return true
    }

    /// The page the tab shows, kept for as long as a navigation away from it is provisional. Read
    /// only while none is.
    private func keepCommittedState(of slot: Slot, interactionState: Data? = nil) {
        // No address: no page (a fresh tab, or its process died). The web view's state stands.
        if interactionState == nil { keptStateReads += 1 }
        slot.shownURL = slot.webView.url
        slot.committed = slot.webView.url.map { ($0, interactionState ?? slot.webView.interactionState as? Data) }
        slot.committedIsSaved = false
    }

    /// `pushState`, `replaceState` or a move within the document changed the address: no navigation
    /// ends, so the save this schedules reads the kept page again, once after the last of a burst
    /// (each read encodes the whole back-forward list on the main thread). Until then the kept page
    /// is the one before the moves.
    func pageMovedWithinDocument(_ slot: Slot) {
        slot.shownURL = slot.webView.url
        scheduleSave(slot)
    }

    func navigationBecameProvisional(_ slot: Slot, _ navigation: WKNavigation?) {
        slot.isNavigationProvisional = true
        slot.provisionalNavigation = navigation
        slot.startedNavigationCount = slot.tab?.navigationCount ?? 0
        // The tab's record keeps the page until the commit (`Tab.savedURL`).
        if let committed = slot.committed, let tab = slot.tab, !tab.showsPostFrame {
            tab.set(\.uncommittedFrom, .some(committed.url))
        }
    }

    /// The main-frame navigation committed, failed, was stopped or became a download: a save that
    /// waited for it runs now, not a second later (the app may have left the screen meanwhile).
    /// `navigation` nil ends whichever is in flight; the end of one that a newer navigation
    /// replaced ends nothing.
    func navigationLeftProvisional(_ slot: Slot, _ navigation: WKNavigation?) {
        if let navigation, let current = slot.provisionalNavigation, current !== navigation { return }
        slot.isNavigationProvisional = false
        slot.provisionalNavigation = nil
        stoppedLoadEnded(slot, navigation)
        keepCommittedState(of: slot)
        slot.tab?.set(\.uncommittedFrom, nil)
        guard let fetchingSessionStorage = slot.skippedSaveFetchesSessionStorage else { return }
        slot.skippedSaveFetchesSessionStorage = nil
        slot.pendingSave?.cancel()
        slot.pendingSave = Task { [weak self, weak slot] in
            guard !Task.isCancelled, let self, let slot else { return }
            await self.save(slot, fetchingSessionStorage: fetchingSessionStorage)
        }
    }

    // MARK: - Slots and tiers

    private func tick() -> UInt64 {
        useClock += 1
        return useClock
    }

    @discardableResult
    private func ensureSlot(for tab: Tab) -> Slot {
        if let slot = slots[tab.id] { return slot }
        let (webView, controller, warmUp) = takeWebView(isPrivate: tab.isPrivate, profile: tab.profileID)
        let slot = Slot(tab: tab, webView: webView, controller: controller, pool: self)
        slot.warmUpNavigation = warmUp
        slot.showGround()
        slot.lastUse = tick()
        slots[tab.id] = slot
        tab.set(\.tier, .live)
        adoptSavedPostFrame(for: tab)
        if tab.showsPostFrame, tab.postFrame?.coversPage == true, let state = tab.restoration {
            // Post View over the page its link was tapped on: that page comes back under it, so
            // Back still finds it after the web view was discarded.
            tab.restoration = nil
            restore(state, into: slot, readingSavedFile: tab.readsSavedState ? tabStates : nil)
        } else if tab.showsPostFrame {
            // The frame is the tab's page: nothing of an earlier page comes back under it.
            tab.restoration = nil
            tab.readsSavedState = false
        } else if let state = tab.restoration {
            tab.restoration = nil
            restore(state, into: slot, readingSavedFile: tab.readsSavedState ? tabStates : nil)
        } else if let keeper = cookieKeeper(isPrivate: tab.isPrivate, profile: tab.profileID), keeper.isHolding {
            holdForCookies(slot, keeper: keeper)
        }
        return slot
    }

    /// Nil for private tabs.
    func cookieKeeper(isPrivate: Bool, profile: ProfileID) -> SessionCookieKeeper? {
        guard !isPrivate else { return nil }
        return sessionCookies(websiteDataStore(isPrivate: false, profile: profile))
    }

    /// A new tab's loads wait until the store's saved session cookies are back: its first page must
    /// go out signed in.
    private func holdForCookies(_ slot: Slot, keeper: SessionCookieKeeper) {
        guard let ready = keeper.ready else { return }
        slot.waitsForCookies = true
        Task { [weak slot] in
            await ready.value
            guard let slot, slot.waitsForCookies else { return }
            slot.waitsForCookies = false
            slot.runPendingAfterRestore()
        }
    }

    /// Runs `work` once the store of `slot`'s tab has its cookies back: at once when no check is
    /// under way. `lost`: the last check found the network process ended (its sessionStorage went
    /// with it).
    private func afterCookies(of slot: Slot, _ work: @escaping (_ lost: Bool) -> Void) {
        guard let tab = slot.tab, let keeper = cookieKeeper(isPrivate: tab.isPrivate, profile: tab.profileID) else {
            return work(false)
        }
        guard let ready = keeper.ready else { return work(keeper.lastCheckFoundLoss) }
        Task { [weak keeper] in
            await ready.value
            work(keeper?.lastCheckFoundLoss ?? false)
        }
    }

    /// Brings a discarded tab back: sessionStorage first (it must be in place before the page
    /// loads), then `interactionState`, which loads the current history item. With
    /// `readingSavedFile`, the state comes from the tab's file, read off the main thread first;
    /// `fallback` (the address) stands in until then and when there is no file.
    private func restore(_ fallback: TabRestorationState, into slot: Slot, readingSavedFile file: TabStateStore? = nil) {
        let signposter = Signposts.signposter
        slot.restoreInterval = signposter.beginInterval(Signposts.tabRestore, id: signposter.makeSignpostID())
        slot.pendingRestore = fallback
        slot.lastSessionStorage = fallback.sessionStorage
        let webView = slot.webView
        let id = slot.tab?.id
        Task { [weak self, weak slot] in
            var state = fallback
            if let file, let id {
                // A close that just wrote this tab's latest state (Reopen right after) lands first.
                await self?.stateWrites?.value
                let read = await Self.readSavedState(id, from: file)
                if case .found(let saved) = read { state = saved }
                guard let slot, slot.pendingRestore != nil else { return }
                slot.pendingRestore = state
                slot.lastSessionStorage = state.sessionStorage
                if case .unreadable = read {
                    // The file is there but could not be read (an I/O error): it still holds the
                    // tab's history. The tab shows its address, and saves stay off
                    // (`readsSavedState`) so nothing overwrites the file, until the user goes to
                    // another page (`savedStateNavigationCommitted`) or a later restore reads it.
                    slot.savedStateUnreadable = true
                } else {
                    slot.tab?.readsSavedState = false
                }
                if state.isFormResult { slot.tab?.isFormResult = true }
            }
            if let session = state.sessionStorage {
                await withWebKitTimeout(fallback: ()) { done in webView.restoreData(session) { _ in done(()) } }
            }
            // The page goes out with the store's session cookies (a login), not before they are back.
            if let tab = slot?.tab, let ready = self?.cookieKeeper(isPrivate: tab.isPrivate, profile: tab.profileID)?.ready {
                await ready.value
            }
            // A page that was the result of a form would be sent again: only the shell's explicit
            // yes does that. A Reload, Back or Forward of the user's waiting behind the restore is
            // their answer, and the page loads by it (`performUserLoad`): history comes back
            // without loading.
            var resubmit = !state.isFormResult
            // Kept on the slot until it runs below: a discard meanwhile must keep the slot for it.
            let reloadAsked = slot?.reloadAsked == true
            if state.isFormResult, !reloadAsked, let self, let slot, slot.userLoadsWaiting == 0, let tab = slot.tab, let host = self.host {
                resubmit = await Signposts.prompt("resubmit") { await host.pool(self, shouldResubmitFormIn: tab) }
            }
            if state.isFormResult, reloadAsked || (slot?.userLoadsWaiting ?? 0) > 0 { resubmit = false }
            if !resubmit, state.interactionState != nil {
                // The page's process first: with none, WebKit keeps the page's load and makes it
                // whenever the process starts, where nothing can tell it from a load the user asks
                // for later.
                await withWebKitTimeout(fallback: (), timeout: self?.heldPageSettleTimeout ?? EngineChoices.heldPageSettleTimeout) { done in
                    webView.evaluateJavaScript("0") { _, _ in done(()) }
                }
            }
            guard let slot, slot.pendingRestore != nil else { return }
            Self.apply(state, to: webView, slot: slot, resubmit: resubmit)
            if slot.settlesHeldPage { self?.expireSettling(slot) }
            // The Reload given before the saved form result was read: it sends it, once.
            slot.reloadAsked = false
            if state.isFormResult, reloadAsked, let tab = slot.tab { self?.reload(tab) }
            // The restored page is not a new visit: history already has it.
            slot.markCurrentItemVisited()
            slot.pendingRestore = nil
            slot.runPendingAfterRestore()
        }
    }

    private static func apply(_ state: TabRestorationState, to webView: WKWebView, slot: Slot, resubmit: Bool) {
        // The warm web view's empty warm-up page may still be loading: if it commits after the
        // restore, the tab shows a blank page over its restored history. Stop it first.
        if webView.isLoading { webView.stopLoading() }
        // The user's Send (or a page that sends no form) ends a wait left from before a discard.
        if resubmit {
            slot.endFormHold()
            slot.tab?.set(\.isAwaitingResubmit, false)
        }
        if let interaction = state.interactionState {
            if !resubmit {
                // History and URL come back; the form is not sent until the user asks. The page's
                // load that history starts is held (`TabWebViewHandler`); the user's commands wait
                // until it has been (`settlesHeldPage`).
                slot.holdsForm = true
                slot.userFormLoads = 0
                slot.tab?.set(\.isAwaitingResubmit, true)
                webView.interactionState = interaction
                // History WebKit could not read is dropped without a word, and loads nothing.
                slot.settlesHeldPage = Self.hasHeldPage(webView)
                slot.endRestoreInterval()
                return
            }
            webView.interactionState = interaction
        }
        // `interactionState` that fails to decode is dropped without an error: load the URL. The
        // warm web view's empty page leaves an address of its own (`about:blank`), so what counts
        // is whether history now holds a web page.
        if !Self.hasHeldPage(webView) {
            if let url = state.url {
                webView.load(URLRequest(url: url))
            } else {
                slot.endRestoreInterval()
            }
        }
    }

    /// Attached tabs are live; of the rest, the most recently used keep their web view up to
    /// `EngineChoices.maxWebViews` in all, and the others are discarded. Busy tabs are always kept.
    func enforceTiers() {
        var kept = 0
        var hidden: [Slot] = []
        for slot in slots.values {
            if slot.container != nil {
                kept += 1
                slot.tab?.set(\.tier, .live)
            } else {
                hidden.append(slot)
            }
        }
        hidden.sort { $0.lastUse > $1.lastUse }
        for slot in hidden {
            if kept < EngineChoices.maxWebViews || slot.isBusy(in: self) {
                kept += 1
                slot.tab?.set(\.tier, .suspended)
            } else {
                discard(slot, fetchingSessionStorage: true)
            }
        }
    }

    /// Saves the tab's history, scroll and sessionStorage, then releases its web view. The state
    /// read is asynchronous; attaching the tab meanwhile cancels the discard.
    private func discard(_ slot: Slot, fetchingSessionStorage: Bool) {
        // Commands the user gave wait in the slot (behind a restore or a held page): kept for them.
        guard !slot.isDiscarding, slot.container == nil, !slot.keepsUserCommand, let tab = slot.tab else { return }
        slot.isDiscarding = true
        slot.pendingSave?.cancel()
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.tabDiscard, id: signposter.makeSignpostID())
        let webView = slot.webView
        let finish: (Data?) -> Void = { [weak self, weak slot, weak tab] session in
            defer { signposter.endInterval(Signposts.tabDiscard, interval) }
            guard let self, let slot, let tab, slot.isDiscarding, self.slots[tab.id] === slot else { return }
            // It may have started playing or downloading meanwhile, or the user given it a command.
            guard !slot.isBusy(in: self), !slot.keepsUserCommand else {
                slot.isDiscarding = false
                return
            }
            // A restore still in flight has not applied its state yet: `currentState` keeps that
            // state, not the empty web view's.
            let state = self.currentState(of: slot, tab: tab, sessionStorage: session)
            // A navigation in flight ends with the web view: the tab is on the page it showed.
            if tab.uncommittedFrom != nil {
                tab.set(\.url, state.url)
                tab.set(\.uncommittedFrom, nil)
            }
            self.slots[tab.id] = nil
            self.tearDown(slot)
            // A load still waiting went with the web view.
            self.dropAskedLoad(in: tab)
            tab.restoration = state
            tab.set(\.tier, .discarded)
            tab.set(\.isLoading, false)
            tab.setProgress(0)
            if let tabStates = self.tabStates, !tab.isPrivate, !tab.readsSavedState {
                self.write(state, for: tab.id, to: tabStates)
            }
        }
        if !fetchingSessionStorage || slot.pendingRestore != nil || webView.url == nil {
            finish(nil)
        } else {
            Task { [weak slot] in
                let session = await fetchSessionStorage(webView)
                // Ask again right before releasing: playback may have started since the detach.
                await slot?.refreshMediaPlayback()
                finish(session)
            }
        }
    }

    /// Tests: every state file write queued so far has run.
    func stateWritesSettled() async {
        await stateWrites?.value
    }

    private func enqueueStateWork(_ work: @escaping @Sendable () async -> Void) {
        let previous = stateWrites
        stateWrites = Task {
            await previous?.value
            await work()
        }
    }

    @concurrent
    private nonisolated static func encode(_ state: TabRestorationState) async throws -> Data {
        try state.encoded()
    }

    /// A saved tab's file, as read: its state, no file (or one that does not decode: nothing in it
    /// to keep), or a file that is there but could not be read.
    enum SavedStateRead {
        case found(TabRestorationState)
        case none
        case unreadable
    }

    @concurrent
    nonisolated static func readSavedState(_ id: UUID, from store: TabStateStore) async -> SavedStateRead {
        let data: Data?
        do { data = try await store.read(for: id) } catch { return .unreadable }
        guard let data, let state = try? TabRestorationState(encoded: data) else { return .none }
        return .found(state)
    }

    /// A main-frame navigation is being decided in a tab whose saved file could not be read: one
    /// the user asked for gives the file way when it commits. A reload, a redirect or a page's own
    /// script does not: the page the user sees is still the one that stood in for the file.
    func savedStateNavigationDecided(_ slot: Slot, _ action: WKNavigationAction) {
        guard slot.savedStateUnreadable, let tab = slot.tab else { return }
        let userLoad = slot.savedStateUserLoad
        slot.savedStateUserLoad = false
        guard action.navigationType != .reload else { return }
        let tapped = (action.navigationType == .linkActivated || action.navigationType == .formSubmitted)
            && isTapped(tab, isLinkActivation: true)
        if userLoad || tapped { slot.savedStateGivesWay = true }
    }

    /// After a navigation the user asked for, the page is the tab's now, so its saves start again.
    func savedStateNavigationCommitted(_ slot: Slot) {
        guard slot.savedStateUnreadable, slot.savedStateGivesWay, let tab = slot.tab else { return }
        slot.savedStateUnreadable = false
        slot.savedStateGivesWay = false
        tab.readsSavedState = false
    }

    /// The persistent stores, or for a private tab in-memory ones for this private session (reading
    /// falls back to the persistent choices).
    func siteChoices(for tab: Tab) -> SiteChoices {
        guard tab.isPrivate else {
            return SiteChoices(contentModes: contentModes, pageZooms: pageZooms, permissions: permissionStore, popups: popupStore)
        }
        if let privateSiteChoices { return privateSiteChoices }
        let choices = SiteChoices(
            contentModes: LayeredContentModeStore(base: contentModes),
            pageZooms: LayeredPageZoomStore(base: pageZooms),
            permissions: InMemorySitePermissionStore(),
            popups: LayeredPopupStore(base: popupStore)
        )
        privateSiteChoices = choices
        return choices
    }

    /// Reads the regular choices and keeps its own changes for the private session.
    private func privatePageAppearance() -> any PageAppearanceStore {
        if let privatePageAppearanceStore { return privatePageAppearanceStore }
        let store = LayeredPageAppearanceStore(base: darkPages)
        privatePageAppearanceStore = store
        return store
    }

    private func privateStore() -> WKWebsiteDataStore {
        if let privateDataStore { return privateDataStore }
        let store = WKWebsiteDataStore.nonPersistent()
        DemoProxy.apply(to: store)
        privateDataStore = store
        return store
    }

    /// The private session's, Personal's (`dataStore`) or the profile's own.
    func websiteDataStore(isPrivate: Bool, profile: ProfileID) -> WKWebsiteDataStore {
        if isPrivate { return privateStore() }
        if profile == Profile.defaultID { return dataStore }
        if let store = profileStores[profile] { return store }
        let store = profileStore(profile)
        profileStores[profile] = store
        return store
    }

    public func websiteDataStore(for tab: Tab) -> WKWebsiteDataStore {
        websiteDataStore(isPrivate: tab.isPrivate, profile: tab.profileID)
    }

    /// Points a configuration copied from the base (Personal's store) at another store when the web
    /// view is private or another profile's.
    private func useStore(of isPrivate: Bool, profile: ProfileID, in configuration: WKWebViewConfiguration) {
        guard isPrivate || profile != Profile.defaultID else { return }
        configuration.websiteDataStore = websiteDataStore(isPrivate: isPrivate, profile: profile)
    }

    /// A deleted profile's store is let go; the caller closed its tabs first and then removes the
    /// store's data (`AppWebsiteData.removeProfileData`).
    public func forgetProfile(_ profile: ProfileID) {
        profileStores[profile] = nil
        favicons.forget(profile: profile)
    }

    private func tearDown(_ slot: Slot) {
        let tab = slot.tab
        // WebKit must get its answer before the web view goes.
        endAppLinkWindow(slot)
        slot.pendingSave?.cancel()
        slot.stop.newLoadAsked()
        cancelSwitch(slot)
        forgetPlace(of: slot)
        slot.invalidate()
        let webView = slot.webView
        slot.holdsKeysHidden = false
        webView.isHidden = false
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
        contentRules?.release(slot.controller)
        autoFillDidDiscard(slot)
        slot.controller.removeAllUserScripts()
        slot.controller.removeAllScriptMessageHandlers()
        // No web view, no media: a restored page starts silent.
        tab?.resetMediaState()
    }

    // MARK: - Site Settings' permissions

    /// Answers are read when a page commits, so the page sheet's Site Settings lists them at once
    /// (a menu is built without waiting).
    private func answersKey(for tab: Tab) -> String? {
        guard let url = tab.url, let site = Self.site(of: url) else { return nil }
        return Self.answersKey(site, isPrivate: tab.isPrivate)
    }

    private static func answersKey(_ site: String, isPrivate: Bool) -> String {
        (isPrivate ? privateAnswersPrefix : "") + site
    }

    private static let privateAnswersPrefix = "private "

    /// Nothing for a permission never asked.
    public func rememberedPermissions(for tab: Tab) -> [SitePermission: Bool] {
        answersKey(for: tab).flatMap { siteAnswers[$0] } ?? [:]
    }

    public func permissionsAskedWhileOff(for tab: Tab) -> Set<SitePermission> {
        answersKey(for: tab).flatMap { askedWhileOff[$0] } ?? []
    }

    private func noteAskedWhileOff(_ features: [SystemFeature], site: String, isPrivate: Bool) {
        let permissions = SitePermission.allCases.filter { permission in
            permission.systemFeature.map { features.contains($0) } == true
        }
        askedWhileOff[Self.answersKey(site, isPrivate: isPrivate), default: []].formUnion(permissions)
    }

    /// The site `url` committed in `tab`: reads its answers off the main thread.
    func loadRememberedPermissions(for tab: Tab, url: URL?) {
        guard let url, let site = Self.site(of: url) else { return }
        let key = Self.answersKey(site, isPrivate: tab.isPrivate)
        let store = siteChoices(for: tab).permissions
        let generation = privateSessionGeneration
        let cleared = siteSettingsGeneration
        Task { [weak self] in
            let answers = await store.answers(forSite: site)
            guard let self, !tab.isPrivate || generation == privateSessionGeneration,
                  cleared == siteSettingsGeneration else { return }
            siteAnswers[key] = answers
        }
    }

    /// A permission taken back applies from the next page on (`Tab.reload()` by the caller).
    public func setPermission(_ permission: SitePermission, allowed: Bool, for tab: Tab) {
        guard let url = tab.url, let site = Self.site(of: url) else { return }
        siteAnswers[Self.answersKey(site, isPrivate: tab.isPrivate), default: [:]][permission] = allowed
        let store = siteChoices(for: tab).permissions
        let mark = store.clearMark()
        Task { await store.setAllowed(allowed, [permission], forSite: site, ifNotClearedSince: mark) }
    }

    // MARK: - Switched-off features

    private func startSystemAccess() {
        guard !systemAccessStarted else { return }
        systemAccessStarted = true
        systemAccess.onChange = { [weak self] changed in self?.systemAccessDidChange(changed) }
        systemAccess.onReconnect = { [weak self] in
            guard let self else { return }
            host?.poolDidReconnect(self)
        }
        systemAccess.start()
    }

    /// Pages are watched for requests of exactly the features that are off now, and the shell
    /// updates what it says.
    private func systemAccessDidChange(_ changed: Set<SystemFeature>) {
        let watched = AccessRequestWatch.watched(by: systemAccess)
        let wasWatching = !accessWatch.isEmpty
        accessWatch = watched
        if watched.isEmpty == wasWatching {
            var controllers = slots.values.map(\.controller)
            if let warm { controllers.append(warm.controller) }
            // WebKit removes user scripts only all at once: keep every other script and swap ours.
            for controller in controllers {
                let others = controller.userScripts.filter { !AccessRequestWatch.isWatchScript($0) }
                controller.removeAllUserScripts()
                others.forEach(controller.addUserScript)
                if !watched.isEmpty { controller.addUserScript(AccessRequestWatch.script) }
            }
            for slot in slots.values {
                slot.setWatchesAccess(!watched.isEmpty)
                // A user script runs from the next document on: the pages already open, and their
                // iframes, are watched from now (the script leaves what it already wrapped alone).
                if !watched.isEmpty {
                    slot.webView.evaluateJavaScript(AccessRequestWatch.source, in: nil, in: .page) { _ in }
                    for frame in slot.subframes {
                        slot.webView.evaluateJavaScript(AccessRequestWatch.source, in: frame, in: .page) { _ in }
                    }
                }
            }
        }
        host?.pool(self, systemAccessDidChange: changed)
    }

    /// WebKit has already denied the request; the shell says why. Only the tab on screen is heard,
    /// as only it may ask.
    func pageAskedForSwitchedOff(_ features: [SystemFeature], in tab: Tab) {
        let blocked = features.filter { systemAccess.access($0).isBlocked }
        guard !blocked.isEmpty, isAttached(tab), let host, let url = tab.url, let site = Self.site(of: url) else { return }
        noteAskedWhileOff(blocked, site: site, isPrivate: tab.isPrivate)
        host.tab(tab, wasDenied: blocked, forSite: site)
    }

    /// `https://example.com`, with the port only when it isn't the scheme's default, as
    /// `TabWebViewHandler.site(of:)` names a security origin.
    static func site(of url: URL) -> String? {
        guard let scheme = url.scheme, let host = url.host(), !host.isEmpty else { return nil }
        return url.port.map { "\(scheme)://\(host):\($0)" } ?? "\(scheme)://\(host)"
    }

    // MARK: - Events from the tab handler

    func slot(for tab: Tab) -> Slot? {
        slots[tab.id]
    }

    func tabsWithWebViews() -> [Tab] {
        slots.values.compactMap(\.tab)
    }

    func attachedSlots() -> [Slot] {
        slots.values.filter { $0.container != nil }
    }

    /// `createWebViewWith`: a popup, `window.open` or `target=_blank`. The new web view must use
    /// the configuration WebKit passes in, or `window.opener` breaks. It gets its own controller.
    /// - Parameter byLinkTap: a link the person tapped asked for the new window (`target=_blank`),
    ///   not a script's `window.open`.
    func openChild(configuration: WKWebViewConfiguration, from opener: Tab, byLinkTap: Bool = false) -> WKWebView? {
        // Plain's own open of a held-back pop-up passes the page's rate limit (one child, by its
        // gate).
        let gate = mayOpenChild(from: opener)
        guard let host, gate.allowed, gate.replaying || popupLimiter.allow(opener.id, at: popupClock()) else { return nil }
        let controller = makeController(isPrivate: opener.isPrivate)
        configuration.userContentController = controller
        let webView = makeWebView(configuration: configuration, controller: controller, isPrivate: opener.isPrivate)
        // WebKit's configuration carries the opener's data store: a private opener's child is
        // private.
        let child = Tab(
            id: UUID(), openerID: opener.id, isPrivate: opener.isPrivate, profileID: opener.profileID, pool: self, restoring: nil
        )
        let slot = Slot(tab: child, webView: webView, controller: controller, pool: self)
        slot.showGround()
        // A window a script opened is its opener's to write into, with or without an address: the
        // page may never come, and what is written must show.
        if !byLinkTap {
            slot.ground?.watchForWriting { [weak webView] in await Self.isWrittenInto { webView } }
        }
        slot.popups.openedByItself = gate.byItself || (self.slot(for: opener)?.popups.openedByItself ?? false)
        slot.lastUse = tick()
        slots[child.id] = slot
        child.tier = .live
        let ticket = gate.replaying ? gate.ticket : host.popupPaneTicket(for: opener)
        childByLinkTap = byLinkTap ? child.id : nil
        host.pool(self, didOpen: child, from: opener, ticket: ticket)
        childByLinkTap = nil
        enforceTiers()
        return webView
    }

    /// `window.close()`: only a tab a page opened may close itself.
    func childRequestsClose(_ tab: Tab) {
        guard tab.openerID != nil else { return }
        host?.pool(self, tabRequestsClose: tab)
    }

    /// A tab a page opened only for a file it sent (a Wallet pass): it never showed a page and
    /// loads nothing now, so it closes as by `window.close()`.
    func closeIfBlankPopup(_ tab: Tab) {
        guard tab.openerID != nil, let webView = slot(for: tab)?.webView,
              webView.backForwardList.currentItem == nil, !webView.isLoading
        else { return }
        host?.pool(self, tabRequestsClose: tab)
    }

    /// Only for the tab on screen, and at most `dialogLimit` per window.
    func mayShowDialog(for tab: Tab) -> Bool {
        isAttached(tab) && dialogLimiter.allow(tab.id)
    }

    /// The site's remembered choice, otherwise the pane's size.
    func contentMode(for url: URL, in tab: Tab) -> ContentMode {
        if let site = NavigationRules.siteKey(for: url),
           let mode = siteChoices(for: tab).contentModes.contentMode(forSite: site) {
            return mode
        }
        return NavigationRules.contentMode(forPaneSize: paneSize(of: tab), widePanesGetDesktop: widePanesGetDesktop)
    }

    func userAgent(for mode: ContentMode) -> String? { mode == .desktop ? EngineChoices.desktopUserAgent : nil }

    /// A page WebKit kept still has the user agent of the page it was left for: WebKit tells a page
    /// only of a change, and only the one on screen.
    func userAgentReturns(_ slot: Slot, _ navigation: WKNavigation?) {
        guard slot.hasUsedDesktopAgent, slot.contentMode.pendingIsBackForward, let tab = slot.tab,
              !slot.hasNewerNavigation(than: navigation) else { return }
        slot.webView.customUserAgent = userAgent(for: tab.contentMode == .desktop ? .mobile : .desktop)
        slot.webView.customUserAgent = userAgent(for: tab.contentMode)
    }

    /// `navigation` ended without a page. Another load may have set its own settings already.
    func settingsLoadEnded(_ slot: Slot, _ navigation: WKNavigation?) {
        if slot.hasSettings(of: navigation) { restorePageSettings(of: slot) }
    }

    /// A load that ends without a page leaves the web view's settings as they were for the page on
    /// screen. They are set before the load's request, which needs them.
    func restorePageSettings(of slot: Slot) {
        slot.settingsLoad = nil
        guard let tab = slot.tab, let page = slot.shownURL else { return }
        slot.webView.customUserAgent = userAgent(for: tab.contentMode)
        contentRules?.apply(to: slot.controller, forMainFrameURL: page, isPrivate: tab.isPrivate)
    }

    func applyContentRules(_ slot: Slot, mainFrameURL: URL, isPrivate: Bool) {
        contentRules?.apply(to: slot.controller, forMainFrameURL: mainFrameURL, isPrivate: isPrivate)
        // Before the page's own navigation starts: its documents begin after this.
        slot.mainFrameDecidedAt = Date()
    }

    /// A WebContent process ended. iOS kills suspended ones under memory pressure all the time;
    /// those are not crashes. A hidden tab becomes discarded and restores in place on attach. A
    /// visible tab reloads now, or when the app is active again; only those reloads count toward
    /// the crash-loop limit. A visible form result does not reload (that would send the form
    /// again): it waits for the user's reload (`isAwaitingResubmit`), and one the user starts
    /// before the crash's own comes is theirs.
    func webContentProcessDidTerminate(_ tab: Tab) {
        if let slot = slot(for: tab) { popupsProcessEnded(slot) }
        Signposts.signposter.emitEvent(Signposts.tabCrash)
        guard let slot = slots[tab.id] else { return }
        slot.documentIsGone()
        // A form's result never reloads on its own, shown or kept hidden (busy): it waits for the
        // user's reload.
        if !tab.showsPostFrame, tab.isFormResult || tab.isAwaitingResubmit || slot.holdsForm {
            slot.holdsForm = true
            slot.userFormLoads = 0
            tab.set(\.isAwaitingResubmit, true)
        }
        // This crash's own reload, whenever it comes, must not send the form: not even after the
        // user's reload has ended the hold.
        let skipsReload = slot.holdsForm
        // The held page's own load, if it was still to come, died with the process: the commands
        // that waited for it run, and a hidden tab with one just started is not discarded under it.
        let hadCommands = slot.keepsUserCommand
        heldPageSettled(slot)
        if slot.container == nil {
            // If it is kept anyway (still busy), it reloads when shown. A dead process plays nothing.
            slot.needsReload = true
            slot.noCrashReload = skipsReload
            slot.media = .idle
            slot.isDiscarding = false
            if !hadCommands { discard(slot, fetchingSessionStorage: false) }
            return
        }
        if isAppActive {
            // The network process may have ended with it (its session cookies and sessionStorage):
            // check, and reload once they are back.
            cookieKeeper(isPrivate: tab.isPrivate, profile: tab.profileID)?.check()
            afterCookies(of: slot) { [weak self, weak slot] lost in
                if let self, let slot { self.reloadAfterCrash(slot, tab: tab, restoringSessionStorage: lost, skipsReload: skipsReload) }
            }
        } else {
            slot.needsReload = true
            slot.noCrashReload = skipsReload
        }
    }

    /// The restored page's load has been decided (held, committed, or its process ended): the
    /// user's commands that waited for it run, and may send a form again.
    func heldPageSettled(_ slot: Slot) {
        guard slot.settlesHeldPage else { return }
        slot.settlesHeldPage = false
        slot.settleExpired = false
        slot.runPendingAfterRestore()
    }

    /// A held page's load not decided by the deadline (a process that never answers): the user's
    /// commands run, but none may send a form until a page commits or the process ends, since no
    /// held load can be told from theirs from then on.
    private func expireSettling(_ slot: Slot) {
        let timeout = heldPageSettleTimeout
        Task { [weak slot] in
            try? await Task.sleep(for: timeout)
            guard let slot, slot.settlesHeldPage, !slot.settleExpired else { return }
            slot.settleExpired = true
            slot.runPendingAfterRestore()
        }
    }

    /// `restoringSessionStorage`: the network process ended too, and the page's sessionStorage with
    /// it; the last one saved goes back first.
    private func reloadAfterCrash(_ slot: Slot, tab: Tab, restoringSessionStorage: Bool = false, skipsReload: Bool) {
        // A form's result: no reload, it waits for the user's. Its sessionStorage comes back for
        // that reload, unless the user reloaded already.
        if skipsReload {
            if restoringSessionStorage, tab.isAwaitingResubmit, let session = slot.lastSessionStorage {
                slot.webView.restoreData(session) { _ in }
            }
            return
        }
        // Under a post frame there is no page to bring back.
        guard !tab.showsPostFrame else { return }
        guard crashLimiter.allow(tab.id) else {
            host?.pool(self, tabKeepsCrashing: tab)
            return
        }
        if restoringSessionStorage, let session = slot.lastSessionStorage {
            let webView = slot.webView
            callWithWebKitTimeout(fallback: (), { done in webView.restoreData(session) { _ in done(()) } }) { [weak self, weak slot] in
                guard let self, let slot, slot.tab === tab else { return }
                self.reloadPage(of: slot, tab: tab)
            }
            return
        }
        reloadPage(of: slot, tab: tab)
    }

    private func reloadPage(of slot: Slot, tab: Tab) {
        if slot.webView.backForwardList.currentItem == nil, let url = tab.url, NavigationRules.schemeKind(of: url) == .web {
            // The process died before the tab's first page began: the web view may still name its
            // address, but its reload has no page to reload and does nothing. A form on its way is
            // not sent again, and its address alone would replace it: it waits for the user, also
            // once the tab was discarded or saved meanwhile (`isFormResult`).
            if slot.pendingNavigationIsFormSubmission {
                slot.holdsForm = true
                tab.isFormResult = true
                tab.set(\.isAwaitingResubmit, true)
            } else {
                slot.webView.load(URLRequest(url: url))
            }
        } else if slot.webView.url != nil {
            slot.webView.reload()
        } else if let url = tab.url {
            slot.webView.load(URLRequest(url: url))
        }
    }

    /// Asks once per site and permission, then answers from `permissionStore`. A request that comes
    /// while the site has a question open waits for its end and asks only for what is open then.
    /// Only the tab on screen can ask; background requests are denied without being remembered.
    func decide(_ permissions: [SitePermission], site: String, for tab: Tab) async -> Bool {
        let session = privateSessionGeneration
        // A private ask belongs to its private session: a later session never shares it.
        let key = Self.answersKey(site, isPrivate: tab.isPrivate) + (tab.isPrivate ? " \(session)" : "")
        let unanswered = unansweredPermissionAsks[key]
        // Each round reads everything again after a wait. A private request whose session ended is
        // refused.
        while !tab.isPrivate || session == privateSessionGeneration {
            // Off for Plain in iOS: no question of Plain's could help. WebKit usually refuses these
            // before asking (a simulator's stand-in cameras skip that check). Nothing is remembered,
            // and the shell says why.
            let blocked = permissions.compactMap(\.systemFeature).filter { systemAccess.access($0).isBlocked }
            if !blocked.isEmpty {
                noteAskedWhileOff(blocked, site: site, isPrivate: tab.isPrivate)
                if isAttached(tab), let host { host.tab(tab, wasDenied: blocked, forSite: site) }
                return false
            }
            // A private tab's answers last for its private session and never reach disk.
            let store = siteChoices(for: tab).permissions
            let cleared = siteSettingsGeneration
            let ended = endedPermissionAsks
            var answers: [SitePermission: Bool] = [:]
            for permission in permissions {
                answers[permission] = await store.isAllowed(permission, forSite: site)
            }
            // Clear History and Data, the end of a question or of the private session came while the
            // answers were read: they may be old ones.
            guard cleared == siteSettingsGeneration, ended == endedPermissionAsks,
                  !tab.isPrivate || session == privateSessionGeneration else { continue }
            if answers.values.contains(false) { return false }
            let unknown = permissions.filter { answers[$0] == nil }
            guard !unknown.isEmpty else { return true }
            // The site's question ended unanswered meanwhile: another one would open at once.
            guard unanswered == unansweredPermissionAsks[key] else { return false }
            guard isAttached(tab), let host else { return false }
            if let pending = pendingPermissionAsks[key] {
                // A No holds also when it could not be stored.
                let refused = await pending.value.refused
                if permissions.contains(where: refused.contains) { return false }
                continue
            }
            let ask = askPermission(unknown, site: site, for: tab, key: key, store: store, host: host)
            pendingPermissionAsks[key] = ask
            let allowed = await ask.value.allowed
            return allowed && (!tab.isPrivate || session == privateSessionGeneration)
        }
        return false
    }

    private struct PermissionAnswer {
        var allowed: Bool
        /// What a No that counts from now on was given to.
        var refused: [SitePermission] = []
    }

    /// Shows the prompt, remembers its answer and ends the question `key`.
    private func askPermission(
        _ permissions: [SitePermission], site: String, for tab: Tab, key: String,
        store: any SitePermissionStore, host: any EngineHost
    ) -> Task<PermissionAnswer, Never> {
        // Read as the prompt goes up, before any wait: a clear that deletes the stored answers
        // while it shows leaves the answer unremembered; the page still gets it this once. The
        // store's mark is checked inside its write, so a delete that lands before the pool hears of
        // the clear drops it too.
        let askedAt = siteSettingsGeneration
        let session = privateSessionGeneration
        let mark = store.clearMark()
        return Task { [weak self] in
            defer {
                self?.pendingPermissionAsks[key] = nil
                self?.endedPermissionAsks += 1
            }
            let answer = await Signposts.prompt("permission") {
                await host.tab(tab, allow: permissions, forSite: site)
            }
            guard let allowed = answer else {
                // Nobody answered: a No for this once, and nothing is remembered.
                if let self, !tab.isPrivate || session == privateSessionGeneration {
                    unansweredPermissionAsks[key, default: 0] += 1
                }
                return PermissionAnswer(allowed: false)
            }
            guard let self else { return PermissionAnswer(allowed: allowed) }
            guard !tab.isPrivate || session == privateSessionGeneration else { return PermissionAnswer(allowed: false) }
            guard askedAt == siteSettingsGeneration else { return PermissionAnswer(allowed: allowed) }
            await store.setAllowed(allowed, permissions, forSite: site, ifNotClearedSince: mark)
            guard !tab.isPrivate || session == privateSessionGeneration else { return PermissionAnswer(allowed: false) }
            // A clear that came while it was written takes this answer too.
            guard askedAt == siteSettingsGeneration, store.clearMark() == mark else { return PermissionAnswer(allowed: allowed) }
            for permission in permissions {
                siteAnswers[Self.answersKey(site, isPrivate: tab.isPrivate), default: [:]][permission] = allowed
            }
            return PermissionAnswer(allowed: allowed, refused: allowed ? [] : permissions)
        }
    }

    func handleCertificateError(_ error: NSError, in tab: Tab) {
        guard let url = error.userInfo[NSURLErrorFailingURLErrorKey] as? URL, let hostName = url.host() else { return }
        let trust = error.userInfo[NSURLErrorFailingURLPeerTrustErrorKey].map { $0 as! SecTrust }
        let certificateError = CertificateError(
            url: url, host: hostName, code: URLError.Code(rawValue: error.code), trust: trust
        )
        guard let host else { return }
        Task {
            let proceed = await Signposts.prompt("certificate") {
                await host.tab(tab, shouldProceedPast: certificateError)
            }
            guard proceed, let trust, tab.pool === self else {
                return
            }
            self.trustExceptions.allow(trust, forHost: hostName)
            // The same navigation, tried again: a link from outside stays one (the flag is already
            // off when the user navigated while the question was up).
            let fromOutside = tab.arrivedFromOutside
            tab.load(url)
            if fromOutside { tab.arrivedFromOutside = true }
        }
    }
}

// MARK: - Slot

extension WebViewPool {
    /// One tab's web view and what hangs off it. Exists only while the tab has a web view.
    final class Slot {
        weak var tab: Tab?
        let webView: WKWebView
        let controller: WKUserContentController
        let handler: TabWebViewHandler
        weak var container: UIView?
        /// Detached while it held the keys: hidden, still in the window, until they move on
        /// (`WebViewPool.releaseKeyHolders`).
        var holdsKeysHidden = false
        var lastUse: UInt64 = 0
        var isDiscarding = false
        /// The state being restored until its `interactionState` is applied.
        var pendingRestore: TabRestorationState?
        /// The warm web view's empty warm-up page, still loading when the tab took the view. Its
        /// process can take a second or more to start, so it may commit, finish or be cancelled
        /// well after the tab has the view: none of that is the tab's, or its address
        /// (`about:blank`) stands in the bar and its cancel empties the tab. Cleared when it ends.
        var warmUpNavigation: WKNavigation?
        /// `navigation` is the warm-up page's: the tab ignores it, and its end clears it.
        func isWarmUp(_ navigation: WKNavigation?, ended: Bool) -> Bool {
            guard let warmUp = warmUpNavigation, let navigation, navigation === warmUp else { return false }
            if ended { warmUpNavigation = nil }
            return true
        }
        /// The tab's own ground, until its first page has painted.
        private(set) var ground: PageGround?
        func showGround() {
            guard let tab else { return }
            ground = PageGround(over: webView, isPrivate: tab.isPrivate, paints: { [weak tab] in
                guard let tab, let pool = tab.pool else { return false }
                return await pool.firstPaint(in: tab, contentfulOnly: true, limitMs: EngineChoices.pageGroundPaintLimitMs)
            }, givesEdgesBack: { [weak self] in
                guard let self else { return }
                webView.underPageBackgroundColor = convertedOverscroll
            }, lifted: { [weak self] in
                self?.ground = nil
            })
        }
        var isRestoring: Bool { pendingRestore != nil }
        /// Waiting for the store's session cookies (`holdForCookies`): commands wait with the
        /// restore's.
        var waitsForCookies = false
        var needsReload = false
        /// The page is a form's result waiting for the user (a restore answered Don't Send, a
        /// crash): no load that sends a form goes but the user's (`userFormLoads`), until a page
        /// commits.
        var holdsForm = false
        /// Commands of the user's (`WebViewPool.performUserLoad`) that started a load: the next
        /// load that sends a form is one of them.
        var userFormLoads = 0
        /// The load of the page a restore answered Don't Send is still to be decided.
        var settlesHeldPage = false
        /// That load was not decided by `EngineChoices.heldPageSettleTimeout`.
        var settleExpired = false
        /// The page's process ended on a form's result while the reload it needs waits
        /// (`needsReload`): that reload is skipped. Set again by each such crash.
        var noCrashReload = false
        /// The user's loads waiting in `afterRestore`.
        var userLoadsWaiting = 0
        /// Reload of a discarded tab, whose restore is the reload unless its state shows a form's
        /// result (read from its file later): then that restore asks nothing and the Reload sends
        /// it.
        var reloadAsked = false
        /// Commands run now: no restore, cookie wait or held page settling (before its deadline).
        var isReady: Bool { !isRestoring && !waitsForCookies && !(settlesHeldPage && !settleExpired) }

        func endFormHold() {
            holdsForm = false
            userFormLoads = 0
        }
        var restoreInterval: OSSignpostIntervalState?
        /// The last one read or restored, reused by saves that don't fetch it.
        var lastSessionStorage: Data?
        var pendingSave: Task<Void, Never>?
        /// A main-frame navigation has started and not committed yet: until then it is not the
        /// tab's page.
        var isNavigationProvisional = false
        /// WebKit names some navigations with nil (a page from the back/forward cache), so the flag
        /// above says one is in flight.
        var provisionalNavigation: WKNavigation?
        /// The person's Stop, until WebKit has ended the load too (`WebViewPool+Stop`).
        var stop = StoppedLoad()
        /// Set when a save was due while a navigation was provisional: whether that save read
        /// sessionStorage. It runs when the navigation ends.
        var skippedSaveFetchesSessionStorage: Bool?
        /// The page the tab shows, as it was when its navigation ended or it was last saved: saved
        /// in place of the web view's state while a navigation is provisional (`currentState`). Nil
        /// until the tab has a page.
        var committed: (url: URL, interactionState: Data?)?
        /// The address of the page on screen, its own moves (`pushState`) counted at once: what
        /// Stop goes back to. `committed` keeps address and history together, so it follows later.
        var shownURL: URL?
        /// Until it has, every page in the web view has the same user agent.
        var hasUsedDesktopAgent = false
        /// The load the rules and the user agent were last set for, until it ends or its page begins.
        struct SettingsLoad { let navigation: WKNavigation? }
        var settingsLoad: SettingsLoad?
        /// An end WebKit gives no name is the one of the load in flight.
        func hasSettings(of navigation: WKNavigation?) -> Bool {
            guard let settingsLoad else { return false }
            return settingsLoad.navigation === (navigation ?? provisionalNavigation)
        }
        /// `Tab.navigationCount` when the last navigation started.
        var startedNavigationCount = 0
        /// Whether another main-frame navigation was decided or started after `navigation`.
        func hasNewerNavigation(than navigation: WKNavigation?) -> Bool {
            if let navigation, let current = provisionalNavigation, current !== navigation { return true }
            return tab.map { $0.navigationCount != startedNavigationCount } ?? false
        }
        /// The tab's file holds `committed`.
        var committedIsSaved = false
        /// `isLoading` too, so a navigation WebKit never reported the end of (a WebContent process
        /// that died) can't stop the tab's saves for good.
        var hasProvisionalNavigation: Bool { isNavigationProvisional && webView.isLoading }
        enum MediaState { case idle, unknown, playing }
        /// As last asked (on detach and before a discard). Unknown until WebKit answers, and
        /// protected meanwhile.
        var media = MediaState.idle
        /// The current main-frame navigation is a form submission (POST).
        var pendingNavigationIsFormSubmission = false
        /// The tab's saved file could not be read at its restore: its saves stay off until the user
        /// goes to another page (`savedStateNavigationCommitted`).
        var savedStateUnreadable = false
        /// A load from Plain's chrome (`performUserLoad`) is about to start in such a tab.
        var savedStateUserLoad = false
        /// The user asked for the navigation under way: its commit lets saves start again.
        var savedStateGivesWay = false
        /// From the main-frame response.
        var pendingNavigationIsPDF = false
        /// The mode in flight and a switch in progress.
        var contentMode = SlotContentMode()
        /// Real taps, the app prompt's gate and the redirect window (`WebViewPool+AppLinks`).
        var appLinks = SlotAppLinks()
        /// The post a navigation went to, and the posts shown as the website.
        var postView = SlotPostView()
        var translation = SlotTranslation()
        /// The focused form, the offer and what a sent form held (`WebViewPool+AutoFill`).
        var autoFill = SlotAutoFill()
        var popups = SlotPopups()
        /// What each frame's media script last reported, by the frame's own id.
        private var frameMedia: [String: (playing: Bool, audible: Bool, pictureInPicture: Bool)] = [:]
        private var afterRestore: [(WKWebView) -> Void] = []
        /// The back-forward item last reported through `Tab.onVisit`.
        private weak var visitedItem: WKBackForwardListItem?
        private var observations: [NSKeyValueObservation] = []

        init(tab: Tab, webView: WKWebView, controller: WKUserContentController, pool: WebViewPool) {
            self.tab = tab
            self.webView = webView
            self.controller = controller
            handler = TabWebViewHandler(tab: tab, pool: pool)
            webView.navigationDelegate = handler
            webView.uiDelegate = handler
            let messages = EngineMessageHandler(slot: self)
            controller.add(messages, contentWorld: UserScripts.world, name: UserScripts.mediaHandlerName)
            controller.add(messages, contentWorld: UserScripts.world, name: UserScripts.subframePressHandlerName)
            controller.add(messages, contentWorld: UserScripts.world, name: SignInScripts.passkeyHandlerName)
            controller.add(messages, contentWorld: UserScripts.world, name: DarkPages.handlerName)
            controller.add(messages, contentWorld: UserScripts.world, name: UserScripts.blockedLoadsHandlerName)
            controller.addScriptMessageHandler(
                TranslationMessageHandler(slot: self), contentWorld: PageTranslation.world, name: PageTranslation.handlerName
            )
            controller.add(AutoFillMessageHandler(slot: self), contentWorld: AutoFillScripts.world, name: AutoFillScripts.handlerName)
            controller.add(PopupMessageHandler(slot: self), contentWorld: .page, name: PopupWatch.handlerName)
            setWatchesAccess(!pool.accessWatch.isEmpty)
            observe()
            pool.installTapWatch(on: self)
        }

        /// Whether `AccessRequestWatch`'s handler is on this tab's controller: only while a feature
        /// a page can ask for is off for Plain.
        private(set) var watchesAccess = false

        func setWatchesAccess(_ watches: Bool) {
            guard watches != watchesAccess, let tab else { return }
            watchesAccess = watches
            if watches {
                controller.add(AccessRequestWatch.Handler(tab: tab), contentWorld: .page, name: AccessRequestWatch.handlerName)
            } else {
                controller.removeScriptMessageHandler(forName: AccessRequestWatch.handlerName, contentWorld: .page)
            }
        }

        /// The iframes of the current document, as their navigations went by (WebKit has no public
        /// list of a page's frames), so a script can run in the frames already loaded. Emptied when
        /// a new main-frame document commits. A frame that navigated again may be here twice, which
        /// costs one extra idempotent run.
        private(set) var subframes: [WKFrameInfo] = []

        static let subframeLimit = FixedChoices.subframesKept

        func noteSubframe(_ frame: WKFrameInfo) {
            subframes.append(frame)
            if subframes.count > Self.subframeLimit { subframes.removeFirst(subframes.count - Self.subframeLimit) }
        }

        func forgetSubframes() {
            subframes.removeAll()
        }

        static let trackerLog = Logger(subsystem: Signposts.subsystem, category: "privacyReport")

        /// Bumped when a main-frame document commits, so a judgement of the old page's loads that
        /// lands later is dropped.
        private var trackerDocument = 0
        /// The content rules' counting token when this document committed; nil: not counted.
        private var trackerToken: Int?
        /// When the last main-frame navigation was allowed (`applyContentRules`): a report from a
        /// document that began before it is an earlier page's, even on the same host.
        var mainFrameDecidedAt = Date.distantPast
        private var documentDecidedAt = Date.distantPast

        /// Its tracker count starts empty, counted only while the blocking lists stay as they are
        /// now.
        func beginTrackerDocument(rules: (any UserContentRules)?) {
            trackerDocument &+= 1
            trackerToken = rules?.countingToken(for: controller)
            documentDecidedAt = mainFrameDecidedAt
            // This entry's kept count belongs to the document it was made on: only a return of that
            // document from the cache may show it again (`restoreTrackers`).
            let item = webView.backForwardList.currentItem
            restorable = item.flatMap { item in keptTrackers.last { $0.item.item === item } }
            keptTrackers.removeAll { $0.item.item == nil || $0.item.item === item }
            tab?.set(\.blockedTrackers, PageTrackers())
        }

        /// Failed loads the page's script reported (`UserScripts.blockedLoadsSource`), judged off
        /// the main thread; the trackers among them join the count if the page and its lists are
        /// still the same. `failedAt`: when the first of them failed, by the page's clock.
        func receiveBlockedLoads(
            _ loads: [BlockedLoad], failedAt: Date, documentStart: Date, pageHost: String, pageIsSecure: Bool
        ) {
            // A document starts after its navigation was allowed; a little slack for the clock.
            let rules = tab?.pool?.contentRules
            let current = rules?.countingToken(for: controller)
            // Why a page's loads count or not, for debugging (not persisted).
            Self.trackerLog.debug("""
                \(loads.count) failed loads; document start \(documentStart.timeIntervalSince(self.documentDecidedAt)) s \
                after its navigation; token \(String(describing: self.trackerToken)), now \(String(describing: current))
                """)
            guard !loads.isEmpty, documentStart >= documentDecidedAt.addingTimeInterval(-0.02),
                  let rules, let judge = rules.trackerJudge,
                  let token = trackerToken, current == token
            else { return }
            let document = trackerDocument
            let blockedAt = Self.blockedAt(failedAt: failedAt, documentStart: documentStart, now: Date())
            Task { [weak self] in
                let found = await judge.trackers(in: loads, pageHost: pageHost, pageIsSecure: pageIsSecure)
                guard !found.isEmpty, let self, self.trackerDocument == document,
                      rules.countingToken(for: self.controller) == token, let tab = self.tab
                else { return }
                var trackers = tab.blockedTrackers
                let new = trackers.add(found, onPageHost: pageHost)
                tab.set(\.blockedTrackers, trackers)
                self.keepTrackers(trackers, token: token)
                if !new.isEmpty { tab.onTrackersBlocked?(pageHost, new, blockedAt) }
            }
        }

        /// When a batch's loads were blocked: no later than the first of them, so a clear made while
        /// the page held the batch or while it is judged covers it. The page's clock counts only
        /// between the document's start and now.
        static func blockedAt(failedAt: Date, documentStart: Date, now: Date) -> Date {
            min(now, max(documentStart, failedAt))
        }

        /// Each recent back-forward entry's count and the token it was made under, so a page back
        /// from the back-forward cache (which loads nothing again) shows its count again. Memory
        /// only, the most recent `FixedChoices.trackerPagesKept`.
        private var keptTrackers: [(item: WeakItem, trackers: PageTrackers, token: Int)] = []
        /// The committed entry's kept count, taken out at the commit, for a return from the cache.
        private var restorable: (item: WeakItem, trackers: PageTrackers, token: Int)?

        final class WeakItem {
            weak var item: WKBackForwardListItem?
            init(_ item: WKBackForwardListItem) { self.item = item }
        }

        private func keepTrackers(_ trackers: PageTrackers, token: Int) {
            guard let item = webView.backForwardList.currentItem else { return }
            keptTrackers.removeAll { $0.item.item == nil || $0.item.item === item }
            keptTrackers.append((WeakItem(item), trackers, token))
            if keptTrackers.count > FixedChoices.trackerPagesKept {
                keptTrackers.removeFirst(keptTrackers.count - FixedChoices.trackerPagesKept)
            }
        }

        /// The page came back from the back-forward cache (a trusted `pageshow`): its count is the
        /// one it had, if it was counted under the lists attached now. Nothing is recorded again.
        func restoreTrackers(documentStart: Date) {
            guard documentStart >= documentDecidedAt.addingTimeInterval(-0.02),
                  let tab, let item = webView.backForwardList.currentItem,
                  let token = trackerToken, tab.pool?.contentRules?.countingToken(for: controller) == token,
                  let kept = restorable, kept.item.item === item, kept.token == token
            else { return }
            restorable = nil
            tab.set(\.blockedTrackers, kept.trackers)
            keepTrackers(kept.trackers, token: token)
        }

        /// When a finger last went down inside an iframe, in milliseconds since 1970 (the page's
        /// `Date.now()`). A main-frame press older than this is not the one a menu is for.
        var lastSubframePress: Double = 0
        /// The image under that press and its enclosing link, as the iframe reported them.
        var lastSubframeImage: (source: String, link: String?)?

        func receiveSubframePress(at time: Double, imageSource: String?, link: String?) {
            lastSubframePress = time
            lastSubframeImage = imageSource.flatMap {
                $0.utf16.count <= UserScripts.subframeImageSourceLimit ? ($0, link) : nil
            }
        }

        /// Bumped whenever media state is reset, so a WebKit answer requested before it is dropped
        /// instead of overwriting the reset.
        private var mediaGeneration = 0
        /// How many reports the page's scripts have made: an older WebKit answer is about the
        /// players before the report.
        private var mediaReports = 0
        private var mediaAnsweredReport = 0
        /// Only the newest question's answer counts.
        private var mediaQuestions = 0
        /// A player the scripts can't see sounds, as WebKit said while no other played. It lasts
        /// until WebKit says that nothing plays, or a new document: a muted video that starts
        /// beside it says nothing about it, nor does a tab leaving the screen.
        private var hearsUnseenPlayer = false

        func receiveMediaReport(frame id: String, playing: Bool, audible: Bool, pictureInPicture: Bool) {
            mediaReports += 1
            if playing || pictureInPicture {
                frameMedia[id] = (playing, audible, pictureInPicture)
            } else {
                frameMedia[id] = nil
            }
            publishMedia()
            // The scripts can't see every player (`new Audio()` never added to the page, media in a
            // shadow root), so each report also asks WebKit, which knows them all.
            Task { [weak self] in await self?.refreshMediaPlayback() }
        }

        /// The choices revision this page was last told (`WebViewPool.darkPagesRevision`).
        var darkPagesRevision = 0

        /// `document`: the page's token, nil when the shell resets the state for a new document;
        /// `theme`: the way it converts; `ground`: the converted page's own background. The area
        /// past a converted page's edges (overscroll) takes the converted color.
        func receiveDarkPagesState(
            _ state: DarkPagesState, document: String? = nil, theme: PageAppearance = .dark, ground: UIColor? = nil
        ) {
            let overscroll = state == .converted ? ground ?? DarkPages.overscrollColor(toward: theme) : nil
            // A new document (the shell's reset at commit): WebKit fills the status area from it.
            if state == .inactive, document == nil { endAppearanceChangeWhileShown() }
            tab?.set(\.darkPagesDocument, document)
            tab?.set(\.pageTheme, theme)
            tab?.set(\.darkPages, state)
            if overscroll != convertedOverscroll {
                convertedOverscroll = overscroll
                webView.underPageBackgroundColor = overscroll
            }
            refreshStatusGround()
        }

        /// The page's colors changed while it showed, with no reload. WebKit keeps filling the
        /// status bar's area from the page as it first showed, so until the next document the tab
        /// carries the page's ground for the shell to draw there (`Tab.statusGround`). A page still
        /// loading, or one that never reported, is filled by WebKit itself.
        func appearanceChangedWhileShown() {
            guard let tab, !tab.isLoading, tab.darkPagesDocument != nil else { return }
            isAppearanceChangedWhileShown = true
            if pageGroundWatch == nil {
                pageGroundWatch = webView.observe(\.underPageBackgroundColor) { [weak self] _, _ in
                    Task { @MainActor in self?.refreshStatusGround() }
                }
            }
            refreshStatusGround()
        }

        /// A page that reported an old choice got the current one: it changes in place. A page
        /// still loading (one back from the back-forward cache reports as it comes back) is marked
        /// once its load ends, if it is still that document.
        func appearanceChangedOnReport(document: String?) {
            guard let tab, let document, tab.darkPagesDocument == document else { return }
            if tab.isLoading {
                changedWhileLoading = document
            } else {
                appearanceChangedWhileShown()
            }
        }

        /// A page whose colors changed while it loaded is marked now.
        func loadDidEnd() {
            guard let document = changedWhileLoading else { return }
            changedWhileLoading = nil
            if tab?.darkPagesDocument == document { appearanceChangedWhileShown() }
        }

        /// The document `appearanceChangedOnReport` saw changed while it loaded.
        private var changedWhileLoading: String?

        private func endAppearanceChangeWhileShown() {
            changedWhileLoading = nil
            isAppearanceChangedWhileShown = false
            pageGroundWatch?.invalidate()
            pageGroundWatch = nil
        }

        /// The page's ground as WebKit has it now, while its colors changed in place; nil
        /// otherwise.
        private func refreshStatusGround() {
            tab?.set(\.statusGround, isAppearanceChangedWhileShown ? webView.underPageBackgroundColor : nil)
        }

        private var isAppearanceChangedWhileShown = false
        private var pageGroundWatch: NSKeyValueObservation?

        /// The overscroll area's converted color, nil while it is the page's own.
        private var convertedOverscroll: UIColor?

        /// A new main-frame document committed or the process died: nothing that the old one said
        /// counts any more, nor what it was still asked.
        func documentIsGone() {
            mediaGeneration += 1
            frameMedia = [:]
            media = .idle
            hearsUnseenPlayer = false
            contentMode.endFramelessPlace()
            publishMedia()
        }

        private func publishMedia() {
            guard let tab else { return }
            let playing = media == .playing || frameMedia.values.contains { $0.playing }
            tab.set(\.isPlayingMedia, playing)
            // WebKit's answer can't tell muted playback from sound: it counts as heard only when no
            // frame's script reports the playing elements. Only a fresh answer can make a quiet
            // page a sounding one: right after a muted video pauses or ends, the old answer still
            // says "playing".
            let scriptsSeePlaying = frameMedia.values.contains { $0.playing }
            let maybeUnseen = media == .playing && !scriptsSeePlaying
            if maybeUnseen, mediaAnsweredReport == mediaReports { hearsUnseenPlayer = true }
            let audible = frameMedia.values.contains { $0.audible } || hearsUnseenPlayer || (maybeUnseen && tab.isPlayingAudibly)
            // The session is the page's while it is heard: the intro's music, if any, goes.
            PageAudio.setHeard(audible, by: tab.id)
            if audible, !tab.isPlayingAudibly { NotificationCenter.default.post(name: PageAudio.began, object: nil) }
            tab.set(\.isPlayingAudibly, audible)
            tab.set(\.isInPictureInPicture, frameMedia.values.contains { $0.pictureInPicture })
        }

        /// KVO only where WebKit has no delegate callback: title changes, same-document
        /// navigations, progress and late mixed content.
        private func observe() {
            observations = [
                webView.observe(\.url, options: .new) { [weak self] webView, _ in
                    MainActor.assumeIsolated {
                        // Under a post frame the tab shows the post's address, not what its own web
                        // view last held.
                        guard let self, let tab = self.tab, !tab.showsPostFrame, let url = webView.url else { return }
                        // The warm-up page's own address is not the tab's (`warmUpNavigation`).
                        if self.warmUpNavigation != nil, url.absoluteString == "about:blank" { return }
                        // The shown page's own address, without its fragment, to end a stopped load.
                        if self.stop.wayOutURL != nil { return }
                        let previous = tab.url
                        let sameDocument = previous != nil && previous != url && !webView.isLoading
                        tab.set(\.url, url)
                        if sameDocument {
                            tab.pool?.darkPagesAddressChanged(in: self)
                            tab.pool?.pageMovedWithinDocument(self)
                        }
                        self.handler.updateSecurity(of: webView)
                        // `pushState` never ends a load: its new back-forward item is a visit here.
                        // A jump to an anchor on the same page is no new page, but its item still
                        // counts as reported, so a `replaceState` or a reload on it adds no visit
                        // either.
                        if sameDocument, let previous {
                            if Self.differOnlyInFragment(previous, url) {
                                self.markCurrentItemVisited()
                            } else {
                                self.reportVisit()
                            }
                        }
                    }
                },
                webView.observe(\.title, options: .new) { [weak self] webView, _ in
                    MainActor.assumeIsolated {
                        guard webView.url != nil, self?.tab?.showsPostFrame != true else { return }
                        self?.tab?.set(\.title, webView.title ?? "")
                        self?.reportVisitTitle()
                    }
                },
                webView.observe(\.isLoading, options: .new) { [weak self] webView, _ in
                    MainActor.assumeIsolated {
                        guard self?.tab?.showsPostFrame != true else { return }
                        // Stopped: only the next load's start shows loading again.
                        if webView.isLoading, self?.stop.isShown == true { return }
                        self?.tab?.set(\.isLoading, webView.isLoading)
                        if !webView.isLoading {
                            if self?.stop.wayOutURL == nil { self?.stop.ended() }
                            // The page may have moved while it loaded.
                            if let self, !self.isNavigationProvisional, self.warmUpNavigation == nil, self.tab != nil,
                               webView.url == webView.backForwardList.currentItem?.url { self.shownURL = webView.url }
                            self?.reportVisit()
                            self?.loadDidEnd()
                        }
                    }
                },
                webView.observe(\.canGoBack, options: .new) { [weak self] webView, _ in
                    // Post View over a page: Back shows that page (`leavePostView`).
                    MainActor.assumeIsolated {
                        guard let tab = self?.tab else { return }
                        tab.set(\.canGoBack, webView.canGoBack || tab.postViewCoversPage)
                    }
                },
                webView.observe(\.canGoForward, options: .new) { [weak self] webView, _ in
                    MainActor.assumeIsolated { self?.tab?.set(\.canGoForward, webView.canGoForward) }
                },
                webView.observe(\.estimatedProgress, options: .new) { [weak self] webView, _ in
                    MainActor.assumeIsolated {
                        guard self?.tab?.showsPostFrame != true else { return }
                        self?.tab?.setProgress(webView.estimatedProgress)
                    }
                },
                webView.observe(\.hasOnlySecureContent, options: .new) { [weak self] webView, _ in
                    MainActor.assumeIsolated { self?.handler.updateSecurity(of: webView) }
                },
                webView.observe(\.fullscreenState, options: .new) { [weak self] webView, _ in
                    MainActor.assumeIsolated {
                        self?.tab?.set(\.isFullscreen, webView.fullscreenState != .notInFullscreen)
                    }
                },
                webView.observe(\.cameraCaptureState, options: .new) { [weak self] _, _ in
                    MainActor.assumeIsolated { self?.publishCapture() }
                },
                webView.observe(\.microphoneCaptureState, options: .new) { [weak self] _, _ in
                    MainActor.assumeIsolated { self?.publishCapture() }
                },
            ]
        }

        private func publishCapture() {
            tab?.set(\.isCapturingMedia, webView.cameraCaptureState != .none || webView.microphoneCaptureState != .none)
        }

        /// Reports the page once per back-forward item (`Tab.onVisit`). A load that failed or
        /// stopped before committing ends on the item already reported; no current item means
        /// nothing ever committed. A restore in flight is not a visit.
        private func reportVisit() {
            guard !isRestoring, let tab, let url = webView.url, let item = webView.backForwardList.currentItem,
                  item !== visitedItem
            else { return }
            visitedItem = item
            // Show Website's load of the post Post View already put in History: the same open.
            if let key = tab.postViewVisited {
                tab.postViewVisited = nil
                if let link = SocialLink(url), PostViewRules.websiteKey(link) == key {
                    postView.quietItem = item
                    return
                }
            }
            tab.onVisit?(url, webView.title)
        }

        /// An anchor on the page, not another page.
        nonisolated static func differOnlyInFragment(_ a: URL, _ b: URL) -> Bool {
            var left = URLComponents(url: a, resolvingAgainstBaseURL: false)
            var right = URLComponents(url: b, resolvingAgainstBaseURL: false)
            left?.fragment = nil
            right?.fragment = nil
            return left != nil && left == right
        }

        func markCurrentItemVisited() {
            visitedItem = webView.backForwardList.currentItem
        }

        /// Titles rename only the page last reported, never an earlier visit to the same address.
        private func reportVisitTitle() {
            guard let tab, let url = webView.url, let title = webView.title, !title.isEmpty,
                  let item = webView.backForwardList.currentItem, item === visitedItem, item !== postView.quietItem
            else { return }
            tab.onVisitTitleChange?(url, title)
        }

        func invalidate() {
            observations.forEach { $0.invalidate() }
            observations = []
            if let recognizer = appLinks.recognizer { webView.removeGestureRecognizer(recognizer) }
            appLinks.recognizer = nil
            endRestoreInterval()
            // The tab may get a new slot; nothing this one asked for may reach it.
            mediaGeneration += 1
            tab = nil
        }

        /// Never discarded: media playing, camera or microphone on, fullscreen, or a download from
        /// this tab running.
        func isBusy(in pool: WebViewPool) -> Bool {
            media != .idle || !frameMedia.isEmpty
                || webView.cameraCaptureState != .none || webView.microphoneCaptureState != .none
                || webView.fullscreenState != .notInFullscreen
                || (tab.map { pool.downloads.hasActiveDownload(fromTab: $0.id) } ?? false)
        }

        /// A frozen process that never answers counts as not playing.
        func refreshMediaPlayback() async {
            let webView = self.webView
            let asked = askAboutMedia()
            let (state, isAnswer) = await withWebKitTimeout(fallback: (WKMediaPlaybackState.none, false)) { done in
                webView.requestMediaPlaybackState { done(($0, true)) }
            }
            receiveMediaAnswer(state, to: asked, isAnswer: isAnswer)
        }

        typealias MediaQuestion = (generation: Int, report: Int, number: Int)

        /// The newest question to WebKit, and the moment it is about.
        var mediaQuestion: MediaQuestion { (mediaGeneration, mediaReports, mediaQuestions) }

        func askAboutMedia() -> MediaQuestion {
            mediaQuestions += 1
            return mediaQuestion
        }

        /// An answer that a newer report or question has overtaken is dropped: it was asked again.
        /// Without an answer in time (`isAnswer`) an unseen player may still sound.
        func receiveMediaAnswer(_ state: WKMediaPlaybackState, to asked: MediaQuestion, isAnswer: Bool = true) {
            guard asked == mediaQuestion else { return }
            media = state == .playing ? .playing : .idle
            if media == .idle, isAnswer { hearsUnseenPlayer = false }
            mediaAnsweredReport = asked.report
            publishMedia()
        }

        /// Runs `work` once a pending restore has applied its history, so a load issued meanwhile
        /// lands on top of the restored history instead of being replaced by it.
        func whenRestored(_ work: @escaping (WKWebView) -> Void) {
            if !isReady {
                afterRestore.append(work)
            } else {
                work(webView)
            }
        }

        var hasCommandsWaiting: Bool { !afterRestore.isEmpty }
        /// A command of the user's still to run: one waiting, or a Reload kept for its restore.
        var keepsUserCommand: Bool { hasCommandsWaiting || reloadAsked }

        func runPendingAfterRestore() {
            guard isReady else { return }
            let pending = afterRestore
            afterRestore = []
            pending.forEach { $0(webView) }
        }

        func endRestoreInterval() {
            guard let interval = restoreInterval else { return }
            restoreInterval = nil
            Signposts.signposter.endInterval(Signposts.tabRestore, interval)
        }
    }

    /// The controller keeps it strongly, so it holds the slot weakly; the pool removes it when the
    /// web view goes away.
    final class EngineMessageHandler: NSObject, WKScriptMessageHandler {
        private weak var slot: Slot?

        init(slot: Slot) {
            self.slot = slot
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if message.name == UserScripts.subframePressHandlerName {
                if let press = message.body as? [String: Any], let time = press["at"] as? Double {
                    slot?.receiveSubframePress(at: time, imageSource: press["src"] as? String, link: press["href"] as? String)
                }
                switch message.body as? String {
                case "typed": slot?.contentMode.subframeTyped = true
                case "field": slot?.handler.fieldFocusChanged(true)
                case "noField": slot?.handler.fieldFocusChanged(false)
                default: break
                }
                return
            }
            if message.name == UserScripts.blockedLoadsHandlerName {
                // The main document's script only; a report from a page that already left (a
                // cross-site navigation's other process can speak after the new commit) is dropped.
                guard message.frameInfo.isMainFrame, let report = message.body as? [String: Any],
                      let origin = report["origin"] as? Double else { return }
                if report["restored"] as? Bool == true {
                    slot?.restoreTrackers(documentStart: Date(timeIntervalSince1970: origin / 1000))
                    return
                }
                guard let body = report["loads"] as? [[Any]], let failedAt = report["failedAt"] as? Double,
                      let pageURL = message.webView?.url, let host = pageURL.host(),
                      host == message.frameInfo.securityOrigin.host
                else { return }
                let loads = body.prefix(FixedChoices.blockedLoadsPerPage).compactMap { load -> BlockedLoad? in
                    guard let url = load.first as? String, url.utf16.count <= FixedChoices.blockedLoadAddressLimit else { return nil }
                    return BlockedLoad(url: url, resourceType: load.dropFirst().first as? String)
                }
                slot?.receiveBlockedLoads(
                    Array(loads), failedAt: Date(timeIntervalSince1970: failedAt / 1000),
                    documentStart: Date(timeIntervalSince1970: origin / 1000), pageHost: host,
                    pageIsSecure: message.frameInfo.securityOrigin.protocol == "https"
                )
                return
            }
            if message.name == SignInScripts.passkeyHandlerName {
                if let tab = slot?.tab { tab.pool?.passkeyRequestFailed(in: tab) }
                return
            }
            if message.name == DarkPages.handlerName {
                if !message.frameInfo.isMainFrame {
                    // A same-origin frame asks for the engine; it runs in that frame alone.
                    guard let body = message.body as? [String: Any], body[DarkPages.frameRequest] as? Bool == true,
                          let tab = slot?.tab, let pool = tab.pool, let webView = message.webView else { return }
                    webView.evaluateJavaScript(
                        pool.darkPagesSource(isPrivate: tab.isPrivate), in: message.frameInfo, in: UserScripts.world
                    ) { _ in }
                    return
                }
                guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any],
                      let raw = body["state"] as? String, let state = DarkPagesState(rawValue: raw) else { return }
                // A report from a document that already left. A same-site page's messages arrive in
                // order, before the commit that resets the state; a cross-site navigation runs in
                // another process, whose last words can arrive after the new page committed.
                if let host = message.webView?.url?.host(), host != message.frameInfo.securityOrigin.host { return }
                let ground = (body["ground"] as? [NSNumber]).flatMap { rgb -> UIColor? in
                    guard rgb.count == 3 else { return nil }
                    return UIColor(
                        red: CGFloat(rgb[0].doubleValue) / 255, green: CGFloat(rgb[1].doubleValue) / 255,
                        blue: CGFloat(rgb[2].doubleValue) / 255, alpha: 1
                    )
                }
                slot?.receiveDarkPagesState(
                    state, document: body["doc"] as? String, theme: body["to"] as? String == "light" ? .light : .dark,
                    ground: ground
                )
                if let tab = slot?.tab, let mode = body["mode"] as? String, let isOwn = body["own"] as? Bool {
                    tab.pool?.reconcileDarkPages(
                        appearance: PageAppearance(rawValue: mode), isOwn: isOwn, document: body["doc"] as? String, in: tab
                    )
                }
                return
            }
            guard let body = message.body as? [String: Any], let id = body["id"] as? String else { return }
            slot?.receiveMediaReport(
                frame: id, playing: body["playing"] as? Bool ?? false, audible: body["audible"] as? Bool ?? false,
                pictureInPicture: body["pip"] as? Bool ?? false
            )
        }
    }
}
extension UIScrollView {
    /// Puts the page between the obscured sides (a phone on its side). `obscuredContentInsets`
    /// makes WebKit lay the page out for the width between them, but the scroll view's range still
    /// starts at the web view's edge, so the page would sit against one edge with both insets'
    /// worth of empty background on the other. The sides become the scroll view's own horizontal
    /// insets, and the page keeps its place across the change. Set with the obscured insets, never
    /// per frame.
    public func followObscuredSides(of obscured: UIEdgeInsets) {
        let left = max(0, obscured.left - (adjustedContentInset.left - contentInset.left))
        let right = max(0, obscured.right - (adjustedContentInset.right - contentInset.right))
        guard abs(contentInset.left - left) > 0.5 || abs(contentInset.right - right) > 0.5 else { return }
        let fromStart = contentOffset.x + adjustedContentInset.left
        contentInset.left = left
        contentInset.right = right
        horizontalScrollIndicatorInsets.left = left
        horizontalScrollIndicatorInsets.right = right
        contentOffset.x = fromStart - adjustedContentInset.left
    }
}
#endif
