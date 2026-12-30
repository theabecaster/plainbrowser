import BrowserCore
import BrowserKit
import CloudSync
import FeatureUI
import Foundation
import Messages
import PerfSignposts
import PlainShared
import ShellUI
import Storage
import SystemSync
import UIKit
import WebEngine

/// What every window of the app shares, made once per process: the database (opened off the main
/// thread as the first scene connects, so launch never waits on disk), the stores and the system
/// sync. Each window keeps its own address bar data and sheets, since each shows its own profile.
@MainActor
final class AppServices {
    static let shared = AppServices()

    let options = LaunchOptions(arguments: ProcessInfo.processInfo.arguments)
    /// `makeDatabase` and `seed` are @concurrent: the disk work runs on the global executor.
    private(set) lazy var database: Task<AppDatabase?, Never> = { [options] in
        Task(priority: .userInitiated) {
            await Self.openDatabase(syncs: CloudKitSync.containerIdentifier() != nil) {
                let database = try await options.makeDatabase()
                await options.seed(database)
                return database
            }
        }
    }()

    nonisolated static func openDatabase(syncs: Bool, _ make: @Sendable () async throws -> AppDatabase) async -> AppDatabase? {
        guard let database = try? await make() else { return nil }
        if syncs { CloudKitSync.holdCachedDevices(in: database) }
        return database
    }

    private(set) lazy var stores: AppStores = {
        let stores = AppStores(
            database: { [database] in await database.value }, profileData: options.profileData, now: { [options] in options.now }
        )
        // Windows whose scene is gone for good join a window that has one (`AppTabs`).
        stores.tabs.sessionWindowIDs = {
            Set(SceneState.valuesOfOpenSessions(forKey: Windows.windowIDKey).compactMap(UUID.init(uuidString:)))
        }
        return stores
    }()
    private var opening: Task<AppDatabase?, Never>?
    /// The App Group file and widget timelines, following the favorites. It also empties Spotlight
    /// of older builds' favorites, once.
    private(set) var systemSync: SystemSync?
    private var systemSyncTask: Task<Void, Never>?
    /// The favorites the sync follows: the profile of the window the user was in last.
    private var profileFavorites: AppDatabase?
    private weak var followedFavorites: AppDatabase?
    /// Every window's address bar data, so a setting saved in one reaches the others.
    private let addressBars = NSHashTable<LiveAddressBarData>.weakObjects()
    let browsers = NSHashTable<BrowserViewController>.weakObjects()
    /// Nil until it starts, and for good in a build without the iCloud container or in an isolated
    /// test run (docs/decisions.md, "iCloud sync").
    private(set) var cloudSync: CloudKitSync?
    /// Messages' engine: nil until after the first frame (`startMessages`).
    var messages: MessagesService?
    /// A notification's tap waiting for the window and the account (`openFromNotification`).
    var notificationOpen: Task<Void, Never>?
    var commentMentionRoute: CommentMentionRoute?
    let commentMentionScenes = CommentMentionSceneHistory()
    /// Binds cold-launch taps to the first browser's initial side-pane ticket.
    let notificationTargets = NotificationTargetBinder()
    /// Nil until Messages starts.
    var notices: NoticesCenter?
    var noticesWatch: NoticesAccountWatch?
    var noticeOffer: Task<Void, Never>?
    var noticeOfferID = 0
    let messagesWindows = NSHashTable<BrowserViewController>.weakObjects()
    private lazy var syncHost = AppSyncHost(services: self)
    /// Nil in a process without the App Group. Made by the first import, off the main thread:
    /// finding the group's folder waits for a system service.
    private nonisolated static let shareSaves = ShareSaveImport.live
    private var watchingShareSaves = false

    /// Every window waits for the same opening. Nil when it could not open.
    func openedDatabase() async -> AppDatabase? {
        if let opening { return await opening.value }
        let databaseTask = database
        let task = Task(priority: .userInitiated) { [weak self] () -> AppDatabase? in
            guard let database = await databaseTask.value else { return nil }
            // Pruning and SQLite upkeep, at most daily, at background priority after launch settles.
            database.scheduleDailyMaintenance()
            self?.startSystemSync(database)
            self?.startCloudSync(database)
            self?.startShareSaves()
            return database
        }
        opening = task
        return await task.value
    }

    func register(_ data: LiveAddressBarData) {
        addressBars.add(data)
    }

    /// Binds any pending cold-launch notification tap to the new window's initial side-pane ticket,
    /// before any user input arrives.
    func register(_ browser: BrowserViewController) {
        browsers.add(browser)
        notificationTargets.registerBrowser(browser)
    }

    func settingsSaved(_ settings: BrowserSettings, by data: LiveAddressBarData) {
        for other in addressBars.allObjects where other !== data { other.apply(settings) }
    }

    /// Once per app, at background priority once launch has settled
    /// (`FixedChoices.systemSyncLaunchDelay`).
    private func startSystemSync(_ database: AppDatabase) {
        guard systemSync == nil else { return }
        // In an isolated test run: its own folder, and a Spotlight and widgets that do nothing.
        let sync = SystemSync.live()
        systemSync = sync
        followFavorites(of: profileFavorites ?? database, after: FixedChoices.systemSyncLaunchDelay)
    }

    /// iCloud sync, once per app, `FixedChoices.cloudSyncLaunchDelay` after the database opens. It
    /// syncs only while iCloud is on for Plain (the system's switch, the only one). An isolated
    /// test run never syncs; `-PlainSyncTracking` there turns on the change tracking alone, to
    /// measure its cost.
    private func startCloudSync(_ database: AppDatabase) {
        guard cloudSync == nil else { return }
        if TestIsolation.isActive {
            guard options.syncTracking else { return }
            Task.detached(priority: .background) { _ = try? await database.startSyncTracking(markingExisting: false) }
            return
        }
        guard let container = CloudKitSync.containerIdentifier() else { return }
        let device = UIDevice.current
        let kind: OtherDevice.Kind = device.userInterfaceIdiom == .pad ? .pad : .phone
        let sync = CloudKitSync(
            containerIdentifier: container, main: database, host: syncHost,
            device: SyncDeviceInfo(name: DeviceModelName.current(fallback: device.name), kind: kind))
        cloudSync = sync
        Task.detached(priority: .background) {
            try? await Task.sleep(for: FixedChoices.cloudSyncLaunchDelay)
            sync.start()
        }
    }

    /// Once the database is open, at each return to Plain, and as soon as the extension says it
    /// wrote one.
    private func startShareSaves() {
        guard !watchingShareSaves else { return }
        watchingShareSaves = true
        if let name = ShareSaveInbox.notificationName {
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetDarwinNotifyCenter(), nil,
                { _, _, _, _, _ in Task { @MainActor in AppServices.shared.importShareSaves() } },
                name as CFString, nil, .deliverImmediately
            )
        }
        importShareSaves(after: FixedChoices.shareSaveImportDelay)
    }

    /// Always into the default profile (docs/decisions.md, "Share sheet: Read Later and Add to
    /// Favorites"): the extension cannot say which profile.
    func importShareSaves(after delay: Duration = .zero) {
        guard watchingShareSaves, let opening else { return }
        Task.detached(priority: .utility) { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard let shareSaves = Self.shareSaves, let main = await opening.value else { return }
            let stored = await shareSaves.run(into: main)
            guard stored > 0 else { return }
            await MainActor.run {
                for browser in self?.browsers.allObjects ?? [] { browser.shareSavesArrived() }
            }
        }
    }

    /// The widgets and Shortcuts offer the favorites of the profile of the window the user moved to
    /// last (docs/decisions.md, "Profiles, no tab groups").
    func followFavorites(of database: AppDatabase, after delay: Duration = .zero) {
        guard let sync = systemSync else {
            profileFavorites = database
            return
        }
        guard database !== followedFavorites else { return }
        followedFavorites = database
        systemSyncTask?.cancel()
        systemSyncTask = Task.detached(priority: .background) {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await sync.follow(database)
        }
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private let services = AppServices.shared
    private var options: LaunchOptions { services.options }
    private var session: BrowserSession!
    private let addressBarData = LiveAddressBarData()
    /// A saved setting goes straight to every window's address bar, so the next search uses it.
    private lazy var sheets = FeatureSheets(addressBar: addressBarData)

    private(set) var introWindow: UIWindow?
    /// This scene showed the intro: its music is this scene's to cut.
    private var showedIntro = false
    private(set) var browserShown = false
    /// The browser's first screen is up (`onLaunchReady`): from then on only a full screen over it
    /// takes its view out of the window.
    private var browserIsUp = false
    weak var browser: BrowserViewController?
    /// A queued system command with the window's side-pane ticket from when it was received; nil on
    /// a cold launch, filled in when the browser becomes interactive.
    struct PendingCommand {
        let command: PlainCommand
        var ticket: IntentGate.Ticket?
    }

    /// What the system asked for before the browser could do it.
    var pendingCommands: [PendingCommand] = []
    /// Another browser's data the system brought before the browser was up (`receiveBrowserData`).
    var pendingImportToken: UUID?
    private var addressBarReady = false
    /// "Open in New Window": its page (nil for the start page). Nil when the scene was not made for
    /// that.
    var newWindowRequest: (url: URL?, isPrivate: Bool)?
    /// When the scene last went to the background: a long absence opens a fresh search on return.
    private var leftAt: Date?
    private var currentMemory: LaunchMemory?
    /// A cold launch's first scene only (docs/state-rules.md, "Launch splash").
    private var launchSplash: LaunchSplash?
    var updateIntroWindow: UIWindow?
    var updateIntroController: IntroViewController?
    var updateIntroCoveredScene: ObjectIdentifier?
    /// A splash that ended before the scene was active: the update intro hears of it once the scene
    /// is.
    var updateIntroEndingWaitsForActive: String?
    var showedUpdateIntro = false
    var updateIntroReturning = false

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        #if DEBUG
        SuspendLockProbe.installIfRequested()
        HardwareProbeWindow.attach(to: windowScene)
        DebugOfflineWindow.attach(to: windowScene)
        DebugTouchLog.attach()
        #endif
        // A window a test run opened never comes back in the user's app.
        if SceneState.isTestSession(session) {
            SceneState.destroy(session)
            return
        }
        if PerfReference.isRequested(ProcessInfo.processInfo.arguments) {
            let window = UIWindow(windowScene: windowScene)
            window.rootViewController = PerfReferenceController {
                guard !LaunchFirstFrame.launchEnded else { return }
                LaunchFirstFrame.launchEnded = true
                Signposts.signposter.endInterval(Signposts.launch, launchInterval, "reference")
            }
            window.makeKeyAndVisible()
            TestIsolationMarker.install(in: window)
            self.window = window
            LaunchFirstFrame.endAtNextFrame()
            return
        }
        #if DEBUG && canImport(ActivityKit) && os(iOS)
        if let probePhase = CountdownActivityProbe.requestedPhase(in: ProcessInfo.processInfo.arguments) {
            let window = UIWindow(windowScene: windowScene)
            window.rootViewController = CountdownActivityProbeViewController(phase: probePhase)
            window.makeKeyAndVisible()
            TestIsolationMarker.install(in: window)
            self.window = window
            LaunchFirstFrame.endAtNextFrame()
            return
        }
        #endif
        newWindowRequest = options.userActivities.lazy.compactMap(Windows.request(in:)).first
        // Another window opening for a link or as a new window ends an update intro in the first
        // one.
        if newWindowRequest != nil || !options.urlContexts.isEmpty || !options.userActivities.isEmpty {
            UpdateIntroAttempt.shared.commandArrived()
            IntroMusic.commandArrived()
        }
        SceneState.sessionDidConnect(session, isNewWindow: newWindowRequest != nil)
        _ = services.database
        HapticSetup.configure()
        let arguments = ProcessInfo.processInfo.arguments
        #if DEBUG
        Self.debugWindowSize(windowScene, arguments: arguments)
        #endif
        pendingCommands = Self.commands(urls: options.urlContexts.map(\.url), activities: Array(options.userActivities))
            .map { PendingCommand(command: $0, ticket: nil) }
        #if DEBUG
        DefaultBrowserKept.putInPlace()
        #endif
        // A web link that launched Plain: iOS sends those only to the default browser.
        if !options.urlContexts.isEmpty { DefaultBrowserStatus.recordLinkFromAnotherApp(options.urlContexts.map(\.url)) }
        // A launch for another browser's data: the browser comes up (no intro) and imports it.
        pendingImportToken = options.userActivities.lazy.compactMap(Self.importToken(in:)).first
        // App Intents run in this process; their commands come to the window that connected or
        // became active last.
        takeCommandInbox(in: windowScene)
        // A link from another app (or a widget, a shortcut) and a new window open at once: the
        // intro waits for the next launch.
        let showsIntro = pendingCommands.isEmpty && newWindowRequest == nil && pendingImportToken == nil
            && IntroGate.shouldShow(arguments: arguments)
        // The splash's pictures and shaders start off the main thread now, while the browser is
        // built.
        launchSplash = LaunchSplash(
            scene: windowScene, arguments: arguments, launchedForCommand: !pendingCommands.isEmpty || pendingImportToken != nil,
            isNewWindow: newWindowRequest != nil, firstRun: showsIntro
        )
        FrameFoldView.waits(for: launchSplash)
        launchSplash?.onEnd = { [weak self] ending in
            self?.launchSplash = nil
            self?.updateIntroSplashEnded(ending.rawValue)
        }
        if showsIntro {
            showIntro(in: windowScene)
        } else {
            showBrowser(in: windowScene)
        }
        // Over whichever came up, in the same first frame: the app under it takes every touch.
        launchSplash?.show { [weak self] in (self?.introWindow ?? self?.window)?.rootViewController?.view }
    }

    func showIntro(in windowScene: UIWindowScene) {
        let intro = IntroViewController(aiAvailability: OnDeviceAI.availabilityCheck())
        intro.messagesEngine = messagesEngine
        showedIntro = true
        let window = UIWindow(windowScene: windowScene)
        window.windowLevel = .normal + 1
        AppAppearance.prepare(window)
        window.rootViewController = intro
        intro.onFinish = { [weak self, weak intro] in
            guard let self else { return }
            self.showBrowser(in: windowScene)
            intro?.dissolve { [weak self] in
                self?.introWindow?.isHidden = true
                self?.introWindow = nil
            }
        }
        // Under the launch splash the intro waits for the mark, which goes on as its own.
        launchSplash?.leads(into: intro)
        window.makeKeyAndVisible()
        TestIsolationMarker.install(in: window)
        introWindow = window
        LaunchFirstFrame.endAtNextFrame()
    }

    private func showBrowser(in windowScene: UIWindowScene) {
        // A link that takes over during the intro's dissolve, and the intro's own finish, both ask
        // for it.
        guard !browserShown else { return }
        browserShown = true
        // Commands from the keyboard reach the browser even while nothing in it is focused.
        let window = BrowserWindow(windowScene: windowScene)
        AppAppearance.prepare(window)
        let savedWindow = Self.savedWindowID(of: windowScene.session)
        // First, so the last tab's picture decodes off the main thread while the browser is built.
        let launch = launchPlan(for: savedWindow)
        self.session = BrowserSession(
            database: { [database = services.database] in await database.value },
            stores: services.stores,
            tabStates: TabStateStore(directory: self.options.tabStateDirectory),
            // A scene the system made new shows the window whose page the first frame shows.
            windowID: savedWindow ?? launch.hint?.windowID, isNewWindow: newWindowRequest != nil,
            thumbnailDirectory: self.options.thumbnailDirectory
        )
        // Set at once, so the window's id survives even a scene that never goes inactive.
        SceneState.set(session.windowID.uuidString, forKey: Windows.windowIDKey, in: windowScene.session)
        services.register(addressBarData)
        sheets.settingsSaved = { [services, addressBarData] settings in
            services.settingsSaved(settings, by: addressBarData)
        }
        // `services` is read when a clear runs: the sync starts once the database is open.
        sheets.didClearBrowsingData = { [services] in
            await services.systemSync?.browsingDataCleared()
            await MainActor.run { services.notices?.clearDrafts() }
        }
        let browser = BrowserViewController(
            session: self.session, data: addressBarData, sheets: sheets, launch: launch
        ) { [weak self] in
            // The process's launch ends once: a later window's first screen is not a launch.
            if !LaunchFirstFrame.launchEnded {
                LaunchFirstFrame.launchEnded = true
                Signposts.signposter.endInterval(Signposts.launch, launchInterval, "\(launch.opening.name)")
            }
            // Links that launched the app open once the launch focus is done, so the search field
            // never comes up over their page. They take their side-pane ticket now, so a pane the
            // user chooses meanwhile drops only their pane step.
            self?.browserIsUp = true
            self?.stampPendingCommandTickets()
            self?.openNewWindowRequest()
            self?.performPendingCommands()
            self?.performPendingImport()
            // This runs before the first frame is committed (`viewIsAppearing`): Messages and the
            // update intro's check wait for it.
            LaunchFirstFrame.afterFirstFrame { [weak self] in
                self?.meetMessages()
                self?.updateIntroAfterFirstFrame()
            }
        }
        // A launch for a link from outside: Messages left in the pane stays closed.
        browser.launchWillOpen(pendingCommands.map(\.command))
        // The navigation controller gives the page buttons a place in the system's vertical bar
        // (iPhone Duo).
        // Under the launch splash the keyboard waits for the dive. Set before the window shows: the
        // field takes focus as the view appears.
        if let launchSplash {
            browser.holdLaunchKeyboard()
            launchSplash.onOpening = { [weak browser] in browser?.releaseLaunchKeyboard() }
            beginUpdateIntroAttempt(browser: browser, window: window)
        }
        let navigation = UINavigationController(rootViewController: browser)
        navigation.setNavigationBarHidden(true, animated: false)
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        TestIsolationMarker.install(in: window)
        self.window = window
        self.browser = browser
        services.register(browser)
        browser.onProfileDatabaseChange = { [services] database in services.followFavorites(of: database) }
        LaunchFirstFrame.endAtNextFrame()
        attachDatabase(to: browser)
        #if DEBUG
        // Debug arguments: `-PlainOpen <url>,<url>` (`-PlainOpenPrivate` in private tabs),
        // `-PlainSplit`, `-PlainTabLayout above|left|right` and
        // `-PlainSidebar rail|expanded|hidden` (not saved): Duo states the simulator reaches only
        // through Device Hub.
        let arguments = ProcessInfo.processInfo.arguments
        func value(after flag: String) -> String? {
            arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        }
        guard newWindowRequest == nil else { return }
        let pages = value(after: "-PlainOpen")?.split(separator: ",").compactMap { URL(string: String($0)) } ?? []
        if arguments.contains("-PlainPrivate") {
            browser.debugOpenPrivate(pages)
        } else {
            let privatePages = value(after: "-PlainOpenPrivate")?.split(separator: ",").compactMap { URL(string: String($0)) } ?? []
            browser.debugSetUp(
                open: pages, privatePages: privatePages, split: arguments.contains("-PlainSplit"),
                tabLayout: value(after: "-PlainTabLayout"),
                sidebar: value(after: "-PlainSidebar")
            )
        }
        if let delay = value(after: "-PlainSidebarWalk").flatMap(Double.init) { browser.debugSidebarWalk(after: delay) }
        if let delay = value(after: "-PlainPrivateWalk").flatMap(Double.init) {
            browser.debugPrivateWalk(after: delay, page: value(after: "-PlainPrivateWalkPage").flatMap { URL(string: $0) })
        }
        browser.debugSlowMotion()
        if let delay = value(after: "-PlainSidebarToggleAfter").flatMap(Double.init) { browser.debugSidebarToggle(after: delay) }
        if let delay = value(after: "-PlainMessagesGlyphAfter").flatMap(Double.init) { browser.debugMessagesGlyph(after: delay) }
        browser.debugMessagesTaps(value(after: "-PlainMessagesTaps"))
        if let delay = value(after: "-PlainListenAfter").flatMap(Double.init) { browser.debugListen(after: delay) }
        browser.debugSidePane(value(after: "-PlainSidePane"), find: value(after: "-PlainFind"))
        browser.debugNewWindow(value(after: "-PlainNewWindow"))
        browser.debugTopWalk(value(after: "-PlainTopWalk"), step: value(after: "-PlainTopWalkStep").flatMap(Double.init))
        #endif
    }

    #if DEBUG
    /// `-PlainWindowSize <width>x<height>` (Debug builds): holds the window at that size in points,
    /// where the system lets windows resize (the device matrix's iPad rows).
    private static func debugWindowSize(_ scene: UIWindowScene, arguments: [String]) {
        guard let index = arguments.firstIndex(of: "-PlainWindowSize"), arguments.indices.contains(index + 1) else { return }
        let values = arguments[index + 1].split(separator: "x").compactMap { Double($0) }
        guard values.count == 2, let restrictions = scene.sizeRestrictions else { return }
        let size = CGSize(width: values[0], height: values[1])
        restrictions.minimumSize = size
        restrictions.maximumSize = size
    }
    #endif

    // MARK: Launch and return (docs/state-rules.md, "Launch and return")

    /// One per window, so its picture writes stay in order.
    private func launchMemory(for windowID: UUID?) -> LaunchMemory {
        if let memory = currentMemory, memory.windowID == windowID { return memory }
        let memory = LaunchMemory(directory: options.launchDirectory, windowID: windowID)
        currentMemory = memory
        return memory
    }

    /// The first frame's screen: search with no last tab or with a command to do; else the last
    /// tab, or a fresh search over it after a long time away. A scene without a window id takes the
    /// page any window left last only when it is the app's one scene, and then restores that
    /// window, so the picture and the restored tab agree.
    private func launchPlan(for windowID: UUID?) -> LaunchPlan {
        let onlyScene = UIApplication.shared.connectedScenes.count <= 1
        let memory = launchMemory(for: windowID)
        guard pendingCommands.isEmpty, newWindowRequest == nil, windowID != nil || onlyScene, let hint = memory.hint,
              // A known window that never left a hint gets no other window's page.
              windowID == nil || hint.windowID == windowID else { return .search }
        let opening = LaunchRules.opening(hint: hint, now: options.now)
        // A page that had not painted when it was left has no picture: the paper, no decode.
        return LaunchPlan(opening: opening, hint: hint, picture: hint.picture.isEmpty ? nil : memory.startDecodingPicture(for: hint))
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        guard let windowScene = scene as? UIWindowScene else { return }
        services.commentMentionScenes.recordActive(windowScene)
        takeCommandInbox(in: windowScene)
        launchSplash?.sceneDidBecomeActive()
        updateIntroSceneBecameActive()
        browser?.sceneDidBecomeActive()
        browser?.privateSceneDidBecomeActive()
    }

    private func takeCommandInbox(in windowScene: UIWindowScene) {
        CommandInbox.shared.handler = { [weak self, weak windowScene] command in
            guard let self, let windowScene else { return }
            self.receive([command], in: windowScene)
        }
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
        // Pushes from iCloud can be late: a return to Plain looks for other devices' changes.
        services.cloudSync?.fetchSoon()
        services.importShareSaves()
        // Locked while away: the locked screen takes the cover's place before the first frame.
        browser?.privateSceneWillEnterForeground()
        guard let leftAt, let browser else { return }
        self.leftAt = nil
        browser.appDidReturn(awayFrom: leftAt, now: options.now)
    }

    // MARK: Links, intents and Handoff

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        // iOS sends another app's web links only to the default browser.
        DefaultBrowserStatus.recordLinkFromAnotherApp(URLContexts.map(\.url))
        receive(Self.commands(urls: URLContexts.map(\.url), activities: []), in: scene)
    }

    /// A page continued from another device, or another browser's data for an import.
    func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
        if receiveBrowserData(userActivity, in: scene) { return }
        receive(Self.commands(urls: [], activities: [userActivity]), in: scene)
    }

    /// The system's import (BrowserKit): the person picked Plain in an import sheet. A cold launch
    /// keeps the token until the browser is up.
    private static func importToken(in activity: NSUserActivity) -> UUID? {
        guard activity.activityType == BEBrowserDataImportManager.userActivityType else { return nil }
        return activity.userInfo?[BEBrowserDataImportManager.importTokenUserInfoKey] as? UUID
    }

    private func receiveBrowserData(_ activity: NSUserActivity, in scene: UIScene) -> Bool {
        guard let token = Self.importToken(in: activity) else { return false }
        UpdateIntroAttempt.shared.commandArrived()
        IntroMusic.commandArrived()
        launchSplash?.end()
        if let browser, !browser.isOutOfItsWindow {
            browser.receiveBrowserData(token: token)
        } else {
            pendingImportToken = token
            if browserIsUp { return clearFullScreen() }
            if let windowScene = scene as? UIWindowScene, introWindow != nil {
                introGivesWay()
                showBrowser(in: windowScene)
            }
        }
        return true
    }

    /// The intro gives way, unseen, and comes back on the next launch. The window's side-pane
    /// ticket is captured as each command is received.
    func receive(_ commands: [PlainCommand], in scene: UIScene) {
        guard !commands.isEmpty else { return }
        // A link always wins: an update intro and the splash give way at once.
        UpdateIntroAttempt.shared.commandArrived()
        launchSplash?.end()
        let ticket = browser?.sidePaneTicket()
        // Before the browser's first layout (a cold launch's late intent): a pane left on Messages
        // stays closed for its link.
        browser?.launchWillOpen(commands)
        for command in commands {
            pendingCommands.append(PendingCommand(command: command, ticket: ticket))
        }
        if let browser, !browser.isOutOfItsWindow {
            performPendingCommands()
            return
        }
        if browserIsUp {
            clearFullScreen()
            return
        }
        guard let windowScene = scene as? UIWindowScene, introWindow != nil else { return }
        introGivesWay()
        showBrowser(in: windowScene)
    }

    /// The intro's window goes at once, and a finish already on its way brings up nothing more.
    private func introGivesWay() {
        (introWindow?.rootViewController as? IntroViewController)?.onFinish = nil
        introWindow?.isHidden = true
        introWindow = nil
    }

    /// Gives commands received before a browser existed the window's side-pane ticket, as it
    /// becomes interactive.
    private func stampPendingCommandTickets() {
        guard let browser, !pendingCommands.isEmpty else { return }
        let ticket = browser.sidePaneTicket()
        for index in pendingCommands.indices where pendingCommands[index].ticket == nil {
            pendingCommands[index].ticket = ticket
        }
    }

    /// Under a full screen (a camera, a scanner) nothing can open: it closes, and what waits goes
    /// then.
    @discardableResult
    private func clearFullScreen() -> Bool {
        browser?.clearScreen { [weak self] in
            self?.performPendingCommands()
            self?.performPendingImport()
        }
        return true
    }

    private func performPendingImport() {
        guard let browser, let token = pendingImportToken else { return }
        pendingImportToken = nil
        browser.receiveBrowserData(token: token)
    }

    /// In order. A search, and what follows it, waits until the saved engine is in, so it never
    /// goes to the default engine by mistake.
    private func performPendingCommands() {
        guard let browser, !pendingCommands.isEmpty else { return }
        // Before the links: a comment's link (`/c#`) finds Site Comments.
        meetMessages()
        while let pending = pendingCommands.first {
            if case .search = pending.command, !addressBarReady { return }
            pendingCommands.removeFirst()
            // The command's page is the change: the intro's ending stops ringing.
            IntroMusic.commandArrived()
            let ticket = pending.ticket ?? browser.sidePaneTicket()
            switch pending.command {
            case .openChat(let conversationID, let messageID, let accountTag):
                Signposts.signposter.emitEvent(Signposts.systemCommand, "\(pending.command.signpostName, privacy: .public)")
                browser.inOrder { [services] in
                    services.openMessagesFromLink(
                        conversationID: conversationID, messageID: messageID, accountTag: accountTag, browser: browser, ticket: ticket
                    )
                }
            case .openMessages:
                Signposts.signposter.emitEvent(Signposts.systemCommand, "\(pending.command.signpostName, privacy: .public)")
                browser.inOrder { [services] in
                    services.openMessagesFromLink(conversationID: nil, messageID: nil, browser: browser, ticket: ticket)
                }
            default:
                browser.perform(pending.command, fromOutside: true, cause: .late(ticket, door: "system.command"))
            }
        }
    }

    /// Once per process and once per window: after the first frame, or sooner when a link opens and
    /// might need Site Comments.
    private func meetMessages() {
        guard let browser else { return }
        services.startMessages()
        services.connectMessages(to: browser)
    }

    private func openNewWindowRequest() {
        guard let browser, let request = newWindowRequest else { return }
        newWindowRequest = nil
        guard let url = request.url else { return }
        meetMessages()
        browser.openInThisWindow(url, isPrivate: request.isPrivate, cause: .late(browser.sidePaneTicket(), door: "newWindow"))
    }

    private static func commands(urls: [URL], activities: [NSUserActivity]) -> [PlainCommand] {
        // Passport's own-scheme links travel as an open command, so they wait for the browser like
        // any link.
        urls.compactMap { url in PassportLink.isPassportLink(url) ? .open(url, from: .otherApp) : PlainLink.command(from: url) }
            + activities.compactMap(SystemActivity.command(from:))
    }

    func sceneWillResignActive(_ scene: UIScene) {
        launchSplash?.sceneDidLeave()
        updateIntroSceneLeft()
        // Private tabs are covered before the system's snapshot (the app switcher).
        browser?.privateSceneWillResignActive()
        // Final once the saved tabs are in; written each time so the next launch finds it.
        guard let session else { return }
        SceneState.set(session.windowID.uuidString, forKey: Windows.windowIDKey, in: scene.session)
        browser?.rememberForLaunch(in: launchMemory(for: session.windowID))
    }

    /// The scene's window id (`SceneState`: never the owner's scene state in an isolated run).
    private static func savedWindowID(of sceneSession: UISceneSession) -> UUID? {
        SceneState.string(forKey: Windows.windowIDKey, in: sceneSession).flatMap(UUID.init(uuidString:))
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        // This window shows nothing now; another may stay in front (iPad, the Duo's two screens).
        browser?.privateSceneDidLeave()
        // Also a scene that goes to the background without ever becoming active: its splash never
        // plays.
        launchSplash?.sceneDidLeave()
        if let scene = scene as? UIWindowScene { LaunchSplash.prepareNextStart(in: scene) }
        updateIntroSceneLeft()
        updateIntroSceneEnteredBackground()
        guard browserShown else { return }
        services.cloudSync?.willEnterBackground()
        leftAt = Date()
        let data = addressBarData
        Task { await data.flush() }
        // The pool saves every tab's page state on its own (willResignActive); this is the tab
        // list.
        guard let session else { return }
        Task { await session.saveTabs() }
    }

    /// The browser hears about the database once the address bar and the sheets have it.
    private func attachDatabase(to browser: BrowserViewController) {
        let services = services
        let data = addressBarData
        let sheets = sheets
        let profiles = session?.profileData
        Task(priority: .userInitiated) { [weak self] in
            guard let database = await services.openedDatabase() else {
                self?.addressBarIsReady()
                return
            }
            await data.attach(database) { await profiles?.database(for: $0) }
            sheets.attach(database)
            browser.addressBarDataDidChange()
            TestIsolationMarker.storeIsReady()
            self?.addressBarIsReady()
        }
    }

    private func addressBarIsReady() {
        addressBarReady = true
        guard let browser, !pendingCommands.isEmpty else { return }
        if !browser.isOutOfItsWindow { performPendingCommands() } else if browserIsUp { clearFullScreen() }
    }

    /// Its window stays in the app's tabs, so the scene comes back to it; the app delegate closes
    /// it if the session is discarded.
    func sceneDidDisconnect(_ scene: UIScene) {
        services.commentMentionScenes.remove(scene)
        launchSplash?.sceneDidLeave()
        if showedIntro || showedUpdateIntro { IntroMusic.introSceneDisconnected() }
        UpdateIntroAttempt.shared.sceneDisconnected(self)
        if let sceneID = updateIntroCoveredScene {
            updateIntroCoveredScene = nil
            BrowserViewController.setSceneCover(.updateIntro, in: sceneID, covered: false)
        }
        CommandInbox.shared.handler = nil
        browser?.privateSceneDidLeave()
        session?.sceneDidDisconnect()
    }
}

/// Ends `launch.firstFrame` at the first display-link callback after the first window became
/// visible.
@MainActor
private enum LaunchFirstFrame {
    private static var pending = true
    static var launchEnded = false
    private static var ended = false
    private static var waiting: [@MainActor () -> Void] = []

    /// Runs `work` on the main queue's next turn after the first frame, so nothing in it counts in
    /// `launch.firstFrame` or delays that frame.
    static func afterFirstFrame(_ work: @escaping @MainActor () -> Void) {
        guard ended else { return waiting.append(work) }
        work()
    }

    static func endAtNextFrame() {
        guard pending else { return }
        pending = false
        let link = CADisplayLink(target: Tick.shared, selector: #selector(Tick.fire(_:)))
        link.add(to: .main, forMode: .common)
    }

    @MainActor
    private final class Tick: NSObject {
        static let shared = Tick()

        @objc func fire(_ link: CADisplayLink) {
            link.invalidate()
            Signposts.signposter.endInterval(Signposts.launchFirstFrame, launchFirstFrameInterval)
            ended = true
            let work = waiting
            waiting = []
            DispatchQueue.main.async {
                for item in work { item() }
            }
        }
    }
}

/// Where the database lives, and the test-only launch arguments. The isolation arguments
/// (`TestIsolation`) work in every configuration, so a Release perf run on a real phone uses
/// throwaway state too. The seeds are Debug only.
nonisolated struct LaunchOptions: Sendable {
    /// `-PlainInMemoryStore`: a fresh, empty database (UI tests).
    let inMemory: Bool
    /// `-PlainSeedFavorites`.
    var seedFavorites = false
    /// `-PlainSeedArchive`: a few archived tabs across Today, Yesterday, This Week and Earlier.
    var seedArchive = false
    /// `-PlainSeedFullArchive`: `FixedChoices.archivedTabLimit` archived tabs, to measure the
    /// Archive screen at its largest.
    var seedFullArchive = false
    /// `-PlainSeedHistory`.
    var seedHistory = false
    /// `-PlainFakeOtherDevices`: two other devices with open tabs, as iCloud sync would have
    /// fetched them.
    var seedOtherDevices = false
    /// `-PlainSyncTracking` (isolated runs only): change tracking without iCloud, so a perf run
    /// measures what the triggers cost.
    var syncTracking: Bool { TestIsolation.isActive && ProcessInfo.processInfo.arguments.contains("-PlainSyncTracking") }
    /// `-PlainSeedSitePermissions <site> camera=true,location=false`: remembered answers for one
    /// origin.
    /// A local page can't reach WebKit's prompts, which need a secure page.
    var seedSitePermissions: (site: String, answers: [(String, Bool)])?
    /// `-PlainTestStore`: a database and tab state on disk in a temporary folder that survives
    /// relaunches; `-PlainResetStore` empties it first.
    let resetStore: Bool
    /// `-PlainAwayOffset <seconds>`: the clock of the launch and return rules and the tabs runs
    /// this far ahead. Debug only.
    var awayOffset: TimeInterval = 0

    init(arguments: [String]) {
        #if DEBUG
        seedFavorites = arguments.contains("-PlainSeedFavorites")
        seedArchive = arguments.contains("-PlainSeedArchive")
        seedFullArchive = arguments.contains("-PlainSeedFullArchive")
        seedHistory = arguments.contains("-PlainSeedHistory")
        seedOtherDevices = arguments.contains("-PlainFakeOtherDevices")
        if let index = arguments.firstIndex(of: "-PlainSeedSitePermissions"), arguments.indices.contains(index + 2) {
            let answers = arguments[index + 2].split(separator: ",").compactMap { pair -> (String, Bool)? in
                let parts = pair.split(separator: "=")
                guard parts.count == 2 else { return nil }
                return (String(parts[0]), parts[1] == "true")
            }
            seedSitePermissions = (arguments[index + 1], answers)
        }
        if let index = arguments.firstIndex(of: "-PlainAwayOffset"), arguments.indices.contains(index + 1) {
            awayOffset = TimeInterval(arguments[index + 1]) ?? 0
        }
        #endif
        inMemory = TestIsolation.mode == .inMemory
        resetStore = TestIsolation.resetRequested
        directory = TestIsolation.directory
            ?? URL.applicationSupportDirectory.appending(path: "Plain", directoryHint: .isDirectory)
    }

    let directory: URL

    /// A path only: nothing touches the disk until the first save.
    var tabStateDirectory: URL { directory.appending(path: "TabState", directoryHint: .isDirectory) }

    /// Where profiles other than Personal keep their data; in memory for an in-memory run.
    var profileData: ProfileDataLocation { ProfileDataLocation(directory: inMemory ? nil : directory) }

    var now: Date { Date().addingTimeInterval(awayOffset) }

    /// A folder of its own beside the thumbnails, whose pruning only looks at the top level.
    var launchDirectory: URL {
        let thumbnails = thumbnailDirectory ?? URL.cachesDirectory.appending(path: "Thumbnails", directoryHint: .isDirectory)
        return thumbnails.appending(path: "Launch", directoryHint: .isDirectory)
    }

    /// Nil: the pool's Caches/Thumbnails. Launch prunes thumbnails no tab in the database names, so
    /// a test store must never share the user's.
    var thumbnailDirectory: URL? { TestIsolation.folder("Thumbnails") }

    @concurrent func makeDatabase() async throws -> AppDatabase {
        if inMemory { return try AppDatabase.inMemory() }
        if resetStore { try? FileManager.default.removeItem(at: directory) }
        return try await AppDatabase.open(
            at: directory.appending(path: "Plain.sqlite"), tabStateDirectory: tabStateDirectory
        )
    }

    @concurrent func seed(_ database: AppDatabase) async {
        if let seedSitePermissions {
            for (permission, allowed) in seedSitePermissions.answers {
                try? await database.setSitePermission(allowed, permission, forSite: seedSitePermissions.site)
            }
        }
        if seedArchive {
            // Hours before the start of today, so each lands in its section whatever time the run
            // starts.
            let today = Calendar.current.startOfDay(for: Date())
            let pages: [(String, String, Double)] = [
                ("https://www.theverge.com/tech", "The Verge — Tech", -0.02),
                ("https://en.wikipedia.org/wiki/Liquid_glass", "Liquid glass — Wikipedia", 4),
                ("https://developer.apple.com/documentation/webkit", "WebKit | Apple Developer Documentation", 10),
                ("https://news.ycombinator.com/item?id=1", "Show HN: A plain browser", 50),
                ("https://www.nytimes.com/section/food", "Food — The New York Times", 100),
                ("https://arc.net/blog/farewell", "A farewell to Arc", 230),
                ("https://www.apple.com/iphone/", "iPhone - Apple", 400),
            ]
            for (address, title, hours) in pages {
                let date = min(Date(), today.addingTimeInterval(-hours * 3600))
                let entry = TabEntry(url: URL(string: address), title: title, createdAt: date, lastActiveAt: date)
                database.tabSession.enqueue(.archive([entry], at: date))
            }
            await database.tabSession.flush()
        }
        if seedFullArchive {
            let count = FixedChoices.archivedTabLimit
            let step = FixedChoices.archivedTabLifetime / Double(count + 1)
            let entries = (0 ..< count).map { index in
                let date = Date().addingTimeInterval(-step * Double(index + 1))
                return (TabEntry(
                    url: URL(string: "https://example.com/archive/\(index)"), title: "Archived page \(index)",
                    createdAt: date, lastActiveAt: date
                ), date)
            }
            for (entry, date) in entries { database.tabSession.enqueue(.archive([entry], at: date)) }
            await database.tabSession.flush()
        }
        if seedHistory {
            let pages: [(String, String, Double)] = [
                ("https://www.apple.com/iphone/", "iPhone - Apple", 1),
                ("https://arc.net/blog/farewell", "A farewell to Arc", 2),
                ("https://www.nytimes.com/section/food", "Food — The New York Times", 5),
                ("https://en.wikipedia.org/wiki/Liquid_glass", "Liquid glass — Wikipedia", 9),
                ("https://developer.apple.com/documentation/webkit", "WebKit | Apple Developer Documentation", 26),
            ]
            for (address, title, hours) in pages.reversed() {
                guard let url = URL(string: address) else { continue }
                await database.historyRecorder.record(
                    HistoryVisit(url: url, title: title, visitedAt: Date().addingTimeInterval(-hours * 3600), kind: .typed)
                )
            }
            await database.historyRecorder.flush()
        }
        if seedOtherDevices {
            let tabs: [(String, String, Double)] = [
                ("https://en.wikipedia.org/wiki/Liquid_glass", "Liquid glass — Wikipedia", 5),
                ("https://www.nytimes.com/section/food", "Food — The New York Times", 40),
                ("https://developer.apple.com/documentation/webkit", "WebKit | Apple Developer Documentation", 300),
            ]
            let pad = tabs.map {
                DeviceTab(url: URL(string: $0.0)!, title: $0.1, profileID: Profile.defaultID, lastActiveAt: Date().addingTimeInterval(-$0.2 * 60))
            }
            try? await database.saveOtherDevice(OtherDevice(id: "fake-pad", name: "Abe's iPad", kind: .pad, updatedAt: Date(), tabs: pad))
            let phone = [DeviceTab(
                url: URL(string: "https://arc.net/blog/farewell")!, title: "A farewell to Arc", profileID: Profile.defaultID,
                lastActiveAt: Date().addingTimeInterval(-3600))]
            try? await database.saveOtherDevice(OtherDevice(
                id: "fake-phone", name: "Abe's iPhone", kind: .phone, updatedAt: Date().addingTimeInterval(-3600), tabs: phone))
        }
        guard seedFavorites else { return }
        let pages: [(String, String)] = [
            ("https://en.wikipedia.org", "Wikipedia"),
            ("https://news.ycombinator.com", "Hacker News"),
            ("https://github.com", "GitHub"),
            ("https://developer.apple.com", "Apple Developer"),
            ("https://www.theverge.com", "The Verge"),
        ]
        for (address, title) in pages {
            guard let url = URL(string: address) else { continue }
            _ = try? await database.addFavorite(url: url, title: title)
        }
    }
}

/// The safety net's app side: in an isolated test run every window carries an invisible
/// accessibility element (`TestIsolation.markerIdentifier`). The UI tests stop at once when it is
/// missing, so a build that ignored the isolation arguments can't touch the user's data. Its value
/// also says when the store is ready (`TestIsolation.storeReadyValue`).
@MainActor
enum TestIsolationMarker {
    private static let markers = NSHashTable<UIView>.weakObjects()
    private static var storeReady = false
    /// `keys:N`: a UI test can tell a key the simulator never delivered from one Plain ignored.
    private static var keyEvents = 0
    /// `swiping:1` while a tab switch is running or queued: a UI test sends its next key after it.
    private static var switching = false
    /// `queued:N`: Next Tab / Previous Tab presses that waited behind a running switch.
    private static var queuedPresses = 0
    /// `ev:name=N;...`: the moments UI tests wait on (`TestIsolation.note`).
    private static var events: [String: Int] = [:]

    static func install(in window: UIWindow) {
        guard TestIsolation.isActive else { return }
        let marker = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        marker.isUserInteractionEnabled = false
        marker.isAccessibilityElement = true
        marker.accessibilityIdentifier = TestIsolation.markerIdentifier
        marker.accessibilityLabel = "Test isolation"
        marker.accessibilityValue = value
        window.addSubview(marker)
        markers.add(marker)
        HapticSetup.installLog(in: window)
        BarLog.install(in: window)
        SoundtrackLog.install(in: window)
        #if DEBUG
        BrowserWindow.keyEventReached = {
            keyEvents += 1
            for marker in markers.allObjects { marker.accessibilityValue = value }
        }
        BrowserWindow.tabSwitchChanged = { now in
            switching = now
            for marker in markers.allObjects { marker.accessibilityValue = value }
        }
        TestIsolation.noted = { event in
            events[event, default: 0] += 1
            for marker in markers.allObjects { marker.accessibilityValue = value }
        }
        BrowserWindow.tabSwitchQueued = {
            queuedPresses += 1
            for marker in markers.allObjects { marker.accessibilityValue = value }
        }
        #endif
    }

    static func storeIsReady() {
        guard TestIsolation.isActive, !storeReady else { return }
        storeReady = true
        for marker in markers.allObjects { marker.accessibilityValue = value }
    }

    private static var value: String {
        let mode = TestIsolation.mode.rawValue
        let base = storeReady ? "\(mode) \(TestIsolation.storeReadyValue)" : mode
        #if DEBUG
        return "\(base) keys:\(keyEvents) swiping:\(switching ? 1 : 0) queued:\(queuedPresses) ev:\(events.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ";"))"
        #else
        return base
        #endif
    }
}
