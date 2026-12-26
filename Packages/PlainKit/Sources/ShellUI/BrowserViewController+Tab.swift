#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import Observation
import os
import PerfSignposts
import Reader
import UIKit
import WebEngine
import WebKit

/// What the browser keeps about the tab on screen besides the tab itself, in one place so
/// `BrowserViewController` gains a single stored property for it.
final class EngineUIState {
    var observation: TabObservation?
    let reader = ReaderPresenter()
    var readerTask: Task<Void, Never>?
    /// The status bar's area over a page converted in place (`updateStatusGround`).
    let statusGround: UIView = {
        let view = UIView()
        view.isHidden = true
        return view
    }()
    /// What covers a page that can't show. Made on first use (`updatePageState`), never for the
    /// launch's first frame: most launches show no page state at all.
    var pageState: PageStateView {
        if let madePageState { return madePageState }
        let made = PageStateView()
        madePageState = made
        preparePageState?(made)
        return made
    }
    /// The page state if it was made, for keeping it in front without making it.
    private(set) var madePageState: PageStateView?
    /// Ties a new page state to the browser (`updatePageState`).
    var preparePageState: ((PageStateView) -> Void)?
    /// Tabs whose next visit the address bar asked for (`VisitKind.typed`).
    var typedVisitTabs: Set<UUID> = []
    /// Typed addresses whose site can't be found: the checks and "Did you mean" pages
    /// (`+DidYouMean`).
    let corrections = AddressCorrectionState()
    /// Tabs whose page kept crashing after the engine's automatic reloads.
    var crashedTabs: Set<UUID> = []
    let prompts = PromptQueue()
    /// Which sites were told that a feature is off for Plain: once per site until it changes.
    /// Private tabs keep theirs apart, dropped with the private session.
    var accessNotices = SystemAccessNoticeMemory()
    var privateAccessNotices = SystemAccessNoticeMemory()
    /// The current tab's network error page was shown because of a switch of Plain's (cellular
    /// data off for Plain): turning it back on retries the page.
    var networkBlockedTab: UUID?
    /// Try Again on the error page, until its load ends (the warning if it fails again).
    var retry = RetryWatch()
    /// Checks a few times a second, while the find bar is open, whether it has closed: UIKit
    /// tells no one when the system find bar goes away (it can close without the keyboard).
    var findWatch: Task<Void, Never>?
    /// Find was asked for and its bar is on its way in: the keyboard that comes with it is its own.
    var isOpeningFind = false
    /// From the moment Find is asked for until it closes.
    var find: FindBar?
    #if DEBUG
    var didPreviewPermissionPrompt = false
    #endif
}

/// Whether a tab's page is covered by a parent's Screen Time limit (WebKit's blocking view). The
/// web view pool answers in the app; tests stub it.
@MainActor
protocol ScreenTimeStatus {
    func isBlockedByScreenTime(_ id: TabID) -> Bool
}

/// Features that read a page's content and show it outside its web view: Reader and Summarize
/// Page. A page Screen Time covers stays covered: they read nothing from it.
enum PageContentGate {
    @MainActor
    static func mayRead(_ id: TabID, status: some ScreenTimeStatus) -> Bool {
        !status.isBlockedByScreenTime(id)
    }
}

/// The pool's answer, by tab id.
struct PoolScreenTimeStatus: ScreenTimeStatus {
    let tabs: EngineTabs
    let pool: WebViewPool

    func isBlockedByScreenTime(_ id: TabID) -> Bool {
        tabs.existingTab(id).map(pool.isBlockedByScreenTime) ?? false
    }
}

/// What the edge swipe back to the opener shows under the leaving page (`beginOpenerUnderlay`).
final class OpenerUnderlay {
    let view: UIView
    /// Between the opener and the page, moving with the page: its edge's shadow on the opener
    /// (the page's own container clips, so it can't cast one).
    let shade: UIView
    let opener: Tab
    /// The opener's web view sits in `view` (else its picture does).
    let isLive: Bool

    init(view: UIView, shade: UIView, opener: Tab, isLive: Bool) {
        self.view = view
        self.shade = shade
        self.opener = opener
        self.isLive = isLive
    }

    func remove() {
        shade.removeFromSuperview()
        view.removeFromSuperview()
    }
}

// MARK: - The tab on screen

extension BrowserViewController {
    /// The scroll view on screen: the reader's while it shows, else the tab's page. The collapsing
    /// toolbar and pull to refresh follow it.
    var pageScrollView: UIScrollView? {
        if let reader = engineUI.reader.webView { return reader.scrollView }
        return currentTab.flatMap { session.pool.scrollView(for: $0) }
    }

    var isShowingReader: Bool { engineUI.reader.isShowing }

    /// Back closes the reader, then goes back in the page's history, then closes a popup and
    /// returns to the page that opened it.
    var canGoBack: Bool {
        guard let tab = currentTab else { return false }
        // A post tab opened from a card goes back to its conversation.
        if !isShowingReader, !tab.canGoBack, postReturnsToConversation(tab) { return true }
        return isShowingReader || tab.canGoBack || returnsToOpener(tab) || summaryUI.returnTab === tab
    }

    /// The tab was opened from another one still open (a popup, a link, a search over a page):
    /// Back on its first page closes it and shows that one again (state rules §8).
    func returnsToOpener(_ tab: Tab) -> Bool {
        if tab.openerID != nil { return true }
        guard let opener = session.tabs.store.tabs[tab.id]?.openerID else { return false }
        return session.tabs.store.tabs[opener] != nil
    }

    func performBack() {
        guard let tab = currentTab else { return }
        dropLaunchCover(animated: true)
        // A post tab on its first page zooms back into its card (after Reader, the page's own
        // history and a summary's source, as the chain below orders them).
        if !isShowingReader, !tab.canGoBack, summaryUI.returnTab !== tab, postReturnsToConversation(tab) {
            return postBackToConversation(tab, cause: .user)
        }
        if isShowingReader {
            readerClosedByHand()
            closeReader(animated: true)
        } else if tab.canGoBack {
            tab.goBack()
        } else if summaryUI.returnTab === tab {
            // A source opened from a summary: Back closes it and the summary comes back.
            closeTab(tab, offer: .undoOnly, animatesPage: false)
            reopenSummary()
        } else if returnsToOpener(tab) {
            closeReturningToOpener(tab)
        }
    }

    /// Back on a link-opened tab's first page closes it and shows its opener with a pop: the
    /// tab's page slides off toward the trailing edge, where Back sends a page, and the opener
    /// slides in from a little behind it (docs/plan.md, motion table, "Back to the opener").
    /// Reduce Motion: the page crossfades to the opener. Nothing waits on it: the opener is live
    /// and takes touches from the first frame.
    private func closeReturningToOpener(_ tab: Tab) {
        let clip = pageClip
        let page = webContainer
        guard view.window != nil, let cover = page.snapshotView(afterScreenUpdates: false) else {
            return closeTab(tab, offer: .undoOnly, animatesPage: false)
        }
        closeTab(tab, offer: .undoOnly, animatesPage: false)
        // The opener (or the tab chosen in its place) holds the same pane; anything else (the
        // search field, the other pane of a split) gets no motion.
        guard currentTab != nil, !isEditingAddress, pageClip === clip, webContainer === page else { return }
        // The swap's own layout (the pill's text, the buttons) lands now, unanimated, so only the
        // pages move: otherwise the pill's host slid in from the side with them.
        UIView.performWithoutAnimation { view.layoutIfNeeded() }
        cover.frame = page.frame
        cover.isUserInteractionEnabled = false
        clip.addSubview(cover)
        if Motion.prefersCrossfade {
            UIView.animate(withDuration: Motion.crossfadeDuration, delay: 0, options: [.allowUserInteraction]) {
                cover.alpha = 0
            } completion: { _ in cover.removeFromSuperview() }
            return
        }
        let direction: CGFloat = view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? -1 : 1
        let width = clip.bounds.width
        // The leaving page's edge casts a soft shadow on the opener, as a popped page does.
        cover.layer.shadowColor = Palette.floatingShadow.resolvedColor(with: traitCollection).cgColor
        cover.layer.shadowOpacity = 0.18
        cover.layer.shadowRadius = 12
        cover.layer.shadowPath = UIBezierPath(rect: cover.bounds).cgPath
        page.transform = CGAffineTransform(translationX: -direction * width * Motion.backToOpenerParallax, y: 0)
        Motion.animate(Motion.even(Motion.backToOpenerSpring), changes: {
            cover.transform = CGAffineTransform(translationX: direction * (width + 24), y: 0)
            page.transform = .identity
        }, completion: Motion.ensured(Motion.backToOpenerSpring) {
            cover.removeFromSuperview()
        })
    }

    // MARK: The edge swipe back to the opener

    /// The opener `tab` goes back to, when the close will show it in this pane: the tab the store
    /// picks after the close (`TabStore`, `closingChildSelectsOpener`), of the same kind and
    /// profile and not on screen in the other pane. nil otherwise (a summary's source, an opener
    /// closed meanwhile): the edge swipe then slides the page over paper, as before.
    func openerShownAfterClose(of tab: Tab) -> Tab? {
        guard summaryUI.returnTab !== tab else { return nil }
        guard let id = tab.openerID ?? session.tabs.store.tabs[tab.id]?.openerID,
              let opener = session.tabs.existingTab(id), opener !== tab, opener.isPrivate == tab.isPrivate,
              tab.isPrivate || opener.profileID == tab.profileID, !isShownInOtherPane(opener.id) else { return nil }
        return opener
    }

    /// Puts the opener under the page as the edge swipe begins, as Back's pop shows it: its live
    /// web view (no reload), or its picture when it has none, parked a little behind the page
    /// (`Motion.backToOpenerParallax`). The leaving page casts the pop's shadow on it (`shade`).
    func beginOpenerUnderlay(for tab: Tab) -> OpenerUnderlay? {
        guard let opener = openerShownAfterClose(of: tab), view.window != nil else { return nil }
        let page = webContainer
        let under = UIView()
        under.clipsToBounds = true
        under.isUserInteractionEnabled = false
        Paper.apply(to: under)
        // From bounds and center: the page may already be moved by a transform.
        under.bounds = page.bounds
        under.center = page.center
        pageClip.insertSubview(under, belowSubview: page)
        let isLive = opener.tier != .discarded
        if isLive {
            session.pool.attach(opener, to: under)
        } else {
            under.addSubview(tabPicture(for: opener.id, size: under.bounds.size))
        }
        // The pop's shadow (`closeReturningToOpener`): a clear view the page's size, its path
        // only, under the page.
        let shade = UIView()
        shade.isUserInteractionEnabled = false
        shade.bounds = page.bounds
        shade.center = page.center
        shade.layer.shadowColor = Palette.floatingShadow.resolvedColor(with: traitCollection).cgColor
        shade.layer.shadowOpacity = 0.18
        shade.layer.shadowRadius = 12
        shade.layer.shadowOffset = .zero
        shade.layer.shadowPath = UIBezierPath(rect: shade.bounds).cgPath
        pageClip.insertSubview(shade, belowSubview: page)
        let underlay = OpenerUnderlay(view: under, shade: shade, opener: opener, isLive: isLive)
        moveOpenerUnderlay(underlay, pageOffset: 0)
        return underlay
    }

    /// The underlay with the page moved `pageOffset` toward the trailing edge: the opener comes
    /// out from behind it, from the pop's parallax to its place as the page leaves.
    func moveOpenerUnderlay(_ underlay: OpenerUnderlay, pageOffset: CGFloat) {
        let width = max(underlay.view.bounds.width, 1)
        let p = min(max(pageOffset / width, 0), 1)
        // Toward the trailing edge on screen: the left one in right-to-left, as Back's pop.
        let direction: CGFloat = view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? -1 : 1
        underlay.view.transform = CGAffineTransform(translationX: -direction * width * Motion.backToOpenerParallax * (1 - p), y: 0)
        underlay.shade.transform = CGAffineTransform(translationX: direction * pageOffset, y: 0)
    }

    /// The swipe committed and the page is off screen: closes `tab` the way Back does, and the
    /// opener, on screen under it already, takes the page container with no motion of its own.
    func finishOpenerSwipe(closing tab: Tab, underlay: OpenerUnderlay?) {
        guard let underlay else {
            // Nothing was under the page (a summary's source, an opener in the other pane): the
            // page has already left, so the close takes no motion of its own.
            let toSummary = summaryUI.returnTab === tab
            dropLaunchCover(animated: false)
            closeTab(tab, offer: .undoOnly, animatesPage: false)
            webContainer.transform = .identity
            if toSummary { reopenSummary() }
            return
        }
        Signposts.signposter.emitEvent(Signposts.navBack, "closes child tab")
        dropLaunchCover(animated: false)
        let page = webContainer
        let clip = pageClip
        closeTab(tab, offer: .undoOnly, animatesPage: false)
        let landed = currentTab === underlay.opener && webContainer === page && pageClip === clip
        // Elsewhere on screen now (a split's other pane came back): it stays attached there.
        if underlay.isLive, !landed, underlay.opener !== currentTab, !isShownInOtherPane(underlay.opener.id) {
            session.pool.detach(underlay.opener)
        }
        // The swap's own layout (the pill's text, the buttons) lands at once, as Back's pop does.
        UIView.performWithoutAnimation { view.layoutIfNeeded() }
        page.transform = .identity
        if landed, !underlay.isLive, let picture = underlay.view.subviews.first {
            // The opener reloads under its picture, which fades once the page is back.
            holdCover(picture, over: underlay.opener)
        }
        underlay.remove()
    }

    /// The swipe went back: the opener leaves the underlay (it was off screen before) and the
    /// page loses the pop's shadow.
    func cancelOpenerUnderlay(_ underlay: OpenerUnderlay) {
        if underlay.isLive, underlay.opener !== currentTab, !isShownInOtherPane(underlay.opener.id) {
            session.pool.detach(underlay.opener)
        }
        underlay.remove()
    }

    /// Whether `tab`'s visits go into history: never for a private tab.
    func recordsHistory(for tab: Tab) -> Bool {
        !tab.isPrivate
    }

    /// After the first frame: warms the engine, then shows the last session's tab under the
    /// search sheet when the user has not opened a page meanwhile.
    @discardableResult
    func startSession() -> Task<Void, Never> {
        data.firstFrameDidCommit()
        // After the first frame: is there a copied link to offer (asked without reading it)?
        refreshCopiedLink()
        return Task { [weak self, session] in
            let selected = await session.start()
            guard let self else { return }
            // A tab opened meanwhile, in either mode, is the person's, not the launch's.
            let restored = self.currentTab == nil ? selected : nil
            if let restored { self.show(restored) }
            // A window always shows a tab (principle 1), never a start screen over restored tabs.
            let landed = self.currentTab == nil ? self.showTabAfterRestore() : nil
            // Only the tab the launch showed: one the user opened meanwhile is theirs.
            if let launched = restored ?? landed, launched === self.currentTab { self.markLoneEmptyTabAsFallback() }
            self.launchSessionRestored(restored ?? landed)
            // From here a spare gallery may be built at idle: never inside the launch.
            self.tabsUI.isLaunchDone = true
            self.decideDefaultAskOnceMore()
            // A mention row's tap waiting for the window takes its mark now, in this turn.
            self.noteCommentMentionReadiness()
            self.tabsDidChange()
            self.sessionDidLoadForCommands()
            self.tabsUI.tip.start(in: self)
            // Is Plain the default browser? Asked only when due, off the main thread.
            self.refreshDefaultBrowserStatus()
            // Idle tabs move to the archive once both the saved tabs and the settings are in.
            self.archiveIdleTabs()
            self.startMessagesIfNeeded()
            #if DEBUG
            self.startPostFrameIfRequested()
            self.startProofsIfRequested()
            self.startDesignIfRequested()
            self.startPassportIfRequested()
            self.startSiteCommentsFixtureIfRequested()
            self.startHelpPlaceIfRequested()
            #endif
        }
    }

    /// The saved session put no tab on screen here: the last screen was private (its tabs are
    /// gone), or nothing was ever open. The regular tab seen last shows, else the window's
    /// fallback (docs/state-rules.md, "Launch and return"). Returns the regular tab it showed; nil
    /// for a fallback. A lone empty tab, restored or made, is the window's fallback: the start
    /// screen "with nothing open" (`ControlRules.standsForNoTab`).
    private func showTabAfterRestore() -> Tab? {
        if let id = session.tabs.mostRecent(private: false) {
            let tab = session.tabs.tab(id)
            show(tab)
            return tab
        }
        showFallbackTab(private: false, profile: session.tabs.activeProfile)
        return nil
    }

    /// An empty tab alone in its list after launch stands where "no tab" stood, as the fallback
    /// Plain makes, whatever the other list holds (the private tabs kept locked).
    func markLoneEmptyTabAsFallback() {
        guard let tab = currentTab, session.tabs.isEmpty(tab.id), session.tabs.entries(private: tab.isPrivate).count == 1 else { return }
        session.tabs.store.markFallback(tab.id)
    }

    /// A new tab from the store, on screen.
    @discardableResult
    func openNewTab() -> Tab {
        let tab = session.tabs.newTab()
        show(tab)
        return tab
    }

    /// The user picked `tab` (a row in the sidebar or the strip, a card in the switcher, New Tab,
    /// a mode switch, Leave Private, Reopen Closed, an archived tab, a bar swipe): it shows, and
    /// comes into view under Full Width or in a split's half under the pane (owner, 2026-12-10,
    /// "Show the page"). A tab that changes by itself (one closed, the switcher closing all, a
    /// sync) uses `show` alone.
    func showPicked(
        _ tab: Tab, pickingProfile: Bool = false, keepingSwipeQueue: Bool = false, keysGoToField: Bool = false, cause: PaneCause = .user
    ) {
        show(tab, pickingProfile: pickingProfile, keepingSwipeQueue: keepingSwipeQueue, keysGoToField: keysGoToField)
        // Refused (another profile's tab): nothing was asked to show.
        guard currentTab === tab else { return }
        givePageItsRoom(for: .requestedTab, cause: cause)
    }

    /// Puts `tab` on screen in the focused pane, in place of the current one, which stays in the
    /// store. In a split, a tab already in the other pane gets the focus instead, and the tab it
    /// leaves stays on screen in its own pane.
    /// - Parameter pickingProfile: the user picked `tab` in the switcher's list of its profile, so
    ///   the window may move to that profile. Every other way to a tab stays in the window's
    ///   profile: a regular tab of another one is refused (F14 of the tab model, "The window's
    ///   profile changes only by an explicit pick").
    /// - Parameter keepingPostViewer: the layout changed the focused pane (`focusPane`), so a
    ///   post open beside the chat stays.
    /// - Parameter keepingSwipeQueue: handoff from a finished swipe, so queued tab-switch presses stay.
    /// - Parameter keysGoToField: the caller opens the address field right after (New Tab): keys
    ///   the page that leaves holds wait for it (`passKeysOn(fieldFollows:)`).
    func show(
        _ tab: Tab, pickingProfile: Bool = false, keepingPostViewer: Bool = false, keepingSwipeQueue: Bool = false,
        keysGoToField: Bool = false
    ) {
        guard self.currentTab !== tab else { return }
        // Another tab takes the screen (a link from outside, a tab picked beside the chat): the
        // post viewer does not stay over it. "Open as Tab" has already let go of its page here.
        if !keepingPostViewer {
            dismissPostViewer()
        }
        guard pickingProfile || !session.tabs.isOfOtherProfile(tab) else {
            Signposts.signposter.emitEvent(Signposts.profileKept)
            return Haptic.nothingThere.play(in: view)
        }
        // A picture of the page that leaves (frameless's way back) never lies over the one that comes.
        framelessUI.dropCovers()
        if keepingSwipeQueue {
            // Handoff from a finished swipe: end any visual slide while keeping queued presses.
            tabsUI.swipe.cancelSlide(resume: false)
        } else {
            // Direct tab switch under user or browser action: drop the slide and any queued presses.
            tabsUI.swipe.cancel()
        }
        // Into private or out of it: the page area's picture as it is now, crossfading into the
        // other mode once the tab is on screen (`endModeCrossfade`).
        let modeCover: UIView?
        let changesMode = tab.isPrivate != showsPrivateMode
        if changesMode {
            // A cover from the other mode must never stay over this one.
            tabsUI.closeCovers.removeAll()
            dropPanePictures()
            modeCover = beginModeCrossfade()
            prepareModeFold(cover: modeCover, fieldFollows: keysGoToField)
        } else {
            modeCover = nil
        }
        defer {
            if let modeCover {
                endModeCrossfade(modeCover)
            } else if changesMode, !showsPrivateMode, privateLock.closesOnLeaving {
                // No picture to fade (the switcher is up): the lists change at once all the same.
                endTabListCrossfades()
            }
        }
        // The tab left stays, an empty one too: it is a tab (state rules, principle 7).
        // One window, one mode: a tab of the other kind shows alone and the split stays an entry
        // of its own mode, both halves open, an empty half too (F17; `TabStore.select`).
        let focusBefore = session.tabs.focusedPane
        // The page that leaves held the keys (a hardware keyboard): they pass straight on below.
        var keysWait = false
        var keysLeft: UIView?
        // A strip on screen stays there for the new tab, wherever its page is (a tab picked from
        // the strip must not slip under the band); a tucked one stays tucked.
        if chromeOnTop, duo.top.stripProgress < ChromeRest.pill.progress {
            releaseStripTuck()
        }
        // A split going off screen for `tab`: its other page's picture now, while it still lays
        // out in its pane (its slot widens before it leaves, and a picture then is no picture).
        if let split = session.tabs.shownSplit, !split.tabs.contains(tab.id), let other = otherShownPaneTabID,
           !session.tabs.isEmpty(other), let otherTab = session.tabs.existingTab(other) {
            session.pool.captureThumbnail(of: otherTab)
        }
        // The store decides the pane first: the outgoing tab stays attached if it is still shown.
        session.tabs.select(tab, pickingProfile: pickingProfile)
        if let current = self.currentTab {
            closeReader(animated: false)
            engineUI.observation?.cancel()
            current.onProgress = nil
            // A check for a typed address ends when its tab leaves the screen.
            engineUI.corrections.checks.removeValue(forKey: current.id)?.cancel()
            if !isShownInOtherPane(current.id) {
                keepPreview(of: current, beside: tab)
                keysWait = pageHoldsTheKeys(current)
                if keysWait { keysLeft = session.pool.webView(for: current) }
                session.pool.detach(current, keepingKeys: keysWait)
                forgetAttachment(of: current.id)
            } else {
                // It stays on screen in the other pane, which keeps the expanded bar's reserve.
                applyOtherPaneInsets(to: current)
            }
        }
        self.currentTab = tab
        setPrivateChrome(tab.isPrivate)
        // A typed load that ended while the tab was off screen left its marker behind.
        if !tab.isLoading {
            engineUI.typedVisitTabs.remove(tab.id)
            engineUI.corrections.typed[tab.id] = nil
        }
        // The store may have changed the panes with the tab: a split goes off screen for a tab of
        // its own, or comes back with one of its halves (docs/research/split-tab-entry.md). The
        // layout reads only how many panes there are and which has the focus, so an ordinary
        // switch (a bar swipe, a tap in the strip) skips the pass.
        if needsPaneLayout { updateDuoLayout() }
        if session.tabs.focusedPane != focusBefore { focusDidChange() }
        if tab.id != launchUI.plan.hint?.tabID { dropLaunchCover(animated: false) }
        dropCardFace()
        session.pool.attach(tab, to: webContainer)
        updateStatusGround()
        record(tab.id, inSlot: session.tabs.focusedPane)
        keepLaunchCoverOnTop()
        if let didYouMean = engineUI.corrections.madeView { webContainer.bringSubviewToFront(didYouMean) }
        if let state = engineUI.madePageState { webContainer.bringSubviewToFront(state) }
        if let scrollView = session.pool.scrollView(for: tab) {
            scrollView.delegate = self
            scrollView.alwaysBounceVertical = true
            scrollView.hideChromeEdgeEffects()
        }
        // The page's first web view is off screen until attached: size it before insets apply.
        session.pool.defaultPaneSize = webContainer.bounds.size
        view.layoutIfNeeded()
        updatePageInsets()
        // Another tab (the sidebar, a link's new tab): it opens with the whole bar.
        revealChrome(.newTab)

        tab.onProgress = { [weak self, weak tab] progress in
            guard let self, let tab, tab.isLoading, tab === self.currentTab else { return }
            self.pill.progressBar.setProgress(progress)
            self.showFramelessProgress(progress)
        }
        tab.onVisit = { [weak self, weak tab] url, title in
            guard let self, let tab else { return }
            let kind: VisitKind = self.engineUI.typedVisitTabs.remove(tab.id) != nil ? .typed : .link
            guard self.recordsHistory(for: tab) else { return }
            self.data.pageVisited(url: url, title: title, kind: kind, profile: tab.profileID)
            self.noteVisit(url: url, title: title)
        }
        // The Privacy Report's last 30 days: regular tabs only, never a private one.
        tab.onTrackersBlocked = { [weak self, weak tab] host, trackers, blockedAt in
            guard let self, let tab, self.recordsHistory(for: tab) else { return }
            self.data.trackersBlocked(trackers, onHost: host, at: blockedAt, profile: tab.profileID)
        }
        tab.onVisitTitleChange = { [weak self, weak tab] url, title in
            guard let self, let tab, self.recordsHistory(for: tab) else { return }
            self.data.pageTitleChanged(url: url, title: title, profile: tab.profileID)
            self.noteVisit(url: url, title: title)
        }
        engineUI.observation = TabObservation(tab) { [weak self] old, new in
            self?.tabChanged(from: old, to: new)
        }
        #if DEBUG
        previewPermissionPromptIfAsked(for: tab)
        #endif
        refreshNeighbourPreviews()
        updateButtons()
        syncPanes()
        // The strip and the sidebar list this tab's mode only, from its second page tab: once the
        // page is attached, so a change of mode fades the list without touching the page's show.
        updatePageTabCount()
        // The last tab's web view may have held the keys; the new page takes them.
        if keysWait { passKeysOn(fieldFollows: keysGoToField, from: keysLeft) }
        claimKeyFocusIfFree()
        // A refresh spinning for the tab left behind ends with it.
        pullIndicator.endRefreshing()
    }

    /// Removes an empty tab off screen with no Reopen: a New Tab cancelled, or the empty private tab
    /// Leave Private replaced. Never a tab still on screen or one that has something in it.
    func dropEmptyTab(_ tab: Tab) {
        // A split's other pane may still show it (focus moved): it is still on screen.
        guard tab !== currentTab, session.tabs.isEmpty(tab.id), !isShownInOtherPane(tab.id) else { return }
        engineUI.crashedTabs.remove(tab.id)
        engineUI.typedVisitTabs.remove(tab.id)
        engineUI.corrections.forget(tab.id)
        session.tabs.discard(tab.id)
    }

    /// Takes the page off screen with no tab in its place (the tab on screen is closing, or the
    /// pane shows the start page). A tab still shown in a split's other pane stays attached there.
    func clearPage() {
        // The shown page is leaving the screen (tab closed or pane cleared): drop slide and queue.
        tabsUI.swipe.cancel()
        dropLaunchCover(animated: false)
        if let current = currentTab {
            closeReader(animated: false)
            engineUI.observation?.cancel()
            engineUI.observation = nil
            current.onProgress = nil
            engineUI.corrections.checks.removeValue(forKey: current.id)?.cancel()
            if !isShownInOtherPane(current.id) {
                session.pool.detach(current)
                forgetAttachment(of: current.id)
                engineUI.crashedTabs.remove(current.id)
                engineUI.typedVisitTabs.remove(current.id)
            }
        }
        currentTab = nil
        updateHandoff(page: nil, title: "", isPrivate: false)
        displayAddress(nil, notSecure: false)
        pill.progressBar.finish()
        // An empty pane beside a private page is in the window's private mode.
        setPrivateChrome(showsPrivateMode)
        refreshNeighbourPreviews()
        updateButtons()
        updatePageState()
    }

    /// Closes `tab` (docs/state-rules.md, "Closing a tab"). Every surface closes through here: ×
    /// on a card, the strip and the sidebar, a card swiped away, ⌘W, the menus, Back on a
    /// link-opened tab's first page and a page's `window.close()`. One result everywhere:
    /// - Next applies only to the tab on screen: its opener (a child still on its first page),
    ///   else the right neighbour, else the left one (`TabStore`). A tab closed off screen
    ///   changes nothing on screen.
    /// - A close that made a batch (a regular page) can be undone: ⌘Z and shake bring back
    ///   exactly that batch, and `offer` says how the close offers it besides.
    /// - The last tab of its list leaves the list's fallback, an empty tab of the same mode, with
    ///   the search field: a private window stays private (docs/state-rules.md, principle 1).
    func closeTab(_ tab: Tab, offer: CloseOffer, animatesPage: Bool = true) {
        closeTabs([tab], offer: offer, animatesPage: animatesPage)
    }

    /// Closes a split entry, both tabs as one close (the switcher's split card, docs/research/
    /// tab-model-2026-11-30.md, section 5 "Close a split entry"): one batch, which Reopen and ⌘Z
    /// bring back as the split; the toast only when it holds a regular page.
    func closeSplit(_ id: UUID, offer: CloseOffer, animatesPage: Bool = true) {
        guard let split = (session.tabs.splits(private: false) + session.tabs.splits(private: true)).first(where: { $0.id == id })
        else { return }
        closeTabs(split.tabs.map { session.tabs.tab($0) }, offer: offer, animatesPage: animatesPage)
    }

    /// `closeTab` for one tab or a split's two, as one close.
    private func closeTabs(_ closing: [Tab], offer: CloseOffer, animatesPage: Bool = true) {
        guard let tab = closing.first(where: { $0 === self.currentTab }) ?? closing.first else { return }
        let collapse = beginPaneCollapse()
        let wasSplit = duo.layout?.splitShown == true
        let wasShown = closing.contains { $0 === self.currentTab }
        let leaving: (cover: UIView, clip: UIView, page: UIView, pending: PageCloseCovers.Pending)?
        // The field belongs to the page that goes: its text must never load into the next tab.
        if wasShown {
            if isEditingAddress { endAddressEditing() }
            // Skip the cover while a bar swipe owns the page's motion: capturing before
            // `clearPage()` cancels the swipe would install the cover at rest under the finger.
            // Nor under the private shield: the last private tab closing itself (`window.close()`)
            // takes the shield down with it, and the picture would show what it hid.
            if animatesPage, offer != .gallery, view.window != nil, privateLockUI.shield == nil,
               tabsUI.gallery == nil, tabsUI.galleryTransition == nil,
               !tabsUI.swipe.isActive {
                let pending = tabsUI.closeCovers.begin()
                if let cover = webContainer.snapshotView(afterScreenUpdates: false) {
                    leaving = (cover, pageClip, webContainer, pending)
                } else {
                    pending.skip()
                    leaving = nil
                }
            } else {
                leaving = nil
            }
            // The next tab is this one's mode, so the window never leaves it in between.
            tabsUI.closingMode = tab.isPrivate
            clearPage()
        } else {
            leaving = nil
            if let target = tabsUI.swipe.targetTabID, closing.contains(where: { $0.id == target }) {
                // The in-flight swipe's destination is closing: end the visual slide now so settlement
                // cannot hand over to the closed tab, while keeping queued presses for remaining tabs.
                tabsUI.swipe.cancelSlide()
            }
        }
        for closed in closing {
            engineUI.crashedTabs.remove(closed.id)
            engineUI.typedVisitTabs.remove(closed.id)
            engineUI.corrections.forget(closed.id)
            // The opener is Next only for a child still on its first page.
            if closed.canGoBack { session.tabs.store.forgetOpener(of: closed.id) }
        }
        let batchBefore = session.tabs.lastClosedBatchID
        session.tabs.close(closing.map(\.id))
        // Only a close that made a batch can be undone (a private or an empty tab never does).
        let batch = session.tabs.lastClosedBatchID.flatMap { $0 != batchBefore ? $0 : nil }
        if let batch { registerUndoClose(batch) }
        switch offer {
        case .toast:
            if let batch {
                offerReopen(batch)
            } else {
                // An earlier offer must not read as this close's undo.
                tabsUI.toast.hideOffer()
            }
        case .undoOnly:
            break
        case .gallery:
            // The switcher shows its own Reopen, for exactly this batch.
            tabsUI.galleryCloseBatch = batch
        }
        // A closed half of a split took its pane with it: the page left takes the window.
        defer {
            settlePanesWithStore()
            collapse?()
            // A mode change crossfades the whole screen on its own (`beginModeCrossfade` in
            // `show`); drop any cover from the old mode so a private snapshot never stays over
            // a regular pane.
            if wasShown, currentTab?.isPrivate != tab.isPrivate {
                tabsUI.closeCovers.removeAll()
            }
            if let leaving {
                if let shown = currentTab, shown.isPrivate == tab.isPrivate, !isEditingAddress,
                   pageClip === leaving.clip, webContainer === leaving.page,
                   wasSplit == (duo.layout?.splitShown == true) {
                    // The swap's own layout (the pill's text, the buttons) lands now, unanimated, so
                    // only the leaving page moves.
                    UIView.performWithoutAnimation { view.layoutIfNeeded() }
                    leaving.cover.frame = leaving.page.frame
                    leaving.cover.isUserInteractionEnabled = false
                    tabsUI.closeCovers.play(leaving.cover, in: leaving.clip, pending: leaving.pending)
                } else {
                    leaving.pending.skip()
                }
            }
        }
        guard wasShown else { return updateButtons() }
        if let next = session.tabs.selected {
            show(next)
        } else {
            // A window always shows a tab (principle 1): the list's fallback takes the screen,
            // and it rests there: the start screen with no tabs, keyboard down, in both modes
            // (owner, 2026-12-07: "go to the no tabs state"; until then the search field opened,
            // which read as a new tab). The last private tab's is private, in a fresh private
            // session (the old one ended with it): the window stays private until the user
            // leaves (owner D3 = A).
            showFallbackTab(private: tab.isPrivate, profile: tab.profileID)
            // The switcher still covers it when the last card goes there (`galleryLastTabClosed`).
            if offer != .gallery { makeStartScreen(.lastTabClosed) }
        }
        endClosingMode()
    }

    /// Close Other Tabs on `tab` (docs/state-rules.md, "Closing a tab"), from every surface: the
    /// tabs menu, a card's, a strip tab's or a sidebar row's menu, a split entry's, ⌥⌘W. The rest
    /// of `tab`'s list (its mode and profile) closes as one batch; its split partner and pinned
    /// tabs stay (`TabStore.tabsKept(byCloseOthersOn:)`). Asking first is the surface's
    /// (`CloseOthersPrompt`). The same result as `closeTab` for each tab, once:
    /// - The tab on screen changes only when it closed: the kept tab (with its split) takes it.
    /// - A batch (regular tabs with pages) is one undo: ⌘Z and shake bring all of it back, and
    ///   `offer` offers it once ("Reopen 7 Tabs"). Private leaves no batch, so nothing to offer.
    /// `confirmed`: the tabs the menu counted and the question named; a tab opened since stays.
    func closeOtherTabs(besides tab: Tab, confirmed: [TabID], offer: CloseOffer, source: String) {
        let closing = Set(session.tabs.store.otherTabs(closedByCloseOthersOn: tab.id)).intersection(confirmed)
        guard !closing.isEmpty else { return }
        // A split on screen whose half closes collapses as for one close (a pinned half stays).
        let collapse = beginPaneCollapse()
        let closesShown = currentTab.map { closing.contains($0.id) } ?? false
        // The field belongs to the page that goes: its text must never load into the kept tab.
        if closesShown {
            if isEditingAddress { endAddressEditing() }
            tabsUI.closingMode = tab.isPrivate
            clearPage()
        } else if let target = tabsUI.swipe.targetTabID, closing.contains(target) {
            // The in-flight swipe's destination is closing: end the visual slide while keeping
            // queued presses to resolve against the remaining tabs.
            tabsUI.swipe.cancelSlide()
        }
        for id in closing {
            engineUI.crashedTabs.remove(id)
            engineUI.typedVisitTabs.remove(id)
            engineUI.corrections.forget(id)
        }
        let batchBefore = session.tabs.lastClosedBatchID
        session.tabs.closeOthers(keeping: tab.id, confirmed: Array(closing), source: source)
        let batch = session.tabs.lastClosedBatchID.flatMap { $0 != batchBefore ? $0 : nil }
        if let batch { registerUndoClose(batch) }
        let count = batch.flatMap { id in session.tabs.store.recentlyClosed.last { $0.id == id }?.tabs.count } ?? 0
        switch offer {
        case .toast:
            if let batch {
                offerReopen(
                    batch, message: count == 1 ? String(localized: "Tab closed") : String(localized: "Tabs closed"),
                    button: CloseOthersWording.reopen(count: count)
                )
            } else {
                // An earlier offer must not read as this close's undo.
                tabsUI.toast.hideOffer()
            }
        case .undoOnly:
            break
        case .gallery:
            tabsUI.galleryCloseBatch = batch
        }
        defer {
            settlePanesWithStore()
            collapse?()
        }
        guard closesShown else { return updateButtons() }
        show(session.tabs.selected ?? tab)
        endClosingMode()
    }

    /// Shows a list's fallback tab (`TabStore.fallbackTabIDs`): a new empty tab of that mode (and
    /// profile) where its last tab closed, or at launch with none (docs/state-rules.md,
    /// principle 1). Alone, it shows the start screen "with nothing open"
    /// (`ControlRules.standsForNoTab`).
    @discardableResult
    func showFallbackTab(private isPrivate: Bool, profile: ProfileID?) -> Tab {
        let tab = session.tabs.newFallbackTab(isPrivate: isPrivate, profile: isPrivate ? nil : profile)
        show(tab)
        return tab
    }

    /// The tab arriving content lands in (a link from another app, a widget, a system search, a
    /// dropped link, a new window's page): the list's fallback when it is on screen, filled in
    /// place, else a new tab of `isPrivate`'s mode, shown (docs/state-rules.md, principle 1). An
    /// empty tab the user opened is never filled.
    /// The fallback it fills is the user's tab from then on: content is on its way, so its list
    /// has a tab even before the load commits (a lone fallback counts as no tabs).
    func tabForArrivingContent(private isPrivate: Bool) -> Tab {
        if let current = currentTab, current.isPrivate == isPrivate, session.tabs.isFallback(current.id) {
            session.tabs.takeFallback(current.id)
            return current
        }
        if let fallback = offscreenLoneFallback(private: isPrivate, profile: nil) {
            session.tabs.takeFallback(fallback.id)
            show(fallback)
            return fallback
        }
        let tab = session.tabs.newTab(isPrivate: isPrivate)
        show(tab)
        return tab
    }

    /// A list's fallback that is all the list holds, while another list is on screen (the
    /// switcher picked a card there, or the sidebar's switch): that list has no tab, so a New Tab
    /// of it, or content arriving for it, takes this one instead of adding a tab beside it (which
    /// would leave an empty tab nobody opened). Nil when there is none, or it is on screen.
    func offscreenLoneFallback(private isPrivate: Bool, profile: ProfileID?) -> Tab? {
        guard let id = session.tabs.loneFallback(private: isPrivate, profile: isPrivate ? nil : profile),
              id != currentTab?.id, !isShownInOtherPane(id) else { return nil }
        return session.tabs.tab(id)
    }

    /// Runs `reopen`, which shows the tabs it brings back; a fallback that was on screen goes
    /// with no trace, filled by them (docs/state-rules.md, principle 1: Reopen fills the fallback
    /// instead of adding beside it).
    func fillingFallback(_ reopen: () -> Void) {
        let fallback = currentTab.flatMap { session.tabs.isFallback($0.id) ? $0 : nil }
        reopen()
        if let fallback { dropEmptyTab(fallback) }
    }

    /// How a close offers itself back, besides ⌘Z and shake, which every close that made a batch
    /// gets.
    enum CloseOffer {
        /// The Reopen toast: a close by hand outside the switcher.
        case toast
        /// No toast: Back on a child's first page and a page's `window.close()` are navigation,
        /// and the page they land on is the answer.
        case undoOnly
        /// The switcher's own Reopen toast (`galleryCloseBatch`).
        case gallery
    }

    // MARK: Changing mode

    /// The page area's picture before a change of mode (Coal to paper or back), laid over the
    /// page area to crossfade into what shows next (docs/ui-motion.md, "Crossfade or slide": a
    /// mode change keeps its place). Above the panes only: the chrome over it changes its own
    /// material on the same curve (`setPrivateChrome`), so the pill and the field that rise
    /// from it never show twice. A render-server picture (`afterScreenUpdates: false`): no
    /// drawing on the main thread. Nil where nothing is seen to change: before the launch is
    /// done, off screen, or under the switcher, whose own motion takes the screen. Never while
    /// the private shield is up (locked, or the cover): the panes under it are private, and the
    /// shield's own fade is the change the user sees.
    func beginModeCrossfade() -> UIView? {
        guard tabsUI.isLaunchDone, view.window != nil, !isShowingGallery, !panes.view.isHidden,
              !isUnderPrivateShield,
              let cover = panes.view.snapshotView(afterScreenUpdates: false) else { return nil }
        cover.bounds = panes.view.bounds
        cover.center = panes.view.center
        cover.transform = panes.view.transform
        cover.isUserInteractionEnabled = false
        cover.tag = Self.modeCoverTag
        cover.accessibilityElementsHidden = true
        view.insertSubview(cover, aboveSubview: panes.view)
        return cover
    }

    /// The new mode is on screen under `cover`: it fades away over `Motion.modeChangeDuration`.
    /// Input never waits (the picture takes no touches), and a second change starts its own
    /// cover over this one, so nothing snaps.
    func endModeCrossfade(_ page: UIView) {
        let cover = pictureLeft(page)
        let signposter = Signposts.signposter
        let toPrivate = showsPrivateMode
        if playModeFold(cover) { return }
        // The shield came up with the change: nothing fades under it.
        guard !isUnderPrivateShield else { return cover.removeFromSuperview() }
        #if DEBUG
        let started = CACurrentMediaTime()
        #endif
        tickModeCrossfade()
        // The clock turns once, halfway, when the new mode is most of what shows.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Motion.modeChangeDuration / 2))
            UIView.animate(withDuration: Motion.modeChangeDuration / 2) { self?.updateStatusBarForStart() }
        }
        let state = signposter.beginInterval(Signposts.privateModeSwitch, "\(toPrivate ? "in" : "out")")
        let change = modeFoldUI.generation
        UIView.animate(
            withDuration: Motion.modeChangeDuration, delay: 0,
            options: [.curveEaseInOut, .allowUserInteraction, .beginFromCurrentState],
            animations: { cover.alpha = 0 },
            completion: { [weak self] _ in
                cover.removeFromSuperview()
                if self?.modeFoldUI.generation == change { self?.modeFoldUI.picturesPrivate = false }
                self?.updateStatusBarForStart()
                signposter.endInterval(Signposts.privateModeSwitch, state)
                #if DEBUG
                Logger(subsystem: Signposts.subsystem, category: "measure").log(
                    "[plain-walk] mode crossfade \(toPrivate ? "in" : "out", privacy: .public) took \(Int((CACurrentMediaTime() - started) * 1000)) ms"
                )
                #endif
            }
        )
    }

    /// A mode crossfade is running (its picture is over the panes).
    var isChangingMode: Bool {
        // Its model alpha is already 0 once the fade is set: what shows is the presentation's.
        modeFoldUI.holdsClock || view.subviews.contains { $0.tag == Self.modeCoverTag && ($0.layer.presentation()?.opacity ?? 1) > 0.5 }
    }

    /// A mode crossfade still running ends at once: the switcher takes the screen (its picture
    /// must never lie over the cards), the window changes size (it would no longer fit), or the
    /// app leaves the front (a private page's picture must never reach the app switcher's
    /// snapshot after Leave Private).
    func dropModeCrossfades() {
        for cover in view.subviews where cover.tag == Self.modeCoverTag {
            cover.layer.removeAllAnimations()
            cover.removeFromSuperview()
        }
        endModeFold()
        settleModeChrome()
        forgetModeChange()
        updateStatusBarForStart()
    }

    static let modeCoverTag = 0x6D6F6465

    /// The chrome's private tint, and private suggestions (no remote ones) in the search field.
    func setPrivateChrome(_ isPrivate: Bool) {
        if data.isPrivate != isPrivate { framelessUI.dropCovers() }
        data.isPrivate = isPrivate
        pullIndicator.isPrivate = isPrivate
        // The lock hears every change of mode on screen (leaving private locks it; arriving
        // while locked shows the locked screen).
        defer { updatePrivateShield(animated: true) }
        // The page folds: the bars change colour as its edge passes them (`settleModeChrome`). Their
        // tabs are the new mode's at once.
        guard !modeFoldUI.holdsChrome else { return reloadTabLists() }
        setChromeLook(private: isPrivate)
    }

    /// The bars' glass and ground, and the lists' tabs.
    func setChromeLook(private isPrivate: Bool) {
        guard pill.isPrivateTint != isPrivate else { return }
        pill.isPrivateTint = isPrivate
        // Out of private by any way but the fold's: the clock is the system's again.
        if !isPrivate, modeFoldUI.fold == nil { setClock(nil) }
        // The search sheet takes the mode at once and the pill in `quick`: the field that opens
        // with a change rises from the pill in the new mode. On the long ease their glass and blur
        // kept the old mode's dark through the change and then switched in one frame; the pill's
        // glass set at once vanished while it rose (frame strips, 2026-12-07).
        UIView.performWithoutAnimation {
            sheet.setPrivate(isPrivate)
            launchUI.frost.setPrivateAccent(isPrivate)
        }
        Motion.animate(Motion.quick) { self.pill.setPrivate(isPrivate) }
        if modeFoldUI.fieldFollows { pill.coverWithMode() }
        // The whole screen changes mode together: the material on the page area's crossfade, or
        // whole and at once beside a folding page.
        let material = {
            self.duo.top.band.setPrivate(isPrivate)
            self.duo.strip?.setPrivate(isPrivate)
            self.duo.sidebar?.setPrivate(isPrivate)
            self.duo.sidebarScrim?.setPrivateAccent(isPrivate)
            self.verticalBarGround.setPrivate(isPrivate)
            self.updateVerticalBarStyle()
            self.updateSidePaneStatusGround()
            self.buttonBar.setPrivate(isPrivate)
            for slot in self.panes.slots { slot.setPrivate(isPrivate) }
            self.tabsUI.toast.setPrivate(isPrivate)
            // The strip under the status bar too, so the whole screen says private, quietly.
            self.view.backgroundColor = isPrivate ? Paper.privateBackground : Paper.background
        }
        if modeFoldUI.folds {
            UIView.performWithoutAnimation(material)
        } else {
            Motion.animate(Motion.modeChange, changes: material)
        }
        // The tab lists swap to the mode's own tabs (one crossfade each, `reloadTabs`).
        reloadTabLists()
    }

    /// Follows the tab's observed state: the pill, the buttons, progress and the page's state.
    private func tabChanged(from old: TabSnapshot?, to new: TabSnapshot) {
        // Plain Team's place cards beside the page say again whether they open (a page came, a
        // translation was offered): Messages checks once, after this change has landed.
        shownMessages?.helpPlacesMayHaveChanged()
        // Try Again that failed again: the warning, as the error page shows again, unless the
        // gallery or a sheet covers it.
        if engineUI.retry.update(
            tab: old == nil ? nil : currentTab?.id, isLoading: new.isLoading, isFailed: new.isFailed,
            failures: new.loadFailures,
            failedAddress: new.loadError?.url
        ), !isShowingGallery, presentedViewController == nil {
            Haptic.failed.play(in: view)
        }
        if old?.shownAddress != new.shownAddress || old?.security != new.security || old?.isFailed != new.isFailed {
            // A failed load shows the address that was tried, as Share and Copy Link use it
            // (state rules §4), not the page before it. Nothing loaded, so nothing is "Not Secure".
            let notSecure = !new.isFailed && (new.security == .notSecure || new.security == .certificateBypassed)
            displayAddress(new.shownAddress, notSecure: notSecure)
            if !isEditingAddress { pill.textField.text = new.shownAddress?.absoluteString }
        }
        if let old, old.url != new.url, isShowingReader, !ReaderRenderer.isReaderURL(new.url) {
            // The page went somewhere else under the reader: the article no longer belongs to it.
            closeReader(animated: true)
        }
        if old == nil { framelessTabChanged() }
        if old?.isLoading != new.isLoading {
            if new.isLoading {
                // A new load brings the bar back. Same-document URL changes (pushState) do not.
                if old != nil { expandForNewPage() }
                pill.progressBar.begin()
                beginFramelessProgress()
                showFramelessProgress(currentTab?.progress ?? 0)
                pill.progressBar.setProgress(max(0.1, currentTab?.progress ?? 0))
                if let tab = currentTab { engineUI.crashedTabs.remove(tab.id) }
            } else if old != nil {
                pill.progressBar.finish()
                finishFramelessProgress()
                #if DEBUG
                FramelessWatch.endSoon()
                #endif
                pullIndicator.endRefreshing()
                pullIndicator.prepareColors()
                // A typed load that ended without a new page (it failed): later visits are links.
                if let tab = currentTab { engineUI.typedVisitTabs.remove(tab.id) }
            }
        }
        if old != nil, old?.canTranslate == false, new.canTranslate { offerTranslationOnce() }
        darkPagesPageChanged(from: old, to: new)
        if old?.statusGround != new.statusGround { updateStatusGround() }
        if let tab = currentTab { followTypedAddress(of: tab, from: old, to: new) }
        updateButtons()
        updatePageState()
        updateHandoff(page: new.isFailed ? nil : new.url, title: new.title, isPrivate: currentTab?.isPrivate ?? false)
        // A page from the reading list that can't load offline opens its saved copy instead.
        if new.isFailed, old?.isFailed != true, let error = new.loadError, let tried = new.shownAddress,
           ControlRules.opensSavedCopy(errorDomain: error.domain, code: error.code) {
            openSavedCopy(of: tried)
        }
        // A new tab on screen, a new address or a finished load: the side pane follows the page.
        if old == nil || old?.url != new.url || old?.isLoading != new.isLoading { sidePanePageDidChange() }
        // A tab the person just made, in front: its first load ends the act (`SwitcherHint`).
        switcherHint.pageStateChanged(isLoading: new.isLoading, isFailed: new.isFailed)
    }

    // MARK: Page state (crash, error, form waiting)

    /// One sentence and one button over the page when it can't show (docs/ui-reference.md).
    func updatePageState() {
        // Nothing to say and nothing shown yet: the view is not made for a page that loads fine.
        let needed = currentTab.map {
            engineUI.crashedTabs.contains($0.id) || $0.isAwaitingResubmit || ($0.loadError != nil && !$0.isLoading)
        } ?? false
        guard needed || engineUI.madePageState != nil else { return updateStartScreen() }
        if engineUI.preparePageState == nil { engineUI.preparePageState = { [weak self] in self?.prepareLostPage($0) } }
        let state = engineUI.pageState
        if state.superview !== webContainer {
            state.frame = webContainer.bounds
            state.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            webContainer.addSubview(state)
        }
        updateStartScreen()
        guard let tab = currentTab else {
            hideDidYouMean()
            return state.show(nil)
        }
        state.setPrivate(tab.isPrivate)
        updateLostPageRoom()
        let failedLoad = LostPageID(tab: tab.id, failures: tab.loadFailures)
        // Another failed load, or no network again: nothing is ready any more.
        if engineUI.corrections.ready?.tab == tab.id, engineUI.corrections.ready != failedLoad || !session.pool.systemAccess.isOnline {
            engineUI.corrections.ready = nil
        }
        if engineUI.crashedTabs.contains(tab.id) {
            hideDidYouMean()
            state.show(.init(message: String(localized: "This page stopped working."), button: String(localized: "Reload")) { [weak tab] in
                Signposts.signposter.emitEvent(Signposts.pageStateAction, "reload after crash")
                tab?.reload()
            })
        } else if tab.isAwaitingResubmit {
            hideDidYouMean()
            state.show(.init(message: String(localized: "Reload to send the form again."), button: String(localized: "Reload")) { [weak tab] in
                Signposts.signposter.emitEvent(Signposts.pageStateAction, "resend form")
                tab?.reload()
            })
        } else if let error = tab.loadError, !tab.isLoading, showsAddressCorrection(for: tab, error: error) {
            // A typed address being corrected, or its "Did you mean" page (`+DidYouMean`).
            state.show(nil)
        } else if let error = tab.loadError, !tab.isLoading {
            let retry = error.url ?? tab.url
            let tryAgain = { [weak self, weak tab] in
                Signposts.signposter.emitEvent(Signposts.pageStateAction, "try again")
                guard let tab else { return }
                self?.engineUI.retry.begin(tab.id, address: retry, failures: tab.loadFailures)
                self?.reloadFailedPage(tab, address: retry)
            }
            let access = session.pool.systemAccess
            // A name that can't be found while the device has no network: the network is why.
            let isOffline = error.failure == .offline || (error.failure == .notFound && !access.isOnline)
            if isOffline { noteOfflineFailure(of: tab) }
            if PageStateView.isNetworkFailure(error, simulated: access.simulatesNetworkBlock) || isOffline,
               let block = access.networkBlock {
                // A switch of Plain's, not the connection: say which, and where to turn it on.
                engineUI.networkBlockedTab = tab.id
                state.show(.init(
                    message: block.notice.message, button: String(localized: "Open Settings"),
                    action: { Self.openSettings() }, secondary: (String(localized: "Try Again"), tryAgain)
                ))
            } else if error.failure == .blockedByPlain, let retry, let host = retry.host(),
                      !session.blocker.isPageOpenedAnyway(retry, isPrivate: tab.isPrivate) {
                // A `$document` rule of Plain's pages list blocked the page: trying again fails the
                // same way. Go Back leaves; Open Anyway opens it and remembers the site, with its
                // ads and trackers still blocked (docs/decisions.md, "Content blocking lists").
                let isPrivate = tab.isPrivate
                let openAnyway = { [weak self, weak tab] in
                    Signposts.signposter.emitEvent(Signposts.pageStateAction, "open anyway")
                    self?.session.blocker.openPageAnyway(host: host, isPrivate: isPrivate)
                    tab?.load(retry)
                }
                // Go Back: to the page the blocked load left (still under the error page), else
                // what Back does.
                if tab.pageUnderFailedLoad != nil || canGoBack {
                    state.show(.init(
                        message: PageStateView.message(for: error), button: String(localized: "Go Back"),
                        action: { [weak self, weak tab] in
                            Signposts.signposter.emitEvent(Signposts.pageStateAction, "go back")
                            guard let tab else { return }
                            if tab.pageUnderFailedLoad != nil {
                                tab.leaveFailedLoad()
                            } else {
                                self?.performBack()
                            }
                        },
                        secondary: (String(localized: "Open Anyway"), openAnyway)
                    ))
                } else {
                    state.show(.init(message: PageStateView.message(for: error), button: String(localized: "Open Anyway"), action: openAnyway))
                }
            } else {
                // The network came back while the person flew the lost page: the page waits for their tap.
                let isReady = engineUI.corrections.ready == failedLoad
                let message = isReady ? String(localized: "You're back online.")
                    : isOffline ? LoadFailure.offline.message : PageStateView.message(for: error)
                state.show(.init(
                    message: message, button: isReady ? String(localized: "Open Page") : String(localized: "Try Again"), action: tryAgain,
                    lostPage: isOffline || error.failure.isUnreachable ? failedLoad : nil,
                    isReady: isReady
                ))
            }
        } else {
            hideDidYouMean()
            state.show(nil)
        }
        if engineUI.networkBlockedTab == tab.id, state.isHidden || tab.loadError == nil { engineUI.networkBlockedTab = nil }
        if !isShowingReader { webContainer.bringSubviewToFront(state) }
    }

    /// One failed load: another one is another error page.
    struct LostPageID: Hashable {
        var tab: UUID
        var failures: Int
    }

    private func prepareLostPage(_ state: PageStateView) {
        state.isCovered = { [weak self] in self?.coversLostPage ?? true }
        state.runEnded = { [weak self] in self?.updatePageState() }
    }

    /// Something lies over the error page, so the lost page waits: a menu, a sheet, the switcher,
    /// the reader, the address bar at work, Messages or a side pane, a fold or a turn under way.
    private var coversLostPage: Bool {
        presentedViewController != nil || MenuPresence.isOpen || isShowingGallery || isShowingReader || isEditingAddress
            || isPageCovered || duo.isResizing || tabsUI.galleryTransition != nil || tabsUI.swipe.isActive
    }

    // MARK: Insets

    /// Every inset change goes through here: the page and, while it shows, the reader. Values
    /// come from `updatePageInsets()`, which decides them. The top is the status bar's height
    /// (`pageStatusInset`), the same in every state of the bar.
    func applyPageInsets(obscuredBottom: CGFloat, minimumBottom: CGFloat, expandedBottom: CGFloat) {
        let top = pageStatusInset
        let obscured = UIEdgeInsets(top: top, left: 0, bottom: obscuredBottom, right: 0)
        let minimum = UIEdgeInsets(top: top, left: 0, bottom: minimumBottom, right: 0)
        let maximum = UIEdgeInsets(top: top, left: 0, bottom: expandedBottom, right: 0)
        if let tab = currentTab {
            session.pool.setInsets(for: tab, obscured: obscured, minimumViewport: minimum, maximumViewport: maximum)
            session.pool.scrollView(for: tab)?.followObscuredBottom(obscuredBottom)
            session.pool.scrollView(for: tab)?.showStatusEdgeEffect(showsStatusEdgeEffect)
        }
        engineUI.reader.setInsets(obscured: obscured, minimumViewport: minimum, maximumViewport: maximum)
        engineUI.reader.webView?.scrollView.showStatusEdgeEffect(showsStatusEdgeEffect)
        updateStatusGround()
    }

    /// The status bar's area over a page Page Appearance converted while it showed
    /// (`Tab.statusGround`): drawn here in the converted page's ground, where the page runs under
    /// the status bar (phones, the Duo's outer screen). WebKit fills that area from the page as it
    /// first showed and does not follow a conversion in place, so a darkened page kept a white
    /// strip above it (docs/decisions.md, "The status area over a page darkened in place"). In the
    /// focused pane's container, over the page, so it goes wherever the page goes (the switcher's
    /// zoom, a crossfade), and under the reader, which opens over the page with its own top. The
    /// top bar has its own band, and frameless has no clock to keep a ground for.
    func updateStatusGround() {
        let cover = engineUI.statusGround
        let color = chromeOnTop || framelessUI.isOn ? nil : currentTab?.statusGround
        let height = pageStatusInset
        guard let color, height > 0 else {
            if !cover.isHidden { cover.isHidden = true }
            return
        }
        let container = webContainer
        cover.isUserInteractionEnabled = false
        cover.autoresizingMask = [.flexibleWidth, .flexibleBottomMargin]
        // Right over the page's web view (attached after it, for another tab), so the reader, the
        // page state's sentence, the start screen, the launch cover and a crossfade's picture
        // stay above it.
        let page = currentTab.flatMap { session.pool.scrollView(for: $0)?.superview }
        if let page, page.superview === container {
            let pageIndex = container.subviews.firstIndex(of: page)
            let coverIndex = cover.superview === container ? container.subviews.firstIndex(of: cover) : nil
            if let pageIndex, coverIndex != pageIndex + 1 { container.insertSubview(cover, aboveSubview: page) }
        } else if cover.superview !== container {
            container.addSubview(cover)
        }
        let frame = CGRect(x: 0, y: 0, width: container.bounds.width, height: height)
        if cover.frame != frame { cover.frame = frame }
        if cover.backgroundColor != color { cover.backgroundColor = color }
        if cover.isHidden { cover.isHidden = false }
    }

    /// The same ground for `tab`'s live page outside the page container (the bar swipe's
    /// neighbour, `TabSwipe`), so a page darkened in place slides in without WebKit's stale fill
    /// above it; nil where none shows. Drawn once: the preview lives for one gesture.
    func statusGround(for tab: Tab, width: CGFloat) -> UIView? {
        let height = pageStatusInset
        guard !chromeOnTop, let color = tab.statusGround, height > 0 else { return nil }
        let ground = UIView(frame: CGRect(x: 0, y: 0, width: width, height: height))
        ground.isUserInteractionEnabled = false
        ground.autoresizingMask = [.flexibleWidth, .flexibleBottomMargin]
        ground.backgroundColor = color
        return ground
    }

    /// Under a bottom bar (phones, the Duo's outer screen) the page runs under the status bar, as
    /// in Safari, and its obscured top inset is the status bar: a fixed header rests just under
    /// the clock, and WebKit extends its color up behind the status bar the way Safari's does. The
    /// page's first line starts under the status bar too: that is the scroll view's safe-area
    /// adjustment (`setPageTopStart(0)`), the same height, so WebKit's own top and the scroll
    /// range's start agree and nothing needs moving after a load.
    var pageStatusInset: CGFloat { framelessUI.safeTop ?? view.safeAreaInsets.top }

    // MARK: Page commands

    func reloadPage() {
        dropLaunchCover(animated: true)
        if isShowingReader {
            engineUI.reader.webView?.reload()
        } else {
            currentTab?.reload()
        }
    }

    /// Reload Without Cache: the page and everything on it from the site again. Only where Reload
    /// itself shows (`ControlRules.reloadFromOrigin`), so never under the reader.
    func reloadPageFromOrigin() {
        guard currentRules().reloadFromOrigin else { return Haptic.nothingThere.play() }
        // On screen it looks like any reload, so `tap` says the stronger one was taken.
        Haptic.tap.play()
        dropLaunchCover(animated: true)
        currentTab?.reloadFromOrigin()
    }

    /// Find on Page: in the reader while it shows, else on the page (`Tab.beginFind`, which emits
    /// the signpost itself).
    func findOnPage(cause: PaneCause) {
        // A list of matches beside the page where the side pane can show.
        if currentRules().findInSidePane {
            openSidePane(.find, focus: true, cause: cause)
            return
        }
        if engineUI.find == nil || engineUI.find?.interaction !== findInteraction {
            engineUI.find = FindBar(on: findInteraction, over: view)
        }
        // Only this mark comes before the find bar: the keyboard that comes with it is not the page's. Plain's own
        // bars change after it, while UIKit is not putting the bar in.
        engineUI.isOpeningFind = true
        if let reader = engineUI.reader.webView {
            Signposts.signposter.emitEvent(Signposts.findOnPage)
            reader.findInteraction?.presentFindNavigator(showingReplace: false)
        } else {
            currentTab?.beginFind()
        }
        // The find bar replaces the bar; when it closes, the whole bar is back, but for frameless.
        revealChrome(.find)
        watchFindBar()
        engineUI.isOpeningFind = false
    }

    /// Puts the find bar away; `watchFindBar` sees it go.
    func closeFind() {
        // A bar UIKit lost (`FindBarWatch`) has nothing to put away, and is not asked for again.
        if engineUI.find?.watch.isLost == true { engineUI.find = nil }
        findInteraction?.dismissFindNavigator()
    }

    /// Frameless ends with Find open: the bars that come back are there to be seen and used, now.
    func closeFindForBars() {
        guard isFinding else { return }
        closeFind()
        setChromeHiddenForFind(false, animated: false)
    }

    /// The find bar replaces the page's bar while it is open (state rules §7): the pill and the
    /// buttons fade out, so the find bar never sits on top of them once the keyboard goes down,
    /// and come back when it closes.
    private func watchFindBar() {
        engineUI.findWatch?.cancel()
        setChromeHiddenForFind(true)
        // The Duo's vertical bar empties too (`ControlRules.barShown`).
        updateButtons()
        engineUI.findWatch = Task { [weak self] in
            // The find bar can take a moment to show (it rides in with the keyboard): the chrome
            // stays hidden until it has shown and closed again, or never showed within
            // `FixedChoices.findBarShowWait`.
            while !Task.isCancelled {
                try? await Task.sleep(for: FixedChoices.findBarCloseCheck)
                guard let self, !Task.isCancelled else { return }
                let isCovered = self.isEditingAddress || self.presentedViewController != nil
                let isOn = self.engineUI.find?.isStillOn(self.findInteraction, isCovered: isCovered) == true
                // Before the look below: a lost bar that is let go counts as open until then.
                if !isOn { self.engineUI.find = nil }
                // Bar gestures follow the rules, which read the find bar when they are applied.
                if self.isFindOpen != self.rules.state.isFindOpen { self.updateButtons() }
                if isOn { continue }
                self.engineUI.findWatch = nil
                self.setChromeHiddenForFind(false)
                // A tab shown meanwhile asked for the keys while Find still held them.
                self.claimKeyFocusIfFree()
                return
            }
        }
    }

    func setChromeHiddenForFind(_ hidden: Bool, animated: Bool = true) {
        let content = chromeGlass.contentView
        content.isUserInteractionEnabled = !hidden
        let alpha: CGFloat = hidden ? 0 : 1
        guard content.alpha != alpha else { return }
        // Once faded, the whole glass container hides, so the pill and the bar also leave the
        // accessibility tree: the glass exposes its controls even inside a hidden content view.
        // The gallery hides the same container; it cannot open while the find bar is up.
        if !hidden { chromeGlass.isHidden = isShowingGallery }
        // The top band holds nothing while the find bar stands in for the bar.
        duo.top.isHiddenForFind = hidden
        guard animated else {
            content.alpha = alpha
            return updateTopBandAlpha()
        }
        Motion.animate(Motion.quick, changes: { content.alpha = alpha; self.updateTopBandAlpha() }, completion: Motion.ensured(Motion.quickSpring) { [weak self] in
            guard let self, content.alpha == 0, engineUI.findWatch != nil else { return }
            chromeGlass.isHidden = true
        })
    }

    // MARK: Page menu items

    /// Desktop Site, blocking and dark pages for this site, all remembered per site. Desktop Site
    /// and blocking apply by reloading; dark pages applies at once. `desktop`, `blocking` and
    /// `darkPages` are the state rules' answer for the page (§4). Each item is named for what it
    /// controls and checked while it is on (clarity audit 20): under a menu titled Site Settings,
    /// "Turn Off … on This Site" said the same thing three ways and Desktop Site's state not at all.
    func siteMenuItems(
        for tab: Tab, url: URL, desktop showsDesktop: Bool, blocking showsBlocking: Bool, darkPages: Bool
    ) -> [UIMenuElement] {
        guard showsDesktop, let host = url.host() else { return [] }
        let isDesktop = tab.contentMode == .desktop
        let desktop = UIAction(
            title: String(localized: "Desktop Site"), image: UIImage(systemName: "desktopcomputer"), state: isDesktop ? .on : .off
        ) { [weak self, weak tab] _ in
            Signposts.signposter.emitEvent(Signposts.desktopSite)
            // A tick: the state flipped, and the menu is gone before the reload shows (haptics
            // plan, §4.2). Content Blocking and Cookie Banner Blocking tick the same way.
            Haptic.selection.play(in: self?.view)
            tab?.setContentModeOverride(isDesktop ? .mobile : .desktop)
        }
        desktop.accessibilityIdentifier = "menu.desktopSite"
        // In a private tab the choice is the private session's only (`ContentBlocker`).
        let cookies = cookieBannerMenuItems(for: tab, url: url)
        guard showsBlocking else { return [desktop] + cookies + darkPagesMenuItems(for: tab, shown: darkPages) }

        let blocking = session.isBlockingEnabled(for: url, isPrivate: tab.isPrivate)
        let isPrivate = tab.isPrivate
        let toggle = UIAction(
            title: String(localized: "Content Blocking"), image: UIImage(glyph: .contentBlocking), state: blocking ? .on : .off
        ) { [weak self, weak tab] _ in
            Haptic.selection.play(in: self?.view)
            self?.session.blocker.setBlockingEnabled(!blocking, forHost: host, isPrivate: isPrivate)
            tab?.reload()
        }
        toggle.accessibilityIdentifier = "menu.blocking"
        return [desktop, toggle] + openedPageMenuItems(for: tab, url: url, host: host, blocking: blocking)
            + privacyReportMenuItems(for: tab, blocking: blocking) + cookies
            + darkPagesMenuItems(for: tab, shown: darkPages)
    }

    /// "Open Blocked Pages", checked, under Content Blocking, only on a site where the user chose
    /// Open Anyway on a page Plain blocked (state rules §4): a tap forgets it, and the page loads
    /// again under the full lists.
    private func openedPageMenuItems(for tab: Tab, url: URL, host: String, blocking: Bool) -> [UIMenuElement] {
        let isPrivate = tab.isPrivate
        guard blocking, session.blocker.isPageOpenedAnyway(url, isPrivate: isPrivate) else { return [] }
        let item = UIAction(
            title: String(localized: "Open Blocked Pages"), image: UIImage(glyph: .openBlockedPages), state: .on
        ) { [weak self, weak tab] _ in
            Haptic.selection.play(in: self?.view)
            self?.session.blocker.forgetOpenedPage(host: host, isPrivate: isPrivate)
            tab?.reload()
        }
        item.accessibilityIdentifier = "menu.openedPages"
        return [item]
    }

    /// "Privacy Report", under Content Blocking, once Plain blocked a tracker on this page (state
    /// rules §4): a page with none, or with blocking off, has nothing to report. It opens the
    /// page's report; the last 30 days are one step further in a regular tab.
    private func privacyReportMenuItems(for tab: Tab, blocking: Bool) -> [UIMenuElement] {
        let count = tab.blockedTrackers.count
        guard blocking, count > 0 else { return [] }
        let item = UIAction(
            title: String(localized: "Privacy Report"), subtitle: String(localized: "\(count) trackers blocked"),
            image: UIImage(systemName: "checkmark.shield")
        ) { [weak self, weak tab] _ in
            guard let self, let tab else { return }
            self.showPagePrivacyReport(for: tab)
        }
        item.accessibilityIdentifier = "menu.privacyReport"
        return [item]
    }

    /// The page's Privacy Report as a sheet (`PagePrivacyReportView`).
    func showPagePrivacyReport(for tab: Tab) {
        let site = tab.url?.host().map(Self.siteName) ?? ""
        let page = PageTrackersReport(site: site, trackers: tab.blockedTrackers.sorted, isPrivate: tab.isPrivate)
        present(
            sheets.pagePrivacyReport(page, showsLast30Days: !tab.isPrivate) { [weak self] in self?.closeSheet() },
            signpost: Signposts.privacyReportOpen
        )
    }

    /// Cookie Banner Blocking for the site, checked while on (state rules §4, `cookieBanners`).
    /// Applies by reloading, like the blocking switch; a private tab keeps it for its session.
    private func cookieBannerMenuItems(for tab: Tab, url: URL) -> [UIMenuElement] {
        let item = currentRules().cookieBanners
        guard item != .hidden else { return [] }
        let isOff = item == .turnOn
        let action = UIAction(
            title: String(localized: "Cookie Banner Blocking"), image: UIImage(systemName: "bubble.left.and.exclamationmark.bubble.right"),
            state: isOff ? .off : .on
        ) { [weak self, weak tab] _ in
            guard let self, let tab else { return }
            Haptic.selection.play(in: self.view)
            self.session.cookieBanners.setOff(!isOff, for: url, isPrivate: tab.isPrivate)
            tab.reload()
        }
        action.accessibilityIdentifier = "menu.cookieBanners"
        return [action]
    }

    /// Show Reader only when the page's readerable check said yes; Hide Reader while it shows.
    func readerMenuItems(_ item: ReaderItem) -> [UIMenuElement] {
        switch item {
        case .hidden:
            return []
        case .hide:
            let hide = UIAction(title: String(localized: "Hide Reader"), image: UIImage(systemName: "doc.plaintext")) { [weak self] _ in
                Signposts.signposter.emitEvent(Signposts.readerToggle, "hide")
                self?.readerClosedByHand()
                self?.closeReader(animated: true)
            }
            hide.accessibilityIdentifier = "menu.reader"
            // On: the sheet's tile shows in the accent while the reader is open.
            hide.state = .on
            return [hide]
        case .show:
            break
        }
        let show = UIAction(title: String(localized: "Show Reader"), image: UIImage(systemName: "doc.plaintext")) { [weak self] _ in
            Signposts.signposter.emitEvent(Signposts.readerToggle, "show")
            self?.openReader()
        }
        show.accessibilityIdentifier = "menu.reader"
        return [show]
    }

    // MARK: Reader

    /// Extracts the page's article, then shows it in the reader view over the page.
    func openReader() {
        guard let tab = currentTab, let page = session.pool.webView(for: tab) else { return }
        // A page Screen Time covers has no article to show.
        guard pageContentIsReadable(tab) else { return Haptic.nothingThere.play() }
        engineUI.readerTask?.cancel()
        engineUI.readerTask = Task { [weak self, session] in
            let article = try? await session.reader.article(in: page)
            guard let self, !Task.isCancelled, self.currentTab === tab else { return }
            // The limit may have come while the article was read.
            guard let article, self.pageContentIsReadable(tab) else { return Haptic.nothingThere.play() }
            await self.presentReader(article, over: tab)
        }
    }

    /// Whether Reader and Summarize Page may read `tab`'s page: not while Screen Time covers it.
    func pageContentIsReadable(_ tab: Tab) -> Bool {
        PageContentGate.mayRead(tab.id, status: PoolScreenTimeStatus(tabs: session.tabs, pool: session.pool))
    }

    /// A saved page failed to load for want of the network (`ControlRules.opensSavedCopy`): its
    /// reader copy, if the reading list has one, opens over the error, as if the user had opened
    /// the reader. Back or Hide Reader returns to the error and its Try Again.
    func openSavedCopy(of url: URL) {
        guard let tab = currentTab, !isShowingReader, let failure = tab.loadError else { return }
        let signposter = Signposts.signposter
        let state = signposter.beginInterval(Signposts.readingListOfflineCopy)
        engineUI.readerTask?.cancel()
        engineUI.readerTask = Task { [weak self, weak tab, data] in
            defer { signposter.endInterval(Signposts.readingListOfflineCopy, state) }
            guard let copy = await data.savedCopy(for: url), let article = await Self.decodeArticle(copy) else { return }
            // Still the same failure: a new load (even one that failed another way, such as a
            // certificate warning that must stay in front) or another tab makes the copy moot.
            guard let self, let tab, !Task.isCancelled, self.currentTab === tab, !tab.isLoading,
                  tab.loadError == failure
            else { return }
            // Once the copy is on screen, say why the page reads as the reader and offer the live
            // page again.
            await self.presentReader(article, over: tab) { [weak self, weak tab] in
                self?.showToastWhenFree { [weak self, weak tab] in
                    self?.tabsUI.toast.show(String(localized: "Showing your saved copy"), button: String(localized: "Try Again")) {
                        guard let self, let tab, self.currentTab === tab else { return }
                        Signposts.signposter.emitEvent(Signposts.pageStateAction, "try again from saved copy")
                        self.closeReader(animated: true)
                        tab.load(url)
                    }
                }
            }
        }
    }

    @concurrent
    nonisolated private static func decodeArticle(_ data: Data) async -> ReaderArticle? {
        try? JSONDecoder().decode(ReaderArticle.self, from: data)
    }

    /// Puts `article` in the reader view over `tab`'s page; `shown` runs once it is on screen.
    private func presentReader(_ article: ReaderArticle, over tab: Tab, shown: (() -> Void)? = nil) async {
        framelessUI.isOn ? pauseFrameless(.reader) : expandChrome(animated: true)
        let reader = engineUI.reader
        reader.onOpenLink = { [weak self] url in
            guard let self, let tab = self.currentTab else { return }
            self.closeReader(animated: true)
            tab.load(url)
        }
        reader.onShown = { [weak self] in
            self?.updateButtons()
            shown?()
        }
        reader.prepare(
            pool: session.pool, isPrivate: tab.isPrivate, profile: tab.profileID, in: webContainer, scrollDelegate: self
        )
        // A tap on the status bar scrolls the reader, not the page under it.
        session.pool.scrollView(for: tab)?.scrollsToTop = false
        updatePageInsets()
        try? await reader.show(article)
        updateButtons()
    }

    /// Back to the page under the reader.
    func closeReader(animated: Bool) {
        engineUI.readerTask?.cancel()
        engineUI.readerTask = nil
        guard isShowingReader else { return }
        engineUI.reader.close(animated: animated)
        if let tab = currentTab { session.pool.scrollView(for: tab)?.scrollsToTop = true }
        updateButtons()
        updatePageInsets()
    }
}

// MARK: - Observing a tab

/// The tab values the chrome shows, compared to find what changed.
struct TabSnapshot: Equatable {
    var url: URL?
    var title: String
    var isLoading: Bool
    var canGoBack: Bool
    var canGoForward: Bool
    var security: SecurityState
    var loadError: LoadError?
    var loadFailures: Int
    var isAwaitingResubmit: Bool
    /// The page is in a language the user doesn't read (Translate Page applies).
    var canTranslate: Bool
    /// Translated text is on screen (the pill's "Translated —").
    var isTranslated: Bool
    /// What page appearance does on the page, and the document that said so.
    var darkPages: DarkPagesState
    var darkPagesDocument: String?
    /// The status area's ground over a page converted in place (`Tab.statusGround`).
    var statusGround: UIColor?
    /// The tab's page is its post frame (`Tab.showsPostFrame`).
    var showsPostFrame: Bool
    /// The page's zoom and desktop site: Plain Team's cards show both beside the page.
    var zoomPercent: Int
    var contentMode: ContentMode

    init(_ tab: Tab) {
        showsPostFrame = tab.showsPostFrame
        zoomPercent = tab.zoomPercent
        contentMode = tab.contentMode
        url = tab.url
        title = tab.title
        isLoading = tab.isLoading
        canGoBack = tab.canGoBack
        canGoForward = tab.canGoForward
        security = tab.security
        loadError = tab.loadError
        loadFailures = tab.loadFailures
        isAwaitingResubmit = tab.isAwaitingResubmit
        canTranslate = tab.translationTarget != nil && tab.translation == .original
        isTranslated = tab.translation == .translated
        darkPages = tab.darkPages
        darkPagesDocument = tab.darkPagesDocument
        statusGround = tab.statusGround
    }

    /// The load failed and nothing newer is loading.
    var isFailed: Bool { loadError != nil && !isLoading }

    /// The address the pill shows: the page's, or the one a failed load tried (`pageAddress`).
    var shownAddress: URL? {
        if isFailed, let tried = loadError?.url { return tried }
        return url
    }
}

/// Calls `changed` when the tab's observed state changes, at most once per main run loop turn
/// however many properties changed, with the values before and after. The first call (old nil)
/// is immediate. Observation instead of KVO: `Tab` is `@Observable`, and changes arrive only a
/// few times per navigation (progress goes through `Tab.onProgress`).
final class TabObservation {
    private weak var tab: Tab?
    private let changed: (TabSnapshot?, TabSnapshot) -> Void
    private var last: TabSnapshot?
    private var isCancelled = false

    init(_ tab: Tab, changed: @escaping (TabSnapshot?, TabSnapshot) -> Void) {
        self.tab = tab
        self.changed = changed
        track()
    }

    func cancel() {
        isCancelled = true
    }

    private func track() {
        guard !isCancelled, let tab else { return }
        let snapshot = withObservationTracking {
            TabSnapshot(tab)
        } onChange: { [weak self] in
            Task { @MainActor in self?.track() }
        }
        guard snapshot != last else { return }
        let old = last
        last = snapshot
        changed(old, snapshot)
    }
}

// MARK: - Prompts one at a time

/// The engine's questions wait for each other, so two never fight for the screen.
final class PromptQueue {
    private var isBusy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        guard isBusy else {
            isBusy = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    func release() {
        if waiting.isEmpty {
            isBusy = false
        } else {
            waiting.removeFirst().resume()
        }
    }
}

/// The key of `UIScrollView.autoFillBarRoom`.
@MainActor private var autoFillBarRoomKey: UInt8 = 0

extension UIScrollView {
    /// Makes the page's scroll range end above the resting chrome: `obscuredContentInsets` places
    /// fixed footers and the viewport, but leaves the range at the safe area, so without this the
    /// page's last lines would stay under the expanded bar. Set with the obscured inset, once per
    /// rest, never per frame: a range change, not a relayout.
    func followObscuredBottom(_ obscuredBottom: CGFloat) {
        let room = autoFillBarRoom
        let system = adjustedContentInset.bottom - contentInset.bottom
        let bottom = max(0, obscuredBottom - system) + room
        guard abs(contentInset.bottom - bottom) > 0.5 else { return }
        contentInset.bottom = bottom
    }

    /// Room at the end of the page's scroll range while the AutoFill bar floats over the keyboard,
    /// as tall as the bar: the page's last controls (a checkout's Pay button) can scroll clear of
    /// it. Kept apart from the chrome's inset (`followObscuredBottom` adds it), so a rest of the
    /// chrome while the bar shows keeps it, and taking it away leaves the chrome's inset alone.
    var autoFillBarRoom: CGFloat {
        get { (objc_getAssociatedObject(self, &autoFillBarRoomKey) as? NSNumber).map { CGFloat($0.doubleValue) } ?? 0 }
        set {
            let old = autoFillBarRoom
            guard abs(old - newValue) > 0.5 else { return }
            objc_setAssociatedObject(self, &autoFillBarRoomKey, NSNumber(value: Double(newValue)), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            contentInset.bottom = max(0, contentInset.bottom - old + newValue)
        }
    }

    /// Keeps a page that WebKit put at its top under a floating top bar, not behind it. WebKit's
    /// top for a page is its obscured top inset: a load's first paint, a history restore and a
    /// page's own `scrollTo(0, 0)` move the scroll view to exactly minus that inset
    /// (`-[WKWebView _initialContentOffsetForScrollView]`), and under the top bar that inset is the
    /// band as drawn (`pageObscuredTop`), short of the expanded bar mid-collapse or with the strip
    /// tucked. The page's top rests lower,
    /// at the scroll range's start under the expanded bar (`setPageTopStart`), so a move to
    /// WebKit's top that no finger made goes on to there, in the same pass, before anything is
    /// drawn. Moves under the finger, a fling's coast and a bounce are the reader's own and are
    /// left alone, and so is a page already there (`previousY`, the offset this scroll view had
    /// at its last callback, nil for none): a horizontal scroll or a zoom's end at a top the
    /// reader left is no move to the top. Returns true when it moved the page.
    ///
    /// A move that came up from just below (`FixedChoices.pageTopEaseReach`) while the page was
    /// already moving up (`stepBefore`, the page's step at the callback before, upward) is the
    /// last frame of a page's smooth scroll to its top (`scrollTo({top: 0, behavior: "smooth"})`,
    /// which WebKit animates to its own top): the page goes on to the range's start in the scroll
    /// view's own animated move, so the scroll eases into its rest instead of stepping the bar's
    /// height in one frame. A load, a restore or a jump comes from farther, from above, or from a
    /// page at rest, and still lands at once, before anything is drawn; so does every move under
    /// Reduce Motion.
    func keepPageTopUnderBar(webKitTop: CGFloat, previousY: CGFloat?, stepBefore: CGFloat? = nil) -> Bool {
        let start = -adjustedContentInset.top
        guard start < -webKitTop - 0.5, abs(contentOffset.y + webKitTop) < 0.01,
              previousY.map({ abs($0 - contentOffset.y) >= 0.01 }) ?? true,
              !isTracking, !isDecelerating, !isZooming, !isZoomBouncing else { return false }
        let reach = CGFloat(FixedChoices.pageTopEaseReach)
        if !Motion.prefersCrossfade, let previousY, let stepBefore,
           previousY > contentOffset.y, previousY - contentOffset.y <= reach, stepBefore < -0.01, -stepBefore <= reach {
            setContentOffset(CGPoint(x: contentOffset.x, y: start), animated: true)
        } else {
            contentOffset.y = start
        }
        return true
    }

    /// The scroll view moves for the reader: a finger, a fling's coast or a bounce, a pinch.
    var isMovedByReader: Bool { isTracking || isDragging || isDecelerating || isZooming || isZoomBouncing }

    /// Puts a page back at its rest while a resize holds it at its top (`PageScrollMark.holdsTop`):
    /// WebKit lays a page out again when its pane or window changes size (a split opening, ending
    /// or coming back, a fold, a web view moving to another pane) and leaves it a little off its
    /// rest, near its own top (logged on the Duo's inner screen with the strip: rest -118, after a
    /// split opened -84.5 and -74.67); `keepPageTopUnderBar` answers only a move to exactly
    /// WebKit's top. Returns true when it moved the page.
    func holdPageTop() -> Bool {
        let start = -adjustedContentInset.top
        guard abs(contentOffset.y - start) > 0.5 else { return false }
        contentOffset.y = start
        return true
    }

    /// No scroll edge effect where Plain's chrome floats: the page runs under the bottom pill and
    /// under the inner screen's top bar, and the glass's own dense tint keeps the controls readable
    /// (owner's rule: no band, docs/decisions.md). The top one would otherwise blur and dim a band
    /// under the status row while reading, after the bar has gone. Set where the scroll view is
    /// attached, once; a scroll view whose effects are hidden is left alone.
    func hideChromeEdgeEffects() {
        if !bottomEdgeEffect.isHidden { bottomEdgeEffect.isHidden = true }
        if !topEdgeEffect.isHidden { topEdgeEffect.isHidden = true }
    }

    /// The system's top edge effect under a status bar that spans the page (phones, the Duo's
    /// outer screen), where the page now runs under the status bar: its soft blur keeps the clock
    /// readable over the page's text, as in Safari. It covers the scroll view's top inset, which
    /// there is the status bar alone (the safe area), never Plain's chrome. Off under the inner
    /// screen's top bar, whose inset is the bar's (`hideChromeEdgeEffects`). Set with the insets.
    func showStatusEdgeEffect(_ show: Bool) {
        if topEdgeEffect.isHidden == show { topEdgeEffect.isHidden = !show }
    }
}

/// A page scroll view as it was at its last scroll callback (`BrowserViewController.pageMarks`).
/// One per scroll view, updated in place on every callback: no allocation and no map write while
/// a page scrolls.
@MainActor
final class PageScrollMark {
    /// The scroll view's size (its pane's) and the page's.
    struct Layout: Equatable {
        let size: CGSize
        let contentSize: CGSize

        @MainActor init(_ scrollView: UIScrollView) {
            size = scrollView.bounds.size
            contentSize = scrollView.contentSize
        }

        /// The page is as wide as its scroll view: WebKit has laid it out for this width at its
        /// fitting scale (not zoomed in, nothing wider than the viewport).
        var fitsWidth: Bool { abs(contentSize.width - size.width) <= 1 }
    }

    private(set) var offsetY: CGFloat
    /// The offset at the callback before the last: with `offsetY`, the page's last step, which
    /// tells a move already under way (a smooth scroll) from a page at rest.
    private(set) var previousOffsetY: CGFloat = 0
    /// When the last callback came (`CACurrentMediaTime`): a step is part of a move under way only
    /// if the next callback follows within a few frames.
    private(set) var time: CFTimeInterval = 0
    private(set) var layout: Layout
    /// At its rest under the chrome (`-adjustedContentInset.top`), or pulled above it.
    private(set) var atTop: Bool
    /// The strip's share this page allows under a top bar with a strip, nil elsewhere
    /// (`BrowserViewController.stripReveal(_:for:keeping:)`).
    private(set) var stripReveal: CGFloat?
    /// The page rested at its top when its scroll view changed width (a pane or window resize),
    /// and WebKit's relayout for that size is not through: a move the reader did not make within
    /// the chrome's height of its rest is the layout's, and the page goes back to its rest
    /// (`UIScrollView.holdPageTop`) with the strip's share it had. Ends with a move of the reader
    /// (finger, coast, bounce, pinch), a move farther than the chrome (the page's own: a restored
    /// position, an anchor), the turn of the run loop in which the relayout landed (the page fits
    /// its new width), or at the latest `FixedChoices.pageTopHoldLimit`. Never set without a
    /// resize, so a page's own scroll at the top (a smooth scroll, an accordion's jump) is left
    /// alone.
    var holdsTop = false
    /// Which resize the hold is for: a release meant for an older one leaves it alone.
    private(set) var holdGeneration = 0
    /// While held: the page fitted its width before the resize, so the relayout has landed only
    /// once it fits the new one.
    private(set) var fittedAtResize = false

    init(_ scrollView: UIScrollView, layout: Layout, stripReveal: CGFloat?, hold: (generation: Int, fitted: Bool)?) {
        // The first step reads as none: the page is where it was first seen.
        offsetY = scrollView.contentOffset.y
        self.layout = layout
        atTop = false
        update(scrollView, layout: layout, stripReveal: stripReveal, hold: hold)
    }

    /// The scroll view as it is now (read the old values first).
    func update(_ scrollView: UIScrollView, layout: Layout, stripReveal: CGFloat?, hold: (generation: Int, fitted: Bool)?) {
        previousOffsetY = offsetY
        offsetY = scrollView.contentOffset.y
        time = CACurrentMediaTime()
        self.layout = layout
        atTop = offsetY <= -scrollView.adjustedContentInset.top + 0.5
        self.stripReveal = stripReveal
        holdsTop = hold != nil
        holdGeneration = hold?.generation ?? 0
        fittedAtResize = hold?.fitted ?? false
    }
}
#endif
