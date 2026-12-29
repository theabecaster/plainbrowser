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

/// The browser's root screen: the page, the URL pill at the bottom, the page's buttons, and the
/// search sheet the pill grows into (`+SearchSheet`).
///
/// Launch order (docs/plan.md, "Engine rules"; docs/state-rules.md, "Launch and return"):
/// 1. The first frame shows what `LaunchPlan` says: with no tab, the search sheet with the field
///    already first responder, keyboard up; with a last tab, its picture and the resting bar; after
///    a long time away, a fresh search over that picture (`+Launch`).
/// 2. After that frame, the pool warms one offscreen web view with `about:blank`
///    (`BrowserSession.start()`), and the last session's tab, if any, comes back under the picture
///    or the sheet; the picture fades once its live page has loaded.
/// 3. The first submitted address goes to that tab, or to a new one that gets the warm web view.
///
/// The tab on screen and its page state live in `+Tab`, the engine's questions (dialogs, sign-in,
/// permissions) in `+EngineHost`, the tab gallery in `+Gallery`, the tabs button, bar swipe
/// hand-offs, archive and link menu in `+Tabs`, and zoom, PDF and downloads in `+PageFeatures`.
/// The bar swipe itself is `TabSwipe`.
///
/// Embed it in a `UINavigationController` with a hidden navigation bar: where the system has a
/// vertical bar (iPhone Duo), the page buttons are the navigation controller's toolbar items and
/// go into that bar.
public final class BrowserViewController: UIViewController, UITextFieldDelegate, UIScrollViewDelegate,
    UIAdaptivePresentationControllerDelegate {
    let session: BrowserSession
    let data: any AddressBarData
    let sheets: FeatureSheets
    /// The window moved to another profile and its history database is open: the app points
    /// the widgets and Shortcuts at that profile's favorites.
    public var onProfileDatabaseChange: ((AppDatabase) -> Void)?
    private let onLaunchReady: () -> Void

    /// The page panes: one, or two in a split on the Duo's inner screen (`+Panes`).
    let panes = PanesController()
    /// The Duo layout: panes, sidebar, the chrome's lane, folds (`+Panes`, `+SideTabs`).
    let duo = DuoUIState()
    #if DEBUG
    /// `-PlainChromeProbe`'s probe (`+ChromeProbe`): told of every glass place the bar sets.
    weak var chromeProbe: ChromeProbe?
    #endif
    /// The side pane beside the page on a wide screen (`+SidePane`).
    let sidePaneUI = SidePaneUIState()
    /// The keyboard shortcuts' focus, the system's undo for a close, the pinch to the overview
    /// and the history menus (`+KeyCommands`, `+Gestures`).
    let gestureUI = GestureUIState()
    /// Where the focused pane's tab is attached. The chrome, the bar swipe, the gallery's zoom and
    /// the reader all act on the focused pane.
    var webContainer: UIView { panes.slots[session.tabs.focusedPane].container }
    /// The focused pane's area (beside a vertical bar, under the status bar): it clips the page and
    /// the bar swipe's neighbour, so neither shows under the system's bar while they slide.
    var pageClip: UIView { panes.slots[session.tabs.focusedPane].clip }
    /// The pill and the button bar, rendered as one glass surface (docs/plan.md, section 5,
    /// Chrome). It covers the view but takes no touches of its own.
    let chromeGlass = Glass.makeContainer(spacing: ChromeGeometry.glassMergeSpacing)
    let pill = AddressPill()
    let buttonBar = ButtonBar()
    /// The pill and the button bar's own parent in the glass container's content: it orders the
    /// row for VoiceOver (`ChromeRowView`).
    let barRow = ChromeRowView()
    let sheet = SearchSheet()
    let pullIndicator = PullIndicator()
    /// The ground of the system's vertical bar (the Duo's outer screen): its column, under the panes.
    let verticalBarGround = VerticalBarGround()
    /// The page whose edge color the ground shows, watched for a change of it (`+VerticalBar`).
    var verticalBarPageColor: NSKeyValueObservation?
    weak var verticalBarPage: WKWebView?
    /// The system's vertical bar itself, for its style in private (`updateVerticalBarStyle`).
    weak var verticalBarContainer: UIView?
    /// The bottom-edge strip a hidden bar leaves behind (the home-indicator zone over the focused
    /// pane): a tap there brings the bar back. It takes touches only while the bar is hidden.
    let revealEdge = UIView()
    var barItems: [PageButton: UIBarButtonItem] = [:]
    /// The system bar's buttons as the rules last had them (`applyToolbarItems`).
    var shownBarItems: Set<PageButton> = []
    /// Every change to the bars' items goes through it: held while a press is on a bar or one of
    /// its menus shows, so the press and the menu are never taken away (`BarItemGate`).
    let barGate = BarItemGate()
    private var watchedBars: [ObjectIdentifier] = []
    private var barWatchers: [BarTouchWatcher] = []
    private var barGateObserver: NSObjectProtocol?

    /// The tab on screen (BrowserCore's `TabStore` owns the list; `EngineTabs` keeps it in step).
    var currentTab: Tab?
    /// The tab's observation, the reader view, the page's error state and the prompt queue.
    let engineUI = EngineUIState()
    /// Hide Distracting Items (`+HiddenItems`).
    let hiddenItemsUI = HiddenItemsUIState()
    /// AutoFill's suggestion bar and save offers (`+AutoFill`).
    let autoFillUI = AutoFillUIState()
    /// The window scene's Full Page answer (`+HiddenItems`), made when the window first shows.
    var fullPageScreenshots: FullPageScreenshots?
    #if DEBUG
    /// UI tests' stand-in for the screenshot editor (`FullPageProbe`).
    var fullPageProbe: FullPageProbe?
    /// The Messages phase 0 proofs (`-PlainProofs`, isolated runs only; `Proofs/`).
    var proofs: ProofsController?
    /// Unit tests only: invoked at the end of `tabSwitchStateDidChange()`.
    var onMenusRefreshedForTests: (() -> Void)?
    #endif
    /// Messages on this window: its full-screen surface and the post tabs' ways back (`Messages/`).
    let messagesUI = MessagesShellState()
    /// The card for a message that arrives while Plain is in front (`Messages/+InAppNotices`).
    let inAppNoticeUI = InAppNoticeUIState()
    let summaryUI = SummaryUIState()
    /// Listen to Page in this window: the tab it reads and the pill's menu (`+Listen`).
    let listenUI = ListenUIState()
    /// Frameless mode in this window (`+Frameless`).
    let framelessUI = FramelessUIState()
    /// Site Comments in this window: the app's hooks, drafts and the open sheet (`SiteComments/`).
    let siteCommentsUI = SiteCommentsUIState()
    /// The pill's package glyph on a carrier's tracking page (`+PagePackage`).
    let pagePackageUI = PagePackageUIState()
    /// The gallery, the bar swipe, neighbour previews and the toast.
    let tabsUI = TabsUIState()
    /// Dark Pages' suggestion and crossfades (`+DarkPages`).
    let darkPagesUI = DarkPagesUIState()
    /// What launch opened to: the last tab's picture and the fresh search's frost (`+Launch`).
    let launchUI = LaunchUIState()
    /// The private lock's shield over this window (`BrowserViewController+PrivateLock`).
    let privateLockUI = PrivateLockUIState()
    let modeFillUI = ModeFillUIState()
    /// What the focused address bar offers before typing, and whether it edits the page's
    /// address (`+AddressFocus`).
    let focusUI = AddressFocusState()
    /// Plain Team's cards: the place opening now and its mark (`+HelpPlaces`).
    let helpPlacesUI = HelpPlacesUIState()
    /// The page sheet's last favorite and reading list answer, for rebuilding the open sheet.
    var lastPageMarks: PageMarks?
    /// The page sheet while it is up, so a change under it (zoom) shows at once.
    weak var pageSheet: PageSheetController?
    /// The view the page sheet's popover hangs from, for what it hands on (Share).
    weak var pageSheetAnchor: UIView?
    /// The window's size classes changed with the page menu or Save Package's card open.
    private var popoverTurned = false
    /// The open `pageSheet.show` interval: More's tap to the sheet at rest.
    private var pageSheetShow: OSSignpostIntervalState?
    /// Show Tabs asked for before the saved tabs were in (a cold launch from Siri); it runs once
    /// they are (`+System`), using the side-pane ticket captured when the command arrived.
    var showTabsAwaitingSession = false
    var showTabsTicket: IntentGate.Ticket?
    /// What commands from outside do once nothing covers the browser, in order (`+System`).
    var waitingForClearScreen: [() -> Void] = []
    /// docs/state-rules.md for the state last applied (`updateButtons`), for hot paths such as
    /// pull to refresh that must not walk the tab list on every scroll callback.
    var rules = ControlRules(ChromeState())
    /// Import from Another Browser: the file picker's delegate and the system's import stream.
    let importUI = ImportUI()

    // Layout.
    private var pillOnBar: NSLayoutConstraint!
    private var pillOnEdge: NSLayoutConstraint!
    /// The pill as the open sheet's field: its top from the root view's top (`+SearchSheet`).
    private var pillOpenTop: NSLayoutConstraint!
    /// The chrome's row: the lane less its margins, at most 640 pt, centered.
    let chromeRow = UILayoutGuide()
    /// The pill's frame as the root view's layout has it. The pill sits two levels down (inside
    /// the glass container), where a frame is applied only after the root view's own pass; a
    /// guide of the root view answers from the layout itself, in `viewDidLayoutSubviews` too.
    let pillFrameGuide = UILayoutGuide()
    /// The button bar's own constraints, activated again when it comes back after a vertical bar.
    private var buttonBarConstraints: [NSLayoutConstraint] = []
    /// The chrome's row: the lane less its margins, at most 640 pt, centered. The pill and the bar
    /// span it on a page; on the start screen the bar shrinks to its trailing end, beside the pill.
    private var pillSpansRow: NSLayoutConstraint!
    private var pillBesideBar: NSLayoutConstraint!
    private var barSpansRow: NSLayoutConstraint!
    /// The pill's leading edge on the bottom row (off while the top bar holds it, `+TopBar`).
    private var pillOnRowLeading: NSLayoutConstraint!
    /// The pill between the capsules of the phone bar's one row (`usesSingleRow`). Collapsed, its
    /// glass spans the row while its frame stays here (`ChromeGeometry.phoneBarPill`).
    private var pillInSingleRow: [NSLayoutConstraint] = []
    /// The pill's resting width and centre and the row's, as the last layout pass left them: the
    /// collapsed phone bar's place follows them (`viewDidLayoutSubviews`).
    private var phoneBarPillInputs: [CGFloat] = []
    /// Fingers on the phone bar: Forward's place waits for them to lift (`updateButtons`).
    let barTouches = BarTouchTracker()
    /// Fingers anywhere on this screen: the taught swipe up never starts under one.
    let screenTouches = ScreenTouchTracker()
    /// The taught swipe up (`SwitcherHint`).
    let switcherHint = SwitcherHint()
    /// Forward's place changed under a finger and was kept; the lift applies it.
    var forwardWaitsForLift = false
    /// Set while `applyEditingLayout` runs, which lays out the bar's shape in its own animation.
    private var isApplyingEditingLayout = false
    private(set) var geometry = ChromeGeometry(viewHeight: 0, safeBottom: 0, hasButtonBar: true)
    private(set) var usesVerticalBar = false

    // State.
    private(set) var isEditingAddress = true
    private var didFocusAtLaunch = false
    private var didWarmUp = false
    /// The first frame is on the screen (`firstFrameDidCommit`). What nobody can see before it waits
    /// for it (docs/decisions.md, "Launch: what the first frame doesn't need").
    private(set) var isPastFirstFrame = false
    /// The window became active before the first frame: its layout pass runs right after it.
    var relaysOutAfterFirstFrame = false
    /// The search sheet's open and close: one progress value, driven frame by frame (`+SearchSheet`).
    let sheetUI = SearchSheetUIState()
    /// The later default-browser asks (`+DefaultAsk`).
    let defaultAsk = DefaultAskState()
    private var collapse = ChromeCollapse()
    private var collapseInterval: OSSignpostIntervalState?
    /// Runs the toolbar snap frame by frame, so a drag can take the bar from where it is on screen.
    private let snap = SpringDriver(spring: Motion.toolbarSnap)
    private var snapInterval: OSSignpostIntervalState?
    /// Which resting state the page's bottom inset follows, and a change waiting for a bounce.
    private var pageInset = PageInsetState()
    /// Each page scroll view as it was at its last scroll callback (`PageScrollMark`): its offset,
    /// so `keepPageTopUnderBar` acts only on a move to WebKit's top, not on a page left there; its
    /// layout and whether it rested at its top, for `holdPageTop` and the strip
    /// (`stripReveal(_:for:)`). Weak keys: a web view's scroll view leaves with it.
    let pageMarks = NSMapTable<UIScrollView, PageScrollMark>.weakToStrongObjects()
    /// Where each shown page was when the window started to turn (`PageTurnAnchor`).
    let turnAnchors = NSMapTable<UIScrollView, PageTurnAnchor>.weakToStrongObjects()
    /// Counts the holds of pages at their top through a resize (`PageScrollMark.holdGeneration`),
    /// so a release meant for one never ends a newer one.
    private var pageHolds = 0
    /// A page started loading under the finger: the bar comes back when the finger lifts.
    private var expandOnRelease = false
    /// The bar came back at the page's end while the finger was down: the page's end (before the
    /// inset grew) to rise from once it lifts.
    private var riseFromEnd: CGFloat?
    /// Counts Reduce Motion crossfades, so only the newest one ends the snap.
    private var crossfades = 0
    /// Where a running Reduce Motion crossfade takes the bar.
    private var crossfadeTarget: CGFloat?
    /// The bar is on its way to a rest (a snap, or its Reduce Motion crossfade).
    var isChromeSnapping: Bool { barHeading != nil || crossfadeTarget != nil }
    /// Where the bar is springing to, on its own spring or along with frameless's paper.
    private var barHeading: CGFloat? { framelessUI.barTarget ?? (snap.isRunning ? snap.target : nil) }
    private var pullTracker = PullToRefreshTracker()
    /// The pull's haptics are readied for this pull (once, past half the threshold).
    private var pullHapticPrepared = false
    private var suggestionTask: Task<Void, Never>?
    /// Runs when the presented feature sheet closes, by Done or by a swipe.
    private var sheetClosed = SheetCloseAction()

    /// - Parameters:
    ///   - session: the web view pool, tabs, content blocking and reader mode.
    ///   - data: history, favorites, settings and engine suggestions for the address bar.
    ///   - sheets: Settings, History and the favorites editor.
    ///   - launch: what the first frame opens to (`LaunchRules.opening`).
    ///   - onLaunchReady: called once, when the first screen is ready: the field first responder,
    ///     or the last tab's picture and resting bar in place.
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
        // Before a touch is hit-tested: the taught swipe up gives the page back (`SwitcherHint`), and the
        // address is where it rests.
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
            // The pane under the clock is put away, or back (`isSidePanePutAway`).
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
        // A pane control acting on VoiceOver's own activation (no touch): as focus moving in.
        NotificationCenter.default.addObserver(
            self, selector: #selector(paneControlActivatesWithoutTouch(_:)), name: .plainActivatesWithoutTouch, object: nil
        )
        verticalBarGround.isHidden = true
        view.insertSubview(verticalBarGround, belowSubview: panes.view)
        barRow.frame = chromeGlass.contentView.bounds
        barRow.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        barRow.buttonBar = buttonBar
        barRow.pill = pill
        // A lane left set without a running driver never holds the bar.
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
        // Reload in the pill (docs/decisions.md, "Reload in the pill").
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
        // Messages, opposite Reload (owner, 2026-12-07; docs/decisions.md, "Messages, easy to find").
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
        // A favorite shows its site's icon, from the window's profile's stored ones.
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
        // What is open at the side is one state: the bar's Messages button and Messages'
        // full-screen surface are drawn from it whenever it changes.
        sidePaneUI.onChange = { [weak self] in self?.sideRequestDidChange() }
        messagesUI.viewer.onCoverChange = { [weak self] in
            self?.updateWhichMessagesShows()
            self?.darkPagesFollowCover()
        }
        // A mention row's tap waiting for the window takes its mark in the turn it is ready.
        messagesUI.onZoomEnd = { [weak self] in self?.noteCommentMentionReadiness() }
        installGestures()
        updateButtons()
        layOut()
        installFrameless()
        updateBarMode()
        // The first frame is the search sheet, focused (viewIsAppearing makes it first responder),
        // or the last tab with the bar resting (`LaunchPlan`).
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
        // Another window's "Switch to Tab" picked one of this window's tabs.
        session.tabs.onShowRequest = { [weak self] id in self?.showRequestedTab(id, cause: .user) ?? false }
        // Another window's tab loaded a page or got its title: this window's search follows.
        session.tabs.onPagesChangedElsewhere = { [weak self] in self?.openTabsChanged() }
        // The archive changed (here or in another window): an open Archived Tabs or Search Tabs
        // follows it, never offering a tab that left it.
        session.tabs.onArchiveChange = { [weak self] in
            self?.sheets.archiveChanged()
            self?.tabsUI.tabSearch?.archiveChanged()
        }
        // A site's icon arrived: the lists that show it read their tabs again (once per turn).
        session.pool.favicons.onChange = { [weak self] _ in self?.siteIconsDidChange() }
        wireProfiles()
        wireImport()
        // Which private sites were told a feature is off ends with the private session.
        session.privateSessionDidEnd = { [weak self] in
            self?.engineUI.privateAccessNotices = SystemAccessNoticeMemory()
        }
        session.summaries.onAvailabilityChange = { [weak self] in self?.summaryAvailabilityChanged() }
        wireListen()
        session.pool.onTranslationFailed = { [weak self] tab in
            guard let self, tab === self.currentTab else { return }
            // The user waited for the translation: the warning, with its toast (haptics plan, §4.2).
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
            // The post viewer's warm page is a convenience: it goes first when memory is short.
            self?.dropWarmPostViewerPage("memory")
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(willEnterForeground), name: UIApplication.willEnterForegroundNotification, object: nil
        )
        // Left mid-way, this window's side pane and Messages' surface are put where the state says
        // before its scene returns: its own scene's background, not the app's (an iPad with two
        // windows sends one window to the background while the app stays active).
        NotificationCenter.default.addObserver(
            self, selector: #selector(sidePaneSceneDidEnterBackground(_:)),
            name: UIScene.didEnterBackgroundNotification, object: nil
        )
        // Again on the way back: the Duo may fold or unfold while Plain is away.
        NotificationCenter.default.addObserver(
            self, selector: #selector(sceneWillEnterForeground(_:)),
            name: UIScene.willEnterForegroundNotification, object: nil
        )
        // The window's undo can bring a page back, whichever way it was asked (`browserUndoDidAct`).
        let undo = gestureUI.closeUndo
        for name in [NSNotification.Name.NSUndoManagerWillUndoChange, .NSUndoManagerWillRedoChange] {
            NotificationCenter.default.addObserver(self, selector: #selector(browserUndoWillAct), name: name, object: undo)
        }
        for name in [NSNotification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            NotificationCenter.default.addObserver(self, selector: #selector(browserUndoDidAct), name: name, object: undo)
        }
        // A page's form taking the keyboard brings the whole bar back, so it is there when the
        // keyboard leaves (state rules §7, item 8).
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardWillShow), name: UIResponder.keyboardWillShowNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardWillHide), name: UIResponder.keyboardWillHideNotification, object: nil
        )
        // VoiceOver and Switch Control keep the bar in reach (`ControlRules.chromeMayHide`).
        for name in [UIAccessibility.voiceOverStatusDidChangeNotification, UIAccessibility.switchControlStatusDidChangeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(assistiveTechChanged), name: name, object: nil)
        }
    }

    /// This window's scene comes back: no finger is on it yet.
    @objc private func sceneWillEnterForeground(_ notification: Notification) {
        guard let scene = view.window?.windowScene, (notification.object as? UIScene) === scene else { return }
        dropStaleTouches()
    }

    /// The window's gestures and watchers let go of touches whose end never came (`StaleTouches`).
    /// The system's own windows (the keyboard, menus) are its to look after.
    func dropStaleTouches() {
        if let window = view.window { StaleTouches.drop(in: window) }
    }

    /// Back from the background: idle tabs move to the archive.
    @objc private func willEnterForeground() {
        // A saved session whose read failed at launch is read again; the tabs opened since join it,
        // its idle tabs get the pass this return could not run without it, and profiles deleted
        // meanwhile lose their data. A read that came in on leaving owes the same.
        session.retrySessionRead { [weak self] in
            self?.archiveIdleTabs()
            self?.finishProfileDeletions()
        }
        archiveIdleTabs()
        finishProfileDeletions()
        // Another app may have copied a link (checked without reading it).
        refreshCopiedLink()
        // A new day may bring a later ask or end one; and back from Settings after Set as Default
        // Browser, the system is asked.
        defaultAskMayHaveChanged()
        refreshDefaultBrowserStatus()
        focusUI.dictation.askAgain()
    }

    private func layOut() {
        let safe = view.safeAreaLayoutGuide
        // Their constants make room for the sidebar (either side) and the tab strip (`+Panes`).
        duo.panesLeading = panes.view.leadingAnchor.constraint(equalTo: safe.leadingAnchor)
        duo.panesTrailing = panes.view.trailingAnchor.constraint(equalTo: safe.trailingAnchor)
        // The panes run under the status bar on every screen: the page goes to the top edge, as in
        // Safari, and the status bar floats over it (docs/decisions.md, "The page's top inset
        // never follows the bar").
        duo.panesTop = panes.view.topAnchor.constraint(equalTo: view.topAnchor)
        let margin = Spacing.m
        makeTopBarConstraints()
        // The resting chrome's bottom: above the home indicator, or 8 pt above a plain edge.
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

        // The chrome's lane: the focused pane, off an active fold and the camera (`DuoLayout`).
        let lane = duo.chromeLane
        view.addLayoutGuide(lane)
        duo.laneLeading = lane.leadingAnchor.constraint(equalTo: view.leadingAnchor)
        // Set before every layout pass (`updateDuoLayout`, from `viewWillLayoutSubviews`).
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

            // The panes fill the view from its top edge, under the status bar, and beside a
            // vertical bar and the sidebar. Their bottom runs under the chrome; obscuredContentInsets tells WebKit what
            // the chrome covers.
            duo.panesTop,
            duo.panesLeading,
            duo.panesTrailing,
            panes.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            // The reveal edge: the home-indicator zone (at least 16 pt) under the focused pane.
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

            // The toast floats just above the pill (under a top bar: low on the page), in the
            // middle of the page.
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
        // Between the capsules; the constants follow the buttons that show
        // (`updateSingleRowPillInsets`).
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
                // The page sheet: the address row, the page's actions, then the app's places.
                button.addAction(UIAction { [weak self, weak button] _ in
                    self?.showPageSheet(from: button)
                }, for: .primaryActionTriggered)
                let action = UIAction(title: kind.title, image: UIImage(systemName: kind.symbol)) { [weak self] _ in
                    self?.showPageSheet()
                }
                item = UIBarButtonItem(primaryAction: action)
            case .tabs:
                // A tap shows the gallery; a long press, the tabs menu.
                let action = UIAction(title: kind.title, image: UIImage(systemName: kind.symbol)) { [weak self] _ in
                    self?.tabsButtonTapped()
                }
                button.addAction(action, for: .primaryActionTriggered)
                button.menu = tabsMenu()
                button.showsMenuAsPrimaryAction = false
                // The same top-to-bottom order wherever the menu opens: Close Tab last, on its own.
                button.preferredMenuElementOrder = .fixed
                item = UIBarButtonItem(primaryAction: action, menu: tabsMenu())
                item.preferredMenuElementOrder = .fixed
            case .newTab:
                // A tap opens a tab of the kind on screen, as the swipe past the last tab does; a
                // long press offers the other kind (docs/research/new-tab.md).
                let action = UIAction(title: kind.title, image: UIImage(systemName: kind.symbol)) { [weak self] _ in
                    self?.newTabButtonTapped()
                }
                button.addAction(action, for: .primaryActionTriggered)
                button.menu = newTabButtonMenu()
                button.showsMenuAsPrimaryAction = false
                item = UIBarButtonItem(primaryAction: action, menu: newTabButtonMenu())
            case .messages:
                // Messages, beside the page where the side pane can show, full screen elsewhere
                // (the Passport signed out); while it is on screen, back to the page.
                let action = UIAction(title: kind.title, image: UIImage(systemName: kind.symbol)) { [weak self, weak button] _ in
                    guard let self else { return }
                    self.barRow.armedStarter = button
                    defer { self.barRow.armedStarter = nil }
                    self.messagesEntryTapped(source: "bar", cause: .user)
                }
                button.addAction(action, for: .primaryActionTriggered)
                // Plain's own button in the system's bar too, so Messages turns on the same way
                // everywhere (`OnCircle`): a system item draws its selected look itself, a small
                // disc behind the outline. In the overflow menu, the system's row.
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
            // Back, Forward and Tabs overflow last (docs/research/design-audit.md, Duo).
            item.visibilityPriority = kind == .more ? .standard : .high
            item.accessibilityIdentifier = kind.identifier
            item.isEnabled = false
            barItems[kind] = item
        }
        toolbarItems = PageButton.allCases.compactMap { barItems[$0] }
    }

    /// Watches presses on the bars (the system's vertical bar, the glass bar) for `barGate`, once
    /// per bar; the gate also asks whether one of their menus shows, and lets go when the app
    /// leaves the front.
    func installBarWatchers() {
        // On the window: the system keeps its vertical bar in a container of its own, outside
        // Plain's views and not `navigationController.toolbar` (measured on the Duo, 2026-12-16),
        // so only the window sees its touches. Touches on the page do not count.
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
        // Layout that follows the bar's items (the pill's clearance, the skinny bar's reserves)
        // and the controls held meanwhile: worked out again once, from the rules as they are.
        barGate.onRelease = { [weak self] in self?.updateButtons() }
        barGateObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.barGate.appLeftFront()
                // Its watchers wait for no touch from before, ended or not (`StaleTouches`).
                self?.barWatchers.forEach { $0.letGo() }
            }
        }
    }

    /// Whether `touch` may be on a bar: anywhere but the page itself. Public means only: the
    /// system keeps the Duo's vertical bar in a container of its own, out of Plain's view tree, so
    /// every touch outside a web view counts (the pill, a sheet too: the bar's changes then wait
    /// as long as that touch, no longer). One walk up the touched view's ancestors, at the touch's
    /// start only; a touch's moves cost nothing.
    private func touchIsOnABar(_ touch: UITouch) -> Bool {
        framelessWindowTouched(touch)
        return touch.view.map { !BarItemGate.isOnPage($0) } ?? false
    }

    /// Whether a menu shows now: any context menu interaction in the window (the bars' and the
    /// system's), the pages' own left out. Asked only while a press holds the bars' changes,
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

    /// Shows the page buttons in the system's vertical bar where it has one, otherwise in the
    /// glass bar under the pill. Layout follows the traits, never the device.
    func updateBarMode() {
        let vertical = wantsVerticalBar
        let changed = vertical != usesVerticalBar || pillOnBar.isActive == pillOnEdge.isActive
        usesVerticalBar = vertical
        if changed { updateStatusBarForStart() }
        navigationController?.setToolbarHidden(!vertical || framelessUI.isOn, animated: false)
        installBarWatchers()
        // Nothing is ever pushed; the left edge belongs to the page's swipe back.
        navigationController?.interactivePopGestureRecognizer?.isEnabled = false
        // The bar leaves the glass container rather than hiding in it: a hidden view inside a
        // glass container still shows up in the accessibility tree, as a second Back and More.
        if vertical {
            buttonBar.removeFromSuperview()
        } else if buttonBar.superview == nil {
            barRow.insertSubview(buttonBar, belowSubview: pill)
            NSLayoutConstraint.activate(buttonBarConstraints)
        }
        if changed || buttonBar.superview != nil { updatePillRestConstraint() }
        view.setNeedsLayout()
        // The rules depend on the bar (the vertical bar dims instead of hiding).
        if changed { updateButtons() }
    }

    /// The system's vertical bar is in use by the traits as they are now. `verticalBarEdge` keeps
    /// the system's edge while the vertical bar is disabled (a wide screen's top bar, `+TopBar`):
    /// it is in use only where Plain leaves it on. Frameless keeps it off for a while where it is
    /// in use, and the edge goes with it then (`FramelessUIState.verticalBarSize`).
    var wantsVerticalBar: Bool {
        (traitCollection.verticalBarEdge != .unspecified || framelessUI.verticalBarSize != nil) && !wantsHorizontalBars
    }

    /// The bar's mode as applied differs from the traits now: the vertical bar's buttons, the
    /// glass bar and the pill's place are from another moment.
    var barModeIsStale: Bool {
        wantsVerticalBar != usesVerticalBar
            || (navigationController.map { $0.isToolbarHidden != (!usesVerticalBar || framelessUI.isOn) } ?? false)
            || (buttonBar.superview == nil) != usesVerticalBar
    }

    /// The phone bar (`ControlRules.usesPhoneBar`): one bottom row on every iPhone without the
    /// Duo's bars, upright and on its side: Back (and Forward while there is somewhere forward),
    /// the pill, then Tabs and More (owner, 2026-11-29; docs/research/phone-bar.md). The start
    /// screen keeps its own one-row shape, the buttons beside the pill.
    var usesSingleRow: Bool {
        !usesVerticalBar && !chromeOnTop && buttonBar.superview != nil
    }

    /// The phone bar's capsules hold only the buttons that show, so the pill's place in the row
    /// follows them: one 44 pt slot each, and the gap.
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
        // The open sheet's field: the pill at the sheet's top. Under a top bar the pill stays in
        // the bar's row, widens to the field's size, and the sheet grows down from it.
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
            // The top bar places it.
        } else if open {
            pillOpenTop.isActive = true
        } else if usesVerticalBar || beside || singleRow {
            pillOnEdge.isActive = true
        } else {
            pillOnBar.isActive = true
        }
        // The start screen's bar: a round glass button at the row's end, the pill beside it.
        // Under a top bar: two groups of bare glyphs at the row's ends.
        // The phone bar: two capsules at the bottom row's ends, the pill between them.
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

    /// Start and Page are different modes (state rules, principle 5): on the start screen the bar
    /// sits beside the pill, on a page under it. Called whenever the rules change; the editing
    /// layout moves the bar itself, inside the keyboard's animation.
    func updateBarShapeIfNeeded() {
        let beside = restingBarBeside
        guard pillOnBar != nil, beside != buttonBar.isBesidePill, !isApplyingEditingLayout, !sheetUI.isLaidOutOpen else { return }
        updatePillRestConstraint()
        guard view.window != nil else { return }
        // Under a bar menu that is still shrinking (Close Tab or New Private Tab from the tabs
        // menu turning the page bar into the Start bar) the bar takes its new shape at once.
        // UIKit draws the shrinking menu inside the bar and places it from the bar's laid-out
        // frame: with the bar still springing from its old frame, the menu showed at the window's
        // leading edge and flew back to More (frame probe on the test iPhone, menu-close-jump,
        // 2026-12-21). More keeps its place, so the menu shrinks into it.
        if buttonBar.showsMenu { return UIView.performWithoutAnimation { view.layoutIfNeeded() } }
        // A Core Animation spring (same curve): as a SwiftUI animation UIKit stepped it and kept
        // its state open when a tab change cut it, and UI tests waited 60 s (ci-green-2 idle probe).
        Motion.animate(spring: Motion.reflowSpring) { self.view.layoutIfNeeded() }
    }

    /// Full Keyboard Access moving into the side pane with the search sheet up closes the sheet,
    /// as a touch there does (`SidePaneTouchWatcher`): a control acted on without a touch never
    /// acts under a sheet left open over the page.
    override public func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {
        super.didUpdateFocus(in: context, with: coordinator)
        // Only a move the keyboard made (Tab, arrows: a heading): focus that follows a touch or
        // the field closing is the touch path's own (`SidePaneTouchWatcher`), and acting on it
        // could close a sheet the same moment opens.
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
        // The pane's slide moves only the pane and the bar's lane on its frames, so the root's
        // Duo pass is not run per frame. A window that changes size mid-slide settles first so
        // the new size gets the state's layout at once.
        if sidePaneUI.slideLane != nil, view.bounds.size != sidePaneUI.slideBoundsSize {
            settleSidePane()
        }
        // The bar's mode and the layout come from the same traits and bounds, in the same pass:
        // the vertical bar never shows beside a pill laid out for another moment.
        if barModeIsStale { updateBarMode() }
        if sidePaneUI.slideLane == nil {
            // Every Duo state comes from the bounds, size classes and the fold's regions here.
            updateDuoLayout()
        }
        checkFramelessLayout()
        // The open sheet's field, before the pass that places it.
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
        // The open sheet follows every pass: the bounds, the lane, the keyboard's layout.
        layOutSearchSheet()
        startGeometryMayHaveChanged()
        // The phone bar's collapsed pill is placed from the pill's resting frame and the row's
        // (`ChromeGeometry.phoneBarPill`): when either changes under a collapsed bar (Forward's
        // slot, a new width), the pill is placed again in the same pass, never on the next scroll.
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
        // During a fold or rotation the insets go with each pane's new frame
        // (`PaneSlot.onContainerResize`).
        if !duo.isResizing { updatePageInsets() }
    }

    /// The vertical bar's column (the safe area's side the system's bar takes) gets its ground,
    /// edge to edge; hidden wherever the bar is not in use.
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

    /// How far the pages run past the safe area on each side. A phone on its side (compact
    /// height, the single bottom row) has the camera's safe area on both sides, and the page
    /// stopped at it: paper bars beside the page. There the web view runs to the screen's edges, as
    /// Safari's does, with the safe area's sides as obscured insets (`applyEdgeToEdgePageInsets`):
    /// WebKit keeps the page's content inside them and draws the page's own background beside it. Not beside the system's vertical bar (the Duo's outer screen),
    /// whose column is glass with no page behind it, nor under a top bar (regular windows have no
    /// side safe area to cross).
    func pageSideBleed(chromeOnTop: Bool) -> (leading: CGFloat, trailing: CGFloat) {
        guard traitCollection.verticalSizeClass == .compact, !usesVerticalBar, !chromeOnTop else { return (0, 0) }
        let safe = view.safeAreaInsets
        let isRTL = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        return isRTL ? (safe.right, safe.left) : (safe.left, safe.right)
    }

    /// A split's gutter starts where the top bar's glass ends now (`PaneSlot.setGutterTop`): the
    /// band's own bottom edge as drawn, which moves with the bar's collapse and the strip's tuck.
    /// Read from the band's glass after each change of it; two small frames move when it differs.
    func updateSplitGutterTop() {
        var bottom: CGFloat = 0
        if duo.topGeometry != nil, duo.layout?.splitShown == true {
            let band = duo.top.band
            bottom = max(0, band.convert(band.glass.frame, to: panes.view).maxY)
        }
        for slot in panes.slots { slot.setGutterTop(bottom) }
    }

    /// Off where the top bar holds the buttons (`+TopBar`): the Duo's inner screen, as Safari.
    /// Off while frameless too: hidden alone, the bar's column stays kept from the page.
    override public var preferredVerticalBarBehavior: UIVerticalBarBehavior {
        wantsHorizontalBars || framelessUI.isOn ? .disabled : .automatic
    }

    /// Light over the private start screen, which is always drawn dark; otherwise the system's,
    /// also where the side pane's paper is under the status items (`holdsStatusItems`), or the
    /// full window's Messages is.
    override public var preferredStatusBarStyle: UIStatusBarStyle {
        guard !messagesUI.holdsClock else { return .default }
        let paneHoldsClock = sidePaneUI.holdsStatusItems && !isSidePanePutAway
        if let style = modeFillUI.clockStyle, !paneHoldsClock, modeFillUI.ink != nil || duo.topGeometry != nil {
            return style
        }
        return tabsUI.prefersLightStatusBar && !paneHoldsClock ? .lightContent : .default
    }

    /// Hidden while the top bar is collapsed where the status items share its row (the Duo's
    /// inner screen, `updateStatusItems`), as Safari's are.
    /// Hidden while frameless too.
    override public var prefersStatusBarHidden: Bool { duo.top.statusItemsHidden || framelessUI.isOn || framelessUI.clockWaits }

    override public var prefersHomeIndicatorAutoHidden: Bool { framelessUI.isOn }

    override public var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .fade }

    /// Every sheet, menu and alert the browser presents: the suggestion gives way to it. A surface
    /// that covers the bar ends the address editing first (fix-hold-keyboard): nothing out of
    /// sight keeps the keyboard, or it comes back over the next menu (a held message's).
    override public func present(_ viewController: UIViewController, animated: Bool, completion: (() -> Void)? = nil) {
        hideDarkPagesSuggestion()
        // Private's ink is over: what comes up stands on the screen as it is.
        dropModeCrossfades()
        // Frameless stays under it, as the page does.
        stopReadingFramelessHint()
        endFramelessTip()
        #if DEBUG
        FramelessWatch.begin(over: self)
        #endif
        if isEditingAddress, Self.coversTheBar(viewController) { endAddressEditing() }
        super.present(viewController, animated: animated, completion: completion)
    }

    /// A presentation that takes the screen from the bar: everything but an alert (asked over
    /// the field, which keeps the keyboard behind it) and a popover beside the field.
    static func coversTheBar(_ viewController: UIViewController) -> Bool {
        !(viewController is UIAlertController) && viewController.modalPresentationStyle != .popover
    }

    /// Something covers the address bar now, so the field must not take the keyboard: the
    /// full-screen Messages, the post viewer over it, or a presentation over the browser (an
    /// alert aside). A viewer in the page area leaves the bar to the person; the gallery manages
    /// its own way in and out of the field.
    var addressBarIsCovered: Bool {
        isMessagesSurfaceOpen || postViewerCoversTheBar || (presentedViewController.map(Self.coversTheBar) ?? false)
    }

    var postViewerCoversTheBar: Bool { isShowingPostViewer && messagesUI.viewer.placement == .overMessages }

    override public func viewWillTransition(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        // A fold, unfold or rotation: the suggestion would point at the wrong place, and a
        // crossfade's picture would no longer fit the page.
        hideDarkPagesSuggestion()
        removeDarkPagesFades()
        dropModeCrossfades()
        // A new tab's start screen is not made for two sizes: its sheet comes now.
        bringSheetNow()
        tabsUI.closeCovers.removeAll()
        // The bar is laid out again for the new size: no push for a change the resize makes.
        duo.top.pushReading = nil
        duo.top.pushStrip = nil
        // A strip under the finger is not carried into the new size's geometry.
        endFingerStrip(expanding: collapse.rest == .expanded)
        // A new size is laid out with the status items showing: they come back first.
        if duo.top.statusItemsHidden {
            duo.top.statusReading = 0
            reconcileStatusItems()
        }
        windowWillResize(to: size, with: coordinator)
    }

    /// UIKit re-runs this when any reserved region changes (the fold's, and the status items'
    /// occlusion region, which grows for a call or a Live Activity and shrinks back), and the
    /// layout pass it asks for re-reads the status corner (`readStatusCorner`).
    override public func updateViewConstraints() {
        super.updateViewConstraints()
        view.setNeedsLayout()
    }

    // MARK: Launch

    override public func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        // The view is in the window now, so it can take first responder before the first frame
        // is committed.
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
        // The window is there now: the bars' touches can be watched (`installBarWatchers`).
        installBarWatchers()
        super.viewDidAppear(animated)
        // The screenshot editor's Full Page for this window's scene.
        claimScreenshotService()
        // What the person starts in the window, for a mention row's tap waiting meanwhile.
        watchPersonActivity()
        noteCommentMentionReadiness()
        guard !didWarmUp else { return }
        didWarmUp = true
        // A dispatch to the main queue can run before Core Animation commits the first frame.
        // A display link's first callback comes at the vsync after that commit, so the warm-up
        // starts only once the first frame has gone to the render server.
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
        // After the first frame: whether the field's microphone can run here.
        prepareDictation()
        // The options the first frame didn't show, before a finger can ask for them.
        pill.fieldOptions.makeTheRest()
        noteVerticalBarColumn()
        // Not before the first frame: it starts GameController. A keyboard that was there already is
        // seen by the claim below.
        claimKeysWhenAKeyboardConnects()
        // The keys (and the system's undo) have a home from launch on, unless the field has them.
        claimKeyFocusIfFree()
        // `-PlainBarLog` (UI tests): Back and Forward's order as drawn, every frame.
        BarLog.watchOrder(of: buttonBar)
    }

    /// Call when the address bar's data changed outside the shell (the database opened), so an
    /// open search sheet shows the favorites.
    public func addressBarDataDidChange() {
        // The settings are in: idle tabs can move to the archive.
        archiveIdleTabs()
        // Favorites and recent pages for the next focus (an open field takes them at once).
        refreshFocusContent()
    }

    // MARK: Address bar

    func pillTapped() {
        // Locked private tabs open nothing until they are unlocked (⌘L comes here too).
        guard !isPrivateLocked else { return }
        notePersonAction()
        // A collapsed bar first comes back, as Safari's does; the next tap edits. A bar already
        // springing back out takes the tap as an edit.
        let restingProgress = barHeading ?? collapse.progress
        if restingProgress > 0 {
            expandChrome(animated: true)
            return
        }
        // The field is the page's: over a chat filling the window the page comes forward with it
        // (design lead, 2026-12-18).
        bringPageForwardForItsBar()
        let interval = Signposts.signposter.beginInterval(Signposts.urlBarFocus)
        OpenIntervals.begin(Signposts.urlBarReady, until: UIResponder.keyboardDidShowNotification)
        OpenIntervals.begin(Signposts.urlBarKeyboardStart, until: UIResponder.keyboardWillShowNotification)
        // On a page the field opens with its address, all selected, Copy inside it: typing over
        // it goes somewhere new and editing part of it changes this page, both in this tab, as in
        // Safari and Chrome (docs/decisions.md, "Typing loads in the same tab"). On the start
        // screen it opens empty and loads in place.
        let overPage = currentTab.map { !session.tabs.isEmpty($0.id) } ?? false
        focusUI.selectsAllOnOpen = true
        launchUI.isFreshSearch = false
        if overPage, let address = pageAddress, let query = data.searchEngine.query(inResults: address) {
            // On the engine's results page the search comes back, selected, to refine in place
            // (Safari), as every query from the pill loads in the tab on screen.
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
        // The sheet is laid out open and starts to grow in this frame; the keyboard follows on
        // its own.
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
            // A keyboard that composes (Japanese, Chinese, Korean) needs UIKit's own replacement
            // of a real selection, so its text is selected at once.
            let language = textField.textInputMode?.primaryLanguage ?? ""
            let composes = ["ja", "zh", "ko"].contains { language.hasPrefix($0) }
            if sheetUI.driver.value < 1, !composes {
                // Selected once the field is at rest (`searchSheetDidSettleOpen`); until then a
                // keystroke replaces it all the same, and no caret rides along.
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
        // The content is already in memory (`refreshFocusContent`); only the pasteboard is asked
        // again, without reading it. The launch's own focus comes before the first frame, and asks
        // right after it (`startSession`).
        if isPastFirstFrame { refreshCopiedLink() }
        decideDefaultAskForOpening()
        queryChanged()
        // The rows are in place on the sheet's first frame.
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
        // Frame strips of the close after Go (`-PlainGoAfter <seconds>`): Return goes that much
        // later, so a UI test's screenshots are already running when the motion starts (XCUITest
        // waits for the app to settle after each key).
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
        // Return ends dictation whatever it does, even in a field where nothing was heard.
        focusUI.dictation.stop()
        let signposter = Signposts.signposter
        let state = signposter.beginInterval(Signposts.addressSubmit)
        // Browse for Me armed from the field: Return browses for what would search.
        if focusUI.browseArmed, session.summaries.isAvailable,
           let query = textField.text?.trimmingCharacters(in: .whitespacesAndNewlines), Self.isSearch(query) {
            signposter.endInterval(Signposts.addressSubmit, state, "browse")
            browseForMe(query)
            return false
        }
        // An inline completion goes where the field and the row nearest it say.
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
        // An address the person typed: corrected if its site can't be found. A search is not.
        let typed: String? = if case .url = input { text.trimmingCharacters(in: .whitespacesAndNewlines) } else { nil }
        // A pasted or typed address loads without its click identifiers (`LinkTracking`); a
        // search is the engine's own address and stays as it is.
        let destination = typed == nil ? url : LinkTracking.cleanedNoting(url, for: .navigation, at: "open")
        // A post beside the chat sits in the page area under the bar: a new address for the
        // page replaces it, as another tab does (`show`; Codex round 38). The page comes into
        // view under Full Width (owner, 2026-12-10, "Show the page").
        dismissPostViewer()
        load(destination, kind: .typed, typed: typed)
        givePageItsRoom(for: .requestedTab, cause: .user)
        signposter.endInterval(Signposts.addressSubmit, state, "loaded")
        return false
    }

    /// The first change to the page's address decides whether the field is a new query or an
    /// edit of this page (`AddressFieldIntent`), from the span the change replaces: the opening
    /// selection, the user's own, or a caret.
    public func textField(
        _ textField: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String
    ) -> Bool {
        focusUI.completion?.willChange(textField.text ?? "", range: range, replacement: string, isKeystroke: pill.isKeystroke)
        if let opened = focusUI.pendingSelection {
            focusUI.pendingSelection = nil
            if textField.text == opened, textField.markedTextRange == nil {
                // Typed before the selection was drawn: it replaces the whole text, as it would
                // have over the selection.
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
        // The user put the caret somewhere during the open: their choice, not the selection
        // Plain was about to make. (Opening leaves the caret at the end; only a move counts.)
        guard focusUI.pendingSelection != nil, let range = textField.selectedTextRange else { return }
        let end = textField.endOfDocument
        guard textField.compare(range.start, to: end) != .orderedSame || !range.isEmpty else { return }
        focusUI.pendingSelection = nil
        pill.holdSelectionHighlight(false)
    }

    public func textFieldShouldClear(_ textField: UITextField) -> Bool {
        focusUI.completion?.reset()
        // Cleared: a new query.
        if focusUI.intent != nil { setFieldIntent(.newQuery) }
        return true
    }

    @objc func queryChanged() {
        let query = pill.textField.text ?? ""
        // Narrowed at once by a character typed along it, or gone (`InlineCompletionController`).
        let completion = focusUI.completion
        completion?.textDidChange()
        suggestionTask?.cancel()
        // Emptied without a keystroke the delegate saw: a new query too.
        if query.isEmpty, focusUI.intent != nil { setFieldIntent(.newQuery) }
        // The current page's address, untouched, is not a query: show favorites, as for an
        // empty field, until the user types.
        let isCurrentAddress = !query.isEmpty && query == pageAddress?.absoluteString
        sheet.setFavoritesAllowed(query.isEmpty || isCurrentAddress)
        // Typed, pasted or said, a space too: the default-browser ask gives way for this opening, and
        // a new tab's sheet comes now.
        if !query.isEmpty {
            endDefaultAskRow()
            bringSheetNow()
        }
        // Copy sits in the field while it still shows the page's own address; an empty field
        // offers its options; a typed one, the clear button.
        updateFieldAccessory()
        updateBrowseForMe(query: isCurrentAddress ? "" : query)
        guard !isCurrentAddress, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            completion?.reset()
            // Before typing: never empty (docs/decisions.md, "Address focus").
            focusUI.shownTabMatches = nil
            let items = focusItems()
            // The sheet covers the start screen's mark whatever it holds: the mark steps back.
            updateStartForTyping(query: query, showsRows: true)
            sheet.show(items: items)
            return
        }
        updateStartForTyping(query: query)
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.suggestionsShown)
        // The address bar's data is the app's: each query carries this window's private state, so
        // another window's tab never decides whether a private query leaves the device.
        let isPrivate = pill.isPrivateTint
        // Open tabs that match ("Switch to Tab"), from memory on this keystroke; they lead the
        // rows and take page rows' places (`OpenTabSuggestions`).
        let tabs = openTabMatches(for: query, isPrivate: isPrivate)
        // The inline completion's sources besides the page rows: the open tabs, never a private
        // field's (a page seen only in a private tab is never completed), and never a search.
        let completes = completion != nil && !focusUI.browseArmed
        let tabPages = isPrivate ? [] : tabs.map(\.candidate.url)
        let engines = data.completionEngines
        // Immediate: the body runs now, inside this keystroke's handling, up to the database
        // read, so the read overlaps the rest of UIKit's work on the keystroke instead of waiting
        // for it in the main queue first. Only the rows' arrival waits for the main thread.
        suggestionTask = Task.immediate { [weak self, data] in
            var shown = false
            await data.suggestions(for: query, isPrivate: isPrivate) { suggestions in
                guard let self, !Task.isCancelled else { return }
                // The completion comes from these rows, and its row goes nearest the field, so
                // the two always agree and Return opens what both show.
                var candidate: InlineCompletion?
                if completes {
                    let pages = suggestions.compactMap { if case .page(let url, _, _, _) = $0 { url } else { nil } }
                    candidate = InlineCompletion.make(typed: query, pages: pages, tabs: tabPages, engines: engines)
                }
                // One pass over the rows on a keystroke: a second only when the completion fell.
                var items = Self.rows(tabs: tabs, suggestions: suggestions, leading: candidate?.key)
                if let found = candidate {
                    // The row nearest the field must open the very page Return opens: a tab kept
                    // in its place (another scheme, `www.`) is not that page.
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

    /// The field's inline completion (docs/decisions.md, "Inline completion"): drawn by the pill's
    /// field, decided by `InlineCompletionController`, its keys and Backspace caught by the field.
    private func installInlineCompletion() {
        let completion = InlineCompletionController(field: pill.completionField) { text in
            // VoiceOver hears the address once per new completion, after what it is already
            // saying (the typed letter), and never over it.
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
            // Taken: the rows follow the whole address, as if it had been typed.
            if key == .accept { self?.queryChanged() }
            return true
        }
    }

    /// `url` as the field shows a page: no fragment.
    static func withoutFragment(_ url: URL) -> URL {
        var page = URLComponents(url: url, resolvingAgainstBaseURL: false)
        page?.fragment = nil
        return page?.url ?? url
    }

    /// Return on an inline completion: the page its row names, in this tab, learned for the text
    /// typed (as a picked row is).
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
            // What the user typed, unless the field still shows the page's own address.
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
        // The page asked for comes into view: under Full Width, or in a split's half under the
        // pane (owner, 2026-12-10, "Show the page").
        givePageItsRoom(for: .requestedTab, cause: .user)
        Signposts.signposter.endInterval(Signposts.addressSubmit, state, "picked")
    }

    /// A hardware keyboard: Command-L opens the search sheet (every browser's Open Location).
    /// Escape closes it (the field's own key, `AddressPill.onEscape`, and a key command for
    /// when the text system passes it on), and so does Command-period, iOS's other Cancel.
    /// `keyCommands` (`+KeyCommands`) adds these to the browser's other shortcuts.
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
        // The side pane's keys (`sidePaneKeyCommands`) where it can show.
        let pane = sidePaneKeyCommands()
        guard canOpenLocation else { return pane.isEmpty ? nil : pane }
        let open = UIKeyCommand(
            title: String(localized: "Open Location"), action: #selector(openLocationPressed), input: "l",
            modifierFlags: .command
        )
        return [open] + pane
    }

    /// The bar is on screen to open from: not the gallery, a sheet, or Find on Page.
    private var canOpenLocation: Bool {
        !isEditingAddress && !sheetUI.isLaidOutOpen && !isShowingGallery && presentedViewController == nil
            && !currentRules().state.isFindOpen
    }

    @objc private func cancelPressed() {
        dismissSearchSheet(.escape)
    }

    @objc private func openLocationPressed() {
        // The browser's keys' one gate and path (`allowsShortcut`, `perform`): Messages over the
        // window gives way to it first (Codex round 41: this key went round it).
        guard canOpenLocation, allowsShortcut(.openLocation) else { return }
        // A collapsed bar comes back at once: the key asked for the field, not for the bar.
        if collapse.progress > 0 || barHeading != nil { settleCollapse(at: 0, animated: false) }
        perform(.openLocation)
    }

    /// Closes the search sheet: it shrinks back into the pill while the keyboard leaves.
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

    /// Opens the search sheet with the field focused (a new tab, the last tab closed), on the
    /// page's address or on `text`.
    func beginAddressEditing(text: String? = nil) {
        #if DEBUG
        focusUI.debugBeginAddressEditingCount += 1
        #endif
        // Locked private tabs open nothing until they are unlocked.
        guard !isPrivateLocked else { return }
        // Never under a surface that covers the bar (a late launch step under Messages opened by
        // a notification or a link): the hidden field would hold the keyboard (fix-hold-keyboard).
        guard !addressBarIsCovered else { return }
        // The field and what it searches take the mode on screen before it opens.
        // The field is the page's: under a whole-width pane the page comes forward with it.
        bringPageForwardForItsBar()
        // The user took the tab: it no longer closes for an app, and a late app answer is dropped.
        currentTab?.endAppHandoff()
        // The drawer over the bar steps back: the field and its rows take the screen.
        collapseFloatingSidebar()
        focusUI.intent = nil
        focusUI.selectsAllOnOpen = true
        updateFieldAccessory()
        pill.textField.text = text ?? pageAddress?.absoluteString ?? ""
        applyEditingLayout(true, animated: true)
        if !pill.beginEditing() { applyEditingLayout(false, animated: false) }
    }

    /// How collapsed the bar is now (0 expanded, 1 collapsed).
    var collapseProgress: CGFloat { collapse.progress }

    /// Where the bar rests, or where the snap running now takes it (`ChromeRest.progress`).
    var chromeRestProgress: CGFloat { collapse.rest.progress }

    /// No finger is on the page on screen and the bar rests expanded or is on its way there: a
    /// page that leaves its top now does so without the bar (a restored position, the page's
    /// own scroll, a coast after a release that brings the bar back).
    var isPageAloneUnderExpandedBar: Bool {
        collapse.rest == .expanded && pageScrollView?.isTracking != true
    }

    /// The bar is collapsed, or on its way there.
    var isChromeCollapsed: Bool {
        (barHeading ?? collapse.progress) > 0
    }

    /// Moves between the resting pill and the open search sheet: the mode changes at once (the
    /// rules, the field's text and options), and the sheet grows from the pill or shrinks back
    /// into it (`+SearchSheet`).
    func applyEditingLayout(_ editing: Bool, animated: Bool) {
        let changed = editing != isEditingAddress
        isEditingAddress = editing
        // A fresh search lasts as long as its field: closing it uncovers the page.
        if !editing {
            launchUI.isFreshSearch = false
            focusUI.intent = nil
            focusUI.microphoneWaits = false
            focusUI.dictation.askAgain()
            endDefaultAskRow()
        }
        guard changed || !animated else { return }
        // Editing is a mode: the bar's controls and gestures follow the rules for it, and the start
        // screen's button and shortcuts step aside for the field.
        isApplyingEditingLayout = true
        if editing { pill.willOpen() }
        updateButtons()
        isApplyingEditingLayout = false
        // The paper takes the start screen before its buttons step aside: they sink with the sheet.
        // Where the paper can't have it the start screen steps back at once: its sheet waits for nothing.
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

    /// The chrome's place for the bar's own collapse, after the sheet let go of it.
    func restoreChromePlacement() {
        applyCollapse(collapse.progress)
    }

    // MARK: Page

    /// Loads `url` in the tab on screen. `.typed` when the address bar asked for it: that visit
    /// then weighs more in ranking. `typed` is the text the person typed or pasted when it was an
    /// address: if its site can't be found, Plain corrects it, offers sites or searches
    /// (`+DidYouMean`).
    func load(_ url: URL, kind: VisitKind = .link, typed: String? = nil) {
        // Navigating the page under the user's action drops any running tab slide and its queue.
        tabsUI.swipe.cancel()
        // A new address replaces the page the launch picture shows.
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
        // Once the keyboard has let go of the field: in an open one it works the new text over first,
        // 13 ms more on a phone (docs/decisions.md, "Return, and the start screen's card").
        pill.textField.text = url.absoluteString
    }

    // MARK: Buttons

    /// Tells WebKit what the chrome covers (docs/plan.md, engine rule 4). The bottom inset is the
    /// chrome at rest: expanded or collapsed, as `pageInset` says. It changes when a snap ends or
    /// the geometry changes (rotation, fold, bar mode), never while the bar moves, so the page
    /// never relayouts during the motion. The viewport insets span collapsed to expanded, so CSS
    /// `svh`/`lvh` stay put.
    ///
    /// During a fold or rotation other calls wait: the layout pass that resizes a pane's web view
    /// applies the insets with its new frame (`applyInsetsDuringResize`, `duringResize`), so
    /// WebKit never lays the page out at one orientation's frame with the other's insets (a phone
    /// turned upright with its side insets still on laid the page out 216 pt wide and lost the
    /// reader's place).
    func updatePageInsets(duringResize: Bool = false) {
        guard view.bounds.height > 0, duringResize || !duo.isResizing else { return }
        defer { updateLostPageRoom() }
        if let top = duo.topGeometry {
            applyTopBarInsets(top)
            updateSplitGutterTop()
            return
        }
        updateSplitGutterTop()
        // Back from a top bar (a fold to the outer screen): the page's top rests at the top again.
        // Frameless holds it itself: the system's safe area moves as the status items and the vertical
        // bar go, and would take the page with it.
        setPageTopStart(framelessUI.safeTop ?? 0, leavesSafeArea: framelessUI.safeTop != nil, for: pageScrollView)
        // The reader's bottom inset was the top bar's own (`pageBottomInset`); the safe area is
        // back in its adjustment.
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

    /// What the bars and the clock leave of an error page, for the lost page's world.
    func updateLostPageRoom() {
        guard let state = engineUI.madePageState else { return }
        if let top = duo.topGeometry {
            state.setRoom(.init(top: pageObscuredTop(top), bottom: pageBottomInset))
        } else {
            let bottom = geometry.obscuredInset(pageBottom: panes.view.frame.maxY, rest: pageInset.rest)
            state.setRoom(.init(top: pageStatusInset, bottom: bottom, isUnderClock: pageStatusInset > 0 && !framelessUI.isOn))
        }
    }

    /// The page's insets where it runs past the side safe area (a phone on its side,
    /// `pageSideBleed`): the same as `applyPageInsets`, with the safe area's sides as obscured
    /// insets. WebKit then lays the page out between them and draws the page's own background
    /// beside it, as Safari does (an iPhone 17 on its side: 750 pt of layout in an 874 pt web
    /// view, the content 62 pt in on both sides). The obscured sides set the layout's width; the
    /// scroll view takes the same sides as its own horizontal insets (`followObscuredSides`,
    /// in the pool), or the page sits against one edge. The safe area adjustment alone does not
    /// move it (`.automatic` leaves a vertical scroller's sides out). One call per change, never
    /// `applyPageInsets` first: two different values in a row would lay the page out twice.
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

    /// Moves the page's inset to the bar's resting state, unless the page is bouncing past an
    /// edge; then the next scroll callback inside the range applies it.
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
        // The bar came back at the page's end: the page rises with it, so its last lines are not
        // left under the bar. Under the finger, it waits for the finger to lift.
        guard let scrollView, let endBefore, pageInset.rest == .expanded,
              scrollView.contentOffset.y >= endBefore - 1 else { return }
        if scrollView.isTracking {
            riseFromEnd = endBefore
        } else {
            riseToEnd(scrollView)
        }
    }

    /// Scrolls the page to its end, which the grown inset moved down. A scroll, not a relayout;
    /// under Reduce Motion it jumps.
    private func riseToEnd(_ scrollView: UIScrollView) {
        riseFromEnd = nil
        let bottom = scrollRange(scrollView).bottom
        guard bottom > scrollView.contentOffset.y + 1 else { return }
        scrollView.setContentOffset(
            CGPoint(x: scrollView.contentOffset.x, y: bottom), animated: !Motion.prefersCrossfade
        )
    }

    /// The rules changed (`updateButtons`): a hidden bar the state no longer allows comes back.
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

    /// Places the pill and button bar for collapse `progress` with transform and alpha only.
    func applyCollapse(_ progress: CGFloat) {
        #if DEBUG
        defer { noteChromeSet() }
        #endif
        // The suggestion sits by the whole bar; a bar on its way down takes it away.
        if progress > 0 { hideDarkPagesSuggestion() }
        // While the search sheet holds the pill and the bar, their place is its progress.
        guard !sheetUI.isLaidOutOpen else { return applyFocusProgress(sheetUI.driver.value) }
        if let top = duo.topGeometry {
            // A fold to the inner screen mid-collapse: the top bar's pill is its frame alone.
            pill.setCollapseOutset(0)
            applyTopBarCollapse(progress, geometry: top)
            updateSplitGutterTop()
            return
        }
        let pillMove = geometry.pillTransform(progress: progress)
        // The phone bar: the pill holds its place while the capsules beside it drop away, then
        // widens to the row and comes to its centre (`ChromeGeometry.phoneBarPill`). Its glass
        // takes the width, frame by frame with the rest of the bar: the laid-out frame stays, so
        // nothing lays out the chrome mid-scroll and no UIKit animation runs over the finger's
        // (until 2026-12-09 a 0.15 s spring widened it once the collapse rested, and held the
        // pill's place on screen while it ran: the bar's stutter on scroll).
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

    /// Frameless takes the chrome over: what a drag or a load left waiting for the bar is dropped.
    func dropPendingChromeMoves() {
        expandOnRelease = false
        riseFromEnd = nil
    }

    /// Frameless ended: the bar comes back whole, and the page's scroll starts fresh with it.
    func bringBarBackFromFrameless(animated: Bool) {
        settleCollapse(at: ChromeRest.expanded.progress, animated: animated)
    }

    /// Another kind of bar came with the window's new size, under frameless: it is there at once.
    func placeNewBarForFrameless(at rest: ChromeRest) {
        settleCollapse(at: rest.progress, animated: false)
        applyCollapse(collapseProgress)
    }

    /// Frameless begins with a bottom bar still out: the bar sinks away as it does for reading. A top
    /// bar goes as one piece (`applyTopBand`).
    func hideBarForFrameless() {
        if !chromeOnTop { hideChrome("frameless") }
    }

    /// The page rests within its scroll range, so an inset may change without cutting a bounce short.
    var isPageWithinItsRange: Bool {
        guard let scrollView = pageScrollView else { return true }
        let range = scrollRange(scrollView)
        let offset = scrollView.contentOffset.y
        return offset >= range.top - 0.5 && offset <= max(range.top, range.bottom) + 0.5
    }

    /// The edge brings a hidden bar back only while the bar rests hidden; frameless has a way back
    /// of its own.
    func updateRevealEdge() {
        revealEdge.isUserInteractionEnabled = collapse.rest == .hidden && !isChromeSnapping && !framelessUI.ownsChrome
    }

    /// Brings a collapsed or hidden bar back whole, and says why (signpost). A bar already
    /// expanded, or on its way there, is left alone.
    func revealChrome(_ reason: ChromeRevealReason) {
        if framelessUI.isOn {
            // Find has a bar of its own, a question says itself what it needs (`presentPrompt`), and whose
            // keyboard it is and what a tab needs the rules know.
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

    /// Lets the pill sink away while the user reads.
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
        startHeldSheet()
        hideDarkPagesSuggestion()
        guard !isEditingAddress, !keysAreInAnotherWindow else { return }
        // The keys of a sheet over the page are not the page's: a field of its own says so itself.
        if isUnderPresentation {
            return revealChrome(.keyboard)
        }
        // Nor are Find's. A page that merely has the keys of a keyboard on a desk announces one of no height, or
        // of its bar of shortcuts: its fields say for themselves when they take them (`onFieldFocus`).
        let keyboard = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
        if (keyboard?.height ?? 0) >= CGFloat(FixedChoices.framelessKeyboardLeast), !(framelessUI.isOn && isFinding) { framelessKeyboard(isUp: true) }
        revealChrome(.keyboard)
    }

    @objc private func keyboardWillHide() { framelessKeyboard(isUp: false, leftField: !keysAreInAnotherWindow && !isUnderPresentation) }

    /// The keyboard's notices go to every window: this one is for a field in another of Plain's.
    private var keysAreInAnotherWindow: Bool {
        guard let scene = view.window?.windowScene, let holder = KeyFocusProbe.current() else { return false }
        let window = (holder as? UIView)?.window ?? (holder as? UIViewController)?.viewIfLoaded?.window
        return window?.windowScene.map { $0 !== scene } ?? false
    }

    @objc private func assistiveTechChanged() {
        // `updateButtons` reads VoiceOver and Switch Control and brings a hidden bar back.
        updateButtons()
    }

    /// The page is long enough for the bar to hide: at least two screens, so the hidden bar has
    /// a page to give back, and the page's end (where the bar returns) is not already in sight.
    /// Measured on the content, not the scroll range, which the resting bar's inset changes.
    /// Under a top bar the chrome never hides: the slim glass band with the host is the page's top
    /// boundary while reading (docs/state-rules.md, "Duo inner screen (top bar)").
    private func pageAllowsHiding(_ scrollView: UIScrollView) -> Bool {
        rules.chromeMayHide && !chromeOnTop && scrollView.contentSize.height >= 2 * scrollView.bounds.height
    }

    #if DEBUG
    /// The top bar walk's collapse (`debugTopWalk`): the snap a release mid-page starts.
    func debugSettleCollapse(at target: CGFloat) {
        settleCollapse(at: target, animated: true)
    }

    /// The top bar walk's slow collapse (`debugTopWalk`, `slowcollapse`): the bar placed at
    /// `progress` as a finger holding it there would, one frame at a time.
    func debugPlaceCollapse(at progress: CGFloat) {
        collapse.place(at: progress)
        applyCollapse(progress)
    }
    #endif

    /// A hidden bar the top bar now holds (a fold to the inner screen while reading) rests at the
    /// slim band instead: under a top bar nothing hides.
    func settleHiddenChromeForTopBar() {
        guard chromeOnTop, collapse.rest == .hidden || (barHeading ?? 0) > ChromeRest.pill.progress else { return }
        settleCollapse(at: ChromeRest.pill.progress, animated: false)
    }

    /// The offset at which the page's end reaches the screen's bottom edge: from there on the bar
    /// is out (`ChromeCollapse.scrolled`).
    private func pageEnd(_ scrollView: UIScrollView) -> CGFloat {
        scrollView.contentSize.height - scrollView.bounds.height
    }

    /// The page rests at its top or its end, where the whole bar is.
    var isPageAtAnEnd: Bool {
        guard let scrollView = pageScrollView else { return true }
        let offset = scrollView.contentOffset.y
        return offset <= scrollRange(scrollView).top || offset >= pageEnd(scrollView)
    }

    /// A new page brings the bar back. A finger on the page keeps the bar until it lifts, and then
    /// the snap expands it.
    func expandForNewPage() {
        // Frameless stays through every load.
        guard !framelessUI.isOn else { return }
        if pageScrollView?.isDragging == true {
            expandOnRelease = true
        } else {
            expandChrome(animated: true)
        }
    }

    /// Snaps the bar to `target` (0 expanded, 1 collapsed) with `.smooth(0.25)`, from where it is
    /// on screen. A snap already running retargets and keeps its velocity unless `velocity`
    /// (progress per second, from the release) is given. When the bar rests, the page's inset
    /// follows.
    private func settleCollapse(at target: CGFloat, animated: Bool, velocity: CGFloat? = nil) {
        // Whatever moves the bar takes it from a finger that pushes it.
        cancelFramelessPush(returnsBar: false)
        // A crossfade already on its way there finishes on its own.
        if let crossfadeTarget, crossfadeTarget == target, animated { return }
        // So does the way there with frameless's paper; any other move takes the bar from it.
        if let framelessTarget = framelessUI.barTarget, framelessTarget == target, animated { return }
        guard barHeading != nil || crossfadeTarget != nil || collapse.progress != target else {
            // Already there (the finger left the bar at an end): it rests now.
            snapEnded(at: target)
            // Under Reduce Motion the top band's strip follows the bar's rest, which just changed
            // without a snap: it goes or comes now, inside a crossfade.
            if chromeOnTop, Motion.prefersCrossfade { applyCollapse(collapse.progress) }
            return
        }
        framelessUI.letBarGo()
        headBar(to: target)
        if animated, Motion.prefersCrossfade {
            // Reduce Motion: the bar crossfades to its place instead of sliding.
            snap.jump(to: target)
            let crossfade = crossfades
            crossfadeTarget = target
            // The top band is the chrome's sibling: it crossfades with it.
            if chromeOnTop { Motion.crossfade(duo.top.band, changes: {}) }
            // So is the strip's clip: the strip goes or comes inside the same crossfade.
            if chromeOnTop, let well = duo.top.stripWell { Motion.crossfade(well, changes: {}) }
            Motion.crossfade(chromeGlass, changes: {
                self.collapse.place(at: target)
                self.applyCollapse(target)
            }, completion: { [weak self] in
                // A newer settle or a drag owns the end.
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
        // At rest the driver's value is stale: the drag moved the bar since. Start from the screen.
        if !snap.isRunning { snap.jump(to: collapse.progress) }
        // Hiding is the calmer spring; everything else (coming back, the snap) the snap's.
        let spring = target >= ChromeRest.hidden.progress ? Motion.toolbarHide : Motion.toolbarSnap
        snap.animate(to: target, velocity: velocity, spring: spring, in: view, onFrame: { [weak self] progress in
            guard let self else { return }
            self.collapse.place(at: progress)
            self.applyCollapse(self.collapse.progress)
        }, completion: { [weak self] in
            self?.snapEnded(at: target)
        })
    }

    /// The bar is on its way to `target`: what follows from that before it moves.
    private func headBar(to target: CGFloat) {
        let signposter = Signposts.signposter
        if collapseInterval == nil { collapseInterval = signposter.beginInterval(Signposts.toolbarCollapse) }
        if snapInterval == nil { snapInterval = signposter.beginInterval(Signposts.toolbarSnap) }
        // A rest that waited for a bounce is stale now that the bar moves again. A bar coming back
        // takes its inset now, so a fixed page footer rises with it, in one motion; a bar going
        // away keeps the inset until it rests (`snapEnded`).
        let rest = ChromeRest(progress: target)
        pageInset.barHeading(to: rest)
        applyPendingInset()
        cancelCrossfade()
        collapse.head(to: rest)
        if rest != .expanded { endFramelessTip() }
        // The edge takes taps only while the bar rests hidden.
        revealEdge.isUserInteractionEnabled = false
    }

    /// Frameless moves the bar on its own progress, with its paper, and not on the bar's spring: the bar
    /// is let go for that, and the caller gets where it stands.
    func takeBarForFrameless(to target: CGFloat) -> CGFloat {
        headBar(to: target)
        snap.stop()
        return collapse.progress
    }

    func placeBarForFrameless(at progress: CGFloat) {
        collapse.place(at: progress)
        applyCollapse(progress)
    }

    /// The bar goes back to where the finger took it, on its own spring.
    func returnBarFromPush(to rest: ChromeRest) { settleCollapse(at: rest.progress, animated: true) }

    func barLandedForFrameless(at target: CGFloat) {
        snap.jump(to: target)
        snapEnded(at: target)
    }

    /// Forgets a running Reduce Motion crossfade, so its completion no longer ends the snap.
    private func cancelCrossfade() {
        crossfades += 1
        crossfadeTarget = nil
    }

    /// The bar is at rest at `target`: close the signposts and let the page's inset follow.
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
        // The reader has moved on: the taught swipe up's moment has passed.
        switcherHint.momentPassed("scrolled")
        // The page is moving under the launch picture: the live page takes over now.
        dropLaunchCover(animated: true)
        riseFromEnd = nil
        // A new drag counts its own move up; a strip a lost drag left under the finger goes on
        // with the field (`endFingerStrip`).
        if duo.top.fingerBandBottom != nil { endFingerStrip(expanding: collapse.rest == .expanded) }
        duo.top.dragUpTravel = 0
        resumeFingerStrip(on: scrollView)
        // A drag during a snap between expanded and the pill takes the bar from where it is on
        // screen, with no jump. Hiding and coming back are not the finger's: they finish, and the
        // drag can still turn them around (`ChromeCollapse.scrolled`).
        let runningTarget = barHeading ?? crossfadeTarget
        if !framelessUI.ownsChrome, let runningTarget, runningTarget <= 1, collapse.progress <= 1 {
            cancelCrossfade()
            // A reveal's inset still waiting for a bounce is the finger's call now.
            pageInset.barMoved()
            collapse.settle(at: snap.stop())
            if let interval = snapInterval {
                Signposts.signposter.endInterval(Signposts.toolbarSnap, interval, "grabbed")
                snapInterval = nil
            }
        }
        collapse.resetTracking()
    }

    /// The system's share of the scroll view's insets changed (a page zoomed past the width
    /// becomes horizontally scrollable, and the safe area's sides join the adjustment, or leave
    /// it): the page's sides are set again so the two together stay the obscured sides
    /// (`followObscuredSides`).
    public func scrollViewDidChangeAdjustedContentInset(_ scrollView: UIScrollView) {
        guard let webView = scrollView.superview as? WKWebView else { return }
        scrollView.followObscuredSides(of: webView.obscuredContentInsets)
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // The whole step on the page on screen, the top bar's band and strip included.
        let signposter = Signposts.signposter
        let step = signposter.isEnabled && scrollView === pageScrollView ? signposter.beginInterval(Signposts.scrollStep) : nil
        defer { if let step { signposter.endInterval(Signposts.scrollStep, step) } }
        // Any page under the top bar, a split's other pane and the reader too: WebKit's own move
        // to a page's top goes on to under the bar, and a page resting at its top whose pane or
        // window changed size stays there through WebKit's relayout (`PageScrollMark.holdsTop`;
        // the move back calls this again). Marked under the bottom pill too, so a page scrolled
        // there is not taken for one at its top after an unfold.
        if keepTurnAnchor(of: scrollView) { return }
        let bar = duo.topGeometry
        let mark = pageMarks.object(forKey: scrollView)
        // The mark's values from the last callback, read before it takes this one's.
        let last = mark.map { (offsetY: $0.offsetY, previousOffsetY: $0.previousOffsetY, time: $0.time, layout: $0.layout, stripReveal: $0.stripReveal) }
        let layout = PageScrollMark.Layout(scrollView)
        var hold: (generation: Int, fitted: Bool)?
        // Only a page at its top or held has anything to check: one comparison per callback while
        // reading.
        if let bar, let mark, mark.holdsTop || mark.atTop, !scrollView.isMovedByReader,
           abs(scrollView.contentOffset.y + scrollView.adjustedContentInset.top) <= bar.expandedInset {
            if mark.holdsTop {
                hold = (mark.holdGeneration, mark.fittedAtResize)
            } else if layout.size.width != mark.layout.size.width {
                // A resize starts: held until it lands, and never longer than the backstop.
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
        // The relayout for the new width landed (the page fits it, or changed size at all when it
        // did not fit the old one either): the hold ends once this turn of the run loop is
        // through, so the rest of WebKit's update for it (its content size and offset are set
        // apart) still counts as the layout's.
        if let hold, let last, layout.contentSize != last.layout.contentSize, layout.fitsWidth || !hold.fitted {
            endPageHold(hold.generation, of: scrollView, after: 0)
        }
        if let bar {
            if !duo.top.isPushingPages, scrollView.keepPageTopUnderBar(
                webKitTop: (scrollView.superview as? WKWebView)?.obscuredContentInsets.top ?? pageObscuredTop(bar), previousY: last?.offsetY, stepBefore: last.flatMap { last in
                    // Only a step of a move still under way: the last callback a few frames ago at most.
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

        // A resting state that waited for a bounce applies once the page is back in range.
        if pageInset.pending != nil { applyPendingInset() }

        let tracking = scrollView.isTracking
        // Two fingers are a zoom (or the pinch to summarize, whose bounce below the smallest zoom
        // moves the page down): never a pull, so the refresh arrow stays away.
        if tracking { trackPull(scrollView.isZooming || scrollView.isZoomBouncing ? 0 : top - offset) }
        if framelessUI.ownsChrome { return framelessPageScrolledUnderIt() }
        // Pushed by a finger, the bar and its strip are that finger's.
        guard !framelessUI.isPushed else { return }
        // Only the user's scrolling moves the bar: a page's own scroll, a zoom or the rise at the
        // end (`applyPendingInset`) leave it alone.
        guard tracking || scrollView.isDecelerating else { return }
        let mayHide = pageAllowsHiding(scrollView)
        // A hidden bar on a page that became too short (or a state that no longer allows it) comes
        // back; a page that barely scrolls keeps its bar.
        if collapse.rest == .hidden, !mayHide { return revealChrome(.shortPage) }
        guard bottom - top > collapse.distance * 2 else { return }
        let isHidden = collapse.rest == .hidden
        // The finger's speed matters only to bring a hidden bar back.
        let velocity = tracking && isHidden ? -scrollView.panGestureRecognizer.velocity(in: scrollView).y / 1000 : 0
        let change = collapse.scrolled(
            to: offset, top: top, bottom: bottom, pageEnd: pageEnd(scrollView),
            tracking: tracking, snapping: isChromeSnapping, velocity: velocity,
            canHide: !isHidden && mayHide
        )
        // Under a top bar a move up mid-page brings the tabs back with the address: the strip's
        // part of this step, drawn with the field's below.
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

    /// Ends hold `generation` of `scrollView`'s page at its top (`PageScrollMark.holdsTop`) after
    /// `delay` (0: once this turn of the run loop is through); a newer hold is left alone.
    /// A page back at the size and layout it had when the window started to turn goes back to
    /// exactly the place it was read at (`PageTurnAnchor`). A move of the reader ends the anchor.
    /// Returns true when it moved the page (the move calls this callback again).
    @discardableResult
    func keepTurnAnchor(of scrollView: UIScrollView) -> Bool {
        guard let anchor = turnAnchors.object(forKey: scrollView) else { return false }
        if scrollView.isMovedByReader {
            turnAnchors.removeObject(forKey: scrollView)
            return false
        }
        // Not while it moves the page itself (the move calls back), and not for a page read at its
        // top: there the top hold keeps it (`PageScrollMark.holdsTop`), one owner per place.
        guard anchor.isSettling, !anchor.isRestoring, !anchor.wasAtTop, anchor.matches(scrollView) else { return false }
        // Off once the turn is over and this turn of the run loop is through: WebKit's own moves
        // for the relayout come until then (a last one at the turn's end, a point or so); a
        // page's later scroll is its own. During the turn its completion ends it
        // (`keepTurnAnchors`).
        if !duo.isResizing { DispatchQueue.main.async { [weak anchor] in anchor?.isSettling = false } }
        guard abs(scrollView.contentOffset.y - anchor.offsetY) > 0.01 else { return false }
        Signposts.signposter.emitEvent(Signposts.pageTurnKept)
        anchor.isRestoring = true
        scrollView.contentOffset.y = anchor.offsetY
        anchor.isRestoring = false
        return true
    }

    /// The pages on screen: each shown pane's, and the reader's while it shows.
    private var shownPageScrollViews: [UIScrollView] {
        var scrollViews = shownPanes.compactMap { index in
            session.tabs.panes[index].flatMap { session.tabs.existingTab($0) }.flatMap { session.pool.scrollView(for: $0) }
        }
        if let reader = engineUI.reader.webView?.scrollView { scrollViews.append(reader) }
        return scrollViews
    }

    /// A fold or rotation ended: a page already laid out as when the turn started goes back to
    /// its place now (WebKit's last move for the relayout may have come before, with no callback
    /// after it).
    func keepTurnAnchors() {
        for scrollView in shownPageScrollViews {
            keepTurnAnchor(of: scrollView)
            if let anchor = turnAnchors.object(forKey: scrollView) {
                DispatchQueue.main.async { [weak anchor] in anchor?.isSettling = false }
            }
            // Where this turn left the page: the next turn keeps the anchor only if the page is
            // still there (nothing scrolled it or loaded another page since).
            turnAnchors.object(forKey: scrollView)?.noteTurnEnded(scrollView)
        }
    }

    /// A fold or rotation starts: each shown page keeps where it is now, unless it is still where
    /// the last turn left it (then the place read before that turn stands).
    func setTurnAnchors() {
        for scrollView in shownPageScrollViews {
            if let anchor = turnAnchors.object(forKey: scrollView), anchor.isUntouchedSinceTurn(scrollView) {
                anchor.isSettling = true
            } else {
                turnAnchors.setObject(PageTurnAnchor(scrollView), forKey: scrollView)
            }
        }
    }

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
        // The strip under the finger (`followUpwardDrag`) goes on with the bar's rest.
        var expanding = true
        defer { endFingerStrip(expanding: expanding) }
        guard !isEditingAddress, !framelessUI.ownsChrome else { return }
        // Under a top bar an upward flick brings the tabs back with the address, however short
        // the drag before it.
        if duo.topGeometry != nil, -velocity.y > ChromeCollapse.clearVelocity,
           scrollView.contentOffset.y > scrollRange(scrollView).top {
            releaseLatchedStrip("flick")
        }
        // The snap starts as the finger lifts, toward the release velocity when it is clear, and
        // runs alongside the page's deceleration instead of waiting for it to end.
        // A reveal under way (a move up brought the bar back mid-drag) finishes as it is.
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
            // A hide already under way keeps going; a flick that will carry the reader past the
            // hide travel goes straight there, in one motion.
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
        // The bar came back at the end under the finger: the page rises now, unless the finger
        // left the end.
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

    /// A status bar tap while the bar is hidden brings the bar back and keeps the reader's place;
    /// the next tap scrolls to the top (as in DuckDuckGo and Brave).
    public func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        guard !framelessUI.ownsChrome else { return true }
        // Under a top bar the bar comes back as the page scrolls up, so its top arrives under the
        // whole bar (the strip comes in with it), never under the slim band with a gap above it.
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
        // Off on Start, in the reader and on error pages, whose own button reloads (state rules §3).
        guard rules.pullToRefresh else { return }
        if distance > 0 { pullIndicator.follow(pull: distance, threshold: PullToRefreshTracker.threshold) }
        // Readied once per pull, when it passes half the threshold (haptics plan, §4).
        if distance > PullToRefreshTracker.threshold / 2, !pullHapticPrepared {
            pullHapticPrepared = true
            Haptic.threshold.prepare(in: view)
            Haptic.selection.prepare(in: view)
        } else if distance <= 0 {
            pullHapticPrepared = false
        }
        switch pullTracker.pulled(distance) {
        case .armed:
            // Into the outcome: the threshold; back out of it: a tick (haptics plan, rule 4).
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
        // It spins in its one color until the load ends (`+Tab`, `tabChanged`).
        pullIndicator.beginRefreshing()
        // A pull starts at the page's top, so the page comes back there (`Tab.reloadAtTop`); the
        // reader reloads its article as before.
        if isShowingReader { return reloadPage() }
        dropLaunchCover(animated: true)
        currentTab?.reloadAtTop()
    }

    // MARK: Buttons and page menu

    func goBack() {
        guard canGoBack else { return Haptic.nothingThere.play() }
        // Going back under the user's action drops any running tab slide and its queued presses.
        tabsUI.swipe.cancel()
        Signposts.signposter.emitEvent(Signposts.navBack)
        notePersonAction()
        bringPageForwardForItsBar()
        performBack()
    }

    func goForward() {
        guard let tab = currentTab, !isShowingReader, tab.canGoForward else { return Haptic.nothingThere.play() }
        // Going forward under the user's action drops any running tab slide and its queued presses.
        tabsUI.swipe.cancel()
        Signposts.signposter.emitEvent(Signposts.navForward)
        notePersonAction()
        dropLaunchCover(animated: true)
        bringPageForwardForItsBar()
        tab.goForward()
    }

    /// Whether something the user chose covers the page while its bar is there: the side pane
    /// with the whole width (a chat filling the window under the top bar), or Messages filling
    /// the window beside the Duo's vertical bar. There the bar's buttons rest, but a menu of
    /// theirs that was open when Messages came up can still pick a page.
    var pageIsCoveredForItsBar: Bool {
        let wholePane = sidePaneUI.isRequested && (sidePaneUI.takesOver || sidePaneUI.widthChoice.takesOver)
        return wholePane || (isMessagesSurfaceOpen && currentRules().state.usesVerticalBar)
    }

    /// The bar belongs to the page behind what covers it: a control that acts on the page brings
    /// it forward first (the chat steps back beside it, or Messages goes down), then acts, so no
    /// control acts on something the user can't see (design lead, 2026-12-18;
    /// docs/state-rules.md, "A page covered by Messages").
    func bringPageForwardForItsBar() {
        guard pageIsCoveredForItsBar else { return }
        givePageItsRoom(for: .requestedTab, cause: .user)
    }

    /// The page sheet (docs/decisions.md, "Address focus and the page sheet"): from More, a long
    /// press on the pill or the Duo's top bar. It reads whether the page is a favorite first (one
    /// indexed read off the main thread), so the sheet opens complete.
    /// - Parameter stillWanted: asked when the read is back, before the sheet shows: false (the
    ///   Open that asked for it ended, the screen changed) and nothing shows.
    func showPageSheet(from source: (any UIPopoverPresentationControllerSourceItem)? = nil, stillWanted: (() -> Bool)? = nil) {
        guard presentedViewController == nil else { return }
        if isEditingAddress { endAddressEditing() }
        Signposts.signposter.emitEvent(Signposts.pageMenu)
        Signposts.signposter.emitEvent(Signposts.pageSheet)
        endPageSheetShow()
        pageSheetShow = Signposts.signposter.beginInterval(Signposts.pageSheetShow)
        // The address the items act on (`pageAddress`): under a saved copy over a failed load,
        // that is the page that failed, not the one the tab last showed.
        guard let url = pageAddress, LiveAddressBarData.isRecordable(url), currentRules().favorite else {
            lastPageMarks = nil
            return presentPageSheet(from: source)
        }
        Task { [weak self, data] in
            let marks = await data.pageMarks(for: url)
            guard let self else { return }
            // Asked for by something that has moved on, or a screen came over meanwhile: no
            // sheet arrives late over whatever is there now.
            guard stillWanted?() ?? true, self.presentedViewController == nil else { return self.endPageSheetShow() }
            // The page changed meanwhile: the answer is for another page.
            self.lastPageMarks = self.pageAddress == url ? marks : nil
            self.presentPageSheet(from: source)
        }
    }

    /// Where the page sheet, and what it hands on (Share, Save Package's card), points from: always
    /// something on screen now. UIKit ends the app on a popover from anything else.
    var moreSource: any UIPopoverPresentationControllerSourceItem {
        // What the page sheet hung from, while it is still there.
        if let anchor = pageSheetAnchor, Self.isOnScreen(anchor) { return anchor }
        // The skinny bar has no More: the pill, whose long press opens the same sheet.
        if rules.usesSkinnyBar { return pill }
        // The system's bar only while it shows: under a top bar it is hidden, its items with it,
        // and More is the top bar's own button.
        if usesVerticalBar, navigationController?.isToolbarHidden == false, let item = barItems[.more] { return item }
        let button = buttonBar.button(.more)
        return Self.isOnScreen(button) ? button : pill
    }

    /// The popover that hangs from `moreSource`: the page menu, or Save Package's card.
    private var hungPopover: UIPopoverPresentationController? {
        guard let presented = presentedViewController, !presented.isBeingDismissed, presented.modalPresentationStyle == .popover,
              presented is PageSheetController || presented is PackageNameCard else { return nil }
        return presented.popoverPresentationController
    }

    /// The sheet turned back into the popover while the bar was still moving: UIKit placed it by
    /// where More was at that moment. Each layout pass until it closes, it points at More again.
    private func pointPopoverAgain() {
        guard let popover = hungPopover else { return popoverTurned = false }
        guard PageSheetController.fitsPopover(traitCollection) else { return }
        popover.sourceItem = moreSource
        popover.containerView?.setNeedsLayout()
    }

    #if DEBUG
    /// `-PlainAnimationSpeed <share>`: Debug builds only, for the page sheet's frame strips.
    static let debugAnimationSpeed: Float? = debugNumber("-PlainAnimationSpeed").map { Float($0) }
    /// `-PlainGoAfter <seconds>`: Debug builds only; Return goes this much later (frame strips).
    static let debugGoAfter: TimeInterval? = debugNumber("-PlainGoAfter")
    /// A delayed Go is waiting (`-PlainGoAfter`); the Go itself runs once.
    static var debugGoPending = false

    /// Frame strips of any motion (`-PlainAnimationSpeed`): the window's animations and the
    /// springs `SpringDriver` drives run at that share of their speed from launch.
    public func debugSlowMotion() {
        guard let speed = Self.debugAnimationSpeed else { return }
        SpringDriver.debugTimeScale = Double(speed)
        DispatchQueue.main.async { [weak self] in self?.view.window?.layer.speed = speed }
    }
    /// `-PlainPageSheetCloseAfter <seconds>`: Debug builds only; the page sheet closes itself that
    /// long after it was asked for (a close mid-open for the frame strips).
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
        // Two quick taps: the first one's sheet, still growing, ends the open interval at rest.
        guard presentedViewController == nil else {
            if presentedViewController !== pageSheet { endPageSheetShow() }
            return
        }
        let isPrivate = currentTab?.isPrivate == true
        let controller = PageSheetController(isPrivate: isPrivate) { [weak self] in
            self?.pageSheetModel(marks: self?.lastPageMarks) ?? PageSheetModel()
        }
        controller.onEditAddress = { [weak self, weak controller] in
            // The field rises as the sheet goes down: one hand-over, no pause between.
            controller?.dismiss(animated: true)
            self?.beginEditingPageAddress()
        }
        // A view that left the window while the page's marks were read gives way to More.
        pageSheetAnchor = source as? UIView
        let anchor = source is UIView ? moreSource : source ?? moreSource
        pageSheetAnchor = anchor as? UIView
        // A wide screen (the Duo's inner screen, an iPad): a popover under More, as Safari's page
        // menu there. Otherwise a bottom sheet over the dimmed page, sized to its content. Regular
        // width alone is not wide: a Pro Max on its side has it with a compact height, where UIKit
        // draws a popover over the whole window with no way out. A window that turns compact with
        // the popover open turns it into that same sheet (`PageSheetController`, its delegate).
        if PageSheetController.fitsPopover(traitCollection) {
            controller.modalPresentationStyle = .popover
            if let popover = controller.popoverPresentationController {
                popover.sourceItem = anchor
                popover.permittedArrowDirections = [.up, .down]
                // Arrow and card as one paper surface (PaperPopoverBackground), not a glass arrow
                // and rim around a paper card.
                popover.popoverBackgroundViewClass = isPrivate ? CoalPopoverBackground.self : PaperPopoverBackground.self
                popover.delegate = controller
                controller.fit(popover.adaptiveSheetPresentationController)
            }
            controller.currentSource = { [weak self] in self?.moreSource }
            // It grows out of the button (PagePopoverMotion) in place of the system's fade,
            // which stays under Reduce Motion: a crossfade.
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
        // Frame strips of the motion (`-PlainAnimationSpeed`; its capture walk was removed 2026-12-06): the window's animations run
        // at this share of their speed, so screenshots can sample every frame's worth.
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
        // A close mid-open for the frame strips: XCUITest can't tap during an animation.
        if let delay = Self.debugCloseAfter {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak controller] in controller?.dismiss(animated: true) }
        }
        #endif
    }

    /// The sheet's content (docs/state-rules.md §4, docs/decisions.md "The page sheet, simplified"):
    /// one order on every screen and in every state, each block only where it applies, never
    /// moved: the address row, the tiles, the page's chips, the page's rows (Listen to Page, Site
    /// Settings, Save PDF to Files), the window's chips (wide screens), Leave Private, Downloads,
    /// and the places. Every item follows its ControlRules rule.
    func pageSheetModel(marks: PageMarks?) -> PageSheetModel {
        let rules = currentRules()
        var model = PageSheetModel()
        // The bottom of the sheet, on every page and on the start screen alike.
        var tail: [PageSheetModel.Row] = []
        if let windowChips = windowChipsRow(for: rules.shareAndCopy ? currentTab : nil, rules: rules) { tail.append(windowChips) }
        // The way out of private browsing, on every private tab (owner D2 = B): a row of its
        // own, so the places keep one row on the narrowest phone.
        if !rules.moreNewTabOpensPrivate { tail.append(.action(leavePrivateAction())) }
        tail += downloadsMenuItems().compactMap { ($0 as? UIAction).map { .action($0) } }
        // The tabs chips first: New Tab and, where the bar's tabs slot is the grabber, Show All
        // Tabs. Both make a row of their own (six chips do not fit one row); alone, New Tab
        // leads the places as before.
        let tabsChips = newTabItemForMore(rules) + showAllTabsItemForMore(rules)
        let places = placesForMore()
        if tabsChips.count > 1 {
            tail.append(.chips(tabsChips))
            tail.append(.chips(places))
        } else if tabsChips.count + places.count > FixedChoices.placesChipsPerRow, let newTab = tabsChips.first {
            // New Tab and the five places are six: New Tab is a row of its own above them, as a
            // lone chip is (packages-polish: Packages is always a place now).
            tail.append(.action(newTab))
            tail.append(.chips(places))
        } else {
            tail.append(.chips(tabsChips + places))
        }

        guard rules.shareAndCopy, let tab = currentTab, let url = pageAddress else {
            model.rows = tail
            return model
        }

        // The address row: Back, Forward, the host, Copy Link, Reload or Stop.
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
        let copy = UIAction(title: String(localized: "Copy Link"), image: UIImage(systemName: "link")) { [weak self] _ in self?.copyPageAddress() }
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
            // Not an X: in a sheet's top corner an X reads as "close the sheet" (clarity audit 8).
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

        // Tiles: the page actions people reach for most, at most four, Share always last.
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
            self.share(from: self.moreSource)
        }
        share.accessibilityIdentifier = "menu.share"
        model.tiles = Array(tiles.prefix(3)) + [share]

        // The page's chips: what people do with this page besides the tiles. Favorite and Read
        // Later (in the accent once kept), Send (Send in Plain) and Comments (Site Comments),
        // each only where it applies.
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
            // On: the sheet shows the filled star in the accent; a tap removes it.
            if isFavorite { favorite.state = .on }
            chips.append(favorite)
        }
        if rules.readLater, let isSaved = marks?.isSaved {
            chips.append(readLaterMenuItem(for: tab, url: url, isSaved: isSaved))
        }
        if let package = savePackageMenuItem(for: tab, url: url) { chips.append(package) }
        if let send = sendInPlainMenuItem(rules) { chips.append(send) }
        if let comments = siteCommentsMenuItem(for: tab, rules: rules) { chips.append(comments) }
        var rows: [PageSheetModel.Row] = []
        switch chips.count {
        case 0: break
        case 1: if let action = chips[0] as? UIAction { rows.append(.action(action)) }
        default: rows.append(.chips(chips))
        }

        // The page's rows: Listen to Page first (or its controls while this page is read,
        // `+Listen`), then Site Settings, Hide Controls and Save PDF to Files.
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
        // The pick bar rises as the sheet goes down: one hand-over, the chrome never back between.
        model.handsOver.insert("menu.hideItems")
        model.redrawsInPlace = ["menu.zoomOut", "menu.zoomReset", "menu.zoomIn"]
        // The page's items act on the page: with it covered (a chat filling the window), each
        // brings the page forward first (`bringPageForwardForItsBar`). Copy Link answers in place,
        // and the window's items at the end (New Tab, the places, Downloads) need no page.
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

    /// `action`, bringing the page forward before it acts (`bringPageForwardForItsBar`): the same
    /// title, glyph, state and identifier, so the sheet draws and finds it as before.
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

    /// A page item's menu (Site Settings, Listen's): each of its choices brings the page forward.
    private func pageFirst(_ menu: UIMenu) -> UIMenu {
        menu.replacingChildren(menu.children.map { element in
            if let submenu = element as? UIMenu { return pageFirst(submenu) }
            return (element as? UIAction).map(pageFirst) ?? element
        })
    }

    /// History, Reading List, Favorites and Settings: the app's places, the sheet's last row on
    /// every screen. They dim only while the database opens (the first moments after launch).

    private func placesForMore() -> [UIAction] {
        let history = UIAction(title: String(localized: "History"), image: UIImage(systemName: "clock")) { [weak self] _ in
            self?.showHistory(cause: .user)
        }
        history.accessibilityIdentifier = "menu.history"
        let readingList = readingListMenuItem()
        // "Favorites": the sheet opens them (clarity audit 7); editing is inside it.
        let favorites = UIAction(title: String(localized: "Favorites"), image: UIImage(systemName: "star.square.on.square")) { [weak self] _ in
            self?.showFavoritesEditor()
        }
        favorites.accessibilityIdentifier = "menu.editFavorites"
        let settings = UIAction(title: String(localized: "Settings"), image: UIImage(systemName: "gearshape")) { [weak self] _ in
            self?.showSettings()
        }
        settings.accessibilityIdentifier = "menu.settings"
        // Packages after Reading List, always (packages-polish, owner 2026-12-19).
        let places = [history, readingList, packagesMenuItem(), favorites, settings]
        if !sheets.isReady { for item in places { item.attributes = .disabled } }
        return places
    }

    /// Site Settings: everything Plain remembers for this site, in one menu row under the site's
    /// name. Zoom first (it keeps the menu open and shows the new size), then Hide Distracting
    /// Items, then Desktop Site, blocking, cookie banners, Page Appearance and Pop-ups, then the
    /// permissions the site asked for. Nil when none of them applies.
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
            // Pop-ups once the site tried to open one or is allowed (`+Popups`), with the site's
            // other remembered choices.
            sections.append(UIMenu(options: .displayInline, children: site + popupMenuItems(for: tab, url: url)))
            // The permissions the site asked for, with what iOS allows (Off in Settings).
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

    /// The window's chips, on the screens that have them (the Duo's inner screen, an iPad): Open
    /// in Other Pane, or Swap Panes and Close Pane while a split shows; Show or Hide Side Pane;
    /// Other Windows. An empty pane of a split can still be swapped or closed.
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

    /// A site's name as the pill shows it: the host without `www.`.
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

    /// - Parameter mark: a Plain Team card's mark on a row (`+HelpPlaces`), sent once the sheet
    ///   has settled.
    func showSettings(mark: PlaceMarkRequest? = nil) {
        // Tab Layout applies only where a tab list fits; elsewhere Settings has no such row.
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

    /// - Parameter asSheet: a sheet even where the side pane could hold it (a Plain Team card
    ///   opened it from Messages in the pane, which stays).
    func showHistory(cause: PaneCause, asSheet: Bool = false) {
        // Beside the page where the side pane can show; a sheet elsewhere.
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

    /// From the favorites strip's Edit Favorites (the search field is open: it closes for the
    /// sheet, which opens editing, and opens again after, showing the edited favorites) or from
    /// the page sheet's Favorites chip. A favorite tapped there opens in the tab, as History's do.
    /// - Parameter fromField: opened from the search field's favorites (their tile's menu): the
    ///   field comes back after the sheet even when the menu already ended the editing (a covering
    ///   presentation does, fix-hold-keyboard).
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
        // Opened from the field: the field comes back once the sheet has gone, never under it or
        // under what took its place (a field out of sight keeps no keyboard, fix-hold-keyboard).
        // The favorites are read again when the sheet closes (`sheetDidClose`).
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

    /// Dismisses the feature sheet, then runs `completion` and the sheet's close action.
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

    /// A sheet is gone: a toast that waited shows, the tabs tip may show, the archive may have
    /// changed.
    private func sheetDidClose() {
        // Plain Team's cards beside the page show what the sheet may have changed (a setting's
        // value, a page's choice).
        shownMessages?.helpPlacesMayHaveChanged(force: true)
        showPendingToast()
        // What changed under the sheet.
        askPageForFramelessField()
        #if DEBUG
        FramelessWatch.endSoon()
        #endif
        tabsUI.tip.showIfPossible(in: self)
        session.tabs.refreshArchiveState()
        // A pass that ended while the sheet covered the switcher.
        offerArchiveNotice()
        // History may have been cleared, favorites edited: read them again.
        refreshFocusContent()
    }

    /// The sheet was swiped down.
    public func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        let closed = takeSheetClosed(for: presentationController.presentedViewController)
        closed?()
        sheetDidClose()
    }

    private func share(from source: (any UIPopoverPresentationControllerSourceItem)?) {
        // A failed page shares the address that was tried.
        guard let url = pageAddress else { return }
        Signposts.signposter.emitEvent(Signposts.share)
        // The page's title heads the sheet, as in Safari; a failed page has only the address tried.
        let title = currentTab.flatMap { $0.loadError == nil && !$0.title.isEmpty ? $0.title : nil }
        // Without its tracking parameters (`LinkTracking`): one address for the link and the
        // Home Screen item.
        let shared = LinkTracking.cleanedNoting(url, for: .sharing, at: "share")
        let item = PageShareItem(url: shared, title: title)
        var items: [Any] = [item]
        if let homeScreen = homeScreenItem(url: shared, title: title) { items.append(homeScreen) }
        // Print and Save as PDF live here, where Safari and Chrome keep them (state rules §4).
        let sheet = UIActivityViewController(activityItems: items, applicationActivities: exportActivities(currentRules()))
        sheet.completionWithItemsHandler = { [weak self, weak sheet] type, completed, _, _ in
            if completed, let type, let sheet { self?.runExportActivity(type, after: sheet) }
            self?.shareSheetDidClose()
        }
        sheet.popoverPresentationController?.sourceItem = source ?? pill
        present(sheet, animated: true)
    }

    /// Add to Home Screen for the page on screen (`HomeScreenItem`): its title, else its site, and
    /// the site's icon from Plain's own store (its apple-touch-icon where it has one, at the largest
    /// size Plain keeps), read only once the sheet asks for it.
    private func homeScreenItem(url: URL, title: String?) -> HomeScreenItem? {
        // No tab yet (the launch's placeholder): not offered until the tab says what it is.
        let isPrivate = currentTab?.isPrivate ?? true
        let scope = currentTab.map { session.tabs.iconScope(of: $0.id) } ?? .profile(session.tabs.activeProfile)
        var icon: (@MainActor @Sendable () async -> UIImage?)?
        if let site = FaviconService.site(of: url) {
            let favicons = session.pool.favicons
            icon = { @MainActor [weak favicons] () async -> UIImage? in
                await favicons?.icon(site: site, scope: scope, pixelSize: FixedChoices.faviconStoredPixelSize)?.image
            }
        }
        return HomeScreenItem.make(url: url, title: title, isPrivate: isPrivate, icon: icon)
    }
}
#endif
