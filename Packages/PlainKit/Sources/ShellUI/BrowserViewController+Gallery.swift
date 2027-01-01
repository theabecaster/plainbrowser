#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import Observation
import PerfSignposts
import TabGalleryUI
import UIKit
import WebEngine

final class TabsUIState: Observable {
    private let observation = ObservationRegistrar()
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
    var onGalleryChange: (() -> Void)?
    /// The gallery kept ready while it is not up: a hidden child with its cards built and their pictures decoded,
    /// so opening it shows them on the first frame. Dropped on a memory warning.
    var spareGallery: TabGalleryViewController?
    var isPrewarmScheduled = false
    /// Tests set it; otherwise the window's quiet moment.
    var prewarmMoment: QuietMoment?
    var isIconReloadScheduled = false
    /// The saved tabs are in and the first frame is long gone: idle work may start.
    var isLaunchDone = false
    var galleryTransition: TabGalleryTransition?
    /// One, or one for each sleeping half of a split (`holdCardFaces`).
    var cardFaces: [CardFaceHold] = []
    var cardFace: CardFaceHold? { cardFaces.first }
    /// Tests that hold a page back give themselves longer.
    var cardFaceMaxHold = FixedChoices.cardFaceMaxHold
    var switcherGround: UIView?
    /// Bumped whenever a transition is replaced or dropped, and at each showing, so a late completion never
    /// removes the gallery a newer showing uses.
    var galleryGeneration = 0
    /// So an older change's end (hide the bar) never lands on a newer one (show it).
    var galleryChromeGeneration = 0
    var galleryTabs: GalleryTabs?
    /// Profiles another device sent open tabs of (iCloud sync): the switcher's More shows for them.
    var otherDevicesProfiles: Set<ProfileID> = []
    /// An older read that ends later is dropped.
    var otherDevicesRead = 0
    let swipe = TabSwipe()
    let closeCovers = PageCloseCovers()
    /// Media time.
    var lastStartMaking: TimeInterval?
    var imprintKeys: [Bool: String] = [:]
    /// The window's mode while a close has taken the tab away and the next one is not there yet. Set only inside a
    /// close, in one turn.
    var closingMode: Bool?
    let toast = ToastView()
    weak var noticesCenter: NoticesCenter?
    var onNoticePageFree: (() -> Void)?
    /// Bumped whenever the attached center changes so an older observation chain stops.
    var noticeWatch = 0
    var noticeSceneObserver: (any NSObjectProtocol)?
    /// The neighbours' full-screen pictures, for a bar swipe toward a tab without a web view: a 2x snapshot taken
    /// when it left the screen, else its thumbnail.
    var previews: [TabID: UIImage] = [:]
    /// Whether `previews[id]` is a full-screen snapshot (better than a thumbnail).
    var fullPreviews: Set<TabID> = []
    var isArchiving = false
    let start = EmptyTabView()
    var startShortcuts: [StartShortcut]?
    var startMessagesBadge = MessagesUnread.none
    /// The private start screen is on screen: drawn dark, it wants the light status bar.
    var prefersLightStatusBar = false
    /// Toasts that wait while the gallery or a sheet is up: they could not act from there.
    var waitingToasts = WaitingToasts<() -> Void>()
    let tip = TabsTipPresenter()
    let splitTip = SplitTipPresenter()
    let openerSwipe = OpenerEdgeSwipe()
    let sidebarSwipe = SidebarEdgeSwipe()
    /// By look (`startPictureKey`): every empty tab of a mode and profile shows the same card.
    var startPictures: [String: UIImage] = [:]
    var startPictureWork: [String: Task<Void, Never>] = [:]
    var startPictureGenerations: [String: Int] = [:]
    var isStartPrewarmScheduled = false
    var refreshesPageThumbnail = false
    var startGeometry: [CGFloat] = []
    /// Nil when the gallery's last close made no batch (a private tab, an empty tab), so its Reopen offer never
    /// brings back an older close.
    var galleryCloseBatch: UUID?

    isolated deinit {
        if let noticeSceneObserver { NotificationCenter.default.removeObserver(noticeSceneObserver) }
    }
}

// MARK: - The tab gallery

extension BrowserViewController: GalleryHost {
    var isShowingGallery: Bool { tabsUI.gallery != nil }

    /// The list the switcher would open on, nil when it has nothing to show: the gallery never opens empty.
    func galleryListToOpen() -> (profile: ProfileID, showsPrivate: Bool)? {
        // With no tabs in the window's profile (and no private ones), the latest list of another profile.
        let profile = session.tabs.userTabCount(private: false) == 0 && session.tabs.userTabCount(private: true) == 0
            ? session.tabs.profileWithLatestTab ?? session.tabs.activeProfile
            : session.tabs.activeProfile
        // Opening the switcher never changes the mode. A split's empty pane has the other pane's.
        let screenMode: Bool? = currentTab != nil || session.tabs.panes.count > 1 ? showsPrivateMode : nil
        guard currentRules().opensGallery else { return nil }
        let showsPrivate = GalleryRules.listToOpen(
            screenTabIsPrivate: screenMode,
            regularCount: session.tabs.userTabCount(private: false, profile: profile),
            privateCount: session.tabs.userTabCount(private: true)
        ) ?? screenMode ?? false
        return (profile, showsPrivate)
    }

    /// With `interactive`, a finger drives the zoom through the returned transition; nil when there is no page to
    /// zoom (the gallery fades in instead) or the gallery is already up. `keepsToast`: for the taught swipe up,
    /// which never opens the switcher.
    @discardableResult
    func presentGallery(source: StaticString, interactive: Bool = false, keepsToast: Bool = false) -> TabGalleryTransition? {
        guard !isShowingGallery, presentedViewController == nil else { return nil }
        // A card's zoom to or from a chat has the screen.
        guard messagesUI.zoom == nil else { return nil }
        tabsUI.closeCovers.removeAll()
        // Over Messages the post viewer is the screen: no switcher from under it.
        if isShowingPostViewer {
            guard messagesUI.viewer.placement == .pageArea else { return nil }
            dismissPostViewer()
        }
        guard let opening = galleryListToOpen() else { return nil }
        // It may be gone after a memory warning.
        InkFillView.warm(now: true)
        let (profile, showsPrivate) = opening
        tabsUI.swipe.cancel()
        // A pane still opening, closing or resizing rests first.
        settleSidePaneForGallery()
        let tabs = galleryTabs()
        tabs.setShowingProfile(profile)
        tabs.setShowingPrivateTabs(showsPrivate)
        refreshOtherDevices()
        Signposts.signposter.emitEvent(Signposts.galleryOpen, "\(source)")
        // Getting the gallery ready and the page's snapshot are part of what the user waits for.
        let showInterval = Signposts.signposter.beginInterval(Signposts.galleryShow)
        let firstFrameInterval = Signposts.signposter.beginInterval(Signposts.galleryShowFirstFrame)
        // An empty tab's card is its start screen as it shows now. With the field open the start screen is the
        // editing one: the mode's resting picture is the card, so it matches the screen the tab comes back to.
        let wasEditing = isEditingAddress
        let isStart = currentTab.map { session.tabs.isEmpty($0.id) } ?? false
        if isStart, !wasEditing { startScreenPicture() }
        if wasEditing { closeFieldForSwitcher() }
        if !keepsToast { tabsUI.toast.hide(animated: false) }
        // The taught swipe up is not the person's act: it never takes what the switcher shows once.
        let isHint = "\(source)" == "hint"
        if !isHint { switcherHint.momentPassed("switcher") }
        let gallery = tabsUI.spareGallery ?? makeGallery(tabs)
        tabsUI.spareGallery = nil
        dropModeCrossfades()
        lowerSidebarForGallery()
        // A side pane with the whole width, or Messages filling the window beside the Duo's vertical bar, is the
        // screen: the switcher covers it too, and leaving without a choice comes back to it.
        let overWholePane = duo.layout?.sidePaneTakesOver == true
        let overMessages = isMessagesSurfaceOpen ? messagesUI.surface?.view : nil
        let cover = overMessages ?? (overWholePane ? sidePaneUI.stage : nil)
        view.insertSubview(gallery.view, aboveSubview: cover ?? pageAreaTopView)
        gallery.leavesToWhatItCovered = cover != nil
        gallery.pageTopInset = currentTab.map { session.pool.obscuredTop(for: $0) } ?? 0
        gallery.prepareToShow()
        if !isHint { gallery.showArchiveNotice(animated: false) }
        gallery.view.isHidden = false
        tabsUI.galleryGeneration += 1
        tabsUI.gallery = gallery
        // Messages out of sight marks nothing read.
        updateWhichMessagesShows()
        if !isHint { notePersonAction() }
        updatePrivateShield(animated: true)
        // The system's vertical bar (Duo) empties rather than hides, so nothing under the gallery lays out again.
        applyToolbarItems()
        updateButtons()

        // Where a pane covers the page, there is nothing to zoom: the gallery fades in.
        let splitFrame = currentTab.flatMap { splitPageFrame(for: $0.id, in: gallery) }
        // Nor for a fallback alone in its list, which has no card.
        guard let tab = currentTab, cover == nil, tab.isPrivate == tabs.isShowingPrivateTabs,
              session.tabs.loneFallback(private: tab.isPrivate, profile: tab.isPrivate ? nil : tab.profileID) != tab.id,
              tab.isPrivate || tab.profileID == tabs.shownProfile,
              let snapshot = splitFrame.flatMap({ splitSnapshot($0, top: session.pool.obscuredTop(for: tab)) }) ?? (isStart && wasEditing
                  ? cardPicture(for: tab.id, top: session.pool.obscuredTop(for: tab))
                  : webContainer.snapshotView(afterScreenUpdates: false))
        else {
            // The taught swipe up needs the page's zoom: with none the gallery goes at once.
            if isHint {
                Signposts.signposter.endInterval(Signposts.galleryShowFirstFrame, firstFrameInterval, "hint")
                Signposts.signposter.endInterval(Signposts.galleryShow, showInterval, "hint")
                removeGallery()
                return nil
            }
            Signposts.signposter.endInterval(Signposts.galleryShowFirstFrame, firstFrameInterval, "none")
            gallery.view.alpha = 0
            // cosmetic completion: ends a signpost interval only; nothing waits on it.
            Motion.animate(Motion.quick, changes: { gallery.view.alpha = 1 }) {
                Signposts.signposter.endInterval(Signposts.galleryShow, showInterval)
            }
            setChromeHiddenForGallery(true, animated: true)
            return nil
        }
        if !isStart { session.pool.captureThumbnail(of: tab) }
        // A split's other page is on screen too. Not one the side pane covers: it draws nothing.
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
        view.bringSubviewToFront(chromeGlass)
        view.bringSubviewToFront(tabsUI.toast)
        tabsUI.galleryTransition = transition
        if !interactive {
            transition.run()
            setChromeHiddenForGallery(true, animated: true)
        }
        return transition
    }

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

    /// Builds the spare gallery once the app is idle. Waits a second and for the default run loop mode, so it
    /// never lands in a scroll or a gesture.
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

    /// Work that holds the main thread would make the splash's keyboard come late.
    func onceSplashIsGone(waited: Bool = false, _ work: @escaping (BrowserViewController) -> Void) {
        let holds = launchUI.keyboardHolds.contains(.splash)
        guard holds || waited else { return work(self) }
        DispatchQueue.main.asyncAfter(deadline: .now() + (holds ? 0.05 : 0.25)) { [weak self] in
            guard let self else { return }
            holds ? onceSplashIsGone(waited: true, work) : work(self)
        }
    }

    /// The build holds the main thread for about 50 ms: never under a finger or while the person types or scrolls.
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
        guard !launchUI.imprintsWait else { return launchUI.imprintsAsked = true }
        refreshOtherDevices()
        // First, so the gallery built next decodes them with the rest.
        prewarmStartPictures()
        guard tabsUI.spareGallery == nil, !isShowingGallery, presentedViewController == nil, wantsSpareGallery else { return }
        let gallery = makeGallery(galleryTabs())
        gallery.pageTopInset = currentTab.map { session.pool.obscuredTop(for: $0) } ?? 0
        gallery.prepareToShow()
        tabsUI.spareGallery = gallery
    }

    private var wantsSpareGallery: Bool {
        let rules = currentRules()
        return rules.opensGallery && !rules.state.sideTabs
    }

    /// For a memory warning.
    func dropSpareGallery() {
        guard let spare = tabsUI.spareGallery else { return }
        tabsUI.spareGallery = nil
        spare.willMove(toParent: nil)
        spare.view.removeFromSuperview()
        spare.removeFromParent()
    }

    private func galleryTabs() -> GalleryTabs {
        if let tabs = tabsUI.galleryTabs { return tabs }
        let tabs = GalleryTabs(tabs: session.tabs)
        tabs.host = self
        // The private list is private content (the lock).
        tabs.onListModeChange = { [weak self] in self?.updatePrivateShield(animated: true) }
        tabsUI.galleryTabs = tabs
        return tabs
    }

    /// `progress` 0 is the page, 1 the gallery. The chrome is gone by a third of the way, so a page held part way
    /// up never shows a faint ghost of the pill.
    func setChromeGalleryProgress(_ progress: CGFloat) {
        let t = min(max(progress, 0), 1)
        chromeGlass.isHidden = false
        chromeGlass.alpha = max(0, 1 - t * 3)
        chromeGlass.transform = CGAffineTransform(translationX: 0, y: t * Spacing.xl)
        duo.top.galleryFade = chromeGlass.alpha
        updateTopBandAlpha()
        placeSidePane(away: t)
        placeSwitcherGround(t)
    }

    /// After a swipe's release the run moves the page's bar with the page, frame by frame: no animation of the
    /// bar's own starts, and an earlier fade's end does not decide.
    func chromeFollowsGalleryRun() {
        tabsUI.galleryChromeGeneration += 1
        chromeGlass.isHidden = false
    }

    /// - Parameter staggered: the bar and the gallery's hand over apart in time; false after a swipe, whose finger
    ///   already moved them apart.
    func setChromeHiddenForGallery(_ hidden: Bool, animated: Bool, staggered: Bool = true) {
        tabsUI.galleryChromeGeneration += 1
        let current = tabsUI.galleryChromeGeneration
        let finish = { [weak self] in
            // A newer change took over: its own end decides.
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
        // Its opacity has a spring of its own, so it leaves before the gallery's bar is readable and comes back
        // only once that bar has gone.
        let target: CGFloat = hidden ? 1 : 0
        slideSidePane(away: target)
        Motion.animate(Motion.galleryZoom, changes: {
            self.chromeGlass.transform = CGAffineTransform(translationX: 0, y: target * Spacing.xl)
        }, completion: Motion.ensured(Motion.galleryZoomSpring, finish))
        let fade = !staggered ? Motion.galleryZoom : (hidden ? Motion.galleryChromeLeave : Motion.galleryChromeArrive)
        Motion.animate(fade) {
            self.chromeGlass.alpha = 1 - target
            self.duo.top.galleryFade = 1 - target
            self.updateTopBandAlpha()
        }
    }

    /// A zoom turned around mid-flight: the page's bar turns with it, from where it shows.
    private func galleryTransitionReversed(to end: TabGalleryTransition.End, staggered: Bool) {
        // A swipe's run moves the bar itself (`onProgress`).
        if tabsUI.galleryTransition?.followsFinger != true {
            setChromeHiddenForGallery(end == .gallery, animated: true, staggered: staggered)
        }
        applyToolbarItems()
    }

    private func galleryTransitionEnded(at end: TabGalleryTransition.End, generation: Int) {
        guard generation == tabsUI.galleryGeneration else { return }
        tabsUI.galleryTransition = nil
        switch end {
        case .gallery:
            setChromeHiddenForGallery(true, animated: false)
            applyToolbarItems()
            offerArchiveNotice()
        case .page:
            removeGallery()
        }
    }

    /// At once; the page under it is already the selected tab.
    private func removeGallery() {
        guard let gallery = tabsUI.gallery else { return }
        dropGalleryTransition()
        // Kept, hidden, as the next opening's gallery.
        gallery.view.isHidden = true
        gallery.view.alpha = 1
        tabsUI.gallery = nil
        // Left without a pick while another window's change took the tab under it.
        showStoreChoiceIfCurrentLeft()
        gallery.leavesToWhatItCovered = false
        updateWhichMessagesShows()
        // What a new window size under the switcher left for now.
        if let layout = duo.layout {
            if sidePaneUI.isRequested, layout.sidePaneColumn == nil { sidePaneUI.controller?.paneWillHide() }
            if layout.sidebarFloats { applySidebarLayout(layout) }
        }
        if currentTab == nil { setPrivateChrome(showsPrivateMode) }
        updatePrivateShield(animated: true)
        tabsUI.spareGallery = gallery
        applyToolbarItems()
        // After a zoom turned back midway the bar may still be leaving: it fades back in, not pops.
        setChromeHiddenForGallery(false, animated: chromeGlass.alpha < 0.5)
        cardFaceLanded()
        updateButtons()
        updatePageState()
        showPendingToast()
        tabsUI.tip.showIfPossible(in: self)
        claimKeyFocusIfFree()
    }

    /// Without running its end: the caller decides what happens next.
    private func dropGalleryTransition() {
        tabsUI.galleryGeneration += 1
        let running = tabsUI.galleryTransition
        tabsUI.galleryTransition = nil
        running?.cancel()
        tabsUI.gallery?.dropCardsTurn()
        if modeFillUI.ink != nil {
            endModeFill()
            forgetModeChange()
        }
    }

    func dismissGalleryFading() {
        guard let gallery = tabsUI.gallery else { return }
        dropGalleryTransition()
        if currentTab == nil { setPrivateChrome(showsPrivateMode) }
        setChromeHiddenForGallery(false, animated: true)
        let generation = tabsUI.galleryGeneration
        Motion.animate(Motion.quick, changes: { gallery.view.alpha = 0 }, completion: Motion.ensured(Motion.quickSpring) { [weak self, weak gallery] in
            // A late end never removes a newer gallery.
            guard let self, let gallery, tabsUI.gallery === gallery, generation == tabsUI.galleryGeneration else { return }
            removeGallery()
        })
    }

    // MARK: GalleryHost

    func galleryOpenTab(_ id: TabID) { galleryOpenTab(id, picked: true) }

    /// The web view goes under the gallery at once; the card's picture stands in for it while it grows.
    /// `picked`: a card the user chose (`showPicked`). The gallery going back to the page by itself is not a pick
    /// and leaves the side pane as it is.
    func galleryOpenTab(_ id: TabID, picked: Bool) {
        guard let gallery = tabsUI.gallery else { return }
        let firstFrameInterval = Signposts.signposter.beginInterval(Signposts.galleryOpenTabFirstFrame)
        dropGalleryTransition()
        // Asked before the tab is shown, which wakes it.
        let sleeping = (session.tabs.split(of: id)?.tabs ?? [id]).filter(isAsleep)
        let tab = session.tabs.tab(id)
        // Only a pick may move the window to the card's profile.
        if picked { showPicked(tab, pickingProfile: true) } else { show(tab, pickingProfile: true) }
        setChromeHiddenForGallery(false, animated: true)
        let generation = tabsUI.galleryGeneration
        // After `show`: the tab's web view is attached and carries the page's insets.
        let top = session.pool.obscuredTop(for: tab)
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

    /// The transition's stand-in until the live page is uncovered, pinned to the page's top. The thumbnail leaves
    /// out the strip a floating bar covers (`top`), so it sits that far down.
    private func cardPicture(for id: TabID, top: CGFloat, size: CGSize? = nil) -> UIView {
        let size = size ?? webContainer.bounds.size
        let view = UIView(frame: CGRect(origin: .zero, size: size))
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
            // The strip takes the picture's top row, stretched: the page's own color, not a paper band that cuts to
            // the page as it lands.
            if y > 0, let cg = image.cgImage, let row = cg.cropping(to: CGRect(x: 0, y: 0, width: cg.width, height: 1)) {
                let strip = UIImageView(image: UIImage(cgImage: row))
                strip.contentMode = .scaleToFill
                strip.frame = CGRect(x: 0, y: 0, width: size.width, height: y)
                view.addSubview(strip)
            }
        } else if let face = tabsUI.gallery?.siteFace(for: id, size: size, top: top) {
            view.addSubview(face)
        }
        return view
    }

    /// Both panes' area, when `id`'s card stands for the split on screen.
    private func splitPageFrame(for id: TabID, in gallery: TabGalleryViewController) -> CGRect? {
        guard gallery.isSplitCard(id), let split = session.tabs.shownSplit, split.tabs.contains(id), panes.shown.count == 2
        else { return nil }
        let frame = panes.shown.reduce(CGRect.null) { frame, index in
            let clip = panes.slots[index].clip
            return frame.union(clip.convert(clip.bounds, to: view))
        }
        return frame.isNull || frame.isEmpty ? nil : frame
    }

    /// Beside the side pane the second one draws nothing: its card's picture stands in.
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

    func galleryCloseTab(_ id: TabID) {
        guard session.tabs.entry(id) != nil else { return }
        closeTab(session.tabs.tab(id), offer: .gallery)
    }

    func galleryCloseOthers(keeping id: TabID, confirmed: [TabID]) {
        guard session.tabs.entry(id) != nil else { return }
        closeOtherTabs(besides: session.tabs.tab(id), confirmed: confirmed, offer: .gallery, source: "card")
    }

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
        // Empty tabs alone make no batch.
        tabsUI.galleryCloseBatch = session.tabs.lastClosedBatchID.flatMap { $0 != before ? $0 : nil }
        if let batch = tabsUI.galleryCloseBatch { registerUndoClose(batch) }
        guard closesShown else { return }
        if let next = session.tabs.selected {
            show(next)
        } else if let pinned = session.tabs.entries(private: isPrivate, profile: profile).first {
            // Pinned tabs stay.
            show(session.tabs.tab(pinned.id))
        } else {
            // Close All never leaves the mode: a private one ends the private session and stays private in a
            // fresh one.
            showFallbackTab(private: isPrivate, profile: profile)
        }
        endClosingMode()
    }

    func galleryNewTab(private isPrivate: Bool, profile: ProfileID) -> TabID {
        let fallback = currentTab.flatMap { session.tabs.isFallback($0.id) ? $0 : nil }
        if let current = fallback, current.isPrivate == isPrivate, isPrivate || current.profileID == profile {
            session.tabs.takeFallback(current.id)
            tabsDidChange()
            dismissGalleryFading()
            givePageItsRoom(for: .requestedTab, cause: .user)
            beginAddressEditing()
            return current.id
        }
        // Always a new tab, also beside empty ones; only a list's lone fallback is used instead.
        let tab: Tab
        if let lone = offscreenLoneFallback(private: isPrivate, profile: profile) {
            session.tabs.takeFallback(lone.id)
            tab = lone
        } else {
            tab = session.tabs.newTab(isPrivate: isPrivate, profile: profile)
        }
        // A pick in the list the gallery shows: the window may move to its profile.
        showPicked(tab, pickingProfile: true, keysGoToField: true)
        dismissGalleryFading()
        openField(on: .newTab)
        if let fallback { dropEmptyTab(fallback) }
        return tab.id
    }

    /// `batch` nil: the last close. Reopened tabs are regular: the gallery shows that list.
    func galleryReopen(batch: UUID?) -> TabID? {
        var ids: [TabID] = []
        // In the switcher a Reopen acts on the list it shows: another profile's card comes back there, and the
        // screen stays as it is. Anywhere else only the window's profile's closes come back.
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
        // A closed window's batch may hold several profiles' tabs: the card to scroll to is one this list shows.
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

    func galleryReturnToPage() {
        leaveGalleryWithoutChoice()
    }

    /// Every way out of the gallery that picks nothing. The tab on screen stays on screen under the gallery, an
    /// empty one too, so this never changes the mode.
    func leaveGalleryWithoutChoice() {
        dismissGalleryFading()
    }

    func galleryShowArchive(of profile: ProfileID) {
        showArchive(of: profile)
    }

    /// The gallery's list is empty after a close, first match: the tab on screen still exists → it opens; the
    /// other list has tabs → the gallery switches to it; else the search field.
    private func galleryLastTabClosed() {
        guard let tabs = tabsUI.galleryTabs, let gallery = tabsUI.gallery else { return }
        let wasPrivate = tabs.isShowingPrivateTabs
        let batch = wasPrivate ? nil : tabsUI.galleryCloseBatch
        let screenTabOpen = currentTab.map { session.tabs.entry($0.id) != nil } ?? false
        let otherCount = session.tabs.userTabCount(private: !wasPrivate)
        // The close left the list's fallback on screen: the start screen, at rest.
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

    /// Now, or when the gallery or a sheet closes: a toast over them could not act.
    /// - Parameter id: what it is about: a later one about the same thing takes its place.
    func showToastWhenFree(id: String? = nil, isFailure: Bool = false, _ show: @escaping () -> Void) {
        if isShowingGallery || presentedViewController != nil {
            tabsUI.waitingToasts.add(show, id: id, isFailure: isFailure)
        } else {
            show()
        }
    }

    /// One whose page has gone shows nothing, so the one after it comes.
    func showPendingToast() {
        guard !isShowingGallery, presentedViewController == nil, !isUnderPresentation else { return }
        while !tabsUI.toast.isBusy, let show = tabsUI.waitingToasts.next() { show() }
        // Never over the search: its close asks again.
        if !sheetUI.isLaidOutOpen { tabsUI.toast.resume() }
        readFramelessHint()
    }

    /// The system's share sheet tells no presentation delegate that it is gone.
    func shareSheetDidClose() {
        guard let closing = presentedViewController?.transitionCoordinator else { return showPendingToast() }
        closing.animate(alongsideTransition: nil) { [weak self] _ in self?.showPendingToast() }
    }

    func removeToast(_ id: String) {
        tabsUI.waitingToasts.remove(id)
        tabsUI.toast.remove(id)
    }

    // MARK: The start screen

    /// The search sheet goes clear over the start screen, so it shows with the keyboard up too.
    func updateStartScreen() {
        let start = tabsUI.start
        // In the page's own container: it moves with a bar swipe and is in the page's snapshot.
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
        if !showsStart { bringSheetNow() }
        updateVerticalBarWash()
        // Back on an idle start screen with the field closed (a load stopped before it committed): the mark
        // returns.
        if showsStart, !isEditingAddress, start.isReceded { start.setReceded(false, animated: !(arrives && start.isImprinted)) }
        if showsStart {
            applyStartShortcuts()
            start.setPrivate(showsPrivateMode)
            updateStartScreenMessage()
            if start.offer != nil { noteDefaultAskInSight() }
        }
        updateStatusBarForStart()
        if showsStart {
            webContainer.bringSubviewToFront(start)
            if let state = engineUI.madePageState { webContainer.bringSubviewToFront(state) }
        }
    }

    /// The safe area knows nothing of the resting bar. Only with the layout, never as the bar moves.
    func updateStartChrome() {
        let start = tabsUI.start
        if let top = duo.topGeometry {
            start.chromeInsets = UIEdgeInsets(top: top.expandedInset, left: 0, bottom: view.safeAreaInsets.bottom, right: 0)
            start.bottomReserve = 0
        } else {
            let bottom = geometry.viewHeight > 0 ? geometry.expandedInset(pageBottom: geometry.viewHeight) : 0
            start.chromeInsets = UIEdgeInsets(top: 0, left: 0, bottom: bottom, right: 0)
            start.bottomReserve = Metrics.favoriteTile + Metrics.rowHeight * 2
        }
        startGeometryMayHaveChanged()
    }

    /// The later default-browser ask, in place of the start screen's sentence and Search button.
    func updateStartOffer(animated: Bool) {
        let start = tabsUI.start
        let shows = startShowsOffer(private: start.isPrivate, profile: session.tabs.activeProfile)
        guard shows != (start.offer != nil) else { return }
        start.setOffer(shows ? startOffer() : nil, animated: animated)
        noteDefaultAskInSight()
    }

    /// Not where the start screen's sentence names a profile: that sentence keeps a search out of the wrong one.
    func startShowsOffer(private isPrivate: Bool, profile: ProfileID) -> Bool {
        guard mayShowDefaultAsk, !isPrivate else { return false }
        return startScreenMessage(private: false, profile: profile) == EmptyTabView.defaultMessage
    }

    func startOffer() -> EmptyTabView.Offer {
        EmptyTabView.Offer(
            message: DefaultBrowserPrompts.cardMessage, buttonTitle: DefaultBrowserPrompts.cardButtonTitle,
            buttonID: DefaultBrowserPrompts.cardButtonID, closeID: DefaultBrowserPrompts.cardCloseID,
            // The ask is over once Settings opened, whatever the answer.
            action: { DefaultBrowserPrompts.openSettings(for: DefaultBrowserPrompts.beginTrip()) },
            close: {
                Signposts.signposter.emitEvent(Signposts.defaultBrowserCardClose)
                DefaultBrowserPrompts.endAsk()
            }
        )
    }

    /// Never on the launch path or the main thread.
    func refreshDefaultBrowserStatus() {
        Task { [weak self] in
            await DefaultBrowserPrompts.refreshStatusIfDue()
            self?.logDefaultAsk()
        }
    }

    func updateStartForTyping(query: String, showsRows: Bool = false) {
        var state = rules.state
        state.isEditing = isEditingAddress
        state.hasQuery = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        state.showsFocusRows = showsRows
        let recedes = ControlRules(state).startScreenRecedes
        let start = tabsUI.start
        guard !start.stands, recedes != start.isReceded else { return }
        // The field closed because a page is on its way: the mark does not come back for a moment.
        if !recedes, !isEditingAddress, let tab = currentTab,
           !session.tabs.isEmpty(tab.id) || engineUI.typedVisitTabs.contains(tab.id) { return }
        start.setReceded(recedes, animated: recedes || !start.isImprinted || sheetUI.isLaidOutOpen)
        updateStatusBarForStart()
    }

    func coverStartScreen() {
        guard tabsUI.start.stands else { return }
        tabsUI.start.cover()
        updateStatusBarForStart()
    }

    /// Light while the dark private start screen is what shows under the status items.
    func updateStatusBarForStart() {
        // The clock's color never flips over the picture of the mode left.
        guard !isChangingMode else { return }
        let start = tabsUI.start
        // The system's vertical bar (the Duo's outer screen) holds the status items on its own light strip.
        let light = !start.isHidden && start.isPrivate && !start.isReceded && !usesVerticalBar
        guard light != tabsUI.prefersLightStatusBar else { return }
        tabsUI.prefersLightStatusBar = light
        setNeedsStatusBarAppearanceUpdate()
    }

    func applyStartShortcuts() {
        let shortcuts = rules.startShortcuts
        guard shortcuts != tabsUI.startShortcuts else { return }
        // The row crossfades rather than jumping to its new centre.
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

    func startShortcutItem(_ shortcut: StartShortcut) -> EmptyTabView.Shortcut {
        switch shortcut {
        case .privateTab:
            EmptyTabView.Shortcut(id: "start.privateTab", title: String(localized: "Private Tab"), symbol: Glyph.privateBrowsing.rawValue) {
                [weak self] in self?.openNewTab(private: true)
            }
        case .regularTab:
            // In an empty private tab this turns it into a regular one, so it says where it goes.
            EmptyTabView.Shortcut(
                id: "start.regularTab", title: String(localized: "Leave Private"),
                accessibilityLabel: String(localized: "Leave Private Browsing"), symbol: Glyph.leavePrivate.rawValue
            ) {
                [weak self] in self?.leavePrivate()
            }
        case .reopenClosedTab:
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
            // Signed out it opens the Passport.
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

    /// A drawer open over the bar goes back under the chrome first, so it is never left over the cards.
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

    /// Icons often arrive several at once: the lists read their tabs again once, on the next turn.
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

    func tabsDidChange() {
        // An empty pane takes its neighbour's mode, which may have just closed.
        if currentTab == nil { setPrivateChrome(showsPrivateMode) }
        // The rules first: the sidebar's New Tab reads them.
        updateButtons()
        scheduleGalleryPrewarm()
        scheduleStartLookRefresh()
        updatePageTabCount()
        tabsUI.gallery?.reloadTabs(animated: false)
        openTabsChanged()
        offerArchiveNotice()
        reloadTabLists()
        // A tab closed or archived elsewhere may have left the other pane, or ended a split.
        settlePanesWithStore()
        updateStartScreen()
    }

    var galleryCanOpenInOtherPane: Bool { canSplit }

    func galleryOpenInOtherPane(_ id: TabID) {
        dismissGalleryFading()
        openInOtherPaneFromMenu(id, cause: .user)
    }
}
#endif
