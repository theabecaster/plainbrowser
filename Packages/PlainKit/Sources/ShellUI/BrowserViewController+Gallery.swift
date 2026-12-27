#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import Observation
import PerfSignposts
import TabGalleryUI
import UIKit
import WebEngine

/// What the browser keeps for tabs besides the tab on screen: the gallery while it shows, the bar
/// swipe, swipe previews and the toast. One stored property on `BrowserViewController`.
final class TabsUIState: Observable {
    private let observation = ObservationRegistrar()
    /// The Search Tabs sheet's model while it is up: tab changes reach its results.
    weak var tabSearch: TabSearchModel?
    private var _gallery: TabGalleryViewController?
    var gallery: TabGalleryViewController? {
        get {
            observation.access(self, keyPath: \.gallery)
            return _gallery
        }
        set {
            let oldValue = _gallery
            observation.withMutation(of: self, keyPath: \.gallery) { _gallery = newValue }
            if (newValue == nil) != (oldValue == nil) { onGalleryChange?() }
        }
    }
    /// The switcher opened or closed (`BrowserViewController.reconcileStatusItems`).
    var onGalleryChange: (() -> Void)?
    /// The gallery kept ready while it is not up: a hidden child, laid out at the page's size with
    /// its cards built and their pictures decoded, so opening it shows them on the first frame
    /// (docs/research/perf-gallery-swipe.md). Dropped on a memory warning.
    var spareGallery: TabGalleryViewController?
    /// A spare gallery build is waiting for an idle moment.
    var isPrewarmScheduled = false
    /// When the spare gallery may be built (tests set it; otherwise the window's quiet moment).
    var prewarmMoment: QuietMoment?
    /// Site icons arrived this turn: the lists read their tabs once, next turn.
    var isIconReloadScheduled = false
    /// The saved tabs are in and the first frame is long gone: idle work may start.
    var isLaunchDone = false
    /// The page ↔ card transition running now, if any.
    var galleryTransition: TabGalleryTransition?
    /// The picked card's face over a page that has not drawn yet (`holdCardFace`): one, or one for
    /// each sleeping half of a split.
    var cardFaces: [CardFaceHold] = []
    var cardFace: CardFaceHold? { cardFaces.first }
    /// How long a face may stay; a test that holds its page back gives itself longer.
    var cardFaceMaxHold = FixedChoices.cardFaceMaxHold
    /// The even ground under the switcher's blur (`placeSwitcherGround`).
    var switcherGround: UIView?
    /// Bumped whenever a running transition is replaced or dropped, and at each showing, so a
    /// late completion is ignored instead of removing the gallery a newer showing uses.
    var galleryGeneration = 0
    /// Bumped by each animated change of the page's bar for the gallery, so an older change's
    /// end (hide the bar) never lands on a newer one (show it).
    var galleryChromeGeneration = 0
    var galleryTabs: GalleryTabs?
    /// Profiles another device sent open tabs of (iCloud sync), as last read off the main thread
    /// (`BrowserViewController.refreshOtherDevices`): the switcher's More shows for them.
    var otherDevicesProfiles: Set<ProfileID> = []
    /// The latest read asked for: an older one that ends later is dropped.
    var otherDevicesRead = 0
    let swipe = TabSwipe()
    /// Leaving-page snapshots in flight after a tab on screen closes (`PageCloseCovers`).
    let closeCovers = PageCloseCovers()
    /// When a start screen was last made in front of the person (media time; `+StartMaking`).
    var lastStartMaking: TimeInterval?
    /// What the relief's pictures at hand show, by private (`prepareImprints`).
    var imprintKeys: [Bool: String] = [:]
    /// The window's mode while a close has taken the tab on screen away and the next one is not
    /// there yet (`showsPrivateMode`). Set only inside a close, in one turn; nil at every other
    /// time (`endClosingMode`).
    var closingMode: Bool?
    let toast = ToastView()
    /// The center whose toast this window offers; set by `attachNotices`.
    weak var noticesCenter: NoticesCenter?
    /// Calls the app's shared toast-offer path when a blocked offer's page comes free.
    var onNoticePageFree: (() -> Void)?
    /// Bumped whenever the attached center changes so an older observation chain stops.
    var noticeWatch = 0
    /// Watches `UIScene.didActivateNotification` for this window's scene.
    var noticeSceneObserver: (any NSObjectProtocol)?
    /// Full-screen pictures of the tab on screen's two neighbours, for a bar swipe toward a tab
    /// without a web view: a 2x snapshot taken when it left the screen, else its thumbnail.
    var previews: [TabID: UIImage] = [:]
    /// Whether `previews[id]` is a full-screen snapshot (better than a thumbnail).
    var fullPreviews: Set<TabID> = []
    /// A launch or foreground archive pass is running.
    var isArchiving = false
    /// What an empty tab shows: the mark above the search field (TabGalleryUI's `EmptyTabView`).
    let start = EmptyTabView()
    /// The start screen's shortcuts as last applied, so they are rebuilt only when they change.
    var startShortcuts: [StartShortcut]?
    /// The unread count the start screen's Messages shortcut shows, as last applied.
    var startMessagesBadge = MessagesUnread.none
    /// The private start screen is on screen: drawn dark, it wants the light status bar.
    var prefersLightStatusBar = false
    /// Toasts that wait while the gallery or a sheet is up (they could not act from there); they
    /// show one after another when it closes.
    var waitingToasts = WaitingToasts<() -> Void>()
    /// The one-time hint for the tabs slot's long press.
    let tip = TabsTipPresenter()
    /// The drag-to-split tip over the strip or the sidebar (`FeatureTips`).
    let splitTip = SplitTipPresenter()
    /// The edge swipe back that closes a link-opened tab on its first page.
    let openerSwipe = OpenerEdgeSwipe()
    /// The swipe in from the sidebar's edge while it is hidden (`SidebarEdgeSwipe`).
    let sidebarSwipe = SidebarEdgeSwipe()
    /// The resting start screen of each look an empty tab has (`startPictureKey`): every empty tab
    /// of a mode and profile shows the same card (`+StartPicture`).
    var startPictures: [String: UIImage] = [:]
    /// The ones being drawn off the main thread now, by look (`startLookKey`, `drawStartPictureAside`).
    var startPictureWork: [String: Task<Void, Never>] = [:]
    /// Bumped when the live start screen redraws a look's picture, so that look's cards take it.
    var startPictureGenerations: [String: Int] = [:]
    /// Start pictures are waiting for an idle moment to be drawn again.
    var isStartPrewarmScheduled = false
    /// The page on screen takes a fresh thumbnail at that moment (its appearance changed).
    var refreshesPageThumbnail = false
    /// The start screen's size and safe area as last laid out (`startGeometryMayHaveChanged`).
    var startGeometry: [CGFloat] = []
    /// The recently closed batch the gallery's last close made: nil when it made none (a private
    /// tab, an empty tab), so its Reopen offer never brings back an older close.
    var galleryCloseBatch: UUID?

    isolated deinit {
        if let noticeSceneObserver { NotificationCenter.default.removeObserver(noticeSceneObserver) }
    }
}

// MARK: - The tab gallery

extension BrowserViewController: GalleryHost {
    var isShowingGallery: Bool { tabsUI.gallery != nil }

    /// The list the switcher would open on, nil when it has nothing to show. Reachable only with
    /// a card to show (state rules §3): another tab (an empty one too), or the page on screen.
    /// The swipe up, Show All Tabs and a Plain Team card's tab places share this one condition,
    /// and the gallery never opens empty.
    func galleryListToOpen() -> (profile: ProfileID, showsPrivate: Bool)? {
        // The window's profile's list, or with none there (and no private tabs) the latest list of
        // another profile: the switcher then says whose it is.
        let profile = session.tabs.userTabCount(private: false) == 0 && session.tabs.userTabCount(private: true) == 0
            ? session.tabs.profileWithLatestTab ?? session.tabs.activeProfile
            : session.tabs.activeProfile
        // The mode on screen: opening the switcher never changes it. A split's empty pane has the
        // other pane's mode; nil with nothing on screen.
        let screenMode: Bool? = currentTab != nil || session.tabs.panes.count > 1 ? showsPrivateMode : nil
        // A list holding only its fallback has no tab (principle 1): opened from its "no tabs"
        // screen, the switcher shows that list empty, the other side one tap away.
        guard currentRules().opensGallery else { return nil }
        // Nothing open at all: the empty list of the mode on screen.
        let showsPrivate = GalleryRules.listToOpen(
            screenTabIsPrivate: screenMode,
            regularCount: session.tabs.userTabCount(private: false, profile: profile),
            privateCount: session.tabs.userTabCount(private: true)
        ) ?? screenMode ?? false
        return (profile, showsPrivate)
    }

    /// Opens the gallery: the page zooms into its card (docs/plan.md, motion table, "Open tab
    /// gallery"). With `interactive`, a finger drives it through the returned transition
    /// (`update(progress:)`, `finish(at:)`); nil when there is no page to zoom (the gallery fades
    /// in instead) or the gallery is already up. `keepsToast`: the toast stays over it (the
    /// taught swipe up, which answers the toast's act and never opens the switcher).
    @discardableResult
    func presentGallery(source: StaticString, interactive: Bool = false, keepsToast: Bool = false) -> TabGalleryTransition? {
        guard !isShowingGallery, presentedViewController == nil else { return nil }
        // A card's zoom to or from a chat has the screen; its end decides what shows.
        guard messagesUI.zoom == nil else { return nil }
        tabsUI.closeCovers.removeAll()
        // The post viewer over Messages is the screen: no switcher from under it. Beside the
        // chat (the page area) the bar is still there, and the switcher takes the viewer's place.
        if isShowingPostViewer {
            guard messagesUI.viewer.placement == .pageArea else { return nil }
            dismissPostViewer()
        }
        guard let opening = galleryListToOpen() else { return nil }
        // It has Private | Tabs: there again if a memory warning took it.
        InkFillView.warm(now: true)
        let (profile, showsPrivate) = opening
        // Opening the tab switcher takes over from any running tab slide and its queued presses.
        tabsUI.swipe.cancel()
        // The side pane is put away with the zoom: one still opening, closing or resizing rests
        // first, and its field lets the keyboard go (`+SidePaneAway`).
        settleSidePaneForGallery()
        let tabs = galleryTabs()
        tabs.setShowingProfile(profile)
        tabs.setShowingPrivateTabs(showsPrivate)
        // Another device's tabs may have come or gone since the last read: More follows.
        refreshOtherDevices()
        Signposts.signposter.emitEvent(Signposts.galleryOpen, "\(source)")
        // `gallery.show` runs from here: getting the gallery ready (a diff of the kept one, or a
        // new one) and the page's snapshot are part of what the user waits for.
        let showInterval = Signposts.signposter.beginInterval(Signposts.galleryShow)
        // And the dead time before the page moves (`gallery.showFirstFrame`), from the same moment.
        let firstFrameInterval = Signposts.signposter.beginInterval(Signposts.galleryShowFirstFrame)
        // An empty tab is a tab (principle 7): its card is its start screen, drawn now as it shows,
        // the way a page's thumbnail is taken, and the screen zooms into it by the page's own path
        // (the container's snapshot), so the card it lands on is what moved. With the field open
        // (the search sheet, a wide top bar, a hardware keyboard) the start screen under it is the
        // editing one: the mode's resting picture is the card and what zooms into it, so the card
        // matches the screen the tab comes back to (`+StartPicture`).
        let wasEditing = isEditingAddress
        let isStart = currentTab.map { session.tabs.isEmpty($0.id) } ?? false
        if isStart, !wasEditing { startScreenPicture() }
        // The field closes at once into the switcher: the sheet and its frost leave with no
        // motion of their own, and the page (or its resting start screen) zooms as from rest.
        if wasEditing { closeFieldForSwitcher() }
        if !keepsToast { tabsUI.toast.hide(animated: false) }
        // The taught swipe up opens the switcher only to show its ground behind the page: it is
        // not the person's act, and it never takes what the switcher shows once (the archive notice).
        let isHint = "\(source)" == "hint"
        // The switcher opened before the taught swipe up's moment: it skips (its own run excepted).
        if !isHint { switcherHint.momentPassed("switcher") }
        let gallery = tabsUI.spareGallery ?? makeGallery(tabs)
        tabsUI.spareGallery = nil
        dropModeCrossfades()
        // Over the page, under the chrome (which fades as the gallery's own bar arrives) and the
        // search sheet (a new tab from the gallery opens it).
        lowerSidebarForGallery()
        // A pane with the whole width (a chat filling the window) is the screen: the switcher
        // covers it too, and leaving without a choice comes back to it as it was (owner,
        // TestFlight 2026-12-18: "press the tab switch button on the address bar then the bar is
        // gone"; under the pane the switcher was out of sight while the bar left for it).
        // Messages filling the window beside the Duo's vertical bar is the same (⇧⌘\ opens it
        // there; Tabs rests): the switcher goes over it, and back to it.
        let overWholePane = duo.layout?.sidePaneTakesOver == true
        let overMessages = isMessagesSurfaceOpen ? messagesUI.surface?.view : nil
        let cover = overMessages ?? (overWholePane ? sidePaneUI.stage : nil)
        view.insertSubview(gallery.view, aboveSubview: cover ?? pageAreaTopView)
        gallery.leavesToWhatItCovered = cover != nil
        gallery.pageTopInset = currentTab.map { session.pool.obscuredTop(for: $0) } ?? 0
        gallery.prepareToShow()
        // Tabs an archive pass moved since the switcher last said so: once, with the bar.
        if !isHint { gallery.showArchiveNotice(animated: false) }
        gallery.view.isHidden = false
        // A new showing: an earlier one's late end (a fade out) no longer applies to it.
        tabsUI.galleryGeneration += 1
        tabsUI.gallery = gallery
        // Messages under the switcher, or in the pane it puts away, is out of sight: it marks
        // nothing read meanwhile.
        updateWhichMessagesShows()
        if !isHint { notePersonAction() }
        updatePrivateShield(animated: true)
        // The gallery has its own bar: the system's vertical bar (Duo) empties rather than hides,
        // so its column keeps its width and nothing under the gallery lays out again.
        applyToolbarItems()
        updateButtons()

        // The page zooms into its card, an empty tab's start screen too (its picture, drawn above).
        // Over the side pane with the whole width, or Messages filling the window, the page is out
        // of sight: the gallery fades in.
        // A split on screen zooms whole into its one card (section 6.1): both panes, one picture.
        let splitFrame = currentTab.flatMap { splitPageFrame(for: $0.id, in: gallery) }
        // A fallback alone in its list has no card to zoom into: the gallery fades in on that
        // list's empty state.
        guard let tab = currentTab, cover == nil, tab.isPrivate == tabs.isShowingPrivateTabs,
              session.tabs.loneFallback(private: tab.isPrivate, profile: tab.isPrivate ? nil : tab.profileID) != tab.id,
              tab.isPrivate || tab.profileID == tabs.shownProfile,
              let snapshot = splitFrame.flatMap({ splitSnapshot($0, top: session.pool.obscuredTop(for: tab)) }) ?? (isStart && wasEditing
                  ? cardPicture(for: tab.id, top: session.pool.obscuredTop(for: tab))
                  : webContainer.snapshotView(afterScreenUpdates: false))
        else {
            // The taught swipe up needs the page's zoom; with none it never opens the switcher:
            // the gallery goes at once and the page stays as it was.
            if isHint {
                Signposts.signposter.endInterval(Signposts.galleryShowFirstFrame, firstFrameInterval, "hint")
                Signposts.signposter.endInterval(Signposts.galleryShow, showInterval, "hint")
                removeGallery()
                return nil
            }
            // Nothing zooms: the gallery fades in.
            Signposts.signposter.endInterval(Signposts.galleryShowFirstFrame, firstFrameInterval, "none")
            gallery.view.alpha = 0
            // cosmetic completion: ends a signpost interval only; nothing the user sees or waits on depends on it.
            Motion.animate(Motion.quick, changes: { gallery.view.alpha = 1 }) {
                Signposts.signposter.endInterval(Signposts.galleryShow, showInterval)
            }
            setChromeHiddenForGallery(true, animated: true)
            return nil
        }
        // A fresh card for the page being left.
        if !isStart { session.pool.captureThumbnail(of: tab) }
        // A split's other page is on screen too: its half of the split card shows it as it is now.
        // (Not one the side pane covers: it draws nothing, and its stored picture stands.)
        if splitFrame != nil, !sidePaneCoversSplitHalf, let other = otherShownPaneTabID, !session.tabs.isEmpty(other),
           let otherTab = session.tabs.existingTab(other) {
            session.pool.captureThumbnail(of: otherTab)
        }
        let generation = tabsUI.galleryGeneration
        let transition = TabGalleryTransition(
            tabID: tab.id, gallery: gallery, container: view, snapshot: snapshot,
            pageFrame: splitFrame ?? pageClip.convert(pageClip.bounds, to: view), contentTop: session.pool.obscuredTop(for: tab),
            from: .page, interval: showInterval, firstFrameInterval: firstFrameInterval
        ) { [weak self] end in
            self?.galleryTransitionEnded(at: end, generation: generation)
        }
        transition.onReverse = { [weak self] end, staggered in self?.galleryTransitionReversed(to: end, staggered: staggered) }
        keepSidePaneOver(transition)
        // The chrome stays above the zooming page while it fades.
        view.bringSubviewToFront(chromeGlass)
        view.bringSubviewToFront(tabsUI.toast)
        tabsUI.galleryTransition = transition
        if !interactive {
            transition.run()
            setChromeHiddenForGallery(true, animated: true)
        }
        return transition
    }

    /// A new gallery, a child of the browser with its view in the hierarchy, hidden.
    private func makeGallery(_ tabs: GalleryTabs) -> TabGalleryViewController {
        let gallery = TabGalleryViewController(dataSource: tabs)
        gallery.shortTitles = session.shortTitles
        gallery.onLastTabClosed = { [weak self] in self?.galleryLastTabClosed() }
        gallery.onPresent = { [weak self] in self?.dropModeCrossfades() }
        addChild(gallery)
        gallery.view.frame = view.bounds
        gallery.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        gallery.view.accessibilityViewIsModal = true
        gallery.view.isHidden = true
        lowerSidebarForGallery()
        view.insertSubview(gallery.view, aboveSubview: pageAreaTopView)
        gallery.didMove(toParent: self)
        return gallery
    }

    /// Builds the spare gallery once the app is idle, when the switcher has cards and none is
    /// ready: its view, its cards for the tabs on screen and their pictures (decoded off the
    /// main thread). Waits a second and for the default run loop mode, so it never lands in a
    /// scroll or a gesture.
    func scheduleGalleryPrewarm() {
        guard tabsUI.isLaunchDone, tabsUI.spareGallery == nil, !isShowingGallery, !tabsUI.isPrewarmScheduled,
              wantsSpareGallery else { return }
        tabsUI.isPrewarmScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            RunLoop.main.perform(inModes: [.default]) { [weak self] in
                MainActor.assumeIsolated { self?.onceSplashIsGone { $0.prewarmWhenQuiet() } }
            }
        }
    }

    /// Idle work that holds the main thread runs once the splash's keyboard is on its way, at the end
    /// of the dive: before it, the keyboard would come late.
    func onceSplashIsGone(waited: Bool = false, _ work: @escaping (BrowserViewController) -> Void) {
        let holds = launchUI.keyboardHolds.contains(.splash)
        guard holds || waited else { return work(self) }
        DispatchQueue.main.asyncAfter(deadline: .now() + (holds ? 0.05 : 0.25)) { [weak self] in
            guard let self else { return }
            holds ? onceSplashIsGone(waited: true, work) : work(self)
        }
    }

    /// The build holds the main thread for 50 to 57 ms (iPhone 14 Pro, Release, 2026-12-16): never
    /// under a finger (a long press on the bar lifting its menu then) or while the person types or
    /// scrolls (`QuietMoment`). Opening the switcher before then builds it then, as without a spare.
    private func prewarmWhenQuiet() {
        let window = view.window as? BrowserWindow
        let moment = tabsUI.prewarmMoment ?? QuietMoment(
            fingerIsDown: { [weak window] in window?.fingersDown ?? false },
            whenFingerLifts: { [weak window] body in
                guard let window else { return body() }
                window.whenFingersLift(body)
            }
        )
        moment.run { [weak self] in self?.prewarmGallery() }
    }

    func prewarmGallery() {
        tabsUI.isPrewarmScheduled = false
        // Its cards draw the start screen's pictures: the launch's keyboard first (`letImprintsIn`).
        guard !launchUI.imprintsWait else { return launchUI.imprintsAsked = true }
        // What the switcher's More shows for On Other Devices, read before its first open.
        refreshOtherDevices()
        // The empty tabs' cards first, so the gallery built next decodes them with the rest.
        prewarmStartPictures()
        guard tabsUI.spareGallery == nil, !isShowingGallery, presentedViewController == nil, wantsSpareGallery else { return }
        let gallery = makeGallery(galleryTabs())
        gallery.pageTopInset = currentTab.map { session.pool.obscuredTop(for: $0) } ?? 0
        gallery.prepareToShow()
        tabsUI.spareGallery = gallery
    }

    /// The switcher can open and is the gallery, not the sidebar.
    private var wantsSpareGallery: Bool {
        let rules = currentRules()
        return rules.opensGallery && !rules.state.sideTabs
    }

    /// Drops the spare gallery (a memory warning).
    func dropSpareGallery() {
        guard let spare = tabsUI.spareGallery else { return }
        tabsUI.spareGallery = nil
        spare.willMove(toParent: nil)
        spare.view.removeFromSuperview()
        spare.removeFromParent()
    }

    /// The gallery data source, made once.
    private func galleryTabs() -> GalleryTabs {
        if let tabs = tabsUI.galleryTabs { return tabs }
        let tabs = GalleryTabs(tabs: session.tabs)
        tabs.host = self
        // The switcher's Private | Tabs: the private list is private content (the lock).
        tabs.onListModeChange = { [weak self] in self?.updatePrivateShield(animated: true) }
        tabsUI.galleryTabs = tabs
        return tabs
    }

    /// The chrome while the gallery is up: it slides down a little and fades, the gallery's own
    /// bar taking its place. `progress` 0 is the page, 1 the gallery (a swipe drives it). It is gone
    /// by a third of the way, so a page held part way up never shows a faint ghost of the pill.
    func setChromeGalleryProgress(_ progress: CGFloat) {
        let t = min(max(progress, 0), 1)
        chromeGlass.isHidden = false
        chromeGlass.alpha = max(0, 1 - t * 3)
        chromeGlass.transform = CGAffineTransform(translationX: 0, y: t * Spacing.xl)
        // The top band goes with the bar it backs (the gallery has its own bar).
        duo.top.galleryFade = chromeGlass.alpha
        updateTopBandAlpha()
        placeSidePane(away: t)
        placeSwitcherGround(t)
    }

    /// A swipe's release: the run now moves the page's bar with the page, frame by frame
    /// (`TabGalleryTransition.onProgress`), so no animation of the bar's own starts here. An
    /// earlier fade's end no longer decides, and the bar is there to be moved.
    func chromeFollowsGalleryRun() {
        tabsUI.galleryChromeGeneration += 1
        chromeGlass.isHidden = false
    }

    /// - Parameter staggered: a button or a tap drives it, so the bar hands over to the gallery's
    ///   apart in time (`Motion.galleryChromeLeave` / `galleryChromeArrive`); false after a swipe,
    ///   whose finger already moved them apart, so the fade simply follows the zoom.
    func setChromeHiddenForGallery(_ hidden: Bool, animated: Bool, staggered: Bool = true) {
        tabsUI.galleryChromeGeneration += 1
        let current = tabsUI.galleryChromeGeneration
        let finish = { [weak self] in
            // A newer change took over (a zoom turned around): its own end decides.
            guard let self, current == tabsUI.galleryChromeGeneration else { return }
            // Hidden, the chrome's glass and controls leave the accessibility tree too.
            chromeGlass.isHidden = hidden && isShowingGallery
            if hidden { restSidePaneAway() }
        }
        if !hidden { chromeGlass.isHidden = false }
        guard animated else {
            setChromeGalleryProgress(hidden ? 1 : 0)
            finish()
            return
        }
        // It slides with the zoom; its opacity has a spring of its own, so it leaves before the
        // gallery's bar is readable and comes back only once that bar has gone.
        let target: CGFloat = hidden ? 1 : 0
        slideSidePane(away: target)
        Motion.animate(Motion.galleryZoom, changes: {
            self.chromeGlass.transform = CGAffineTransform(translationX: 0, y: target * Spacing.xl)
        }, completion: Motion.ensured(Motion.galleryZoomSpring, finish))
        let fade = !staggered ? Motion.galleryZoom : (hidden ? Motion.galleryChromeLeave : Motion.galleryChromeArrive)
        Motion.animate(fade) {
            self.chromeGlass.alpha = 1 - target
            // The top band goes with the bar it backs, on the same spring.
            self.duo.top.galleryFade = 1 - target
            self.updateTopBandAlpha()
        }
    }

    /// A zoom turned around mid-flight (a tap on the moving page): the page's bar turns with it,
    /// from where it shows. Left to the run's end, a zoom turned back to the page landed without
    /// its controls and the bar came in after `Motion.galleryChromeArrive`'s wait; one turned
    /// back to the switcher kept the page's bar until the end and dropped it in one frame.
    private func galleryTransitionReversed(to end: TabGalleryTransition.End, staggered: Bool) {
        // A swipe's run moves the bar with the page itself (`onProgress`), the turn included.
        if tabsUI.galleryTransition?.followsFinger != true {
            setChromeHiddenForGallery(end == .gallery, animated: true, staggered: staggered)
        }
        // The system's vertical bar (Duo) follows: the page's buttons come or go with the page.
        applyToolbarItems()
    }

    private func galleryTransitionEnded(at end: TabGalleryTransition.End, generation: Int) {
        guard generation == tabsUI.galleryGeneration else { return }
        tabsUI.galleryTransition = nil
        switch end {
        case .gallery:
            setChromeHiddenForGallery(true, animated: false)
            // Turned back to the gallery mid-way: the page's buttons leave again.
            applyToolbarItems()
            // A pass that ended during the motion.
            offerArchiveNotice()
        case .page:
            removeGallery()
        }
    }

    /// Takes the gallery off screen at once; the page under it is already the selected tab.
    private func removeGallery() {
        guard let gallery = tabsUI.gallery else { return }
        dropGalleryTransition()
        // Kept, hidden, as the next opening's gallery: its cards and decoded pictures stay.
        gallery.view.isHidden = true
        gallery.view.alpha = 1
        tabsUI.gallery = nil
        // Left without a pick while another window's change took the tab under it.
        showStoreChoiceIfCurrentLeft()
        gallery.leavesToWhatItCovered = false
        updateWhichMessagesShows()
        // What a new window size under the switcher left for now: a pane with no room lets go of
        // its article, and a sidebar with none beside the bar opens over it.
        if let layout = duo.layout {
            if sidePaneUI.isRequested, layout.sidePaneColumn == nil { sidePaneUI.controller?.paneWillHide() }
            if layout.sidebarFloats { applySidebarLayout(layout) }
        }
        if currentTab == nil { setPrivateChrome(showsPrivateMode) }
        updatePrivateShield(animated: true)
        tabsUI.spareGallery = gallery
        applyToolbarItems()
        // Usually the bar is on its way back already. A zoom into the switcher turned back to the
        // page midway (a tap on the moving page) left it leaving: it fades back in, not pops.
        setChromeHiddenForGallery(false, animated: chromeGlass.alpha < 0.5)
        cardFaceLanded()
        updateButtons()
        updatePageState()
        showPendingToast()
        tabsUI.tip.showIfPossible(in: self)
        // The browser held the keys under the switcher (or Back's zoom gave them to it): the
        // page back on screen gets them (Codex r63).
        claimKeyFocusIfFree()
    }

    /// Ends a running transition where it was heading, without running its end (the caller
    /// decides what happens next).
    private func dropGalleryTransition() {
        tabsUI.galleryGeneration += 1
        let running = tabsUI.galleryTransition
        tabsUI.galleryTransition = nil
        running?.cancel()
        tabsUI.gallery?.dropCardsTurn()
        // Ink between its two sides ends with the switcher.
        if modeFillUI.ink != nil {
            endModeFill()
            forgetModeChange()
        }
    }

    /// Fades the gallery out with no zoom (a new tab, the last tab closed).
    func dismissGalleryFading() {
        guard let gallery = tabsUI.gallery else { return }
        dropGalleryTransition()
        // With nothing on screen the chrome comes back in the mode it lands in (the private way
        // back may have gone with the last private card).
        if currentTab == nil { setPrivateChrome(showsPrivateMode) }
        setChromeHiddenForGallery(false, animated: true)
        let generation = tabsUI.galleryGeneration
        Motion.animate(Motion.quick, changes: { gallery.view.alpha = 0 }, completion: Motion.ensured(Motion.quickSpring) { [weak self, weak gallery] in
            // Only the gallery that faded, and only if nothing took it over since (it opened
            // again, another fade or zoom began): a late end never removes a newer one.
            guard let self, let gallery, tabsUI.gallery === gallery, generation == tabsUI.galleryGeneration else { return }
            removeGallery()
        })
    }

    // MARK: GalleryHost

    /// A card was tapped (or Done): its page grows out of the card. The web view goes under the
    /// gallery at once; the card's picture stands in for it while it grows, then the gallery
    /// leaves and the live page shows (motion table, "Open tab").
    func galleryOpenTab(_ id: TabID) { galleryOpenTab(id, picked: true) }

    /// `picked`: a card the user chose, which comes into view under Full Width (`showPicked`); the
    /// gallery going back to the page on screen by itself (Done, the last card of a list closed)
    /// is not a pick and leaves the side pane as it is.
    func galleryOpenTab(_ id: TabID, picked: Bool) {
        guard let gallery = tabsUI.gallery else { return }
        // The dead time before the card moves (`gallery.openTabFirstFrame`) runs from the tap.
        let firstFrameInterval = Signposts.signposter.beginInterval(Signposts.galleryOpenTabFirstFrame)
        // A page still zooming lands at once, without its end; the new zoom starts from the gallery.
        dropGalleryTransition()
        // Asked before the tab is shown, which wakes it.
        let sleeping = (session.tabs.split(of: id)?.tabs ?? [id]).filter(isAsleep)
        let tab = session.tabs.tab(id)
        // A card of the list the switcher shows: the pick that may move the window to its profile.
        if picked { showPicked(tab, pickingProfile: true) } else { show(tab, pickingProfile: true) }
        setChromeHiddenForGallery(false, animated: true)
        let generation = tabsUI.galleryGeneration
        // After `show`: the tab's web view is attached and carries the page's insets.
        let top = session.pool.obscuredTop(for: tab)
        // A split card opens into the whole split: both pages grow from it together.
        if gallery.isSplitCard(id) { view.layoutIfNeeded() }
        let splitFrame = splitPageFrame(for: id, in: gallery)
        holdCardFaces(of: sleeping) { cardPicture(for: $0, top: top, size: $1) }
        let transition = TabGalleryTransition(
            tabID: id, gallery: gallery, container: view,
            snapshot: splitFrame.map { splitCardPicture(frame: $0, top: top) } ?? cardPicture(for: id, top: top),
            pageFrame: splitFrame ?? pageClip.convert(pageClip.bounds, to: view), contentTop: top, from: .gallery,
            firstFrameInterval: firstFrameInterval
        ) { [weak self] end in
            self?.galleryTransitionEnded(at: end, generation: generation)
        }
        transition.onReverse = { [weak self] end, staggered in self?.galleryTransitionReversed(to: end, staggered: staggered) }
        keepSidePaneOver(transition)
        view.bringSubviewToFront(chromeGlass)
        view.bringSubviewToFront(tabsUI.toast)
        tabsUI.galleryTransition = transition
        transition.run()
        applyToolbarItems()
    }

    /// The page as its card shows it, sized like the page and pinned to its top: the transition's
    /// stand-in until the live page is uncovered.
    /// The thumbnail leaves out the strip a floating bar covers (`top`): it sits that far down,
    /// where the live page shows the same content. An empty tab's is its card's own picture, the
    /// resting start screen (`startPicture(for:)`), the same one its card showed.
    private func cardPicture(for id: TabID, top: CGFloat, size: CGSize? = nil) -> UIView {
        let size = size ?? webContainer.bounds.size
        let view = UIView(frame: CGRect(origin: .zero, size: size))
        // A private page with no picture is Coal, as its card is.
        if session.tabs.entry(id)?.isPrivate == true {
            view.setPrivateLook(true)
            Paper.apply(to: view, private: true)
        } else {
            view.backgroundColor = Palette.surface
        }
        view.clipsToBounds = true
        let thumbnail = session.tabs.isEmpty(id) ? startPicture(for: id) : session.pool.thumbnails.cachedThumbnail(for: id)
        if let image = thumbnail ?? tabsUI.previews[id] ?? tabsUI.gallery?.shownPicture(for: id), image.size.width > 0 {
            let imageView = UIImageView(image: image)
            // A neighbour's full-screen picture includes the strip; a thumbnail does not.
            let y = thumbnail == nil && tabsUI.previews[id] != nil ? 0 : top
            imageView.frame = CGRect(x: 0, y: y, width: size.width, height: size.width * image.size.height / image.size.width)
            view.addSubview(imageView)
            // The strip the thumbnail leaves out (under the status bar or a floating bar) takes the
            // picture's top row, stretched: the page's own color there, as the live page shows it,
            // not a paper band that cuts to the page as it lands (docs/research/switcher-open-motion.md).
            if y > 0, let cg = image.cgImage, let row = cg.cropping(to: CGRect(x: 0, y: 0, width: cg.width, height: 1)) {
                let strip = UIImageView(image: UIImage(cgImage: row))
                strip.contentMode = .scaleToFill
                strip.frame = CGRect(x: 0, y: 0, width: size.width, height: y)
                view.addSubview(strip)
            }
        } else if let face = tabsUI.gallery?.siteFace(for: id, size: size, top: top) {
            // No picture yet: the card shows its site on paper, and the page leaves it with the
            // same face, never as an empty sheet.
            view.addSubview(face)
        }
        return view
    }

    /// The split on screen's area in `view` (both panes), when `id`'s card is a split card
    /// standing for it: the zoom between the split and its card runs over this, not one pane.
    private func splitPageFrame(for id: TabID, in gallery: TabGalleryViewController) -> CGRect? {
        guard gallery.isSplitCard(id), let split = session.tabs.shownSplit, split.tabs.contains(id), panes.shown.count == 2
        else { return nil }
        let frame = panes.shown.reduce(CGRect.null) { frame, index in
            let clip = panes.slots[index].clip
            return frame.union(clip.convert(clip.bounds, to: view))
        }
        return frame.isNull || frame.isEmpty ? nil : frame
    }

    /// Both panes as they show, for the zoom into a split card. Beside the side pane the second
    /// one draws nothing: its card's picture stands in under the pane as the pane leaves.
    private func splitSnapshot(_ frame: CGRect, top: CGFloat) -> UIView? {
        if sidePaneCoversSplitHalf, let page = webContainer.snapshotView(afterScreenUpdates: false) {
            let picture = splitCardPicture(frame: frame, top: top)
            page.frame = webContainer.convert(webContainer.bounds, to: view).offsetBy(dx: -frame.minX, dy: -frame.minY)
            picture.addSubview(page)
            return picture
        }
        let host = panes.view
        return host.resizableSnapshotView(from: host.convert(frame, from: view), afterScreenUpdates: false, withCapInsets: .zero)
    }

    /// The split as its card shows it: each pane's card picture at its pane's place.
    private func splitCardPicture(frame: CGRect, top: CGFloat) -> UIView {
        let picture = UIView(frame: CGRect(origin: .zero, size: frame.size))
        picture.backgroundColor = Palette.surface
        picture.clipsToBounds = true
        for index in panes.shown {
            guard session.tabs.panes.indices.contains(index), let id = session.tabs.panes[index] else { continue }
            let clip = panes.slots[index].clip
            let place = clip.convert(clip.bounds, to: view).offsetBy(dx: -frame.minX, dy: -frame.minY)
            let half = cardPicture(for: id, top: top, size: place.size)
            half.frame = place
            picture.addSubview(half)
        }
        return picture
    }

    /// A card's × or swipe: the same close as every other surface (`closeTab`), with the
    /// switcher's own Reopen.
    func galleryCloseTab(_ id: TabID) {
        guard session.tabs.entry(id) != nil else { return }
        closeTab(session.tabs.tab(id), offer: .gallery)
    }

    func galleryCloseOthers(keeping id: TabID, confirmed: [TabID]) {
        guard session.tabs.entry(id) != nil else { return }
        closeOtherTabs(besides: session.tabs.tab(id), confirmed: confirmed, offer: .gallery, source: "card")
    }

    /// A split card's ×, swipe or Close Split: both tabs as one close, with the switcher's own
    /// Reopen.
    func galleryCloseSplit(_ id: UUID) {
        closeSplit(id, offer: .gallery)
    }

    func galleryCloseAll(private isPrivate: Bool, profile: ProfileID) {
        let closesShown = currentTab.map { $0.isPrivate == isPrivate && (isPrivate || $0.profileID == profile) } ?? false
        if closesShown {
            tabsUI.closingMode = isPrivate
            clearPage()
        }
        let before = session.tabs.lastClosedBatchID
        session.tabs.closeAll(private: isPrivate, profile: profile)
        // Empty tabs alone make no batch: then there is nothing to offer.
        tabsUI.galleryCloseBatch = session.tabs.lastClosedBatchID.flatMap { $0 != before ? $0 : nil }
        // ⌘Z and shake undo it too, from every surface (docs/state-rules.md, "Closing a tab").
        if let batch = tabsUI.galleryCloseBatch { registerUndoClose(batch) }
        guard closesShown else { return }
        if let next = session.tabs.selected {
            show(next)
        } else if let pinned = session.tabs.entries(private: isPrivate, profile: profile).first {
            // Pinned tabs stay: the first of them takes the page.
            show(session.tabs.tab(pinned.id))
        } else {
            // A window always shows a tab (principle 1), and Close All never leaves the mode
            // (owner, 2026-11-30): a private one ends the private session and stays private in
            // a fresh one (D3, D10).
            showFallbackTab(private: isPrivate, profile: profile)
        }
        endClosingMode()
    }

    func galleryNewTab(private isPrivate: Bool, profile: ProfileID) -> TabID {
        // The window's fallback of that list is the new tab; one of another list takes its place
        // and the fallback goes with no trace (`openNewTab`, principle 1 of the tab model).
        let fallback = currentTab.flatMap { session.tabs.isFallback($0.id) ? $0 : nil }
        if let current = fallback, current.isPrivate == isPrivate, isPrivate || current.profileID == profile {
            session.tabs.takeFallback(current.id)
            tabsDidChange()
            dismissGalleryFading()
            givePageItsRoom(for: .requestedTab, cause: .user)
            beginAddressEditing()
            return current.id
        }
        // Always a new tab, also beside empty ones (state rules, principle 7); a list with no tab
        // but its fallback off screen gets that one (`offscreenLoneFallback`).
        let tab: Tab
        if let lone = offscreenLoneFallback(private: isPrivate, profile: profile) {
            session.tabs.takeFallback(lone.id)
            tab = lone
        } else {
            tab = session.tabs.newTab(isPrivate: isPrivate, profile: profile)
        }
        // The gallery's New Tab is a pick in the list it shows: the window may move to its profile.
        showPicked(tab, pickingProfile: true, keysGoToField: true)
        // Straight to the search field: it rises over the fading gallery.
        dismissGalleryFading()
        openField(on: .newTab)
        if let fallback { dropEmptyTab(fallback) }
        return tab.id
    }

    /// Reopen Closed Tab from the gallery's menu (`batch` nil: the last close) or its toast (the
    /// close it was offered for). Reopened tabs are regular: the gallery shows that list.
    func galleryReopen(batch: UUID?) -> TabID? {
        var ids: [TabID] = []
        // In the switcher, a Reopen acts on the list it shows; anywhere else only the window's
        // profile's closes come back (F14). Another profile's list: the card comes back to it,
        // unseen, and the screen (a fallback too) stays as it is; opening the card is the pick
        // (owner, 2026-12-01).
        let listed = galleryListedProfile
        let elsewhere = listed.map { $0 != session.tabs.activeProfile } ?? false
        if elsewhere, let batch {
            ids = session.tabs.reopenClosed(batch, profile: listed, inBackground: true)
        } else {
            fillingFallback {
                ids = batch.map { session.tabs.reopenClosed($0, profile: listed) } ?? session.tabs.reopenLastClosed()
                if !ids.isEmpty, let selected = session.tabs.selected { showPicked(selected) }
            }
        }
        guard !ids.isEmpty else {
            Haptic.nothingThere.play()
            return nil
        }
        if galleryListedProfile.map({ $0 == session.tabs.activeProfile }) ?? true {
            tabsUI.galleryTabs?.setShowingProfile(session.tabs.activeProfile)
        }
        // A closed window's batch may hold several profiles' tabs, and tabs of a window still
        // open go back to it: the card to scroll to is one this list shows.
        let shownProfile = tabsUI.galleryTabs?.shownProfile ?? session.tabs.activeProfile
        let store = session.tabs.store
        return ids.first { id in
            store.windowID(of: id) == session.tabs.windowID
                && store.tabs[id].map { $0.isPrivate || $0.profileID == shownProfile } == true
        } ?? ids.first
    }

    var galleryLastClosedBatch: UUID? { tabsUI.galleryCloseBatch }

    /// The regular profile the switcher lists while it is up; nil otherwise (the window's).
    var galleryListedProfile: ProfileID? {
        guard isShowingGallery, let tabs = tabsUI.galleryTabs, !tabs.isShowingPrivateTabs else { return nil }
        return tabs.shownProfile
    }

    func galleryCanShowArchive(of profile: ProfileID) -> Bool {
        sheets.isReady && session.tabs.hasArchivedTabs(in: profile)
    }

    /// Done in a list with no tabs, or the empty space of another profile's list: back to where the
    /// user was, as it is.
    func galleryReturnToPage() {
        leaveGalleryWithoutChoice()
    }

    /// Every way out of the gallery that picks nothing (the empty space, Done without a card, the
    /// tabs button, Escape, Show All Tabs): back to where the user was, in the mode they were in.
    /// The tab on screen stays on screen under the gallery, an empty one too (it is a card, never
    /// dropped on the way in), so this never changes the mode.
    func leaveGalleryWithoutChoice() {
        dismissGalleryFading()
    }

    func galleryShowArchive(of profile: ProfileID) {
        showArchive(of: profile)
    }

    /// The gallery's list is empty after a close (state rules §6), first match: the tab on screen
    /// still exists → it opens; the other list has tabs → the gallery switches to it; else the
    /// search field. Never an empty gallery. A regular close's Reopen follows wherever this lands.
    private func galleryLastTabClosed() {
        guard let tabs = tabsUI.galleryTabs, let gallery = tabsUI.gallery else { return }
        let wasPrivate = tabs.isShowingPrivateTabs
        // Only the batch this close made: an empty card's close made none.
        let batch = wasPrivate ? nil : tabsUI.galleryCloseBatch
        let screenTabOpen = currentTab.map { session.tabs.entry($0.id) != nil } ?? false
        let otherCount = session.tabs.userTabCount(private: !wasPrivate)
        // The close left the list's fallback on screen (principle 1): the start screen with no
        // tabs, at rest, as the last close anywhere else (owner, 2026-12-07).
        if let current = currentTab, session.tabs.isFallback(current.id), current.isPrivate == wasPrivate {
            dismissGalleryFading()
            makeStartScreen(.lastTabClosed)
            if let batch { offerReopen(batch) }
            return
        }
        switch GalleryRules.afterLastCard(screenTabStillOpen: screenTabOpen, otherListCount: otherCount) {
        case .openScreenTab:
            if let current = currentTab {
                if !current.isPrivate { tabs.setShowingProfile(current.profileID) }
                tabs.setShowingPrivateTabs(current.isPrivate)
                gallery.reloadTabs(animated: false)
                galleryOpenTab(current.id, picked: false)
            } else {
                dismissGalleryFading()
            }
            if let batch { offerReopen(batch) }
        case .switchList:
            if wasPrivate { tabs.setShowingProfile(session.tabs.activeProfile) }
            tabs.setShowingPrivateTabs(!wasPrivate)
            gallery.turnSide()
            if let batch {
                tabs.offerReopen(batch)
                gallery.showReopenToast()
            }
        case .search:
            dismissGalleryFading()
            beginAddressEditing()
            if let batch { offerReopen(batch) }
        }
    }

    // MARK: Toasts that wait

    /// Shows a toast now, or when the gallery or a sheet closes (a toast over them could not act).
    /// - Parameter id: what it is about: a later one about the same thing takes its place.
    func showToastWhenFree(id: String? = nil, isFailure: Bool = false, _ show: @escaping () -> Void) {
        if isShowingGallery || presentedViewController != nil {
            tabsUI.waitingToasts.add(show, id: id, isFailure: isFailure)
        } else {
            show()
        }
    }

    /// The next toast that waited: when what covered the page closes, and when the one before it is
    /// gone. One whose page has gone shows nothing, so the one after it comes.
    func showPendingToast() {
        guard !isShowingGallery, presentedViewController == nil, !isUnderPresentation else { return }
        while !tabsUI.toast.isBusy, let show = tabsUI.waitingToasts.next() { show() }
        // One that stays never comes back over the search: its close asks again.
        if !sheetUI.isLaidOutOpen { tabsUI.toast.resume() }
        readFramelessHint()
    }

    /// The system's share sheet tells no presentation delegate that it is gone.
    func shareSheetDidClose() {
        guard let closing = presentedViewController?.transitionCoordinator else { return showPendingToast() }
        closing.animate(alongsideTransition: nil) { [weak self] _ in self?.showPendingToast() }
    }

    /// What `id` tells is over: its toast goes, shown or waiting.
    func removeToast(_ id: String) {
        tabsUI.waitingToasts.remove(id)
        tabsUI.toast.remove(id)
    }

    // MARK: The start screen

    /// An empty tab (or no tab) shows the start screen instead of bare paper: the mark, which a
    /// finger can spin, in the space above the search field, and a Search button while the
    /// keyboard is down. The search sheet goes clear over it, so it shows with the keyboard up too.
    func updateStartScreen() {
        let start = tabsUI.start
        // In the page's own container: it moves with a bar swipe and is in the page's snapshot
        // when the page zooms into its card.
        if start.superview !== webContainer {
            start.frame = webContainer.bounds
            start.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            start.buttonTitle = String(localized: "Search")
            start.onAction = { [weak self] in self?.beginAddressEditing() }
            start.onPaperLost = { [weak self] in self?.bringSheetNow() }
            start.onPressShortcut = { [weak self] id in
                if id == "start.privateTab" || id == "start.regularTab" { self?.modeFillUI.haptics.prepare(in: self?.view) }
            }
            webContainer.addSubview(start)
            updateStartChrome()
        }
        // The last tab's picture stands in for its page until the restored session is in.
        let showsStart = currentTab.map { session.tabs.isEmpty($0.id) } ?? (launchUI.placeholder == nil)
        let arrives = start.isHidden
        start.isHidden = !showsStart
        // A page over a new tab's start screen: its sheet waits for nothing.
        if !showsStart { bringSheetNow() }
        // Its wash under the Duo's vertical bar comes and goes with it.
        updateVerticalBarWash()
        // Back on an idle start screen with the field closed (a load stopped before it
        // committed): the mark and its company return.
        // One that sank before a page came is whole when it shows again, in this or another tab.
        if showsStart, !isEditingAddress, start.isReceded { start.setReceded(false, animated: !(arrives && start.isImprinted)) }
        if showsStart {
            applyStartShortcuts()
            // An empty private tab says what it is, on Coal; with profiles, the
            // window's is named.
            start.setPrivate(showsPrivateMode)
            updateStartScreenMessage()
            if start.offer != nil { noteDefaultAskInSight() }
        }
        updateStatusBarForStart()
        // Over a blank tab's web view, under the page-state message.
        if showsStart {
            webContainer.bringSubviewToFront(start)
            if let state = engineUI.madePageState { webContainer.bringSubviewToFront(state) }
        }
    }

    /// The start screen keeps clear of the resting bar, which the safe area knows nothing of: the
    /// top bar and its strip (the Duo's inner screen, an iPad), or the phone's bar. Only with the
    /// layout, never as the bar moves.
    func updateStartChrome() {
        let start = tabsUI.start
        if let top = duo.topGeometry {
            start.chromeInsets = UIEdgeInsets(top: top.expandedInset, left: 0, bottom: view.safeAreaInsets.bottom, right: 0)
            // The field opens from the bar: nothing of Plain's rests at the bottom, so the column
            // sits in the middle of the room the bar leaves (lead, 2026-12-22).
            start.bottomReserve = 0
        } else {
            let bottom = geometry.viewHeight > 0 ? geometry.expandedInset(pageBottom: geometry.viewHeight) : 0
            start.chromeInsets = UIEdgeInsets(top: 0, left: 0, bottom: bottom, right: 0)
            // The field and the favorites strip sit in this space above the keyboard or the bar.
            start.bottomReserve = Metrics.favoriteTile + Metrics.rowHeight * 2
        }
        startGeometryMayHaveChanged()
    }

    /// The default-browser card on a regular start screen, in place of its sentence and Search
    /// button (state rules, start screen): the later ask, with the field closed.
    func updateStartOffer(animated: Bool) {
        let start = tabsUI.start
        let shows = startShowsOffer(private: start.isPrivate, profile: session.tabs.activeProfile)
        guard shows != (start.offer != nil) else { return }
        start.setOffer(shows ? startOffer() : nil, animated: animated)
        noteDefaultAskInSight()
    }

    /// Whether a start screen in that mode and profile shows the default-browser card: a regular
    /// one whose sentence names no profile (that sentence keeps a search out of the wrong one; there
    /// the field's row alone carries the ask).
    func startShowsOffer(private isPrivate: Bool, profile: ProfileID) -> Bool {
        guard mayShowDefaultAsk, !isPrivate else { return false }
        return startScreenMessage(private: false, profile: profile) == EmptyTabView.defaultMessage
    }

    /// The default-browser card as the start screen shows it (and its resting copy draws it).
    func startOffer() -> EmptyTabView.Offer {
        EmptyTabView.Offer(
            message: DefaultBrowserPrompts.cardMessage, buttonTitle: DefaultBrowserPrompts.cardButtonTitle,
            buttonID: DefaultBrowserPrompts.cardButtonID, closeID: DefaultBrowserPrompts.cardCloseID,
            // The trip's answer needs no words here: the ask is over once Settings opened.
            action: { DefaultBrowserPrompts.openSettings(for: DefaultBrowserPrompts.beginTrip()) },
            close: {
                Signposts.signposter.emitEvent(Signposts.defaultBrowserCardClose)
                DefaultBrowserPrompts.endAsk()
            }
        )
    }

    /// Asks the system whether Plain is the default, when an answer is due (after the launch, and
    /// back from Settings after an offer's button): never on the launch path or the main thread.
    func refreshDefaultBrowserStatus() {
        Task { [weak self] in
            await DefaultBrowserPrompts.refreshStatusIfDue()
            self?.logDefaultAsk()
        }
    }

    /// The start screen while typing (state rules §3): with a query, the mark and its shortcuts
    /// recede and the sheet takes the paper behind the suggestions; cleared, they come back.
    func updateStartForTyping(query: String, showsRows: Bool = false) {
        var state = rules.state
        state.isEditing = isEditingAddress
        state.hasQuery = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        state.showsFocusRows = showsRows
        let recedes = ControlRules(state).startScreenRecedes
        let start = tabsUI.start
        // Whole under a finger, whatever the sheet's rows do (`coverStartScreen`).
        guard !start.stands, recedes != start.isReceded else { return }
        // The field closed because a page is on its way: the start screen leaves with it rather
        // than bringing the mark back for a moment. The next empty field brings it back.
        if !recedes, !isEditingAddress, let tab = currentTab,
           !session.tabs.isEmpty(tab.id) || engineUI.typedVisitTabs.contains(tab.id) { return }
        // The switcher took the field away with no motion: the start screen it zooms from is whole.
        start.setReceded(recedes, animated: recedes || !start.isImprinted || sheetUI.isLaidOutOpen)
        updateStatusBarForStart()
    }

    /// The sheet a finger let go of is back over the start screen, which steps back again.
    func coverStartScreen() {
        guard tabsUI.start.stands else { return }
        tabsUI.start.cover()
        updateStatusBarForStart()
    }

    /// The clock and battery stay light while the dark private start screen is what shows under
    /// them; once it recedes for suggestions the sheet's paper is, and the system's style returns.
    func updateStatusBarForStart() {
        // A change of mode holds the clock's color until halfway through its crossfade, then
        // fades it once (`endModeCrossfade`): it never flips over the picture of the mode left.
        guard !isChangingMode else { return }
        let start = tabsUI.start
        // Not where the system's vertical bar holds the status items (the Duo's outer screen):
        // they sit on that bar's own light strip there, not over the start screen.
        let light = !start.isHidden && start.isPrivate && !start.isReceded && !usesVerticalBar
        guard light != tabsUI.prefersLightStatusBar else { return }
        tabsUI.prefersLightStatusBar = light
        setNeedsStatusBarAppearanceUpdate()
    }

    /// The start screen's shortcuts under the mark (state rules §3): a private tab always, Reopen
    /// Closed Tab and Archived Tabs when they lead somewhere.
    func applyStartShortcuts() {
        let shortcuts = rules.startShortcuts
        guard shortcuts != tabsUI.startShortcuts else { return }
        // Import leaving (or arriving) while the start screen shows, as an import's sheet closes:
        // the row crossfades rather than jumping to its new centre.
        let importChanged = shortcuts.contains(.importData) != (tabsUI.startShortcuts?.contains(.importData) ?? false)
        tabsUI.startShortcuts = shortcuts
        tabsUI.startMessagesBadge = MessagesUnreadWatch.unread
        let items = shortcuts.map(startShortcutItem)
        if importChanged, tabsUI.start.window != nil, !tabsUI.start.isHidden {
            Motion.crossfadeMode(tabsUI.start) { [tabsUI] in tabsUI.start.setShortcuts(items) }
        } else {
            tabsUI.start.setShortcuts(items)
        }
    }

    /// One shortcut under the mark, as the start screen shows it (and its resting copy draws it).
    func startShortcutItem(_ shortcut: StartShortcut) -> EmptyTabView.Shortcut {
        switch shortcut {
        case .privateTab:
            EmptyTabView.Shortcut(id: "start.privateTab", title: String(localized: "Private Tab"), symbol: Glyph.privateBrowsing.rawValue) {
                [weak self] in self?.openNewTab(private: true)
            }
        case .regularTab:
            // An empty private tab: this turns it into a regular one, so it says where it
            // goes (UX audit item 26), with the switcher's word for the other side.
            EmptyTabView.Shortcut(
                id: "start.regularTab", title: String(localized: "Leave Private"),
                accessibilityLabel: String(localized: "Leave Private Browsing"), symbol: Glyph.leavePrivate.rawValue
            ) {
                [weak self] in self?.leavePrivate()
            }
        case .reopenClosedTab:
            // Captions as in the page menu's row ("Reopen Tab", "Archive"); the full names
            // stay for VoiceOver.
            EmptyTabView.Shortcut(
                id: "start.reopenClosedTab", title: String(localized: "Reopen Tab"),
                accessibilityLabel: String(localized: "Reopen Closed Tab"), symbol: "arrow.uturn.backward"
            ) {
                [weak self] in self?.reopenLastClosed(source: "start")
            }
        case .archivedTabs:
            EmptyTabView.Shortcut(
                id: "start.archivedTabs", title: String(localized: "Archive"),
                accessibilityLabel: String(localized: "Archived Tabs"), symbol: "archivebox"
            ) {
                [weak self] in self?.showArchive()
            }
        case .messages:
            // Messages beside Private Tab (owner, 2026-12-07), with the unread count as an app
            // icon's badge; signed out it opens the Passport.
            EmptyTabView.Shortcut(
                id: StartShortcutIDs.messages, title: String(localized: "Messages"), symbol: Glyph.messages.rawValue,
                badge: MessagesUnreadWatch.unread.badge, accessibilityValue: MessagesUnreadWatch.unread.spoken
            ) {
                [weak self] in self?.messagesEntryTapped(source: "start", cause: .user)
            }
        case .importData:
            EmptyTabView.Shortcut(
                id: "start.import", title: String(localized: "Import"),
                accessibilityLabel: String(localized: "Import from Another Browser"), symbol: "square.and.arrow.down"
            ) {
                [weak self] in self?.showImport(source: "start")
            }
        }
    }

    /// The gallery goes over the page area: a drawer open over the bar (portrait) closes and goes
    /// back under the chrome first, so it is never left over the cards.
    func lowerSidebarForGallery() {
        guard duo.isSidebarOverChrome else { return }
        duo.sidebarRequest = .rail
        duo.lastShownSidebar = .rail
        UIView.performWithoutAnimation {
            self.updateDuoLayout()
            self.view.layoutIfNeeded()
        }
        raiseSidebarOverChrome(false)
    }

    /// Site icons arrived (often several at once, as restored pages finish): the sidebar, the
    /// strip and the gallery read their tabs again once, on the next turn. Rows whose icon did
    /// not change are left alone (their item is equal).
    func siteIconsDidChange() {
        guard !tabsUI.isIconReloadScheduled else { return }
        tabsUI.isIconReloadScheduled = true
        Task { [weak self] in
            guard let self else { return }
            tabsUI.isIconReloadScheduled = false
            tabsUI.gallery?.reloadTabs(animated: false)
            reloadTabLists()
        }
    }

    /// The tabs changed outside the gallery (a title, a thumbnail, the archive): it shows them.
    func tabsDidChange() {
        // An empty pane takes its neighbour's mode, which may have just closed.
        if currentTab == nil { setPrivateChrome(showsPrivateMode) }
        // The rules first: the sidebar's New Tab reads them.
        updateButtons()
        scheduleGalleryPrewarm()
        // A tab closed (Reopen Tab), a profile renamed: the empty tabs' cards follow at idle.
        scheduleStartLookRefresh()
        updatePageTabCount()
        tabsUI.gallery?.reloadTabs(animated: false)
        // The field's open-tab words and Search Tabs follow: a tab closed, moved or renamed.
        openTabsChanged()
        // Another window's archive pass moved tabs of the list shown here.
        offerArchiveNotice()
        reloadTabLists()
        // A tab closed or archived elsewhere may have left the other pane, or ended a split.
        settlePanesWithStore()
        updateStartScreen()
    }

    var galleryCanOpenInOtherPane: Bool { canSplit }

    /// The gallery's Open in Other Pane: the gallery fades and the tab shows beside the page.
    func galleryOpenInOtherPane(_ id: TabID) {
        dismissGalleryFading()
        openInOtherPaneFromMenu(id, cause: .user)
    }
}
#endif
