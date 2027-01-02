#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import os
import PerfSignposts
import Reader
import Storage
import UIKit
import WebEngine
import WebKit

/// The browser's root screen: the page, the URL pill, the page's buttons, and the search sheet the pill
/// grows into (`+SearchSheet`).
///
/// Launch order (docs/state-rules.md, "Launch and return"):
/// 1. The first frame shows what `LaunchPlan` says (`+Launch`): the search sheet with the keyboard up, the
///    last tab's picture and the resting bar, or a fresh search over that picture.
/// 2. After that frame the pool warms one offscreen web view (`BrowserSession.start()`) and the last
///    session's tab comes back under the picture or the sheet.
/// 3. The first submitted address goes to that tab, or to a new one that gets the warm web view.
///
/// Embed it in a `UINavigationController` with a hidden navigation bar: where the system has a vertical bar
/// (iPhone Duo), the page buttons are the navigation controller's toolbar items and go into that bar.
public final class BrowserViewController: UIViewController, UITextFieldDelegate, UIScrollViewDelegate,
    UIAdaptivePresentationControllerDelegate {
    let session: BrowserSession
    let data: any AddressBarData
    let sheets: FeatureSheets
    /// The window moved to another profile and its history database is open: the app points the widgets and
    /// Shortcuts at that profile's favorites.
    public var onProfileDatabaseChange: ((AppDatabase) -> Void)?
    private let onLaunchReady: () -> Void

    /// One pane, or two in a split on the Duo's inner screen (`+Panes`).
    let panes = PanesController()
    let duo = DuoUIState()
    #if DEBUG
    /// `-PlainChromeProbe` (`+ChromeProbe`).
    weak var chromeProbe: ChromeProbe?
    #endif
    let sidePaneUI = SidePaneUIState()
    let gestureUI = GestureUIState()
    /// Where the focused pane's tab is attached: what the chrome, the bar swipe, the gallery's zoom and the
    /// reader act on.
    var webContainer: UIView { panes.slots[session.tabs.focusedPane].container }
    /// Clips the page and the bar swipe's neighbour, so neither shows under the system's bar while they slide.
    var pageClip: UIView { panes.slots[session.tabs.focusedPane].clip }
    /// The pill and the button bar as one glass surface. It covers the view but takes no touches of its own.
    let chromeGlass = Glass.makeContainer(spacing: ChromeGeometry.glassMergeSpacing)
    let pill = AddressPill()
    let buttonBar = ButtonBar()
    /// Orders the pill and the button bar for VoiceOver.
    let barRow = ChromeRowView()
    let sheet = SearchSheet()
    let pullIndicator = PullIndicator()
    /// Under the system's vertical bar (the Duo's outer screen).
    let verticalBarGround = VerticalBarGround()
    /// Watches the page's edge color, which the ground shows (`+VerticalBar`).
    var verticalBarPageColor: NSKeyValueObservation?
    weak var verticalBarPage: WKWebView?
    weak var verticalBarContainer: UIView?
    /// The bottom-edge strip a hidden bar leaves behind: a tap there brings the bar back. It takes touches only
    /// while the bar is hidden.
    let revealEdge = UIView()
    var barItems: [PageButton: UIBarButtonItem] = [:]
    var shownBarItems: Set<PageButton> = []
    /// Every change to the bars' items goes through it: held while a press is on a bar or one of its menus
    /// shows, so neither is taken away.
    let barGate = BarItemGate()
    private var watchedBars: [ObjectIdentifier] = []
    private var barWatchers: [BarTouchWatcher] = []
    private var barGateObserver: NSObjectProtocol?

    /// The tab on screen; `TabStore` owns the list.
    var currentTab: Tab?
    let engineUI = EngineUIState()
    let hiddenItemsUI = HiddenItemsUIState()
    let autoFillUI = AutoFillUIState()
    /// Made when the window first shows (`+HiddenItems`).
    var fullPageScreenshots: FullPageScreenshots?
    #if DEBUG
    /// UI tests' stand-in for the screenshot editor.
    var fullPageProbe: FullPageProbe?
    /// The Messages proofs (`-PlainProofs`, isolated runs only; `Proofs/`).
    var proofs: ProofsController?
    /// Unit tests only: called at the end of `tabSwitchStateDidChange()`.
    var onMenusRefreshedForTests: (() -> Void)?
    #endif
    let messagesUI = MessagesShellState()
    let inAppNoticeUI = InAppNoticeUIState()
    let summaryUI = SummaryUIState()
    let listenUI = ListenUIState()
    let framelessUI = FramelessUIState()
    let siteCommentsUI = SiteCommentsUIState()
    let pagePackageUI = PagePackageUIState()
    let tabsUI = TabsUIState()
    let darkPagesUI = DarkPagesUIState()
    let launchUI = LaunchUIState()
    let privateLockUI = PrivateLockUIState()
    let modeFillUI = ModeFillUIState()
    let focusUI = AddressFocusState()
    let helpPlacesUI = HelpPlacesUIState()
    /// The last favorite and reading list answer, for rebuilding the open page sheet.
    var lastPageMarks: PageMarks?
    weak var pageSheet: PageSheetController?
    /// What the page sheet's popover hangs from, for what it hands on (Share).
    weak var pageSheetAnchor: UIView?
    /// The window's size classes changed with the page menu or Save Package's card open.
    private var popoverTurned = false
    /// Signpost: More's tap to the sheet at rest.
    private var pageSheetShow: OSSignpostIntervalState?
    /// Show Tabs asked for before the saved tabs were in (a cold launch from Siri): runs once they are.
    var showTabsAwaitingSession = false
    var showTabsTicket: IntentGate.Ticket?
    /// What commands from outside do once nothing covers the browser, in order (`+System`).
    var waitingForClearScreen: [() -> Void] = []
    /// The rules last applied (`updateButtons`), for hot paths that must not walk the tab list on every scroll
    /// callback.
    var rules = ControlRules(ChromeState())
    let importUI = ImportUI()

    // Layout.
    private var pillOnBar: NSLayoutConstraint!
    private var pillOnEdge: NSLayoutConstraint!
    /// The pill as the open sheet's field, from the root view's top.
    private var pillOpenTop: NSLayoutConstraint!
    /// The chrome's row: the lane less its margins, at most 640 pt, centered.
    let chromeRow = UILayoutGuide()
    /// The pill's frame as the root view's layout has it. The pill sits two levels down, where a frame is
    /// applied only after the root view's own pass; the guide is right in `viewDidLayoutSubviews` too.
    let pillFrameGuide = UILayoutGuide()
    /// Activated again when the button bar comes back after a vertical bar.
    private var buttonBarConstraints: [NSLayoutConstraint] = []
    private var pillSpansRow: NSLayoutConstraint!
    private var pillBesideBar: NSLayoutConstraint!
    private var barSpansRow: NSLayoutConstraint!
    /// Off while the top bar holds the pill.
    private var pillOnRowLeading: NSLayoutConstraint!
    /// The pill between the phone bar's capsules (`usesSingleRow`). Collapsed, its glass spans the row while its
    /// frame stays here (`ChromeGeometry.phoneBarPill`).
    private var pillInSingleRow: [NSLayoutConstraint] = []
    /// What the last layout pass placed the collapsed phone bar from.
    private var phoneBarPillInputs: [CGFloat] = []
    /// Forward's place waits for the fingers on the phone bar to lift (`updateButtons`).
    let barTouches = BarTouchTracker()
    /// The taught swipe up never starts under a finger.
    let screenTouches = ScreenTouchTracker()
    let switcherHint = SwitcherHint()
    var forwardWaitsForLift = false
    private var isApplyingEditingLayout = false
    private(set) var geometry = ChromeGeometry(viewHeight: 0, safeBottom: 0, hasButtonBar: true)
    private(set) var usesVerticalBar = false

    // State.
    private(set) var isEditingAddress = true
    private var didFocusAtLaunch = false
    private var didWarmUp = false
    /// The first frame is on the screen. What nobody can see before it waits for it (docs/decisions.md,
    /// "Launch: what the first frame doesn't need").
    private(set) var isPastFirstFrame = false
    /// The window became active before the first frame: its layout pass runs right after it.
    var relaysOutAfterFirstFrame = false
    let sheetUI = SearchSheetUIState()
    let defaultAsk = DefaultAskState()
    private var collapse = ChromeCollapse()
    private var collapseInterval: OSSignpostIntervalState?
    /// Frame by frame, so a drag can take the bar from where it is on screen.
    private let snap = SpringDriver(spring: Motion.toolbarSnap)
    private var snapInterval: OSSignpostIntervalState?
    /// The resting state the page's bottom inset follows, and a change waiting for a bounce.
    private var pageInset = PageInsetState()
    /// Weak keys: a web view's scroll view leaves with it.
    let pageMarks = NSMapTable<UIScrollView, PageScrollMark>.weakToStrongObjects()
    /// Where each shown page was when the window started to turn.
    let turnAnchors = NSMapTable<UIScrollView, PageTurnAnchor>.weakToStrongObjects()
    /// So a release meant for one hold never ends a newer one (`PageScrollMark.holdGeneration`).
    private var pageHolds = 0
    private var expandOnRelease = false
    /// The bar came back at the page's end while the finger was down: the end, before the inset grew, to rise
    /// from once it lifts.
    private var riseFromEnd: CGFloat?
    /// So only the newest Reduce Motion crossfade ends the snap.
    private var crossfades = 0
    private var crossfadeTarget: CGFloat?
    var isChromeSnapping: Bool { barHeading != nil || crossfadeTarget != nil }
    /// Where the bar is springing to, on its own spring or along with frameless's paper.
    private var barHeading: CGFloat? { framelessUI.barTarget ?? (snap.isRunning ? snap.target : nil) }
    private var pullTracker = PullToRefreshTracker()
    /// Once per pull, past half the threshold.
    private var pullHapticPrepared = false
    private var suggestionTask: Task<Void, Never>?
    private var sheetClosed = SheetCloseAction()

    /// - Parameters:
    ///   - launch: what the first frame opens to (`LaunchRules.opening`).
    ///   - onLaunchReady: called once, when the first screen is ready: the field first responder, or the last
    ///     tab's picture and resting bar in place.
    public init(
        session: BrowserSession, data: any AddressBarData, sheets: FeatureSheets, launch: LaunchPlan = .search,
        onLaunchReady: @escaping () -> Void
    ) {
        self.session = session
        self.data = data
        self.sheets = sheets
        self.onLaunchReady = onLaunchReady
        super.init(nibName: nil, bundle: nil)
        launchUI.plan = launch
        session.pool.host = self
        startPostFrames()
        (session.translator as? AppleTranslator)?.presenter = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: Building

    override public func loadView() {
        let root = BrowserRootView()
        // Before a touch is hit-tested: the taught swipe up gives the page back, and the address is where it
        // rests.
        root.touchLanding = { [weak self] in
            self?.switcherHint.touchLanding()
            self?.stopFramelessDip()
        }
        view = root
    }

    override public func viewDidLoad() {
        super.viewDidLoad()
        Paper.apply(to: view)
        view.tintColor = Palette.accent
        // The switcher shows the status items whatever the bar behind it is doing.
        tabsUI.onGalleryChange = { [weak self] in
            guard let self else { return }
            reconcileStatusItems()
            if sidePaneUI.holdsStatusItems { setNeedsStatusBarAppearanceUpdate() }
        }
        startPrivateLock()
        installAutoFill()
        defer { updateStartScreen() }

        panes.install(in: self)
        for subview in [panes.view, pullIndicator, revealEdge, sheet, chromeGlass, tabsUI.toast] as [UIView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        tabsUI.toast.placementChanged = { [weak self] in self?.placeLowToast() }
        tabsUI.toast.didLeave = { [weak self] in self?.showPendingToast() }
        // A pane control acting on VoiceOver's own activation (no touch) counts as focus moving in.
        NotificationCenter.default.addObserver(
            self, selector: #selector(paneControlActivatesWithoutTouch(_:)), name: .plainActivatesWithoutTouch, object: nil
        )
        verticalBarGround.isHidden = true
        view.insertSubview(verticalBarGround, belowSubview: panes.view)
        barRow.frame = chromeGlass.contentView.bounds
        barRow.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        barRow.buttonBar = buttonBar
        barRow.pill = pill
        barRow.isSliding = { [weak self] in
            guard let self else { return false }
            return self.sidePaneUI.slideLane != nil && self.sidePaneUI.slideDriver.isRunning
        }
        chromeGlass.contentView.addSubview(barRow)
        for subview in [buttonBar, pill] as [UIView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            barRow.addSubview(subview)
        }
        barTouches.tracked = [pill, buttonBar]
        barTouches.onLift = { [weak self] in
            self?.barTouchesLifted()
            self?.tabsUI.swipe.barTouchesEnded()
        }
        barTouches.onDown = { [weak self] in self?.tabsUI.swipe.barTouchDown($0) }
        barTouches.onMove = { [weak self] in self?.tabsUI.swipe.barTouchMoved($0) }
        chromeGlass.contentView.addGestureRecognizer(barTouches)
        view.addGestureRecognizer(screenTouches)
        installPanes()
        installSidePane()
        prepareLaunch()

        revealEdge.isUserInteractionEnabled = false
        revealEdge.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(revealEdgeTapped)))
        pill.textField.delegate = self
        pill.textField.addTarget(self, action: #selector(queryChanged), for: .editingChanged)
        pill.onTap = { [weak self] in self?.pillTapped() }
        pill.onCopy = { [weak self] in self?.copyFieldAddress() }
        pill.onBrowse = { [weak self] in self?.toggleBrowseArmed() }
        pill.onMic = { [weak self] in self?.toggleDictation() }
        pill.onEscape = { [weak self] in self?.dismissSearchSheet(.escape) }
        installInlineCompletion()
        pill.onDisplay = { [weak self] url, lead, isPrivate in self?.duo.top.band.describe(url: url, lead: lead, isPrivate: isPrivate) }
        pill.onHostLayout = { [weak self] in self.map { $0.duo.top.band.show($0.pill.hostDrawing, offset: $0.pill.hostTextOffset) } }
        pill.searchQuery = { [weak self] url in self?.data.searchEngine.query(inResults: url) }
        pill.onLongPress = { [weak self] in
            guard let self else { return }
            // A hold is not a swipe up: any first points of one settle back as the sheet rises.
            self.tabsUI.swipe.endPreLift(animated: true, reason: "hold")
            self.showPageSheet(from: self.pill)
        }
        pill.onReload = { [weak self] in
            Signposts.signposter.emitEvent(Signposts.reload, "pill")
            self?.bringPageForwardForItsBar()
            self?.reloadPage()
        }
        pill.onStop = { [weak self] in
            Signposts.signposter.emitEvent(Signposts.reload, "pill stop")
            self?.bringPageForwardForItsBar()
            self?.currentTab?.stopLoading()
        }
        pill.onMessages = { [weak self] in self?.messagesEntryTapped(source: "pill", cause: .user) }
        pill.onComments = { [weak self] in self?.siteCommentsPillTapped() }
        pill.onPackage = { [weak self] in self?.pagePackageTapped() }
        pill.onReloadFromOrigin = { [weak self] in
            Signposts.signposter.emitEvent(Signposts.reload, "pill from origin")
            self?.bringPageForwardForItsBar()
            self?.reloadPageFromOrigin()
        }

        sheet.onPick = { [weak self] pick in
            guard let self, !self.handleFocusPick(pick) else { return }
            self.open(pick)
        }
        sheet.onBrowse = { [weak self] query in self?.browseForMe(query) }
        sheet.onDismiss = { [weak self] how in self?.dismissSearchSheet(how) }
        sheet.isStillToCome = { [weak self] in self?.sheetIsStillToCome ?? false }
        pill.isStillToOpen = { [weak self] in self?.sheetIsStillToCome ?? false }
        sheet.onPan = { [weak self] pan in self?.searchSheetPanned(pan) }
        sheet.passesTouch = { [weak self] point in
            self?.searchSheetPassesTouchToSidePane(at: point) ?? false
        }
        installSearchSheetGestures()
        sheet.onEditFavorites = { [weak self] in self?.showFavoritesEditor(editing: true, fromField: true) }
        sheet.favoriteIcons = FavoriteIcons(
            cached: { [weak self] url, pixelSize in
                guard let self, let site = FaviconService.site(of: url) else { return nil }
                return session.pool.favicons.cachedIcon(site: site, scope: .profile(session.tabs.activeProfile), pixelSize: pixelSize)
            },
            load: { [weak self] url, pixelSize in
                guard let self, let site = FaviconService.site(of: url) else { return nil }
                return await session.pool.favicons.icon(site: site, scope: .profile(session.tabs.activeProfile), pixelSize: pixelSize)
            }
        )

        buildButtons()
        sidePaneUI.onChange = { [weak self] in self?.sideRequestDidChange() }
        messagesUI.viewer.onCoverChange = { [weak self] in
            self?.updateWhichMessagesShows()
            self?.darkPagesFollowCover()
        }
        messagesUI.onZoomEnd = { [weak self] in self?.noteCommentMentionReadiness() }
        installGestures()
        updateButtons()
        layOut()
        installFrameless()
        updateBarMode()
        applyEditingLayout(launchOpensSearch, animated: false)

        var traits: [UITrait] = [UITraitHorizontalSizeClass.self, UITraitVerticalSizeClass.self]
        traits += UITraitCollection.systemTraitsAffectingVerticalBarEdge
        registerForTraitChanges(traits) { (controller: BrowserViewController, _) in
            controller.setNeedsUpdateOfVerticalBarConfiguration()
            controller.updateBarMode()
            controller.popoverTurned = controller.hungPopover != nil
            controller.view.setNeedsLayout()
        }
        data.observeSettings { [weak self] in self?.settingsDidChange() }
        observeAppearance()
        observeStartLook()
        observeDefaultAsk()

        tabsUI.swipe.browser = self
        tabsUI.swipe.install(on: [pill, buttonBar, duo.top.band])
        installGrabber()
        tabsUI.openerSwipe.install(on: view, browser: self)
        tabsUI.sidebarSwipe.install(on: view, browser: self)
        session.tabs.onChange = { [weak self] in self?.tabsDidChange() }
        session.tabs.onSessionLoadedLate = { [weak self] in self?.noteCommentMentionReadiness() }
        session.tabs.onShowRequest = { [weak self] id in self?.showRequestedTab(id, cause: .user) ?? false }
        session.tabs.onPagesChangedElsewhere = { [weak self] in self?.openTabsChanged() }
        // An open Archived Tabs or Search Tabs never offers a tab that left the archive.
        session.tabs.onArchiveChange = { [weak self] in
            self?.sheets.archiveChanged()
            self?.tabsUI.tabSearch?.archiveChanged()
        }
        session.pool.favicons.onChange = { [weak self] _ in self?.siteIconsDidChange() }
        wireProfiles()
        wireImport()
        session.privateSessionDidEnd = { [weak self] in
            self?.engineUI.privateAccessNotices = SystemAccessNoticeMemory()
        }
        session.summaries.onAvailabilityChange = { [weak self] in self?.summaryAvailabilityChanged() }
        wireListen()
        session.pool.onTranslationFailed = { [weak self] tab in
            guard let self, tab === self.currentTab else { return }
            self.showToastWhenFree(isFailure: true) { [weak self] in self?.tabsUI.toast.show(String(localized: "Couldn't translate this page"), haptic: .failed) }
        }
        session.pool.onFieldFocus = { [weak self] tab, focused in
            if let self, tab === currentTab { framelessFieldFocus(focused) }
        }
        session.pool.onPageArriving = { [weak self] tab, committed in
            if let self, tab === currentTab { framelessPageArriving(committed: committed) }
        }
        session.pool.onPageLost = { [weak self] tab in
            if let self, tab === currentTab { framelessPageLost() }
        }
        session.pool.onMemoryWarning = { [weak self] in
            self?.tabsUI.previews = [:]
            self?.tabsUI.fullPreviews = []
            self?.dropSpareGallery()
            // The post viewer's warm page goes first when memory is short.
            self?.dropWarmPostViewerPage("memory")
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(willEnterForeground), name: UIApplication.willEnterForegroundNotification, object: nil
        )
        // The scene's background, not the app's: an iPad with two windows sends one window to the background
        // while the app stays active.
        NotificationCenter.default.addObserver(
            self, selector: #selector(sidePaneSceneDidEnterBackground(_:)),
            name: UIScene.didEnterBackgroundNotification, object: nil
        )
        // The Duo may fold or unfold while Plain is away.
        NotificationCenter.default.addObserver(
            self, selector: #selector(sceneWillEnterForeground(_:)),
            name: UIScene.willEnterForegroundNotification, object: nil
        )
        let undo = gestureUI.closeUndo
        for name in [NSNotification.Name.NSUndoManagerWillUndoChange, .NSUndoManagerWillRedoChange] {
            NotificationCenter.default.addObserver(self, selector: #selector(browserUndoWillAct), name: name, object: undo)
        }
        for name in [NSNotification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            NotificationCenter.default.addObserver(self, selector: #selector(browserUndoDidAct), name: name, object: undo)
        }
        // A page's form taking the keyboard brings the whole bar back, so it is there when the keyboard leaves.
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardWillShow), name: UIResponder.keyboardWillShowNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardWillHide), name: UIResponder.keyboardWillHideNotification, object: nil
        )
        for name in [UIAccessibility.voiceOverStatusDidChangeNotification, UIAccessibility.switchControlStatusDidChangeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(assistiveTechChanged), name: name, object: nil)
        }
    }

    @objc private func sceneWillEnterForeground(_ notification: Notification) {
        guard let scene = view.window?.windowScene, (notification.object as? UIScene) === scene else { return }
        dropStaleTouches()
    }

    /// The window's gestures and watchers let go of touches whose end never came (`StaleTouches`).
    func dropStaleTouches() {
        if let window = view.window { StaleTouches.drop(in: window) }
    }

    @objc private func willEnterForeground() {
        // A saved session whose read failed at launch is read again; the tabs opened since join it.
        session.retrySessionRead { [weak self] in
            self?.archiveIdleTabs()
            self?.finishProfileDeletions()
        }
        archiveIdleTabs()
        finishProfileDeletions()
        // Checked without reading it.
        refreshCopiedLink()
        // A new day may bring a later ask or end one, and the user may come from Settings.
        defaultAskMayHaveChanged()
        refreshDefaultBrowserStatus()
        focusUI.dictation.askAgain()
    }

    private func layOut() {
        let safe = view.safeAreaLayoutGuide
        duo.panesLeading = panes.view.leadingAnchor.constraint(equalTo: safe.leadingAnchor)
        duo.panesTrailing = panes.view.trailingAnchor.constraint(equalTo: safe.trailingAnchor)
        // The page goes to the top edge and the status bar floats over it (docs/decisions.md, "The page's top
        // inset never follows the bar").
        duo.panesTop = panes.view.topAnchor.constraint(equalTo: view.topAnchor)
        let margin = Spacing.m
        makeTopBarConstraints()
        // Above the home indicator, or 8 pt above a plain edge.
        let rest = UILayoutGuide()
        view.addLayoutGuide(rest)
        let restOverIndicator = rest.topAnchor.constraint(equalTo: safe.bottomAnchor)
        restOverIndicator.priority = .defaultLow
        let restOverEdge = rest.topAnchor.constraint(equalTo: view.bottomAnchor, constant: -ChromeGeometry.edgeMargin)
        restOverEdge.priority = .defaultLow

        let revealEdgeOverIndicator = revealEdge.topAnchor.constraint(equalTo: safe.bottomAnchor)
        revealEdgeOverIndicator.priority = .defaultLow
        let revealEdgeOverEdge = revealEdge.topAnchor.constraint(
            equalTo: view.bottomAnchor, constant: -ChromeGeometry.revealEdgeMinimum
        )
        revealEdgeOverEdge.priority = .defaultLow

        pillOnBar = pill.bottomAnchor.constraint(equalTo: buttonBar.topAnchor, constant: -ChromeGeometry.gap)
        pillOnEdge = pill.bottomAnchor.constraint(equalTo: rest.topAnchor)
        pillOpenTop = pill.topAnchor.constraint(equalTo: view.topAnchor)

        let lane = duo.chromeLane
        view.addLayoutGuide(lane)
        duo.laneLeading = lane.leadingAnchor.constraint(equalTo: view.leadingAnchor)
        // Set before every layout pass (`updateDuoLayout`).
        duo.laneWidth = lane.widthAnchor.constraint(equalToConstant: 0)

        let row = chromeRow
        view.addLayoutGuide(row)

        func capWidth(centerX: NSLayoutXAxisAnchor, width: NSLayoutDimension) -> [NSLayoutConstraint] {
            let fill = width.constraint(equalTo: lane.widthAnchor, constant: -2 * margin)
            // Just under required: only the 640 pt cap may override it, never content size.
            fill.priority = .required - 1
            return [
                centerX.constraint(equalTo: lane.centerXAnchor),
                fill,
                width.constraint(lessThanOrEqualToConstant: 640),
            ]
        }

        let toast = tabsUI.toast.fit(in: lane)
        duo.top.toastCenter = toast[0]
        NSLayoutConstraint.activate([
            rest.heightAnchor.constraint(equalToConstant: 0),
            rest.topAnchor.constraint(lessThanOrEqualTo: safe.bottomAnchor),
            rest.topAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -ChromeGeometry.edgeMargin),
            restOverIndicator,
            restOverEdge,

            duo.laneLeading, duo.laneWidth,
            lane.topAnchor.constraint(equalTo: view.topAnchor),
            lane.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            duo.panesTop,
            duo.panesLeading,
            duo.panesTrailing,
            panes.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            // The home-indicator zone, at least 16 pt.
            revealEdge.leadingAnchor.constraint(equalTo: lane.leadingAnchor),
            revealEdge.trailingAnchor.constraint(equalTo: lane.trailingAnchor),
            revealEdge.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            revealEdge.topAnchor.constraint(lessThanOrEqualTo: safe.bottomAnchor),
            revealEdge.topAnchor.constraint(
                lessThanOrEqualTo: view.bottomAnchor, constant: -ChromeGeometry.revealEdgeMinimum
            ),
            revealEdgeOverIndicator,
            revealEdgeOverEdge,

            duo.top.pullIndicatorTop as NSLayoutConstraint,
            pullIndicator.centerXAnchor.constraint(equalTo: lane.centerXAnchor),
            pullIndicator.widthAnchor.constraint(equalToConstant: PullIndicator.size),
            pullIndicator.heightAnchor.constraint(equalToConstant: PullIndicator.size),

            chromeGlass.topAnchor.constraint(equalTo: view.topAnchor),
            chromeGlass.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            chromeGlass.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            chromeGlass.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            sheet.topAnchor.constraint(equalTo: view.topAnchor),
            sheet.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            sheet.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            sheet.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            duo.top.pillHeight as NSLayoutConstraint,

            duo.top.toastOverPill as NSLayoutConstraint,
        ] + toast + capWidth(centerX: row.centerXAnchor, width: row.widthAnchor))

        view.addLayoutGuide(pillFrameGuide)
        NSLayoutConstraint.activate([
            pillFrameGuide.topAnchor.constraint(equalTo: pill.topAnchor),
            pillFrameGuide.leadingAnchor.constraint(equalTo: pill.leadingAnchor),
            pillFrameGuide.widthAnchor.constraint(equalTo: pill.widthAnchor),
            pillFrameGuide.heightAnchor.constraint(equalTo: pill.heightAnchor),
        ])
        pillSpansRow = pill.trailingAnchor.constraint(equalTo: row.trailingAnchor)
        pillBesideBar = pill.trailingAnchor.constraint(equalTo: buttonBar.leadingAnchor, constant: -ChromeGeometry.gap)
        barSpansRow = buttonBar.leadingAnchor.constraint(equalTo: row.leadingAnchor)
        pillOnRowLeading = pill.leadingAnchor.constraint(equalTo: row.leadingAnchor)
        pillInSingleRow = [
            pill.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: ButtonBar.splitLeadingWidth + ChromeGeometry.gap),
            pill.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -(ButtonBar.splitTrailingWidth + ChromeGeometry.gap)),
        ]
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: lane.topAnchor),
            row.bottomAnchor.constraint(equalTo: lane.bottomAnchor),
            pillOnRowLeading,
            pillSpansRow,
        ])
        buttonBarConstraints = [
            buttonBar.heightAnchor.constraint(equalToConstant: ChromeGeometry.barHeight),
            buttonBar.bottomAnchor.constraint(equalTo: rest.topAnchor),
            buttonBar.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            barSpansRow,
        ]
        NSLayoutConstraint.activate(buttonBarConstraints)
    }

    private func buildButtons() {
        for kind in PageButton.allCases {
            let button = buttonBar.button(kind)
            let item: UIBarButtonItem
            switch kind {
            case .more:
                button.addAction(UIAction { [weak self, weak button] _ in
                    self?.showPageSheet(from: button)
                }, for: .primaryActionTriggered)
                let action = UIAction(title: kind.title, image: UIImage(systemName: kind.symbol)) { [weak self] _ in
                    self?.showPageSheet()
                }
                item = UIBarButtonItem(primaryAction: action)
            case .tabs:
                let action = UIAction(title: kind.title, image: UIImage(systemName: kind.symbol)) { [weak self] _ in
                    self?.tabsButtonTapped()
                }
                button.addAction(action, for: .primaryActionTriggered)
                button.menu = tabsMenu()
                button.showsMenuAsPrimaryAction = false
                // The same top-to-bottom order wherever the menu opens: Close Tab last.
                button.preferredMenuElementOrder = .fixed
                item = UIBarButtonItem(primaryAction: action, menu: tabsMenu())
                item.preferredMenuElementOrder = .fixed
            case .newTab:
                // A tap opens a tab of the kind on screen; a long press offers the other kind.
                let action = UIAction(title: kind.title, image: UIImage(systemName: kind.symbol)) { [weak self] _ in
                    self?.newTabButtonTapped()
                }
                button.addAction(action, for: .primaryActionTriggered)
                button.menu = newTabButtonMenu()
                button.showsMenuAsPrimaryAction = false
                item = UIBarButtonItem(primaryAction: action, menu: newTabButtonMenu())
            case .messages:
                let action = UIAction(title: kind.title, image: UIImage(systemName: kind.symbol)) { [weak self, weak button] _ in
                    guard let self else { return }
                    self.barRow.armedStarter = button
                    defer { self.barRow.armedStarter = nil }
                    self.messagesEntryTapped(source: "bar", cause: .user)
                }
                button.addAction(action, for: .primaryActionTriggered)
                // Plain's own button in the system's bar too: a system item draws its selected look itself, a small disc
                // behind the outline.
                let vertical = BarButton.forVerticalBar()
                vertical.addAction(action, for: .primaryActionTriggered)
                vertical.onJoiningWindow = { [weak self] in self?.updateVerticalBarStyle() }
                item = UIBarButtonItem(customView: vertical)
                item.menuRepresentation = action
            case .back, .forward:
                let action = UIAction(title: kind.title, image: UIImage(systemName: kind.symbol)) { [weak self] _ in
                    kind == .back ? self?.goBack() : self?.goForward()
                }
                button.addAction(action, for: .primaryActionTriggered)
                item = UIBarButtonItem(primaryAction: action)
            }
            item.axisBehavior = .verticalPreferred
            // Back, Forward and Tabs overflow last.
            item.visibilityPriority = kind == .more ? .standard : .high
            item.accessibilityIdentifier = kind.identifier
            item.isEnabled = false
            barItems[kind] = item
        }
        toolbarItems = PageButton.allCases.compactMap { barItems[$0] }
    }

    /// Watches presses on the bars for `barGate`, once per bar.
    func installBarWatchers() {
        // On the window: the system keeps its vertical bar in a container of its own, outside Plain's views
        // and not `navigationController.toolbar`, so only the window sees its touches.
        if let window = view.window, !watchedBars.contains(ObjectIdentifier(window)) {
            watchedBars.append(ObjectIdentifier(window))
            let gate = barGate
            let watcher = BarTouchWatcher(
                onBar: { [weak self] touch in MainActor.assumeIsolated { self?.touchIsOnABar(touch) ?? false } },
                began: { MainActor.assumeIsolated { gate.touchBegan() } },
                ended: { cancelled in MainActor.assumeIsolated { gate.touchEnded(cancelled: cancelled) } }
            )
            barWatchers.append(watcher)
            window.addGestureRecognizer(watcher)
        }
        guard barGate.menuIsVisibleUnset else { return }
        barGate.menuIsVisible = { [weak self] in self?.aBarMenuIsVisible() ?? false }
        barGate.resetWatchers = { [weak self] in self?.barWatchers.forEach { $0.forget() } }
        // Layout that follows the bar's items, and the controls held meanwhile, are worked out again once.
        barGate.onRelease = { [weak self] in self?.updateButtons() }
        barGateObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.barGate.appLeftFront()
                self?.barWatchers.forEach { $0.letGo() }
            }
        }
    }

    /// Whether `touch` may be on a bar: anywhere but a web view, because the Duo's vertical bar is out of
    /// Plain's view tree. One walk up the ancestors, at the touch's start only.
    private func touchIsOnABar(_ touch: UITouch) -> Bool {
        framelessWindowTouched(touch)
        return touch.view.map { !BarItemGate.isOnPage($0) } ?? false
    }

    /// Any context menu in the window but the pages' own. Asked only while a press holds the bars' changes,
    /// every 0.3 s at most.
    private func aBarMenuIsVisible() -> Bool {
        guard let window = view.window else { return false }
        var visible = false
        func visit(_ v: UIView) {
            guard !visible, !(v is WKWebView) else { return }
            for case let interaction as UIContextMenuInteraction in v.interactions {
                interaction.updateVisibleMenu { menu in visible = true; return menu }
                if visible { return }
            }
            for sub in v.subviews { visit(sub) }
        }
        visit(window)
        return visible
    }

    /// The system's vertical bar where it has one, otherwise the glass bar. Follows the traits, never the device.
    func updateBarMode() {
        let vertical = wantsVerticalBar
        let changed = vertical != usesVerticalBar || pillOnBar.isActive == pillOnEdge.isActive
        usesVerticalBar = vertical
        if changed { updateStatusBarForStart() }
        navigationController?.setToolbarHidden(!vertical || framelessUI.isOn, animated: false)
        installBarWatchers()
        // Nothing is ever pushed; the left edge belongs to the page's swipe back.
        navigationController?.interactivePopGestureRecognizer?.isEnabled = false
        // Removed, not hidden: a hidden view inside a glass container still shows up in the accessibility
        // tree, as a second Back and More.
        if vertical {
            buttonBar.removeFromSuperview()
        } else if buttonBar.superview == nil {
            barRow.insertSubview(buttonBar, belowSubview: pill)
            NSLayoutConstraint.activate(buttonBarConstraints)
        }
        if changed || buttonBar.superview != nil { updatePillRestConstraint() }
        view.setNeedsLayout()
        if changed { updateButtons() }
    }

    /// `verticalBarEdge` keeps the system's edge while the vertical bar is disabled (a wide screen's top bar):
    /// it is in use only where Plain leaves it on. Frameless turns it off for a while, and the edge goes with it
    /// (`FramelessUIState.verticalBarSize`).
    var wantsVerticalBar: Bool {
        (traitCollection.verticalBarEdge != .unspecified || framelessUI.verticalBarSize != nil) && !wantsHorizontalBars
    }

    /// The bar's mode as applied differs from the traits now.
    var barModeIsStale: Bool {
        wantsVerticalBar != usesVerticalBar
            || (navigationController.map { $0.isToolbarHidden != (!usesVerticalBar || framelessUI.isOn) } ?? false)
            || (buttonBar.superview == nil) != usesVerticalBar
    }

    /// The phone bar (`ControlRules.usesPhoneBar`): one bottom row on every iPhone without the Duo's bars. The
    /// start screen keeps its own one-row shape.
    var usesSingleRow: Bool {
        !usesVerticalBar && !chromeOnTop && buttonBar.superview != nil
    }

    /// The capsules hold only the buttons that show: one 44 pt slot each, and the gap.
    func updateSingleRowPillInsets() {
        guard pillInSingleRow.count == 2 else { return }
        let slot = CGFloat(FixedChoices.topBarHeight)
        func shown(_ kinds: [PageButton]) -> CGFloat {
            CGFloat(max(1, kinds.count { buttonBar.button($0).isUserInteractionEnabled }))
        }
        let leading = slot * shown([.back, .forward]) + ChromeGeometry.gap
        let trailing = slot * shown(ButtonBar.trailingKinds) + ChromeGeometry.gap
        if pillInSingleRow[0].constant != leading { pillInSingleRow[0].constant = leading }
        if pillInSingleRow[1].constant != -trailing { pillInSingleRow[1].constant = -trailing }
    }

    func updatePillRestConstraint() {
        let onTop = chromeOnTop
        let hasBar = buttonBar.superview != nil
        let beside = sheetUI.barBeside.map { $0 && !onTop && hasBar } ?? restingBarBeside
        let singleRow = usesSingleRow && !beside
        let open = sheetUI.isLaidOutOpen
        let pillOnTop = onTop
        pillOpenTop.isActive = false
        pillOnBar.isActive = false
        pillOnEdge.isActive = false
        pillOnRowLeading.isActive = false
        pillSpansRow.isActive = false
        pillBesideBar.isActive = false
        NSLayoutConstraint.deactivate(pillInSingleRow)
        if hasBar { NSLayoutConstraint.deactivate(buttonBarConstraints) }
        setTopBarConstraints(pill: pillOnTop, bar: onTop && hasBar, open: open)
        if pillOnTop {
        } else if open {
            pillOpenTop.isActive = true
        } else if usesVerticalBar || beside || singleRow {
            pillOnEdge.isActive = true
        } else {
            pillOnBar.isActive = true
        }
        // The start screen's bar is one round button beside the pill, a top bar two groups of bare glyphs, the
        // phone bar two capsules with the pill between.
        buttonBar.setSplit((onTop || singleRow) && hasBar)
        buttonBar.setBare(onTop && hasBar)
        arrangeTopBar()
        updateSingleRowPillInsets()
        buttonBar.keepsDimmedGlyphReadable = usesSingleRow
        buttonBar.setBesidePill(beside)
        if singleRow, !open {
            NSLayoutConstraint.activate(pillInSingleRow)
        } else if !pillOnTop {
            pillOnRowLeading.isActive = true
            if beside, !open {
                pillBesideBar.isActive = true
            } else {
                pillSpansRow.isActive = true
            }
        }
        if hasBar, !onTop {
            NSLayoutConstraint.activate(buttonBarConstraints.filter { $0 !== barSpansRow })
            barSpansRow.isActive = !beside
        }
    }

    /// On the start screen the bar sits beside the pill, on a page under it. The editing layout moves the bar
    /// itself, inside the keyboard's animation.
    func updateBarShapeIfNeeded() {
        let beside = restingBarBeside
        guard pillOnBar != nil, beside != buttonBar.isBesidePill, !isApplyingEditingLayout, !sheetUI.isLaidOutOpen else { return }
        updatePillRestConstraint()
        guard view.window != nil else { return }
        // Under a bar menu that is still shrinking the bar takes its new shape at once: UIKit places the
        // shrinking menu from the bar's laid-out frame, and with the bar still springing the menu would jump to
        // the window's leading edge.
        if buttonBar.showsMenu { return UIView.performWithoutAnimation { view.layoutIfNeeded() } }
        // A Core Animation spring: UIKit steps a SwiftUI animation and keeps its state open when a tab change
        // cuts it, and UI tests then wait 60 s.
        Motion.animate(spring: Motion.reflowSpring) { self.view.layoutIfNeeded() }
    }

    /// Full Keyboard Access moving into the side pane closes the search sheet, as a touch there does: no control
    /// acts under a sheet left open over the page.
    override public func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {
        super.didUpdateFocus(in: context, with: coordinator)
        // Only a move the keyboard made (it has a heading). Focus that follows a touch is
        // `SidePaneTouchWatcher`'s, and acting on it could close a sheet the same moment opens.
        guard !context.focusHeading.isEmpty else { return }
        sidePaneTookFocus(context.nextFocusedItem)
    }

    override public func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        // A pane's width follows the safe area: say so before the web views hear of it.
        notePaneSizes()
    }

    override public func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        // The pane's slide moves only the pane and the bar's lane, so the Duo pass is not run per frame. A
        // window that changes size mid-slide settles first.
        if sidePaneUI.slideLane != nil, view.bounds.size != sidePaneUI.slideBoundsSize {
            settleSidePane()
        }
        // In the same pass as the layout: the vertical bar never shows beside a pill laid out for another moment.
        if barModeIsStale { updateBarMode() }
        if sidePaneUI.slideLane == nil {
            updateDuoLayout()
        }
        checkFramelessLayout()
        let fieldTop = searchFieldTop
        if pillOpenTop.constant != fieldTop { pillOpenTop.constant = fieldTop }
    }

    override public func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // After this pass, once the bar's own layout has placed More.
        if popoverTurned { DispatchQueue.main.async { [weak self] in self?.pointPopoverAgain() } }
        placeVerticalBarGround()
        layoutMessagesSurface()
        layoutPostViewer()
        updateWindowControlsInset()
        let next = ChromeGeometry(
            viewHeight: view.bounds.height, safeBottom: view.safeAreaInsets.bottom,
            hasButtonBar: !usesVerticalBar && !usesSingleRow,
            framelessEdge: framelessUI.insetsEdge ? CGFloat(FixedChoices.framelessEdgeHeight) : 0
        )
        let top = duo.layout?.chromeOnTop == true
            ? makeTopGeometry(stripHeight: duo.layout?.stripHeight ?? 0) : nil
        layOutSearchSheet()
        startGeometryMayHaveChanged()
        // When the pill's resting frame or the row changes under a collapsed phone bar, the pill is placed again
        // in the same pass, not on the next scroll.
        let row = chromeRow.layoutFrame
        let pillInputs = usesSingleRow ? [pill.bounds.width, pill.center.x, row.width, row.midX] : []
        let pillMoved = pillInputs != phoneBarPillInputs
        phoneBarPillInputs = pillInputs
        guard next != geometry || top != duo.topGeometry else {
            if pillMoved, collapse.progress > 0 { applyCollapse(collapse.progress) }
            return
        }
        geometry = next
        duo.topGeometry = top
        updateStartChrome()
        if let top { logTopChrome(top) }
        applyCollapse(collapse.progress)
        // During a fold or rotation the insets go with each pane's new frame (`PaneSlot.onContainerResize`).
        if !duo.isResizing { updatePageInsets() }
    }

    private func placeVerticalBarGround() {
        let edge = traitCollection.verticalBarEdge
        let safe = view.safeAreaInsets
        let bounds = view.bounds
        let onRight = (edge == .trailing) != (view.effectiveUserInterfaceLayoutDirection == .rightToLeft)
        let width = onRight ? safe.right : safe.left
        let shown = usesVerticalBar && width > 0 && !framelessUI.isOn
        if verticalBarGround.isHidden == shown {
            verticalBarGround.isHidden = !shown
            updateVerticalBarGround()
        }
        guard shown else { return }

        verticalBarGround.place(column: CGRect(
            x: onRight ? bounds.width - width : 0, y: 0, width: width, height: bounds.height
        ), pageOnLeft: onRight)
        updateVerticalBarWash()
    }

    /// How far the pages run past the safe area on each side. On a phone on its side the web view runs to the
    /// screen's edges, with the safe area's sides as obscured insets (`applyEdgeToEdgePageInsets`). Not beside
    /// the system's vertical bar, whose column is glass with no page behind it, nor under a top bar.
    func pageSideBleed(chromeOnTop: Bool) -> (leading: CGFloat, trailing: CGFloat) {
        guard traitCollection.verticalSizeClass == .compact, !usesVerticalBar, !chromeOnTop else { return (0, 0) }
        let safe = view.safeAreaInsets
        let isRTL = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        return isRTL ? (safe.right, safe.left) : (safe.left, safe.right)
    }

    /// A split's gutter starts where the top bar's glass ends now, as drawn.
    func updateSplitGutterTop() {
        var bottom: CGFloat = 0
        if duo.topGeometry != nil, duo.layout?.splitShown == true {
            let band = duo.top.band
            bottom = max(0, band.convert(band.glass.frame, to: panes.view).maxY)
        }
        for slot in panes.slots { slot.setGutterTop(bottom) }
    }

    /// Off where the top bar holds the buttons. Off while frameless too: hidden alone, the bar's column stays
    /// kept from the page.
    override public var preferredVerticalBarBehavior: UIVerticalBarBehavior {
        wantsHorizontalBars || framelessUI.isOn ? .disabled : .automatic
    }

    /// Light over the private start screen, which is always drawn dark; otherwise the system's.
    override public var preferredStatusBarStyle: UIStatusBarStyle {
        guard !messagesUI.holdsClock else { return .default }
        let paneHoldsClock = sidePaneUI.holdsStatusItems && !isSidePanePutAway
        if let style = modeFillUI.clockStyle, !paneHoldsClock, modeFillUI.ink != nil || duo.topGeometry != nil {
            return style
        }
        return tabsUI.prefersLightStatusBar && !paneHoldsClock ? .lightContent : .default
    }

    /// Hidden while the top bar is collapsed where the status items share its row (`updateStatusItems`), and
    /// while frameless.
    override public var prefersStatusBarHidden: Bool { duo.top.statusItemsHidden || framelessUI.isOn || framelessUI.clockWaits }

    override public var prefersHomeIndicatorAutoHidden: Bool { framelessUI.isOn }

    override public var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .fade }

    /// A surface that covers the bar ends the address editing first: a field out of sight must not keep the
    /// keyboard, or it comes back over the next menu.
    override public func present(_ viewController: UIViewController, animated: Bool, completion: (() -> Void)? = nil) {
        hideDarkPagesSuggestion()
        dropModeCrossfades()
        stopReadingFramelessHint()
        endFramelessTip()
        #if DEBUG
        FramelessWatch.begin(over: self)
        #endif
        if isEditingAddress, Self.coversTheBar(viewController) { endAddressEditing() }
        super.present(viewController, animated: animated, completion: completion)
    }

    /// Everything but an alert (asked over the field, which keeps the keyboard behind it) and a popover beside
    /// the field.
    static func coversTheBar(_ viewController: UIViewController) -> Bool {
        !(viewController is UIAlertController) && viewController.modalPresentationStyle != .popover
    }

    /// Something covers the address bar, so the field must not take the keyboard. The gallery is not counted: it
    /// manages its own way in and out of the field.
    var addressBarIsCovered: Bool {
        isMessagesSurfaceOpen || postViewerCoversTheBar || (presentedViewController.map(Self.coversTheBar) ?? false)
    }

    var postViewerCoversTheBar: Bool { isShowingPostViewer && messagesUI.viewer.placement == .overMessages }

    override public func viewWillTransition(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        // The suggestion would point at the wrong place, and a crossfade's picture would not fit the page.
        hideDarkPagesSuggestion()
        removeDarkPagesFades()
        dropModeCrossfades()
        bringSheetNow()
        tabsUI.closeCovers.removeAll()
        // No push for a change the resize makes.
        duo.top.pushReading = nil
        duo.top.pushStrip = nil
        endFingerStrip(expanding: collapse.rest == .expanded)
        // A new size is laid out with the status items showing.
        if duo.top.statusItemsHidden {
            duo.top.statusReading = 0
            reconcileStatusItems()
        }
        windowWillResize(to: size, with: coordinator)
    }

    /// UIKit re-runs this when a reserved region changes (the fold's, or the status items', which grows for a
    /// call or a Live Activity); the layout pass it asks for re-reads the status corner.
    override public func updateViewConstraints() {
        super.updateViewConstraints()
        view.setNeedsLayout()
    }

    // MARK: Launch

    override public func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        // The view is in the window now, so it can take first responder before the first frame is committed.
        guard !didFocusAtLaunch else { return }
        if launchOpensSearch {
            guard pill.beginEditing() else { return }
            Signposts.signposter.emitEvent(Signposts.searchFieldReady)
        }
        didFocusAtLaunch = true
        showLaunchPicture()
        onLaunchReady()
    }

    override public func viewDidAppear(_ animated: Bool) {
        #if DEBUG
        installObscuredTopProbe()
        #endif
        installBarWatchers()
        super.viewDidAppear(animated)
        claimScreenshotService()
        watchPersonActivity()
        noteCommentMentionReadiness()
        guard !didWarmUp else { return }
        didWarmUp = true
        // A dispatch to the main queue can run before Core Animation commits the first frame. A display link's
        // first callback comes at the vsync after that commit.
        let link = CADisplayLink(target: self, selector: #selector(firstFrameDidCommit(_:)))
        link.add(to: .main, forMode: .common)
    }

    @objc private func firstFrameDidCommit(_ link: CADisplayLink) {
        link.invalidate()
        isPastFirstFrame = true
        startSession()
        if relaysOutAfterFirstFrame {
            relaysOutAfterFirstFrame = false
            relayOutOnReturn()
            checkFrameless()
        }
        sheet.keepSpareRows()
        prepareDictation()
        pill.fieldOptions.makeTheRest()
        noteVerticalBarColumn()
        // Not before the first frame: it starts GameController.
        claimKeysWhenAKeyboardConnects()
        claimKeyFocusIfFree()
        BarLog.watchOrder(of: buttonBar)
    }

    /// Call when the address bar's data changed outside the shell (the database opened).
    public func addressBarDataDidChange() {
        // The settings are in: idle tabs can move to the archive.
        archiveIdleTabs()
        refreshFocusContent()
    }

    // MARK: Address bar

    func pillTapped() {
        // ⌘L comes here too.
        guard !isPrivateLocked else { return }
        notePersonAction()
        // A collapsed bar first comes back; the next tap edits. A bar already springing back out takes the tap as
        // an edit.
        let restingProgress = barHeading ?? collapse.progress
        if restingProgress > 0 {
            expandChrome(animated: true)
            return
        }
        bringPageForwardForItsBar()
        let interval = Signposts.signposter.beginInterval(Signposts.urlBarFocus)
        OpenIntervals.begin(Signposts.urlBarReady, until: UIResponder.keyboardDidShowNotification)
        OpenIntervals.begin(Signposts.urlBarKeyboardStart, until: UIResponder.keyboardWillShowNotification)
        // On a page the field opens with its address, all selected; on the start screen it opens empty
        // (docs/decisions.md, "Typing loads in the same tab").
        let overPage = currentTab.map { !session.tabs.isEmpty($0.id) } ?? false
        focusUI.selectsAllOnOpen = true
        launchUI.isFreshSearch = false
        if overPage, let address = pageAddress, let query = data.searchEngine.query(inResults: address) {
            // On the engine's results page the search comes back, selected, to refine in place.
            focusUI.intent = nil
            pill.textField.text = query
        } else if overPage, let address = pageAddress {
            focusUI.intent = .pageAddress
            focusUI.openedAddress = address.absoluteString
            pill.textField.text = address.absoluteString
        } else {
            focusUI.intent = nil
            pill.textField.text = ""
        }
        updateFieldAccessory()
        updateStartScreen()
        applyEditingLayout(true, animated: true)
        if !pill.beginEditing() { applyEditingLayout(false, animated: false) }
        Signposts.signposter.endInterval(Signposts.urlBarFocus, interval)
    }

    public func textFieldDidBeginEditing(_ textField: UITextField) {
        // The address bar's data is the app's: this window's private state wins while it types.
        data.isPrivate = pill.isPrivateTint
        // First, so a preconnect to the suggestion host overlaps the sheet opening.
        data.prepareForTyping()
        sheet.session += 1
        // Never on the launch path: the first keystroke there folds the few tabs itself.
        if tabsUI.isLaunchDone { warmOpenTabSearch() }
        applyEditingLayout(true, animated: didFocusAtLaunch)
        if let text = textField.text, !text.isEmpty, focusUI.selectsAllOnOpen {
            // A keyboard that composes (Japanese, Chinese, Korean) needs UIKit's own replacement of a real
            // selection, so its text is selected at once.
            let language = textField.textInputMode?.primaryLanguage ?? ""
            let composes = ["ja", "zh", "ko"].contains { language.hasPrefix($0) }
            if sheetUI.driver.value < 1, !composes {
                // Selected once the field is at rest (`searchSheetDidSettleOpen`); until then a keystroke replaces
                // it all the same.
                focusUI.pendingSelection = text
                pill.holdSelectionHighlight(true)
            } else {
                textField.selectAll(nil)
            }
        } else if !focusUI.selectsAllOnOpen {
            // The page sheet's Edit: the caret at the end, whatever the field kept from before.
            let end = textField.endOfDocument
            textField.selectedTextRange = textField.textRange(from: end, to: end)
        }
        // Only the pasteboard is asked again, without reading it. The launch's own focus comes before the
        // first frame, and asks right after it (`startSession`).
        if isPastFirstFrame { refreshCopiedLink() }
        decideDefaultAskForOpening()
        queryChanged()
        sheet.applyPendingNow()
    }

    public func textFieldDidEndEditing(_ textField: UITextField) {
        focusUI.completion?.reset()
        suggestionTask?.cancel()
        data.cancelSuggestions()
        sheet.session += 1
        focusUI.intent = nil
        focusUI.pendingSelection = nil
        pill.holdSelectionHighlight(false)
        focusUI.browseArmed = false
        focusUI.dictation.stop()
        updateFieldAccessory()
        updateStartForTyping(query: "")
        applyEditingLayout(false, animated: true)
        claimKeyFocusIfFree()
    }

    public func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        #if DEBUG
        // `-PlainGoAfter`: Return goes later, so a UI test's screenshots are already running when the motion
        // starts (XCUITest waits for the app to settle after each key).
        if let delay = Self.debugGoAfter, !Self.debugGoPending {
            Self.debugGoPending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                if self.textFieldShouldReturn(textField) { textField.resignFirstResponder() }
                Self.debugGoPending = false
            }
            return false
        }
        #endif
        bringSheetNow()
        focusUI.dictation.stop()
        let signposter = Signposts.signposter
        let state = signposter.beginInterval(Signposts.addressSubmit)
        if focusUI.browseArmed, session.summaries.isAvailable,
           let query = textField.text?.trimmingCharacters(in: .whitespacesAndNewlines), Self.isSearch(query) {
            signposter.endInterval(Signposts.addressSubmit, state, "browse")
            browseForMe(query)
            return false
        }
        if let completion = focusUI.completion?.returnTarget {
            signposter.endInterval(Signposts.addressSubmit, state, "completed")
            signposter.emitEvent(Signposts.inlineCompletion, "return")
            openCompletion(completion)
            return false
        }
        let text = textField.text ?? ""
        guard let input = AddressBarInput(text),
              let url = input.destination(searchingWith: data.searchEngine)
        else {
            signposter.endInterval(Signposts.addressSubmit, state, "ignored")
            Haptic.nothingThere.play()
            return false
        }
        // Corrected if its site can't be found. A search is not.
        let typed: String? = if case .url = input { text.trimmingCharacters(in: .whitespacesAndNewlines) } else { nil }
        // A pasted or typed address loads without its click identifiers; a search is the engine's own address
        // and stays as it is.
        let destination = typed == nil ? url : LinkTracking.cleanedNoting(url, for: .navigation, at: "open")
        // A post beside the chat sits in the page area: a new address for the page replaces it.
        dismissPostViewer()
        load(destination, kind: .typed, typed: typed)
        givePageItsRoom(for: .requestedTab, cause: .user)
        signposter.endInterval(Signposts.addressSubmit, state, "loaded")
        return false
    }

    /// The first change to the page's address decides whether the field is a new query or an edit of this page
    /// (`AddressFieldIntent`).
    public func textField(
        _ textField: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String
    ) -> Bool {
        focusUI.completion?.willChange(textField.text ?? "", range: range, replacement: string, isKeystroke: pill.isKeystroke)
        if let opened = focusUI.pendingSelection {
            focusUI.pendingSelection = nil
            if textField.text == opened, textField.markedTextRange == nil {
                // Typed before the selection was drawn: it replaces the whole text all the same.
                let length = (opened as NSString).length
                if let intent = focusUI.intent, let address = focusUI.openedAddress {
                    setFieldIntent(intent.after(replacing: 0..<length, of: length, result: string, pageAddress: address))
                }
                pill.holdSelectionHighlight(false)
                textField.text = string
                queryChanged()
                return false
            }
        }
        guard let intent = focusUI.intent, let address = focusUI.openedAddress else { return true }
        let text = (textField.text ?? "") as NSString
        guard range.location != NSNotFound, NSMaxRange(range) <= text.length else { return true }
        let result = text.replacingCharacters(in: range, with: string)
        setFieldIntent(intent.after(
            replacing: range.location..<NSMaxRange(range), of: text.length, result: result, pageAddress: address
        ))
        return true
    }

    public func textFieldDidChangeSelection(_ textField: UITextField) {
        focusUI.completion?.selectionDidChange()
        // The user put the caret somewhere during the open: their choice wins. Opening leaves the caret at the
        // end, so only a move counts.
        guard focusUI.pendingSelection != nil, let range = textField.selectedTextRange else { return }
        let end = textField.endOfDocument
        guard textField.compare(range.start, to: end) != .orderedSame || !range.isEmpty else { return }
        focusUI.pendingSelection = nil
        pill.holdSelectionHighlight(false)
    }

    public func textFieldShouldClear(_ textField: UITextField) -> Bool {
        focusUI.completion?.reset()
        if focusUI.intent != nil { setFieldIntent(.newQuery) }
        return true
    }

    @objc func queryChanged() {
        let query = pill.textField.text ?? ""
        let completion = focusUI.completion
        completion?.textDidChange()
        suggestionTask?.cancel()
        // Emptied without a keystroke the delegate saw.
        if query.isEmpty, focusUI.intent != nil { setFieldIntent(.newQuery) }
        // The current page's address, untouched, is not a query.
        let isCurrentAddress = !query.isEmpty && query == pageAddress?.absoluteString
        sheet.setFavoritesAllowed(query.isEmpty || isCurrentAddress)
        if !query.isEmpty {
            endDefaultAskRow()
            bringSheetNow()
        }
        updateFieldAccessory()
        updateBrowseForMe(query: isCurrentAddress ? "" : query)
        guard !isCurrentAddress, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            completion?.reset()
            // Before typing the sheet is never empty (docs/decisions.md, "Address focus").
            focusUI.shownTabMatches = nil
            let items = focusItems()
            updateStartForTyping(query: query, showsRows: true)
            sheet.show(items: items)
            return
        }
        updateStartForTyping(query: query)
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.suggestionsShown)
        // Each query carries this window's private state, so another window's tab never decides whether a
        // private query leaves the device.
        let isPrivate = pill.isPrivateTint
        // From memory on this keystroke; they lead the rows (`OpenTabSuggestions`).
        let tabs = openTabMatches(for: query, isPrivate: isPrivate)
        // Never from a private field's open tabs: a page seen only in a private tab is never completed.
        let completes = completion != nil && !focusUI.browseArmed
        let tabPages = isPrivate ? [] : tabs.map(\.candidate.url)
        let engines = data.completionEngines
        // Immediate: the body runs inside this keystroke's handling up to the database read, so the read
        // overlaps the rest of UIKit's work instead of waiting for it in the main queue.
        suggestionTask = Task.immediate { [weak self, data] in
            var shown = false
            await data.suggestions(for: query, isPrivate: isPrivate) { suggestions in
                guard let self, !Task.isCancelled else { return }
                // The completion's row goes nearest the field, so Return opens what both show.
                var candidate: InlineCompletion?
                if completes {
                    let pages = suggestions.compactMap { if case .page(let url, _, _, _) = $0 { url } else { nil } }
                    candidate = InlineCompletion.make(typed: query, pages: pages, tabs: tabPages, engines: engines)
                }
                var items = Self.rows(tabs: tabs, suggestions: suggestions, leading: candidate?.key)
                if let found = candidate {
                    // The row nearest the field must open the very page Return opens: a tab kept in its place
                    // (another scheme, `www.`) is not that page.
                    let agrees = items.first?.pageURL.map(Self.withoutFragment) == Self.withoutFragment(found.url)
                    if completion?.offer(agrees ? found : nil, for: query) == nil {
                        items = Self.rows(tabs: tabs, suggestions: suggestions)
                    }
                } else if completes {
                    completion?.offer(nil, for: query)
                }
                self.sheet.show(items: items)
                if !shown {
                    shown = true
                    signposter.endInterval(Signposts.suggestionsShown, interval)
                }
            }
            if !shown { signposter.endInterval(Signposts.suggestionsShown, interval, "cancelled") }
        }
    }

    func loadFavorites() {
        refreshFocusContent()
    }

    /// See docs/decisions.md, "Inline completion".
    private func installInlineCompletion() {
        let completion = InlineCompletionController(field: pill.completionField) { text in
            // VoiceOver hears the address once per new completion, after what it is already saying.
            guard UIAccessibility.isVoiceOverRunning else { return }
            UIAccessibility.post(notification: .announcement, argument: NSAttributedString(string: text, attributes: [
                .accessibilitySpeechAnnouncementPriority: UIAccessibilityPriority.low,
            ]))
        }
        focusUI.completion = completion
        pill.onCompletionUndrawable = { completion.drawingLost() }
        pill.onDeleteBackward = {
            guard completion.deleteBackward() else { return false }
            Signposts.signposter.emitEvent(Signposts.inlineCompletion, "backspace")
            return true
        }
        pill.onCompletionKey = { [weak self] key in
            guard completion.handle(key) else { return false }
            if key == .accept {
                Signposts.signposter.emitEvent(Signposts.inlineCompletion, "accept")
            } else {
                Signposts.signposter.emitEvent(Signposts.inlineCompletion, "dismiss")
            }
            if key == .accept { self?.queryChanged() }
            return true
        }
    }

    static func withoutFragment(_ url: URL) -> URL {
        var page = URLComponents(url: url, resolvingAgainstBaseURL: false)
        page?.fragment = nil
        return page?.url ?? url
    }

    /// Learned for the text typed, as a picked row is.
    private func openCompletion(_ completion: InlineCompletion) {
        if currentTab?.isPrivate != true {
            data.suggestionPicked(input: completion.typed, url: completion.url)
        }
        dismissPostViewer()
        load(completion.url, kind: .typed)
        givePageItsRoom(for: .requestedTab, cause: .user)
    }

    private func open(_ pick: SearchPick) {
        let url: URL?
        switch pick {
        case .page(let page):
            url = page
            let input = pill.textField.text ?? ""
            // A private tab teaches the address bar nothing.
            if input != pageAddress?.absoluteString, currentTab?.isPrivate != true {
                data.suggestionPicked(input: input, url: page)
            }
        case .search(let query): url = data.searchEngine.resultsURL(for: query)
        default: return
        }
        guard let url else { return }
        let state = Signposts.signposter.beginInterval(Signposts.addressSubmit)
        dismissPostViewer()
        load(url, kind: .typed)
        givePageItsRoom(for: .requestedTab, cause: .user)
        Signposts.signposter.endInterval(Signposts.addressSubmit, state, "picked")
    }

    /// Escape is the field's own key (`AddressPill.onEscape`); the key command here is for when the text system
    /// passes it on.
    var searchKeyCommands: [UIKeyCommand]? {
        if isEditingAddress {
            let escape = UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(cancelPressed))
            escape.wantsPriorityOverSystemBehavior = true
            let period = UIKeyCommand(
                title: String(localized: "Cancel"), action: #selector(cancelPressed), input: ".", modifierFlags: .command
            )
            period.wantsPriorityOverSystemBehavior = true
            return [escape, period]
        }
        let pane = sidePaneKeyCommands()
        guard canOpenLocation else { return pane.isEmpty ? nil : pane }
        let open = UIKeyCommand(
            title: String(localized: "Open Location"), action: #selector(openLocationPressed), input: "l",
            modifierFlags: .command
        )
        return [open] + pane
    }

    private var canOpenLocation: Bool {
        !isEditingAddress && !sheetUI.isLaidOutOpen && !isShowingGallery && presentedViewController == nil
            && !currentRules().state.isFindOpen
    }

    @objc private func cancelPressed() {
        dismissSearchSheet(.escape)
    }

    @objc private func openLocationPressed() {
        // Through the browser's keys' one gate: Messages over the window gives way to it first.
        guard canOpenLocation, allowsShortcut(.openLocation) else { return }
        // A collapsed bar comes back at once: the key asked for the field, not for the bar.
        if collapse.progress > 0 || barHeading != nil { settleCollapse(at: 0, animated: false) }
        perform(.openLocation)
    }

    func endEditing() {
        clearPendingPaneTouch()
        applyEditingLayout(false, animated: true)
        pill.textField.resignFirstResponder()
    }

    /// Closes the search sheet, if it is open.
    func endAddressEditing() {
        guard isEditingAddress else { return }
        endEditing()
    }

    /// Opens the search sheet with the field focused, on the page's address or on `text`.
    func beginAddressEditing(text: String? = nil) {
        #if DEBUG
        focusUI.debugBeginAddressEditingCount += 1
        #endif
        guard !isPrivateLocked else { return }
        // Never under a surface that covers the bar: the hidden field would hold the keyboard.
        guard !addressBarIsCovered else { return }
        bringPageForwardForItsBar()
        // The user took the tab: it no longer closes for an app, and a late app answer is dropped.
        currentTab?.endAppHandoff()
        collapseFloatingSidebar()
        focusUI.intent = nil
        focusUI.selectsAllOnOpen = true
        updateFieldAccessory()
        pill.textField.text = text ?? pageAddress?.absoluteString ?? ""
        applyEditingLayout(true, animated: true)
        if !pill.beginEditing() { applyEditingLayout(false, animated: false) }
    }

    /// 0 expanded, 1 collapsed.
    var collapseProgress: CGFloat { collapse.progress }

    /// Where the bar rests, or where the snap running now takes it.
    var chromeRestProgress: CGFloat { collapse.rest.progress }

    /// No finger is on the page and the bar rests expanded or is on its way there: a page that leaves its top now
    /// does so without the bar.
    var isPageAloneUnderExpandedBar: Bool {
        collapse.rest == .expanded && pageScrollView?.isTracking != true
    }

    /// Or on its way there.
    var isChromeCollapsed: Bool {
        (barHeading ?? collapse.progress) > 0
    }

    /// Moves between the resting pill and the open search sheet. The mode changes at once; the sheet follows.
    func applyEditingLayout(_ editing: Bool, animated: Bool) {
        let changed = editing != isEditingAddress
        isEditingAddress = editing
        updatePagesAccessibility()
        // A fresh search lasts as long as its field: closing it uncovers the page.
        if !editing {
            launchUI.isFreshSearch = false
            focusUI.intent = nil
            focusUI.microphoneWaits = false
            focusUI.dictation.askAgain()
            endDefaultAskRow()
        }
        guard changed || !animated else { return }
        isApplyingEditingLayout = true
        if editing { pill.willOpen() }
        updateButtons()
        isApplyingEditingLayout = false
        // The paper takes the start screen before its buttons step aside: they sink with the sheet. Where it
        // can't, the sheet waits for nothing.
        if editing, !(animated && tabsUI.start.takeImprint()) { sheetUI.waitsForMaking = false }
        tabsUI.start.isSearchFieldActive = editing
        tabsUI.start.isBare = editing && modeFillUI.ink != nil
        pill.setEditing(editing)
        if editing {
            settleCollapse(at: 0, animated: false)
            openSearchSheet(animated: animated)
        } else {
            closeSearchSheet(animated: animated)
        }
    }

    func restoreChromePlacement() {
        applyCollapse(collapse.progress)
    }

    // MARK: Page

    /// Loads `url` in the tab on screen. `.typed` weighs the visit more in ranking. `typed` is the address the
    /// person typed or pasted: if its site can't be found, Plain corrects it, offers sites or searches
    /// (`+DidYouMean`).
    func load(_ url: URL, kind: VisitKind = .link, typed: String? = nil) {
        tabsUI.swipe.cancel()
        dropLaunchCover(animated: true)
        let tab = tabForSubmittedAddress()
        noteAddressLoad(url, typed: typed, in: tab)
        if kind == .typed {
            engineUI.typedVisitTabs.insert(tab.id)
        } else {
            engineUI.typedVisitTabs.remove(tab.id)
        }
        tab.load(url)
        pill.display(url: url, notSecure: false)
        if isEditingAddress { endEditing() }
        // Once the keyboard has let go of the field: an open one works the new text over first (docs/decisions.md,
        // "Return, and the start screen's card").
        pill.textField.text = url.absoluteString
    }

    // MARK: Buttons

    /// Tells WebKit what the chrome covers. The bottom inset is the chrome at rest: it changes when a snap ends
    /// or the geometry changes, never while the bar moves, so the page never relayouts during the motion. The
    /// viewport insets span collapsed to expanded, so CSS `svh`/`lvh` stay put.
    ///
    /// During a fold or rotation only the layout pass that resizes a pane's web view applies them
    /// (`duringResize`): with one orientation's frame and the other's insets WebKit lays the page out too narrow
    /// and loses the reader's place.
    func updatePageInsets(duringResize: Bool = false) {
        guard view.bounds.height > 0, duringResize || !duo.isResizing else { return }
        defer { updateLostPageRoom() }
        if let top = duo.topGeometry {
            applyTopBarInsets(top)
            updateSplitGutterTop()
            return
        }
        updateSplitGutterTop()
        // Back from a top bar the page's top rests at the top again. Frameless holds it itself: the safe area
        // moves as the status items and the vertical bar go, and would take the page with it.
        setPageTopStart(framelessUI.safeTop ?? 0, leavesSafeArea: framelessUI.safeTop != nil, for: pageScrollView)
        // The reader's bottom inset was the top bar's own (`pageBottomInset`).
        engineUI.reader.webView?.scrollView.followObscuredBottom(0)
        for slot in panes.slots { slot.setRingTopInset(pageStatusInset) }
        duo.top.pullIndicatorTop.constant = pageStatusInset + Spacing.s
        let pageBottom = panes.view.frame.maxY
        let hidden = geometry.hiddenInset(pageBottom: pageBottom)
        let expanded = geometry.expandedInset(pageBottom: pageBottom)
        let obscured = geometry.obscuredInset(pageBottom: pageBottom, rest: pageInset.rest)
        if duo.pageBleed.leading > 0 || duo.pageBleed.trailing > 0 {
            applyEdgeToEdgePageInsets(obscuredBottom: obscured, minimumBottom: hidden, expandedBottom: expanded)
        } else {
            applyPageInsets(obscuredBottom: obscured, minimumBottom: hidden, expandedBottom: expanded)
        }
    }

    func updateLostPageRoom() {
        guard let state = engineUI.madePageState else { return }
        if let top = duo.topGeometry {
            state.setRoom(.init(top: pageObscuredTop(top), bottom: pageBottomInset))
        } else {
            let bottom = geometry.obscuredInset(pageBottom: panes.view.frame.maxY, rest: pageInset.rest)
            state.setRoom(.init(top: pageStatusInset, bottom: bottom, isUnderClock: pageStatusInset > 0 && !framelessUI.isOn))
        }
    }

    /// The insets of a page that runs past the side safe area (`pageSideBleed`): the safe area's sides are
    /// obscured insets, so WebKit lays the page out between them and draws its background beside it. The scroll
    /// view takes the same sides as its own insets (`followObscuredSides`), or the page sits against one edge:
    /// `.automatic` leaves a vertical scroller's sides out. Never call `applyPageInsets` first: two different
    /// values in a row lay the page out twice.
    private func applyEdgeToEdgePageInsets(obscuredBottom: CGFloat, minimumBottom: CGFloat, expandedBottom: CGFloat) {
        let top = pageStatusInset
        let safe = view.safeAreaInsets
        let obscured = UIEdgeInsets(top: top, left: safe.left, bottom: obscuredBottom, right: safe.right)
        let minimum = UIEdgeInsets(top: top, left: safe.left, bottom: minimumBottom, right: safe.right)
        let maximum = UIEdgeInsets(top: top, left: safe.left, bottom: expandedBottom, right: safe.right)
        if let tab = currentTab {
            session.pool.setInsets(for: tab, obscured: obscured, minimumViewport: minimum, maximumViewport: maximum)
            session.pool.scrollView(for: tab)?.followObscuredBottom(obscuredBottom)
            session.pool.scrollView(for: tab)?.showStatusEdgeEffect(showsStatusEdgeEffect)
        }
        engineUI.reader.setInsets(obscured: obscured, minimumViewport: minimum, maximumViewport: maximum)
        engineUI.reader.webView?.scrollView.showStatusEdgeEffect(showsStatusEdgeEffect)
    }

    /// Waits while the page bounces past an edge: the next scroll callback inside the range applies it.
    private func applyPendingInset() {
        guard pageInset.pending != nil else { return }
        let applied: Bool
        if let scrollView = pageScrollView {
            let range = scrollRange(scrollView)
            applied = pageInset.applyIfSettled(offset: scrollView.contentOffset.y, top: range.top, bottom: range.bottom)
        } else {
            applied = pageInset.applyIfSettled(offset: 0, top: 0, bottom: 0)
        }
        guard applied else { return }
        switch pageInset.rest {
        case .expanded: Signposts.signposter.emitEvent(Signposts.pageInset, "expanded")
        case .pill: Signposts.signposter.emitEvent(Signposts.pageInset, "collapsed")
        case .hidden: Signposts.signposter.emitEvent(Signposts.pageInset, "hidden")
        }
        let scrollView = pageScrollView
        let endBefore = scrollView.map { scrollRange($0).bottom }
        updatePageInsets()
        // The bar came back at the page's end: the page rises with it, so its last lines are not left under
        // the bar. Under the finger, it waits for the finger to lift.
        guard let scrollView, let endBefore, pageInset.rest == .expanded,
              scrollView.contentOffset.y >= endBefore - 1 else { return }
        if scrollView.isTracking {
            riseFromEnd = endBefore
        } else {
            riseToEnd(scrollView)
        }
    }

    /// A scroll, not a relayout; under Reduce Motion it jumps.
    private func riseToEnd(_ scrollView: UIScrollView) {
        riseFromEnd = nil
        let bottom = scrollRange(scrollView).bottom
        guard bottom > scrollView.contentOffset.y + 1 else { return }
        scrollView.setContentOffset(
            CGPoint(x: scrollView.contentOffset.x, y: bottom), animated: !Motion.prefersCrossfade
        )
    }

    /// A hidden bar the state no longer allows comes back.
    func chromeRulesChanged() {
        checkFrameless()
        guard !framelessUI.ownsChrome else { return }
        guard collapse.rest == .hidden, !rules.chromeMayHide else { return }
        revealChrome(rules.state.usesAssistiveTech ? .accessibility : .state)
    }

    /// The smallest and largest content offsets of the page at rest.
    private func scrollRange(_ scrollView: UIScrollView) -> (top: CGFloat, bottom: CGFloat) {
        let top = -scrollView.adjustedContentInset.top
        let bottom = scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
        return (top, bottom)
    }

    // MARK: Toolbar collapse

    /// Transform and alpha only.
    func applyCollapse(_ progress: CGFloat) {
        #if DEBUG
        defer { noteChromeSet() }
        #endif
        if progress > 0 { hideDarkPagesSuggestion() }
        guard !sheetUI.isLaidOutOpen else { return applyFocusProgress(sheetUI.driver.value) }
        if let top = duo.topGeometry {
            // A fold to the inner screen mid-collapse: the top bar's pill is its frame alone.
            pill.setCollapseOutset(0)
            applyTopBarCollapse(progress, geometry: top)
            updateSplitGutterTop()
            return
        }
        let pillMove = geometry.pillTransform(progress: progress)
        // The phone bar's pill holds its place while the capsules drop away, then widens to the row
        // (`ChromeGeometry.phoneBarPill`). Only its glass takes the width: the laid-out frame stays, so nothing
        // lays out the chrome mid-scroll.
        var centring: CGFloat = 0
        var outset: CGFloat = 0
        var widening: CGFloat = 0
        var rowWidth: CGFloat = 0
        if usesSingleRow {
            let row = chromeRow.layoutFrame
            widening = ChromeGeometry.phoneBarWidening(progress: progress)
            rowWidth = row.width
            (centring, outset) = ChromeGeometry.phoneBarPill(
                widening: widening, scale: pillMove.scale, restWidth: pill.bounds.width, rowWidth: row.width,
                restMidX: pill.center.x, rowMidX: row.midX
            )
        }
        pill.setCollapseOutset(outset, widening: widening, wideWidth: rowWidth)
        pill.transform = CGAffineTransform(translationX: centring, y: pillMove.translationY)
            .scaledBy(x: pillMove.scale, y: pillMove.scale)
        pill.alpha = ChromeGeometry.pillAlpha(progress: progress)
        pill.isCompact = progress > 0
        pill.setCollapse(progress)
        let isGone = progress >= ChromeRest.hidden.progress
        if pill.accessibilityElementsHidden != isGone { pill.accessibilityElementsHidden = isGone }
        guard !usesVerticalBar else { return }
        buttonBar.transform = CGAffineTransform(translationX: 0, y: geometry.barTranslation(progress: progress))
        let barAlpha = usesSingleRow ? ChromeGeometry.phoneBarCapsulesAlpha(progress: progress) : ChromeGeometry.barAlpha(progress: progress)
        if !isEditingAddress { buttonBar.alpha = barAlpha }
        if usesSingleRow { applyGrabberCollapse(capsulesAlpha: barAlpha) }
    }

    func expandChrome(animated: Bool) {
        if framelessUI.isOn { return pauseFrameless(.screen, animated: animated) }
        settleCollapse(at: 0, animated: animated)
    }

    /// Where the bar rests, or where it is on its way to.
    var chromeRest: ChromeRest { collapse.rest }

    /// Drops what a drag or a load left waiting for the bar.
    func dropPendingChromeMoves() {
        expandOnRelease = false
        riseFromEnd = nil
    }

    func bringBarBackFromFrameless(animated: Bool) {
        settleCollapse(at: ChromeRest.expanded.progress, animated: animated)
    }

    func placeNewBarForFrameless(at rest: ChromeRest) {
        settleCollapse(at: rest.progress, animated: false)
        applyCollapse(collapseProgress)
    }

    /// Frameless begins with a bottom bar still out. A top bar goes as one piece (`applyTopBand`).
    func hideBarForFrameless() {
        if !chromeOnTop { hideChrome("frameless") }
    }

    /// So an inset may change without cutting a bounce short.
    var isPageWithinItsRange: Bool {
        guard let scrollView = pageScrollView else { return true }
        let range = scrollRange(scrollView)
        let offset = scrollView.contentOffset.y
        return offset >= range.top - 0.5 && offset <= max(range.top, range.bottom) + 0.5
    }

    /// Only while the bar rests hidden; frameless has a way back of its own.
    func updateRevealEdge() {
        revealEdge.isUserInteractionEnabled = collapse.rest == .hidden && !isChromeSnapping && !framelessUI.ownsChrome
    }

    /// A bar already expanded, or on its way there, is left alone.
    func revealChrome(_ reason: ChromeRevealReason) {
        if framelessUI.isOn {
            switch reason {
            case .find, .alert, .keyboard, .newTab: return
            case .accessibility: return endFrameless(.accessibility)
            default: return pauseFrameless(.screen)
            }
        }
        if reason == .alert { completeFramelessReturn() }
        cancelFramelessPush()
        let resting = barHeading ?? crossfadeTarget ?? collapse.progress
        guard resting > 0 else { return }
        Signposts.signposter.emitEvent(Signposts.toolbarReveal, "\(reason.rawValue, privacy: .public)")
        expandChrome(animated: true)
    }

    private func hideChrome(_ reason: String) {
        let resting = barHeading ?? crossfadeTarget ?? collapse.progress
        guard resting < ChromeRest.hidden.progress else { return }
        Signposts.signposter.emitEvent(Signposts.toolbarHide, "\(reason, privacy: .public)")
        settleCollapse(at: ChromeRest.hidden.progress, animated: true)
    }

    @objc private func revealEdgeTapped() {
        revealChrome(.edgeTap)
    }

    @objc private func keyboardWillShow(_ notification: Notification) {
        privateLockUI.isKeyboardUp = true
        startHeldSheet()
        hideDarkPagesSuggestion()
        guard !isEditingAddress, !keysAreInAnotherWindow else { return }
        // The keys of a sheet over the page are not the page's.
        if isUnderPresentation {
            return revealChrome(.keyboard)
        }
        // Nor are Find's. With a hardware keyboard the notice has no height, or that of the bar of shortcuts:
        // the page's fields say for themselves when they take the keys (`onFieldFocus`).
        let keyboard = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
        if (keyboard?.height ?? 0) >= CGFloat(FixedChoices.framelessKeyboardLeast), !(framelessUI.isOn && isFinding) { framelessKeyboard(isUp: true) }
        revealChrome(.keyboard)
    }

    @objc private func keyboardWillHide() {
        privateLockUI.isKeyboardUp = false
        framelessKeyboard(isUp: false, leftField: !keysAreInAnotherWindow && !isUnderPresentation)
    }

    /// The keyboard's notices go to every window.
    private var keysAreInAnotherWindow: Bool {
        guard let scene = view.window?.windowScene, let holder = KeyFocusProbe.current() else { return false }
        let window = (holder as? UIView)?.window ?? (holder as? UIViewController)?.viewIfLoaded?.window
        return window?.windowScene.map { $0 !== scene } ?? false
    }

    @objc private func assistiveTechChanged() {
        updateButtons()
    }

    /// The page is at least two screens long, so its end (where the bar returns) is not already in sight.
    /// Measured on the content: the resting bar's inset changes the scroll range. Under a top bar the chrome never
    /// hides (docs/state-rules.md, "Duo inner screen (top bar)").
    private func pageAllowsHiding(_ scrollView: UIScrollView) -> Bool {
        rules.chromeMayHide && !chromeOnTop && scrollView.contentSize.height >= 2 * scrollView.bounds.height
    }

    #if DEBUG
    /// For `debugTopWalk`: the snap a release mid-page starts.
    func debugSettleCollapse(at target: CGFloat) {
        settleCollapse(at: target, animated: true)
    }

    /// For `debugTopWalk`: the bar placed as a finger holding it there would.
    func debugPlaceCollapse(at progress: CGFloat) {
        collapse.place(at: progress)
        applyCollapse(progress)
    }
    #endif

    /// After a fold to the inner screen a hidden bar rests at the slim band: under a top bar nothing hides.
    func settleHiddenChromeForTopBar() {
        guard chromeOnTop, collapse.rest == .hidden || (barHeading ?? 0) > ChromeRest.pill.progress else { return }
        settleCollapse(at: ChromeRest.pill.progress, animated: false)
    }

    /// The offset at which the page's end reaches the screen's bottom edge: from there on the bar is out.
    private func pageEnd(_ scrollView: UIScrollView) -> CGFloat {
        scrollView.contentSize.height - scrollView.bounds.height
    }

    var isPageAtAnEnd: Bool {
        guard let scrollView = pageScrollView else { return true }
        let offset = scrollView.contentOffset.y
        return offset <= scrollRange(scrollView).top || offset >= pageEnd(scrollView)
    }

    /// A finger on the page keeps the bar until it lifts, and then the snap expands it.
    func expandForNewPage() {
        // Frameless stays through every load.
        guard !framelessUI.isOn else { return }
        if pageScrollView?.isDragging == true {
            expandOnRelease = true
        } else {
            expandChrome(animated: true)
        }
    }

    /// Snaps the bar to `target` (0 expanded, 1 collapsed) from where it is on screen. A snap already running
    /// retargets and keeps its velocity unless `velocity` (progress per second) is given.
    private func settleCollapse(at target: CGFloat, animated: Bool, velocity: CGFloat? = nil) {
        cancelFramelessPush(returnsBar: false)
        // A crossfade already on its way there finishes on its own.
        if let crossfadeTarget, crossfadeTarget == target, animated { return }
        // So does the way there with frameless's paper.
        if let framelessTarget = framelessUI.barTarget, framelessTarget == target, animated { return }
        guard barHeading != nil || crossfadeTarget != nil || collapse.progress != target else {
            snapEnded(at: target)
            // Under Reduce Motion the strip follows the bar's rest, which just changed without a snap.
            if chromeOnTop, Motion.prefersCrossfade { applyCollapse(collapse.progress) }
            return
        }
        framelessUI.letBarGo()
        headBar(to: target)
        if animated, Motion.prefersCrossfade {
            snap.jump(to: target)
            let crossfade = crossfades
            crossfadeTarget = target
            // The band and the strip's clip are the chrome's siblings: they crossfade with it.
            if chromeOnTop { Motion.crossfade(duo.top.band, changes: {}) }
            if chromeOnTop, let well = duo.top.stripWell { Motion.crossfade(well, changes: {}) }
            Motion.crossfade(chromeGlass, changes: {
                self.collapse.place(at: target)
                self.applyCollapse(target)
            }, completion: { [weak self] in
                guard let self, crossfade == self.crossfades else { return }
                self.crossfadeTarget = nil
                self.snapEnded(at: target)
            })
            return
        }
        guard animated else {
            snap.jump(to: target)
            collapse.settle(at: target)
            applyCollapse(target)
            snapEnded(at: target)
            return
        }
        // At rest the driver's value is stale: the drag moved the bar since.
        if !snap.isRunning { snap.jump(to: collapse.progress) }
        let spring = target >= ChromeRest.hidden.progress ? Motion.toolbarHide : Motion.toolbarSnap
        snap.animate(to: target, velocity: velocity, spring: spring, in: view, onFrame: { [weak self] progress in
            guard let self else { return }
            self.collapse.place(at: progress)
            self.applyCollapse(self.collapse.progress)
        }, completion: { [weak self] in
            self?.snapEnded(at: target)
        })
    }

    private func headBar(to target: CGFloat) {
        let signposter = Signposts.signposter
        if collapseInterval == nil { collapseInterval = signposter.beginInterval(Signposts.toolbarCollapse) }
        if snapInterval == nil { snapInterval = signposter.beginInterval(Signposts.toolbarSnap) }
        // A bar coming back takes its inset now, so a fixed page footer rises with it; a bar going away keeps
        // the inset until it rests (`snapEnded`).
        let rest = ChromeRest(progress: target)
        pageInset.barHeading(to: rest)
        applyPendingInset()
        cancelCrossfade()
        collapse.head(to: rest)
        if rest != .expanded { endFramelessTip() }
        revealEdge.isUserInteractionEnabled = false
    }

    /// Lets go of the bar's own spring and returns where the bar stands: frameless moves it on its progress.
    func takeBarForFrameless(to target: CGFloat) -> CGFloat {
        headBar(to: target)
        snap.stop()
        return collapse.progress
    }

    func placeBarForFrameless(at progress: CGFloat) {
        collapse.place(at: progress)
        applyCollapse(progress)
    }

    func returnBarFromPush(to rest: ChromeRest) { settleCollapse(at: rest.progress, animated: true) }

    func barLandedForFrameless(at target: CGFloat) {
        snap.jump(to: target)
        snapEnded(at: target)
    }

    /// So its completion does not end the snap.
    private func cancelCrossfade() {
        crossfades += 1
        crossfadeTarget = nil
    }

    private func snapEnded(at target: CGFloat) {
        let signposter = Signposts.signposter
        if let interval = snapInterval {
            signposter.endInterval(Signposts.toolbarSnap, interval, "settled")
            snapInterval = nil
        }
        if let interval = collapseInterval {
            signposter.endInterval(Signposts.toolbarCollapse, interval)
            collapseInterval = nil
        }
        let rest = ChromeRest(progress: target)
        collapse.settle(at: target)
        updateRevealEdge()
        pageInset.barRested(rest)
        applyPendingInset()
        framelessMayHaveSettled()
    }

    // MARK: UIScrollViewDelegate

    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        guard scrollView === pageScrollView else { return }
        // A second finger that moves the page has the bar.
        cancelFramelessPush()
        switcherHint.momentPassed("scrolled")
        // The page is moving under the launch picture: the live page takes over now.
        dropLaunchCover(animated: true)
        riseFromEnd = nil
        // A strip a lost drag left under the finger goes on with the field.
        if duo.top.fingerBandBottom != nil { endFingerStrip(expanding: collapse.rest == .expanded) }
        duo.top.dragUpTravel = 0
        resumeFingerStrip(on: scrollView)
        // A drag during a snap between expanded and the pill takes the bar from where it is on screen. Hiding
        // and coming back finish, and the drag can still turn them around (`ChromeCollapse.scrolled`).
        let runningTarget = barHeading ?? crossfadeTarget
        if !framelessUI.ownsChrome, let runningTarget, runningTarget <= 1, collapse.progress <= 1 {
            cancelCrossfade()
            pageInset.barMoved()
            collapse.settle(at: snap.stop())
            if let interval = snapInterval {
                Signposts.signposter.endInterval(Signposts.toolbarSnap, interval, "grabbed")
                snapInterval = nil
            }
        }
        collapse.resetTracking()
    }

    /// The system's share of the insets changed (a page zoomed past the width scrolls sideways, and the safe
    /// area's sides join the adjustment): the page's sides are set again so the two together stay the obscured
    /// sides.
    public func scrollViewDidChangeAdjustedContentInset(_ scrollView: UIScrollView) {
        guard let webView = scrollView.superview as? WKWebView else { return }
        scrollView.followObscuredSides(of: webView.obscuredContentInsets)
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        let signposter = Signposts.signposter
        let step = signposter.isEnabled && scrollView === pageScrollView ? signposter.beginInterval(Signposts.scrollStep) : nil
        defer { if let step { signposter.endInterval(Signposts.scrollStep, step) } }
        // Any page under the top bar, a split's other pane and the reader too. Marked under the bottom pill as
        // well, so a page scrolled there is not taken for one at its top after an unfold.
        if keepTurnAnchor(of: scrollView) { return }
        let bar = duo.topGeometry
        let mark = pageMarks.object(forKey: scrollView)
        // Read before the mark takes this callback's values.
        let last = mark.map { (offsetY: $0.offsetY, previousOffsetY: $0.previousOffsetY, time: $0.time, layout: $0.layout, stripReveal: $0.stripReveal) }
        let layout = PageScrollMark.Layout(scrollView)
        var hold: (generation: Int, fitted: Bool)?
        // Only a page at its top or held has anything to check: one comparison per callback while reading.
        if let bar, let mark, mark.holdsTop || mark.atTop, !scrollView.isMovedByReader,
           abs(scrollView.contentOffset.y + scrollView.adjustedContentInset.top) <= bar.expandedInset {
            if mark.holdsTop {
                hold = (mark.holdGeneration, mark.fittedAtResize)
            } else if layout.size.width != mark.layout.size.width {
                // Held until the resize lands, and never longer than the backstop.
                pageHolds += 1
                hold = (pageHolds, mark.layout.fitsWidth)
                endPageHold(pageHolds, of: scrollView, after: FixedChoices.pageTopHoldLimit)
            }
        }
        let reveal = bar.flatMap { stripReveal($0, for: scrollView, keeping: hold != nil ? last?.stripReveal : nil) }
        if let mark {
            mark.update(scrollView, layout: layout, stripReveal: reveal, hold: hold)
        } else {
            pageMarks.setObject(PageScrollMark(scrollView, layout: layout, stripReveal: reveal, hold: hold), forKey: scrollView)
        }
        // The relayout for the new width landed. The hold ends once this turn of the run loop is through:
        // WebKit sets the content size and the offset apart, and both are the layout's.
        if let hold, let last, layout.contentSize != last.layout.contentSize, layout.fitsWidth || !hold.fitted {
            endPageHold(hold.generation, of: scrollView, after: 0)
        }
        if let bar {
            if !duo.top.isPushingPages, scrollView.keepPageTopUnderBar(
                webKitTop: (scrollView.superview as? WKWebView)?.obscuredContentInsets.top ?? pageObscuredTop(bar), previousY: last?.offsetY, stepBefore: last.flatMap { last in
                    // Only a step of a move still under way.
                    CACurrentMediaTime() - last.time <= FixedChoices.pageTopEaseFrameGap ? last.offsetY - last.previousOffsetY : nil
                }
            ) { return }
            if hold != nil, scrollView.holdPageTop() { return }
            topBarPageDidScroll(bar)
            updateSplitGutterTop()
        }
        guard scrollView === pageScrollView, !isEditingAddress else { return }
        let (top, bottom) = scrollRange(scrollView)
        let offset = scrollView.contentOffset.y

        if pageInset.pending != nil { applyPendingInset() }

        let tracking = scrollView.isTracking
        // Two fingers are a zoom, or the pinch to summarize, whose bounce moves the page down: never a pull.
        if tracking { trackPull(scrollView.isZooming || scrollView.isZoomBouncing ? 0 : top - offset) }
        if framelessUI.ownsChrome { return framelessPageScrolledUnderIt() }
        guard !framelessUI.isPushed else { return }
        // Only the user's scrolling moves the bar, not a page's own scroll, a zoom or the rise at the end.
        guard tracking || scrollView.isDecelerating else { return }
        let mayHide = pageAllowsHiding(scrollView)
        // A hidden bar on a page that became too short, or in a state that no longer allows it, comes back.
        if collapse.rest == .hidden, !mayHide { return revealChrome(.shortPage) }
        guard bottom - top > collapse.distance * 2 else { return }
        let isHidden = collapse.rest == .hidden
        let velocity = tracking && isHidden ? -scrollView.panGestureRecognizer.velocity(in: scrollView).y / 1000 : 0
        let change = collapse.scrolled(
            to: offset, top: top, bottom: bottom, pageEnd: pageEnd(scrollView),
            tracking: tracking, snapping: isChromeSnapping, velocity: velocity,
            canHide: !isHidden && mayHide
        )
        let stripMoved = bar != nil && last != nil
            && followUpwardDrag(delta: offset - (last?.offsetY ?? offset), tracking: tracking, scrollView: scrollView)
        switch change {
        case .none:
            if stripMoved { redrawTopBand() }
        case .moved:
            if collapseInterval == nil {
                collapseInterval = signposter.beginInterval(Signposts.toolbarCollapse)
            }
            applyCollapse(collapse.progress)
        case .hide:
            hideChrome(tracking ? "reading" : "coast")
        case .reveal:
            revealChrome(offset <= top ? .pageTop : offset >= pageEnd(scrollView) ? .pageEnd : .scrollUp)
        }
        if offset != last?.offsetY {
            framelessPageScrolled()
            framelessTipScrolled()
        }
    }

    /// A page back at the size and layout it had when the window started to turn goes back to exactly the place
    /// it was read at (`PageTurnAnchor`). A move of the reader ends the anchor. Returns true when it moved the
    /// page (the move calls this callback again).
    @discardableResult
    func keepTurnAnchor(of scrollView: UIScrollView) -> Bool {
        guard let anchor = turnAnchors.object(forKey: scrollView) else { return false }
        if scrollView.isMovedByReader {
            turnAnchors.removeObject(forKey: scrollView)
            return false
        }
        // Not for a page read at its top: there the top hold keeps it (`PageScrollMark.holdsTop`).
        guard anchor.isSettling, !anchor.isRestoring, !anchor.wasAtTop, anchor.matches(scrollView) else { return false }
        // Off once the turn is over and this turn of the run loop is through: WebKit's own moves for the
        // relayout come until then. During the turn its completion ends it (`keepTurnAnchors`).
        if !duo.isResizing { DispatchQueue.main.async { [weak anchor] in anchor?.isSettling = false } }
        guard abs(scrollView.contentOffset.y - anchor.offsetY) > 0.01 else { return false }
        Signposts.signposter.emitEvent(Signposts.pageTurnKept)
        anchor.isRestoring = true
        scrollView.contentOffset.y = anchor.offsetY
        anchor.isRestoring = false
        return true
    }

    private var shownPageScrollViews: [UIScrollView] {
        var scrollViews = shownPanes.compactMap { index in
            session.tabs.panes[index].flatMap { session.tabs.existingTab($0) }.flatMap { session.pool.scrollView(for: $0) }
        }
        if let reader = engineUI.reader.webView?.scrollView { scrollViews.append(reader) }
        return scrollViews
    }

    /// A fold or rotation ended: a page already laid out as when the turn started goes back to its place now,
    /// because WebKit's last move may have come before, with no callback after it.
    func keepTurnAnchors() {
        for scrollView in shownPageScrollViews {
            keepTurnAnchor(of: scrollView)
            if let anchor = turnAnchors.object(forKey: scrollView) {
                DispatchQueue.main.async { [weak anchor] in anchor?.isSettling = false }
            }
            // The next turn keeps the anchor only if the page is still where this turn left it.
            turnAnchors.object(forKey: scrollView)?.noteTurnEnded(scrollView)
        }
    }

    /// A fold or rotation starts: each shown page keeps where it is now, unless it is still where the last turn
    /// left it (then the place read before that turn stands).
    func setTurnAnchors() {
        for scrollView in shownPageScrollViews {
            if let anchor = turnAnchors.object(forKey: scrollView), anchor.isUntouchedSinceTurn(scrollView) {
                anchor.isSettling = true
            } else {
                turnAnchors.setObject(PageTurnAnchor(scrollView), forKey: scrollView)
            }
        }
    }

    /// A newer hold than `generation` is left alone. `delay` 0: once this turn of the run loop is through.
    private func endPageHold(_ generation: Int, of scrollView: UIScrollView, after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak scrollView] in
            guard let self, let scrollView, let mark = pageMarks.object(forKey: scrollView),
                  mark.holdGeneration == generation else { return }
            mark.holdsTop = false
        }
    }

    public func scrollViewWillEndDragging(
        _ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>
    ) {
        guard scrollView === pageScrollView else { return }
        pullHapticPrepared = false
        if pullTracker.released() {
            refresh()
        } else {
            pullIndicator.hide()
        }
        defer { expandOnRelease = false }
        var expanding = true
        defer { endFingerStrip(expanding: expanding) }
        guard !isEditingAddress, !framelessUI.ownsChrome else { return }
        // An upward flick brings the tabs back with the address, however short the drag before it.
        if duo.topGeometry != nil, -velocity.y > ChromeCollapse.clearVelocity,
           scrollView.contentOffset.y > scrollRange(scrollView).top {
            releaseLatchedStrip("flick")
        }
        // The snap runs alongside the page's deceleration instead of waiting for it to end. A reveal under way
        // finishes as it is.
        let runningTarget = barHeading ?? crossfadeTarget
        if runningTarget == 0, collapse.rest == .expanded { return }
        let (top, bottom) = scrollRange(scrollView)
        let offset = scrollView.contentOffset.y
        let collapsible = bottom - top > collapse.distance * 2
        let rest: ChromeRest
        let coastEnd = targetContentOffset.pointee.y
        if !collapsible || expandOnRelease || ChromeCollapse.staysAtTop(offset: offset, top: top, coastEnd: coastEnd) {
            rest = .expanded
        } else {
            let nearEnd = pageEnd(scrollView) - collapse.distance
            rest = collapse.settleTarget(
                velocity: velocity.y, coast: coastEnd - offset,
                canHide: pageAllowsHiding(scrollView),
                coastReachesEnd: coastEnd >= nearEnd, atEnd: offset >= nearEnd
            )
        }
        expanding = rest == .expanded
        let target = rest.progress
        switch rest {
        case .hidden:
            // A flick that will carry the reader past the hide travel goes straight there, in one motion.
            if collapse.rest != .hidden { hideChrome("flick") }
        case .expanded where collapse.rest == .hidden:
            revealChrome(.scrollUp)
        default:
            settleCollapse(
                at: target, animated: true, velocity: collapse.snapVelocity(scrollVelocity: velocity.y, toward: target)
            )
        }
    }

    public func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        guard scrollView === pageScrollView else { return }
        // The bar came back at the end under the finger: the page rises now, unless the finger left the end.
        if let riseFromEnd {
            if scrollView.contentOffset.y >= riseFromEnd - 1 { riseToEnd(scrollView) } else { self.riseFromEnd = nil }
        }
        guard !decelerate else { return }
        applyPendingInset()
    }

    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        guard scrollView === pageScrollView else { return }
        applyPendingInset()
    }

    public func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
        guard scrollView === pageScrollView, !framelessUI.ownsChrome else { return }
        expandChrome(animated: true)
    }

    /// A status bar tap while the bar is hidden brings the bar back and keeps the reader's place; the next tap
    /// scrolls to the top.
    public func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        guard !framelessUI.ownsChrome else { return true }
        // Under a top bar the bar comes back as the page scrolls up, so its top arrives under the whole bar,
        // never under the slim band with a gap above it.
        if scrollView === pageScrollView, chromeOnTop, collapse.rest != .expanded {
            revealChrome(.statusBar)
            return true
        }
        guard scrollView === pageScrollView, collapse.rest == .hidden else { return true }
        revealChrome(.statusBar)
        return false
    }

    // MARK: Pull to refresh

    private func trackPull(_ distance: CGFloat) {
        guard rules.pullToRefresh else { return }
        if distance > 0 { pullIndicator.follow(pull: distance, threshold: PullToRefreshTracker.threshold) }
        if distance > PullToRefreshTracker.threshold / 2, !pullHapticPrepared {
            pullHapticPrepared = true
            Haptic.threshold.prepare(in: view)
            Haptic.selection.prepare(in: view)
        } else if distance <= 0 {
            pullHapticPrepared = false
        }
        switch pullTracker.pulled(distance) {
        case .armed:
            Haptic.threshold.play(in: view)
            Signposts.signposter.emitEvent(Signposts.pullToRefreshArm)
            pullIndicator.setArmed(true)
        case .disarmed:
            Haptic.selection.play(in: view)
            pullIndicator.setArmed(false)
        case nil:
            break
        }
    }

    private func refresh() {
        Signposts.signposter.emitEvent(Signposts.pullToRefresh)
        pullIndicator.beginRefreshing()
        if isShowingReader { return reloadPage() }
        dropLaunchCover(animated: true)
        currentTab?.reloadAtTop()
    }

    // MARK: Buttons and page menu

    func goBack() {
        guard canGoBack else { return Haptic.nothingThere.play() }
        tabsUI.swipe.cancel()
        Signposts.signposter.emitEvent(Signposts.navBack)
        notePersonAction()
        bringPageForwardForItsBar()
        performBack()
    }

    func goForward() {
        guard let tab = currentTab, !isShowingReader, tab.canGoForward else { return Haptic.nothingThere.play() }
        tabsUI.swipe.cancel()
        Signposts.signposter.emitEvent(Signposts.navForward)
        notePersonAction()
        dropLaunchCover(animated: true)
        bringPageForwardForItsBar()
        tab.goForward()
    }

    /// Something the user chose covers the page while its bar is there: the side pane at full width, or Messages
    /// filling the window beside the Duo's vertical bar. The bar's buttons rest then, but a menu of theirs opened
    /// before can still pick a page.
    var pageIsCoveredForItsBar: Bool {
        let wholePane = sidePaneUI.isRequested && (sidePaneUI.takesOver || sidePaneUI.widthChoice.takesOver)
        return wholePane || (isMessagesSurfaceOpen && currentRules().state.usesVerticalBar)
    }

    /// A control that acts on the page brings it forward first, so no control acts on something the user can't
    /// see (docs/state-rules.md, "A page covered by Messages").
    func bringPageForwardForItsBar() {
        guard pageIsCoveredForItsBar else { return }
        givePageItsRoom(for: .requestedTab, cause: .user)
    }

    /// Reads whether the page is a favorite first (one indexed read off the main thread), so the sheet opens
    /// complete.
    /// - Parameter stillWanted: asked when the read is back, before the sheet shows: on false nothing shows.
    func showPageSheet(from source: (any UIPopoverPresentationControllerSourceItem)? = nil, stillWanted: (() -> Bool)? = nil) {
        guard presentedViewController == nil else { return }
        if isEditingAddress { endAddressEditing() }
        Signposts.signposter.emitEvent(Signposts.pageMenu)
        Signposts.signposter.emitEvent(Signposts.pageSheet)
        endPageSheetShow()
        pageSheetShow = Signposts.signposter.beginInterval(Signposts.pageSheetShow)
        // Under a saved copy over a failed load, that is the page that failed, not the one the tab last showed.
        guard let url = pageAddress, LiveAddressBarData.isRecordable(url), currentRules().favorite else {
            lastPageMarks = nil
            return presentPageSheet(from: source)
        }
        Task { [weak self, data] in
            let marks = await data.pageMarks(for: url)
            guard let self else { return }
            // No sheet arrives late over whatever is there now.
            guard stillWanted?() ?? true, self.presentedViewController == nil else { return self.endPageSheetShow() }
            self.lastPageMarks = marks
            self.presentPageSheet(from: source)
        }
    }

    /// Where the page sheet, and what it hands on, points from: always something on screen now. UIKit ends the
    /// app on a popover from anything else.
    var moreSource: any UIPopoverPresentationControllerSourceItem {
        if let anchor = pageSheetAnchor, Self.isOnScreen(anchor) { return anchor }
        // The skinny bar has no More: the pill's long press opens the same sheet.
        if rules.usesSkinnyBar { return pill }
        // Under a top bar the system's bar is hidden, its items with it.
        if usesVerticalBar, navigationController?.isToolbarHidden == false, let item = barItems[.more] { return item }
        let button = buttonBar.button(.more)
        return Self.isOnScreen(button) ? button : pill
    }

    private var hungPopover: UIPopoverPresentationController? {
        guard let presented = presentedViewController, !presented.isBeingDismissed, presented.modalPresentationStyle == .popover,
              presented is PageSheetController || presented is PackageNameCard else { return nil }
        return presented.popoverPresentationController
    }

    /// UIKit placed the popover by where More was while the bar was still moving. Each layout pass until it
    /// closes, it points at More again.
    private func pointPopoverAgain() {
        guard let popover = hungPopover else { return popoverTurned = false }
        guard PageSheetController.fitsPopover(traitCollection) else { return }
        popover.sourceItem = moreSource
        popover.containerView?.setNeedsLayout()
    }

    #if DEBUG
    /// `-PlainAnimationSpeed <share>` (Debug builds): for frame strips.
    static let debugAnimationSpeed: Float? = debugNumber("-PlainAnimationSpeed").map { Float($0) }
    /// `-PlainGoAfter <seconds>` (Debug builds): Return goes this much later.
    static let debugGoAfter: TimeInterval? = debugNumber("-PlainGoAfter")
    static var debugGoPending = false

    /// The window's animations and `SpringDriver`'s springs run at `debugAnimationSpeed` from launch.
    public func debugSlowMotion() {
        guard let speed = Self.debugAnimationSpeed else { return }
        SpringDriver.debugTimeScale = Double(speed)
        DispatchQueue.main.async { [weak self] in self?.view.window?.layer.speed = speed }
    }
    /// `-PlainPageSheetCloseAfter <seconds>` (Debug builds): the page sheet closes itself, mid-open.
    static let debugCloseAfter: TimeInterval? = debugNumber("-PlainPageSheetCloseAfter")

    static func debugNumber(_ flag: String) -> Double? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count,
              let value = Double(arguments[index + 1]), value > 0 else { return nil }
        return value
    }
    #endif

    private func endPageSheetShow() {
        guard let state = pageSheetShow else { return }
        pageSheetShow = nil
        Signposts.signposter.endInterval(Signposts.pageSheetShow, state)
    }

    private func presentPageSheet(from source: (any UIPopoverPresentationControllerSourceItem)?) {
        guard presentedViewController == nil else {
            if presentedViewController !== pageSheet { endPageSheetShow() }
            return
        }
        let isPrivate = currentTab?.isPrivate == true
        let controller = PageSheetController(isPrivate: isPrivate) { [weak self] in
            self?.pageSheetModel(marks: self?.lastPageMarks) ?? PageSheetModel()
        }
        controller.onEditAddress = { [weak self, weak controller] in
            controller?.dismiss(animated: true)
            self?.beginEditingPageAddress()
        }
        // A view that left the window while the page's marks were read gives way to More.
        pageSheetAnchor = source as? UIView
        let anchor = source is UIView ? moreSource : source ?? moreSource
        pageSheetAnchor = anchor as? UIView
        // A popover on a wide screen, otherwise a bottom sheet. Regular width alone is not wide: a Pro Max on its
        // side has it with a compact height, where UIKit draws a popover over the whole window with no way out.
        if PageSheetController.fitsPopover(traitCollection) {
            controller.modalPresentationStyle = .popover
            if let popover = controller.popoverPresentationController {
                popover.sourceItem = anchor
                popover.permittedArrowDirections = [.up, .down]
                // Arrow and card as one paper surface, not a glass arrow and rim around a paper card.
                popover.popoverBackgroundViewClass = isPrivate ? CoalPopoverBackground.self : PaperPopoverBackground.self
                popover.delegate = controller
                controller.fit(popover.adaptiveSheetPresentationController)
            }
            controller.currentSource = { [weak self] in self?.moreSource }
            controller.growsFromSource = !Motion.prefersCrossfade
            controller.onRest = { [weak self] in
                self?.endPageSheetShow()
                self?.pageSheetDidSettle()
            }
        } else {
            controller.modalPresentationStyle = .pageSheet
            if let sheet = controller.sheetPresentationController { controller.fit(sheet) }
        }
        controller.onDismissed = { [weak self] in self?.sheetDidClose() }
        pageSheet = controller
        #if DEBUG
        if let speed = Self.debugAnimationSpeed, view.window?.layer.speed != speed { view.window?.layer.speed = speed }
        #endif
        if controller.growsFromSource {
            present(controller, animated: false)
        } else {
            present(controller, animated: true) { [weak self] in
                self?.endPageSheetShow()
                self?.pageSheetDidSettle()
            }
        }
        #if DEBUG
        // XCUITest can't tap during an animation.
        if let delay = Self.debugCloseAfter {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak controller] in controller?.dismiss(animated: true) }
        }
        #endif
    }

    /// The sheet's content (docs/state-rules.md §4, docs/decisions.md "The page sheet, simplified"): one order on
    /// every screen and in every state, each block only where its `ControlRules` rule allows it, never moved.
    func pageSheetModel(marks: PageMarks?) -> PageSheetModel {
        let rules = currentRules()
        var model = PageSheetModel()
        // The bottom of the sheet, on every page and on the start screen alike.
        var tail: [PageSheetModel.Row] = []
        if let windowChips = windowChipsRow(for: rules.shareAndCopy ? currentTab : nil, rules: rules) { tail.append(windowChips) }
        // A row of its own, so the places keep one row on the narrowest phone.
        if !rules.moreNewTabOpensPrivate { tail.append(.action(leavePrivateAction())) }
        tail += downloadsMenuItems().compactMap { ($0 as? UIAction).map { .action($0) } }
        // New Tab and Show All Tabs together make a row of their own: six chips do not fit one row.
        let tabsChips = newTabItemForMore(rules) + showAllTabsItemForMore(rules)
        let places = placesForMore()
        if tabsChips.count > 1 {
            tail.append(.chips(tabsChips))
            tail.append(.chips(places))
        } else if tabsChips.count + places.count > FixedChoices.placesChipsPerRow, let newTab = tabsChips.first {
            tail.append(.action(newTab))
            tail.append(.chips(places))
        } else {
            tail.append(.chips(tabsChips + places))
        }

        guard rules.shareAndCopy, let tab = currentTab, let url = pageAddress else {
            model.rows = tail
            return model
        }
        let page = namedPage(tab, url: url)
        // Marks of the page before a redirect are not this one's.
        let marks = marks?.url == url ? marks : nil

        var back: UIAction?
        if rules.back.isVisible {
            let action = UIAction(title: String(localized: "Back"), image: UIImage(systemName: "chevron.backward")) { [weak self] _ in self?.goBack() }
            if !rules.back.isEnabled { action.attributes = .disabled }
            action.accessibilityIdentifier = "pageSheet.back"
            back = action
        }
        var forward: UIAction?
        if rules.forward.isVisible {
            let action = UIAction(title: String(localized: "Forward"), image: UIImage(systemName: "chevron.forward")) { [weak self] _ in self?.goForward() }
            if !rules.forward.isEnabled { action.attributes = .disabled }
            action.accessibilityIdentifier = "pageSheet.forward"
            forward = action
        }
        let copy = UIAction(title: String(localized: "Copy Link"), image: UIImage(systemName: "link")) { [weak self] _ in self?.copyPageAddress(url) }
        copy.accessibilityIdentifier = "menu.copyLink"
        var reload: UIAction?
        switch rules.reload {
        case .reload:
            let action = UIAction(title: String(localized: "Reload"), image: UIImage(systemName: "arrow.clockwise")) { [weak self] _ in
                Signposts.signposter.emitEvent(Signposts.reload)
                self?.reloadPage()
            }
            action.accessibilityIdentifier = "menu.reload"
            reload = action
        case .stop:
            // Not an X: in a sheet's top corner an X reads as "close the sheet".
            let action = UIAction(title: String(localized: "Stop"), image: UIImage(systemName: "stop.circle")) { [weak tab] _ in
                Signposts.signposter.emitEvent(Signposts.reload, "stop")
                tab?.stopLoading()
            }
            action.accessibilityIdentifier = "menu.stop"
            reload = action
        case .hidden:
            break
        }
        let host = url.host().map(Self.siteName) ?? url.absoluteString
        let notSecure = tab.security == .notSecure || tab.security == .certificateBypassed
        model.address = .init(
            host: host, notSecure: notSecure, profile: shownProfileName, back: back, forward: forward, copy: copy, reload: reload
        )

        // At most four, Share always last.
        var tiles: [UIAction] = []
        if rules.findOnPage {
            let find = UIAction(title: String(localized: "Find on Page"), image: UIImage(systemName: "doc.text.magnifyingglass")) { [weak self] _ in
                self?.findOnPage(cause: .user)
            }
            find.accessibilityIdentifier = "menu.find"
            tiles.append(find)
        }
        tiles += readerMenuItems(rules.reader).compactMap { $0 as? UIAction }
        tiles += summarizeMenuItems(rules).compactMap { $0 as? UIAction }
        tiles += translateMenuItems(for: tab, item: rules.translate).compactMap { $0 as? UIAction }
        let share = UIAction(title: String(localized: "Share"), image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in
            guard let self else { return }
            self.share(page, from: self.moreSource)
        }
        share.accessibilityIdentifier = "menu.share"
        model.tiles = Array(tiles.prefix(3)) + [share]

        var chips: [UIMenuElement] = []
        if rules.favorite, let isFavorite = marks?.isFavorite {
            let title = tab.title
            let favorite = UIAction(
                title: isFavorite ? String(localized: "Remove from Favorites") : String(localized: "Add to Favorites"),
                image: UIImage(systemName: isFavorite ? "star.fill" : "star")
            ) { [weak self] _ in
                self?.setFavorite(!isFavorite, url: url, title: title)
            }
            favorite.accessibilityIdentifier = "menu.favorite"
            if isFavorite { favorite.state = .on }
            chips.append(favorite)
        }
        if rules.readLater, let isSaved = marks?.isSaved {
            chips.append(readLaterMenuItem(for: tab, url: url, isSaved: isSaved))
        }
        if let package = savePackageMenuItem(for: tab, url: url) { chips.append(package) }
        if let send = sendInPlainMenuItem(rules, page: page) { chips.append(send) }
        if let comments = siteCommentsMenuItem(for: tab, rules: rules) { chips.append(comments) }
        var rows: [PageSheetModel.Row] = []
        switch chips.count {
        case 0: break
        case 1: if let action = chips[0] as? UIAction { rows.append(.action(action)) }
        default: rows.append(.chips(chips))
        }

        if let listen = listenSheetRow(for: tab, rules: rules) { rows.append(listen) }
        if let site = siteSettingsMenu(for: tab, url: url, rules: rules) { rows.append(.menu(site)) }
        if mayHideControls {
            let hide = UIAction(title: String(localized: "Hide Controls"), image: UIImage(glyph: .frameless)) { [weak self] _ in
                self?.hideControls(of: tab)
            }
            hide.accessibilityIdentifier = "menu.hideControls"
            rows.append(.action(hide))
        }
        if rules.savePDF { rows += pdfMenuItems(for: tab).compactMap { ($0 as? UIAction).map { .action($0) } } }
        // The pick bar rises as the sheet goes down: the chrome never comes back between.
        model.handsOver.insert("menu.hideItems")
        model.redrawsInPlace = ["menu.zoomOut", "menu.zoomReset", "menu.zoomIn"]
        // With the page covered, each of its items brings it forward first. Copy Link answers in place, and the
        // window's items need no page.
        if pageIsCoveredForItsBar {
            if let reload = model.address?.reload { model.address?.reload = pageFirst(reload) }
            model.tiles = model.tiles.map(pageFirst)
            rows = rows.map { row in
                switch row {
                case .action(let action, let stays): .action(pageFirst(action), stays: stays)
                case .menu(let menu): .menu(pageFirst(menu))
                case .chips(let chips): .chips(chips.map { ($0 as? UIAction).map(pageFirst) ?? ($0 as? UIMenu).map(pageFirst) ?? $0 })
                }
            }
        }
        model.rows = rows + tail
        return model
    }

    /// `action`, bringing the page forward before it acts: the same title, glyph, state and identifier, so the
    /// sheet draws and finds it as before.
    private func pageFirst(_ action: UIAction) -> UIAction {
        let wrapped = UIAction(
            title: action.title, subtitle: action.subtitle, image: action.image,
            identifier: action.identifier, discoverabilityTitle: action.discoverabilityTitle,
            attributes: action.attributes, state: action.state
        ) { [weak self] _ in
            self?.bringPageForwardForItsBar()
            action.performWithSender(nil, target: nil)
        }
        wrapped.accessibilityIdentifier = action.accessibilityIdentifier
        wrapped.accessibilityLabel = action.accessibilityLabel
        return wrapped
    }

    private func pageFirst(_ menu: UIMenu) -> UIMenu {
        menu.replacingChildren(menu.children.map { element in
            if let submenu = element as? UIMenu { return pageFirst(submenu) }
            return (element as? UIAction).map(pageFirst) ?? element
        })
    }

    /// They dim only while the database opens (the first moments after launch).

    private func placesForMore() -> [UIAction] {
        let history = UIAction(title: String(localized: "History"), image: UIImage(systemName: "clock")) { [weak self] _ in
            self?.showHistory(cause: .user)
        }
        history.accessibilityIdentifier = "menu.history"
        let readingList = readingListMenuItem()
        let favorites = UIAction(title: String(localized: "Favorites"), image: UIImage(systemName: "star.square.on.square")) { [weak self] _ in
            self?.showFavoritesEditor()
        }
        favorites.accessibilityIdentifier = "menu.editFavorites"
        let settings = UIAction(title: String(localized: "Settings"), image: UIImage(systemName: "gearshape")) { [weak self] _ in
            self?.showSettings()
        }
        settings.accessibilityIdentifier = "menu.settings"
        let places = [history, readingList, packagesMenuItem(), favorites, settings]
        if !sheets.isReady { for item in places { item.attributes = .disabled } }
        return places
    }

    /// Everything Plain remembers for this site. Zoom first: it keeps the menu open and shows the new size. Nil
    /// when nothing applies.
    func siteSettingsMenu(for tab: Tab, url: URL, rules: ControlRules) -> UIMenu? {
        var sections: [UIMenuElement] = []
        if rules.zoom {
            sections.append(UIMenu(options: .displayInline, preferredElementSize: .medium, children: zoomActions(for: tab)))
        }
        let hidden = hiddenItemsMenuItems(for: tab, rules: rules)
        if !hidden.isEmpty { sections.append(UIMenu(options: .displayInline, children: hidden)) }
        let site = siteMenuItems(
            for: tab, url: url, desktop: rules.desktopSite, blocking: rules.blockingToggle, darkPages: rules.pageAppearanceMenu
        )
        if !site.isEmpty {
            // Pop-ups once the site tried to open one or is allowed (`+Popups`).
            sections.append(UIMenu(options: .displayInline, children: site + popupMenuItems(for: tab, url: url)))
            let permissions = sitePermissionMenuItems(for: tab)
            if !permissions.isEmpty { sections.append(UIMenu(options: .displayInline, children: permissions)) }
        }
        guard !sections.isEmpty else { return nil }
        let menu = UIMenu(
            // No host under it: the page sheet's header names the site.
            title: String(localized: "Site Settings"), image: UIImage(systemName: "slider.horizontal.3"),
            children: sections
        )
        menu.accessibilityIdentifier = "menu.siteSettings"
        return menu
    }

    /// Only on a wide screen. An empty pane of a split can still be swapped or closed.
    private func windowChipsRow(for tab: Tab?, rules: ControlRules) -> PageSheetModel.Row? {
        var chips: [UIMenuElement] = paneMenuItems(for: tab, rules: rules) + sidePaneMenuItems(rules)
        for case let inline as UIMenu in otherWindowsMenu() { chips += inline.children }
        switch chips.count {
        case 0: return nil
        case 1:
            if let menu = chips[0] as? UIMenu { return .menu(menu) }
            return (chips[0] as? UIAction).map { .action($0) }
        default: return .chips(chips)
        }
    }

    /// The host without `www.`, as the pill shows it.
    static func siteName(_ host: String) -> String {
        host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    func setFavorite(_ isFavorite: Bool, url: URL, title: String?) {
        Signposts.signposter.emitEvent(Signposts.favoriteToggle)
        Task { [weak self, data] in
            if await data.setFavorite(isFavorite, url: url, title: title) {
                self?.refreshFocusContent()
                Haptic.success.play()
            } else {
                Haptic.nothingThere.play()
            }
        }
    }

    // MARK: Feature sheets

    /// - Parameter mark: a Plain Team card's mark on a row, sent once the sheet has settled.
    func showSettings(mark: PlaceMarkRequest? = nil) {
        // Tab Layout applies only where a tab list fits.
        let isTabLayoutAvailable = duo.layout?.tabLayoutAvailable ?? false
        // AutoFill's first address starts with the name the user already gave Plain (the Passport's).
        sheets.autoFillModel?.suggestedName = autoFillSuggestedName
        let shown = Signposts.signposter.beginInterval(Signposts.settingsShow)
        let sheet = sheets.settings(isTabLayoutAvailable: isTabLayoutAvailable, passport: settingsPassport(), mark: mark) { [weak self] in
            self?.closeSheet()
        }
        guard let sheet, presentedViewController == nil else {
            mark?.onMarked?(false)
            return Signposts.signposter.endInterval(Signposts.settingsShow, shown)
        }
        present(sheet, signpost: Signposts.settingsOpen, shown: {
            Signposts.signposter.endInterval(Signposts.settingsShow, shown)
            mark?.fire()
        })
    }

    /// - Parameter asSheet: a sheet even where the side pane could hold it: a Plain Team card opened it from
    ///   Messages in the pane, which stays.
    func showHistory(cause: PaneCause, asSheet: Bool = false) {
        if !asSheet, currentRules().historyInSidePane {
            openSidePane(.history, cause: cause)
            return
        }
        let history = sheets.history(
            onOpen: { [weak self] url in
                self?.closeSheet { self?.load(url) }
            },
            onDone: { [weak self] in self?.closeSheet() }
        )
        present(history, signpost: Signposts.historyShow)
    }

    /// - Parameter fromField: opened from the search field's favorites: the field comes back after the sheet, even
    ///   when the menu already ended the editing.
    func showFavoritesEditor(editing: Bool = false, fromField: Bool = false) {
        var opened = false
        let editor = sheets.favoritesEditor(
            startsEditing: editing,
            onOpen: { [weak self] url in
                opened = true
                self?.closeSheet { self?.load(url) }
            },
            onImport: { [weak self] in
                // The import sheet takes the favorites sheet's place; the field stays closed.
                opened = true
                self?.showImport(source: "favorites")
            },
            onDone: { [weak self] in self?.closeSheet() }
        )
        guard let editor else { return }
        let wasEditing = fromField || isEditingAddress
        if wasEditing { endEditing() }
        // Once the sheet has gone, never under it or under what took its place: a field out of sight keeps no
        // keyboard.
        let reopen: () -> Void = { [weak self] in
            guard let self, wasEditing, !opened, self.presentedViewController == nil, !self.addressBarIsCovered, !self.isPrivateLocked
            else { return }
            _ = self.pill.beginEditing()
        }
        present(editor, signpost: Signposts.favoritesEditorOpen, onClose: reopen)
    }

    /// - Parameter shown: runs once the sheet is on screen and settled.
    func present(
        _ controller: UIViewController?, signpost: StaticString, onClose: (() -> Void)? = nil, shown: (() -> Void)? = nil
    ) {
        guard let controller, presentedViewController == nil else { return }
        Signposts.signposter.emitEvent(signpost)
        controller.presentationController?.delegate = self
        sheetClosed.set(onClose, for: controller)
        present(controller, animated: true, completion: shown)
    }

    func closeSheet(then completion: (() -> Void)? = nil) {
        guard presentedViewController != nil else { return }
        let closed = takeSheetClosed(for: presentedViewController)
        dismiss(animated: true) { [weak self] in
            completion?()
            closed?()
            self?.sheetDidClose()
        }
    }

    private func takeSheetClosed(for sheet: UIViewController?) -> (() -> Void)? {
        sheetClosed.take(for: sheet)
    }

    private func sheetDidClose() {
        shownMessages?.helpPlacesMayHaveChanged(force: true)
        showPendingToast()
        askPageForFramelessField()
        #if DEBUG
        FramelessWatch.endSoon()
        #endif
        tabsUI.tip.showIfPossible(in: self)
        session.tabs.refreshArchiveState()
        // A pass that ended while the sheet covered the switcher.
        offerArchiveNotice()
        // History may have been cleared, favorites edited.
        refreshFocusContent()
    }

    /// The sheet was swiped down.
    public func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        let closed = takeSheetClosed(for: presentationController.presentedViewController)
        closed?()
        sheetDidClose()
    }

    /// The page a More sheet built now names. Until a load commits, and once it failed, the tab's title is still the
    /// page's before.
    private func namedPage(_ tab: Tab, url: URL) -> NamedPage {
        let isItsTitle = tab.loadError == nil && tab.savedURL == tab.url
        let title = isItsTitle && !tab.title.isEmpty ? tab.title : nil
        return NamedPage(url: url, title: title, tabID: tab.id, isPrivate: tab.isPrivate)
    }

    /// `page` with the title that came in since, while its tab still shows it.
    func upToDate(_ page: NamedPage) -> NamedPage {
        guard let tab = currentTab, tab.id == page.tabID, pageAddress == page.url else { return page }
        return namedPage(tab, url: page.url)
    }

    /// Print and Save as PDF act on the page on screen: they need it drawn.
    private func share(_ named: NamedPage, from source: (any UIPopoverPresentationControllerSourceItem)?) {
        let page = upToDate(named)
        Signposts.signposter.emitEvent(Signposts.share)
        // Without its tracking parameters.
        let shared = LinkTracking.cleanedNoting(page.url, for: .sharing, at: "share")
        let item = PageShareItem(url: shared, title: page.title)
        var items: [Any] = [item]
        if let homeScreen = homeScreenItem(page, url: shared) { items.append(homeScreen) }
        let sheet = UIActivityViewController(activityItems: items, applicationActivities: exportActivities(currentRules()))
        sheet.completionWithItemsHandler = { [weak self, weak sheet] type, completed, _, _ in
            if completed, let type, let sheet { self?.runExportActivity(type, after: sheet) }
            self?.shareSheetDidClose()
        }
        sheet.popoverPresentationController?.sourceItem = source ?? pill
        present(sheet, animated: true)
    }

    /// The site's icon comes from Plain's own store, read only once the sheet asks for it.
    private func homeScreenItem(_ page: NamedPage, url: URL) -> HomeScreenItem? {
        let scope = session.tabs.iconScope(of: page.tabID)
        var icon: (@MainActor @Sendable () async -> UIImage?)?
        if let site = FaviconService.site(of: url) {
            let favicons = session.pool.favicons
            icon = { @MainActor [weak favicons] () async -> UIImage? in
                await favicons?.icon(site: site, scope: scope, pixelSize: FixedChoices.faviconStoredPixelSize)?.image
            }
        }
        return HomeScreenItem.make(url: url, title: page.title, isPrivate: page.isPrivate, icon: icon)
    }
}
#endif
