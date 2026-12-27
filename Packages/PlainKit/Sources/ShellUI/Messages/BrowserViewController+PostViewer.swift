#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import Observation
import PerfSignposts
import TabGalleryUI
import UIKit
import WebEngine
import os

/// The post viewer's state on one browser window (docs/research/post-viewing.md): the page on
/// screen, the one kept warm after a close, and the zoom's bookkeeping. The pages are tabs of
/// the pool's that are in no list (`EngineTabs.makeDetachedTab`); the pool owns their web views.
final class PostViewerShellState: Observable {
    private let registrar = ObservationRegistrar()
    private var _rules = PostViewerState()
    var rules: PostViewerState {
        get {
            registrar.access(self, keyPath: \.rules)
            return _rules
        }
        set {
            let phase = _rules.phase
            registrar.withMutation(of: self, keyPath: \.rules) { _rules = newValue }
            if newValue.phase != phase { onCoverChange() }
        }
    }
    /// The viewer came, went or changed place: the chat it covers follows.
    var onCoverChange: () -> Void = {}
    /// It lies over the full window's Messages, or a fold is about to put it there. Not one opened
    /// late for a pane that has gone since: that one is behind the chat.
    var coversMessages: Bool { placement == .overMessages || leavesWithMessages }
    var view: PostViewerView?
    /// The page on screen.
    var tab: Tab?
    var post: MessagesPost?
    var content: FramedPost?
    var placement = PostViewerPlacement.overMessages {
        didSet { if placement != oldValue { onCoverChange() } }
    }
    /// True when the viewer opened beside Messages in the side pane (or was carried there on
    /// unfold), so it leaves when Messages leaves the pane. False when a late card answer opened
    /// the viewer in `.pageArea` after Messages had already left the pane.
    var leavesWithMessages = false {
        didSet { if leavesWithMessages != oldValue { onCoverChange() } }
    }
    weak var source: MessagesViewController?
    var observation: TabObservation?
    /// Watches for the page having something to show (the cover drops, the ready interval ends).
    var readyWatch: Task<Void, Never>?
    /// The page has something to show: the cover goes as soon as the viewer itself is on screen.
    var isPageReady = false
    var readyInterval: OSSignpostIntervalState?
    /// The closing zoom while a swipe down drives it.
    var closing: TabGalleryTransition?
    /// The closed Duo's column as the chat at rest shows it, over the chat while a zoom runs.
    var columnPicture: UIView?
    /// Side-pane ticket captured when the current viewer finished opening (after any room change),
    /// so a pop-up replay from an earlier warm lifecycle cannot predate a newer automatic close.
    var openedTicket: IntentGate.Ticket?
    /// True while `.closing` was started automatically by `postViewerLeavesWithMessages()`
    /// (not by the user's explicit Close or swipe down).
    var isClosingAutomatically = false
    /// Side-pane ticket at the moment an automatic close started (`closePostViewer(automatic: true)`).
    /// Only a pop-up replay whose ticket predates this marker was requested before the close.
    var automaticCloseTicket: IntentGate.Ticket?
    /// The page closed last, alive and paused in `warmHolder` until its time is up.
    var warmTab: Tab?
    /// True when `warmTab` came from an automatic `postViewerLeavesWithMessages()` close rather
    /// than a person's explicit dismissal.
    var warmClosedAutomatically = false
    /// Opening and automatic-close ticket bounds carried onto `warmTab` from its automatic close.
    var warmOpenedTicket: IntentGate.Ticket?
    var warmAutomaticCloseTicket: IntentGate.Ticket?
    var warmHolder: UIView?
    var warmExpiry: Task<Void, Never>?
    /// Bumped at every open and close, so a late end of an older one is ignored.
    var generation = 0
    #if DEBUG
    /// The page's navigations when "Open as Tab" was tapped, and after the tab showed: equal
    /// means the promotion loaded nothing (the UI test reads `postViewer.promoted`'s value).
    var promotedNavigations: (before: Int, after: Int)?
    /// When the card was tapped: the UI test reads the tap-to-ready time (`postViewer.ready`).
    var tappedAt: ContinuousClock.Instant?
    var markers: [String: UIView] = [:]
    /// Test hook fired when an opening or closing fade commits its phase transition.
    var debugOnPhaseChange: ((PostViewerPhase) -> Void)?
    #endif
}

extension BrowserViewController {
    private var viewerUI: PostViewerShellState { messagesUI.viewer }

    /// Whether the post viewer is on screen (opening, shown or closing).
    var isShowingPostViewer: Bool { viewerUI.rules.phase != .closed }

    /// The viewer's page, or nil: the tab is in no list, so nothing else may treat it as one.
    func isPostViewerTab(_ tab: Tab) -> Bool { tab === viewerUI.tab || tab === viewerUI.warmTab }

    // MARK: Open

    /// A card was tapped: its post opens in the viewer, over the chat. From Messages'
    /// full-screen surface the viewer grows out of the card (the switcher's card-to-page zoom);
    /// with Messages in the side pane it takes the page area beside the chat, in a fade.
    /// - Returns: false when the card is not a post Post View shows (an ordinary link: a tab).
    @discardableResult
    func openPostViewer(
        _ post: MessagesPost, from controller: MessagesViewController, cause: PaneCause
    ) -> Bool {
        guard let content = FramedPost(post.card) else { return false }
        let state = messagesUI
        let viewer = viewerUI
        _ = finishAutomaticPostViewerCloseIfNeeded()
        let key = PostViewerKey(message: post.message, url: content.url)
        let how = viewer.rules.open(key, now: Date())
        if how == .refused { return true }
        let overMessages = controller === state.surface && isMessagesSurfaceOpen
        let placement = PostViewerPlacement(messagesInSidePane: !overMessages)
        let signposter = Signposts.signposter
        let label = how == .reuseWarm ? "warm" : how == .replace ? "replace" : "load"
        let interval = signposter.beginInterval(Signposts.postViewerOpen, id: signposter.makeSignpostID(), "\(label, privacy: .public)")
        let firstFrame = signposter.beginInterval(Signposts.postViewerOpenFirstFrame, id: signposter.makeSignpostID())
        endPostViewerReady("left")
        viewer.readyInterval = signposter.beginInterval(Signposts.postViewerReady, id: signposter.makeSignpostID(), "\(label, privacy: .public)")
        viewer.generation += 1
        let generation = viewer.generation
        controller.view.endEditing(true)

        // The page: the one kept warm for this very card, else a new one.
        let tab: Tab
        var reused = false
        switch how {
        case .reuseWarm:
            viewer.warmExpiry?.cancel()
            viewer.warmExpiry = nil
            if let warm = viewer.warmTab, warm.showsPostFrame, warm.postFrame?.post == content {
                tab = warm
                reused = true
            } else {
                // The person had gone on from the post to another page: the card shows its post.
                releasePostViewerPage(viewer.warmTab)
                tab = session.tabs.makeDetachedTab()
            }
            viewer.warmTab = nil
            viewer.warmClosedAutomatically = false
            viewer.warmOpenedTicket = nil
            viewer.warmAutomaticCloseTicket = nil
        case .replace:
            releasePostViewerPage(viewer.tab)
            tab = session.tabs.makeDetachedTab()
        case .load(let dropsWarm):
            if dropsWarm { dropWarmPostViewerPage("replaced") }
            tab = session.tabs.makeDetachedTab()
        case .refused:
            return true
        }
        PostFrames.detached.insert(tab.id)
        viewer.tab = tab
        viewer.post = post
        viewer.content = content
        viewer.placement = placement
        viewer.leavesWithMessages = placement == .pageArea && isMessagesInPane
        viewer.source = controller
        viewer.openedTicket = sidePaneUI.ticket()
        #if DEBUG
        viewer.promotedNavigations = nil
        viewer.tappedAt = .now
        postViewerMarker("postViewer.ready").accessibilityValue = "waiting"
        debugShowWebsiteAfterOpening(generation)
        debugWidenAfterOpening(generation)
        debugNarrowUnderSheet(generation)
        #endif

        let viewerView = viewer.view ?? makePostViewerView()
        viewer.view = viewerView
        viewerView.alpha = 1
        viewerView.isHidden = false
        // Over Messages it is the screen; beside the pane the chat and the bar stay in reach,
        // for VoiceOver too.
        viewerView.accessibilityViewIsModal = placement == .overMessages
        view.addSubview(viewerView)
        placePostViewer(viewerView, placement)
        // The page it covers gives up the keys (beside the chat it is under the viewer).
        messagesTakesTheKeys()
        // Beside the pane it starts under the whole bar: a bar the page had collapsed comes
        // back, so no strip of the page shows between them.
        if placement == .pageArea { revealWholeBar(.postViewer) }
        updatePostViewerAccessibility()
        viewerView.layoutIfNeeded()
        let picture = controller.postPicture(for: post.message)
        // Kept warm and done loading: closed while it still loaded, it waits as a new one does.
        let isReady = reused && tab.postFrame.map { $0.phase != .loading && $0.phase != .idle } == true
        let pageSize = viewerView.pageContainer.bounds.size
        func makeCover() -> PostFrameView {
            PostFrameView.standIn(for: content, picture: picture, size: pageSize, top: 0, bottom: view.safeAreaInsets.bottom, waits: !isReady)
        }
        if !reused { session.pool.framePost(content, in: tab) }
        viewerView.setCover(isReady ? nil : makeCover())
        session.pool.attach(tab, to: viewerView.pageContainer)
        viewerView.keepCoverOnTop()
        watchPostViewerPage(tab, isReady: isReady)

        switch placement {
        case .pageArea:
            // The pane gives the page area its room, as it did for a post's tab (gated via
            // `LateWork` when deferred, so Full Width stays while the post viewer still opens; F6).
            switch cause {
            case .user:
                givePageItsRoom(for: .post, cause: .user)
            case .late(let ticket, let door):
                sidePaneUI.finish(LateWork(ticket: ticket), door: door, content: {}, pane: {
                    self.givePageItsRoom(for: .post, cause: .late(ticket, door: door))
                })
            }
            viewer.openedTicket = sidePaneUI.ticket()
            placePostViewer(viewerView, placement)
            // Beside the chat: nothing to zoom from across the divider. A fade (ui-motion §4.2).
            signposter.endInterval(Signposts.postViewerOpenFirstFrame, firstFrame)
            viewerView.alpha = 0
            UIView.animate(withDuration: Motion.crossfadeDuration, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                viewerView.alpha = 1
            } completion: { [weak self] _ in
                signposter.endInterval(Signposts.postViewerOpen, interval)
                // Ended already by a tap on the viewer (`postViewerEndOpeningNow`): nothing to do.
                guard let self, self.viewerUI.generation == generation, self.viewerUI.rules.phase == .opening else { return }
                self.viewerUI.rules.openEnded(landed: true)
                #if DEBUG
                self.viewerUI.debugOnPhaseChange?(.shown)
                #endif
                UIAccessibility.post(notification: .screenChanged, argument: viewerView)
            }
        case .overMessages:
            guard state.zoom == nil else {
                // Another zoom runs (it cannot from a tap, but never two at once): no motion.
                signposter.endInterval(Signposts.postViewerOpenFirstFrame, firstFrame)
                signposter.endInterval(Signposts.postViewerOpen, interval)
                viewer.rules.openEnded(landed: true)
                return true
            }
            // The live viewer loads under the moving picture of it. A page that is ready
            // has it too: the zoom lands on the card's picture, which then fades off the post.
            if isReady { viewerView.setCover(makeCover()) }
            viewerView.isHidden = true
            let standIn = PostViewerView.standIn(
                url: content.url, cover: makeCover(), size: viewerView.bounds.size,
                safeTop: view.safeAreaInsets.top
            )
            state.zoomGeneration += 1
            let zoomGeneration = state.zoomGeneration
            holdColumnBesidePost(over: controller.view)
            let source = MessagesZoomSource(controller)
            state.zoomSource = source
            let transition = TabGalleryTransition(
                itemID: post.message, source: source, container: view, snapshot: standIn,
                pageFrame: viewerView.frame, contentTop: view.safeAreaInsets.top + PostViewerView.headerHeight, from: .gallery,
                fades: controller.postFrame(for: post.message, in: view) == nil,
                signposts: (Signposts.postViewerOpen, Signposts.postViewerOpenFirstFrame),
                interval: interval, firstFrameInterval: firstFrame
            ) { [weak self] end in
                self?.postViewerOpenEnded(at: end, zoomGeneration: zoomGeneration, generation: generation)
            }
            state.zoom = transition
            transition.run()
        }
        return true
    }

    private func postViewerOpenEnded(at end: TabGalleryTransition.End, zoomGeneration: Int, generation: Int) {
        let state = messagesUI
        let viewer = viewerUI
        guard zoomGeneration == state.zoomGeneration else { return }
        state.zoom = nil
        state.zoomSource = nil
        releaseColumnBesidePost()
        guard generation == viewer.generation, let viewerView = viewer.view else { return }
        switch end {
        case .page:
            viewer.rules.openEnded(landed: true)
            viewerView.isHidden = false
            // In front again, and where the page is now: the screen may have turned under the zoom.
            placePostViewer(viewerView, viewer.placement)
            dropPostViewerCoverIfReady()
            // The window changed sides while the zoom ran: Messages, and the post with it,
            // follows the layout first, so VoiceOver lands on the viewer where it now is.
            messagesFollowLayout()
            // Carried beside the pane, the carry has spoken already.
            if viewer.view === viewerView, !viewerView.isHidden, viewer.placement == .overMessages {
                UIAccessibility.post(notification: .screenChanged, argument: viewerView)
            }
            return
        case .gallery:
            // Turned back to the card mid-way: the page that had begun to load goes.
            viewer.rules.openEnded(landed: false)
            endPostViewerReady("left")
            let tab = viewer.tab
            clearPostViewer()
            releasePostViewerPage(tab)
        }
        // The window changed sides while the zoom ran: Messages follows the layout now.
        messagesFollowLayout()
    }

    // MARK: The page

    private func makePostViewerView() -> PostViewerView {
        let viewerView = PostViewerView()
        viewerView.onClose = { [weak self] in self?.closePostViewer() }
        viewerView.onOpenAsTab = { [weak self] in self?.promotePostViewer(cause: .user) }
        viewerView.onBack = { [weak self] in
            // The full site's first page goes back to the post frame it came from.
            guard let tab = self?.messagesUI.viewer.tab, !tab.returnToPostFrame() else { return }
            tab.goBack()
        }
        viewerView.onShare = { [weak self] source in self?.sharePostViewer(from: source) }
        viewerView.onCopyLink = { [weak self] in self?.copyPostViewerLink() }
        viewerView.dismissPan.addTarget(self, action: #selector(postViewerPanned(_:)))
        return viewerView
    }

    /// Where the viewer sits in the window: the page area, as a page fills it. Over Messages'
    /// surface it is the window's whole height, between the page's own sides: on the closed Duo it
    /// ends where the vertical bar's column starts, and the chat's paper stays under the bar.
    func postViewerFrame(_ placement: PostViewerPlacement) -> CGRect {
        let page = pageClip.convert(pageClip.bounds, to: view)
        switch placement {
        case .overMessages: return CGRect(x: page.minX, y: 0, width: page.width, height: view.bounds.height)
        case .pageArea: return page
        }
    }

    /// The part of the window beside a post over the chat: the closed Duo's column, nil elsewhere.
    private var columnBesidePost: CGRect? {
        let page = postViewerFrame(.overMessages)
        let whole = view.bounds
        if page.minX > 0 { return CGRect(x: 0, y: 0, width: page.minX, height: whole.height) }
        return page.maxX < whole.width ? CGRect(x: page.maxX, y: 0, width: whole.width - page.maxX, height: whole.height) : nil
    }

    /// The chat grows with the post and would run into the column, then be gone as the zoom lands:
    /// while it runs, the column keeps the picture of the chat at rest, under the moving post.
    private func holdColumnBesidePost(over chat: UIView) {
        releaseColumnBesidePost()
        guard chat.superview === view, let column = columnBesidePost,
              let picture = chat.resizableSnapshotView(from: chat.convert(column, from: view), afterScreenUpdates: false, withCapInsets: .zero)
        else { return }
        picture.frame = column
        picture.isUserInteractionEnabled = false
        picture.accessibilityElementsHidden = true
        view.insertSubview(picture, aboveSubview: chat)
        viewerUI.columnPicture = picture
    }

    private func releaseColumnBesidePost() {
        viewerUI.columnPicture?.removeFromSuperview()
        viewerUI.columnPicture = nil
    }

    /// Places the viewer: its frame, its header's start and its place among the window's views.
    /// Beside the pane it lies under the top bar as a page does, and the bar stays in reach
    /// (the switcher or another tab from the bar closes the viewer: state-rules, "The post
    /// viewer"). Its header starts below the whole bar, and its own paper fills the space above,
    /// so a bar that collapses, tucks its strip or springs back never shows the page under the
    /// post, nor hands it a touch.
    private func placePostViewer(_ viewerView: PostViewerView, _ placement: PostViewerPlacement) {
        let frame = postViewerFrame(placement)
        if viewerView.frame != frame { viewerView.frame = frame }
        var reserve: CGFloat?
        if placement == .pageArea, !duo.top.band.isHidden, duo.top.band.superview === view {
            reserve = max(0, duo.top.bandHeight.constant - frame.minY)
        }
        if viewerView.topReserve != reserve { viewerView.topReserve = reserve }
        stackPostViewer(viewerView, placement)
    }

    /// Where the viewer sits among the window's views. Over Messages it is the screen: in front
    /// of everything. Beside the pane it is the page area's, as a page: just over the pages,
    /// under the bar's band, its strip, the bar's controls, and the pane and its divider, so
    /// Full Width or a drag of the divider covers it as it covers the page.
    private func stackPostViewer(_ viewerView: PostViewerView, _ placement: PostViewerPlacement) {
        switch placement {
        case .overMessages:
            if view.subviews.last !== viewerView { view.bringSubviewToFront(viewerView) }
        case .pageArea:
            let below = panes.view
            guard below.superview === view,
                  let index = view.subviews.firstIndex(of: below), view.subviews.firstIndex(of: viewerView) != index + 1
            else { return }
            view.insertSubview(viewerView, aboveSubview: below)
        }
    }

    /// A post shows over the chat, at rest or still fading in: when the window widens, it can go
    /// with Messages. Its place follows the layout in every phase but its zoom (whose end carries
    /// it) and its close (asked for already), both ways: a fold brings it over Messages whatever
    /// its phase (`layoutPostViewer`), so an unfold must take it back (second round 8: a resize
    /// there and back during the opening fade lost the post).
    var postViewerCanMoveBesidePane: Bool {
        let viewer = viewerUI
        let phase = viewer.rules.phase
        guard phase == .shown || phase == .opening, viewer.placement == .overMessages, messagesUI.zoom == nil,
              let viewerView = viewer.view, viewerView.superview === view
        else { return false }
        return !viewerView.isHidden
    }

    /// The window widened with a post open over the chat (an unfold, an iPad resize, or either
    /// during the card's zoom, at its end): the post goes with Messages into the page area beside
    /// the pane, where one opened there shows (`messages-placement.md`, "Unfold with Messages
    /// open": what was on screen is kept). The caller has already given that area its room (the
    /// pane at its rest width, the first page focused in a split), before the layout, so nothing
    /// waits on the resize; each layout pass places the viewer from here on (`layoutPostViewer`).
    /// - Returns: false when there is no post over the chat to carry, or no pane to sit beside.
    func carryPostViewerBesidePane() -> Bool {
        guard postViewerCanMoveBesidePane, isMessagesInPane, let viewerView = viewerUI.view else { return false }
        viewerUI.placement = .pageArea
        viewerUI.leavesWithMessages = true
        // Beside the pane the chat and the bar stay in reach, for VoiceOver too.
        viewerView.accessibilityViewIsModal = false
        updateDuoLayout()
        placePostViewer(viewerView, .pageArea)
        // It starts under the whole bar: a collapsed one comes back (as when one opens here).
        revealWholeBar(.postViewer)
        updatePostViewerAccessibility()
        view.setNeedsLayout()
        // VoiceOver lands on the post where it is now (the surface's leaving spoke before). Still
        // fading in, the opening's own end speaks for it, once.
        if viewerUI.rules.phase == .shown { UIAccessibility.post(notification: .screenChanged, argument: viewerView) }
        return true
    }

    /// What VoiceOver reaches follows what is drawn. A post beside the pane covers its page: the
    /// page leaves the accessibility tree while it does. A pane with the whole width covers the
    /// post: the post leaves it then, as the pages do (`applySidePaneLayout`). Derived on every
    /// layout pass and when the viewer goes, so nothing is left hidden after it.
    func updatePostViewerAccessibility() {
        let viewer = viewerUI
        let viewerView = viewer.view
        let beside = viewer.placement == .pageArea && viewer.rules.phase != .closed
            && viewerView?.superview === view && viewerView?.isHidden == false
        let underPane = beside && sidePaneUI.isRequested && duo.layout?.sidePaneTakesOver == true && !sidePaneUI.revealsPage
        if let viewerView, viewerView.accessibilityElementsHidden != underPane { viewerView.accessibilityElementsHidden = underPane }
        for (index, slot) in panes.slots.enumerated() {
            let covered = beside && index == session.tabs.focusedPane
            if slot.clip.accessibilityElementsHidden != covered { slot.clip.accessibilityElementsHidden = covered }
        }
    }

    /// Messages left the screen beside the page (the pane shows another section, or closed): a
    /// post beside the chat is Messages', and goes with it, as Done takes it on a phone. At rest
    /// or still fading in, it fades as its Close does; already closing, it runs on.
    func postViewerLeavesWithMessages() {
        let viewer = viewerUI
        guard viewer.placement == .pageArea, viewer.leavesWithMessages else { return }
        switch viewer.rules.phase {
        case .closed, .closing: return
        case .shown: closePostViewer(automatic: true)
        case .opening where messagesUI.zoom == nil:
            // Still fading in beside the pane: the opening ends where it is (no new focus to
            // speak of), and the Close fade leaves from the opacity drawn (ui-motion §4.3).
            // Its generation moves on, so the fade-in's end does nothing.
            viewer.rules.openEnded(landed: true)
            closePostViewer(automatic: true)
        case .opening:
            dismissPostViewer()
        }
    }

    /// The window was laid out: the viewer follows its place (a fold, a divider's move).
    func layoutPostViewer() {
        updatePostViewerAccessibility()
        let viewer = viewerUI
        // Turned or folded under the zoom: the column is somewhere else now.
        if let picture = viewer.columnPicture, picture.frame != columnBesidePost { releaseColumnBesidePost() }
        guard let viewerView = viewer.view, viewerView.superview === view, messagesUI.zoom == nil else { return }
        if viewer.placement == .pageArea, viewer.leavesWithMessages, !isMessagesInPane {
            guard isMessagesSurfaceOpen else {
                // Messages left the screen beside the page (the pane shows another section, or
                // closed): the post goes with it (`postViewerLeavesWithMessages`). Before, it
                // filled the window over whatever was there (second round 5).
                return postViewerLeavesWithMessages()
            }
            // A fold: Messages is over the window now, and the post with it is the screen again.
            viewer.placement = .overMessages
            viewer.leavesWithMessages = false
            viewerView.accessibilityViewIsModal = true
            stackPostViewer(viewerView, .overMessages)
        }
        if viewer.placement == .pageArea {
            // Beside the pane it follows the page area and the bar, and keeps its place in the
            // page area's stack as views come and go (a sidebar, the tab strip).
            placePostViewer(viewerView, .pageArea)
        } else {
            let frame = postViewerFrame(.overMessages)
            if viewerView.frame != frame { viewerView.frame = frame }
            if viewerView.topReserve != nil { viewerView.topReserve = nil }
        }
    }

    /// The header follows the page, and the cover leaves once the page has something to show.
    private func watchPostViewerPage(_ tab: Tab, isReady: Bool) {
        let viewer = viewerUI
        viewer.observation?.cancel()
        tab.onProgress = { [weak self, weak tab] progress in
            guard let self, let tab, tab === self.viewerUI.tab else { return }
            self.viewerUI.view?.setProgress(progress, isLoading: tab.isLoading)
        }
        viewer.observation = TabObservation(tab) { [weak self, weak tab] _, new in
            guard let self, let tab, tab === self.viewerUI.tab, let viewerView = self.viewerUI.view else { return }
            // A framed post's own header says who posted it: the viewer's says where it is from.
            viewerView.setTitle(tab.showsPostFrame ? nil : new.title, url: new.shownAddress ?? self.viewerUI.content?.url)
            viewerView.setProgress(tab.progress, isLoading: new.isLoading)
            viewerView.setCanGoBack(new.canGoBack || tab.returnsToPostFrame)
        }
        viewer.readyWatch?.cancel()
        viewer.isPageReady = isReady
        if isReady {
            endPostViewerReady("warm")
            return
        }
        let deadline = ContinuousClock.now + FixedChoices.postFrameLoadWait
        viewer.readyWatch = Task { [weak self, weak tab] in
            var how = "failed"
            while ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled, let self, let tab, tab === self.viewerUI.tab else { return }
                if tab.showsPostFrame {
                    // A post frame says itself when its embed is in (or will not come).
                    guard let phase = tab.postFrame?.phase, phase != .loading, phase != .idle else { continue }
                    how = phase == .shown ? "frame" : "failed"
                    break
                }
                if tab.isLoading { continue }
                if tab.loadError != nil { break }
                // Committed and no longer loading, however fast that was (a cached page can end
                // before the first look): the web view has an address only once a page is in it.
                if tab.tier == .live, self.session.pool.webView(for: tab)?.url != nil {
                    // Loaded: one more beat for WebKit to put the first frame on screen.
                    try? await Task.sleep(for: .milliseconds(100))
                    how = "page"
                    break
                }
            }
            guard !Task.isCancelled, let self, let tab, tab === self.viewerUI.tab else { return }
            self.endPostViewerReady(how)
            self.viewerUI.isPageReady = true
            self.dropPostViewerCoverIfReady()
        }
    }

    /// The cover fades off a page that is ready, once the viewer is on screen: under a zoom the
    /// moving picture still shows it, and dropped there the landing would cut to the page.
    private func dropPostViewerCoverIfReady() {
        guard viewerUI.isPageReady, let viewerView = viewerUI.view, !viewerView.isHidden else { return }
        viewerView.dropCover()
    }

    private func endPostViewerReady(_ how: String) {
        guard let interval = viewerUI.readyInterval else { return }
        viewerUI.readyInterval = nil
        Signposts.signposter.endInterval(Signposts.postViewerReady, interval, "\(how, privacy: .public)")
        #if DEBUG
        if let tappedAt = viewerUI.tappedAt {
            let elapsed = ContinuousClock.now - tappedAt
            let ms = Int(Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
            postViewerMarker("postViewer.ready").accessibilityValue = "\(how) \(ms)"
        }
        #endif
    }

    /// The viewer holds no page and is off screen.
    private func clearPostViewer() {
        let viewer = viewerUI
        viewer.observation?.cancel()
        viewer.observation = nil
        viewer.readyWatch?.cancel()
        viewer.readyWatch = nil
        viewer.tab?.onProgress = nil
        viewer.tab = nil
        viewer.post = nil
        viewer.content = nil
        viewer.leavesWithMessages = false
        viewer.openedTicket = nil
        viewer.isClosingAutomatically = false
        viewer.automaticCloseTicket = nil
        viewer.closing = nil
        releaseColumnBesidePost()
        viewer.view?.setCover(nil)
        viewer.view?.removeFromSuperview()
        // The page it covered is VoiceOver's again, and gets its keys back (next turn, once the
        // close, a tab switch or Open as Tab has put the page on screen).
        updatePostViewerAccessibility()
        claimKeyFocusIfFree()
    }

    /// The pool releases everything it held for a viewer's page.
    private func releasePostViewerPage(_ tab: Tab?) {
        guard let tab else { return }
        tab.onProgress = nil
        PostFrames.detached.remove(tab.id)
        session.tabs.closeDetached(tab)
    }

    // MARK: Close

    /// Close, or a swipe down's start: the viewer shrinks back into its card (a fade when the
    /// card is gone, or beside the side pane), and its page is kept warm for a moment.
    /// - Parameter driven: a swipe drives the zoom; it does not run by itself.
    /// - Parameter automatic: true when Messages leaving the side pane triggered this close
    ///   (`postViewerLeavesWithMessages`), false for an explicit user close.
    func closePostViewer(driven: Bool = false, automatic: Bool = false) {
        let state = messagesUI
        let viewer = viewerUI
        guard let viewerView = viewer.view, let post = viewer.post, state.zoom == nil, viewer.rules.beginClose() else { return }
        viewer.isClosingAutomatically = automatic
        viewer.automaticCloseTicket = automatic ? sidePaneUI.ticket() : nil
        viewer.generation += 1
        let generation = viewer.generation
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.postViewerClose, id: signposter.makeSignpostID())
        let firstFrame = signposter.beginInterval(Signposts.postViewerCloseFirstFrame, id: signposter.makeSignpostID())
        if !driven { Haptic.close.play(in: view) }
        let surface = viewer.placement == .overMessages ? state.surface : nil
        guard let surface, isMessagesSurfaceOpen, let snapshot = viewerView.snapshotView(afterScreenUpdates: false) else {
            signposter.endInterval(Signposts.postViewerCloseFirstFrame, firstFrame)
            UIView.animate(withDuration: Motion.crossfadeDuration, delay: 0, options: [.beginFromCurrentState]) {
                viewerView.alpha = 0
            } completion: { [weak self] _ in
                signposter.endInterval(Signposts.postViewerClose, interval)
                guard let self, self.viewerUI.generation == generation else { return }
                self.postViewerDidClose()
            }
            return
        }
        // The card on screen (the conversation is still at it): zoom. Gone: the viewer fades.
        let known = surface.preparePost(conversation: post.conversation, message: post.message, reveal: true)
        let fades = !known || surface.postFrame(for: post.message, in: view) == nil
        state.zoomGeneration += 1
        let zoomGeneration = state.zoomGeneration
        holdColumnBesidePost(over: surface.view)
        let source = MessagesZoomSource(surface)
        state.zoomSource = source
        let transition = TabGalleryTransition(
            itemID: post.message, source: source, container: view, snapshot: snapshot,
            pageFrame: viewerView.frame, contentTop: viewerView.contentTop, from: .page, fades: fades,
            signposts: (Signposts.postViewerClose, Signposts.postViewerCloseFirstFrame), fadesIntoCard: true,
            interval: interval, firstFrameInterval: firstFrame
        ) { [weak self] end in
            self?.postViewerCloseEnded(at: end, zoomGeneration: zoomGeneration, generation: generation)
        }
        // The picture of the viewer moves; the live one waits under it, out of sight.
        viewerView.isHidden = true
        state.zoom = transition
        viewer.closing = transition
        if !driven { transition.run() }
    }

    private func postViewerCloseEnded(at end: TabGalleryTransition.End, zoomGeneration: Int, generation: Int) {
        let state = messagesUI
        let viewer = viewerUI
        guard zoomGeneration == state.zoomGeneration else { return }
        state.zoom = nil
        state.zoomSource = nil
        releaseColumnBesidePost()
        viewer.closing = nil
        guard generation == viewer.generation else { return }
        switch end {
        case .gallery:
            postViewerDidClose()
        case .page:
            // The swipe let go short: the viewer is the screen again.
            viewer.isClosingAutomatically = false
            viewer.automaticCloseTicket = nil
            viewer.rules.closeEnded(closed: false, now: Date())
            if let viewerView = viewer.view {
                viewerView.isHidden = false
                placePostViewer(viewerView, viewer.placement)
            }
            dropPostViewerCoverIfReady()
        }
        // The window changed sides while the zoom ran: Messages follows the layout now.
        messagesFollowLayout()
    }

    /// Finishes an automatic, pane-triggered close (`postViewerLeavesWithMessages`) synchronously
    /// and invalidates its fade completion, so a late card open or queued pop-up replay never
    /// drops content while the fade runs. Explicit user closes are left alone.
    @discardableResult
    func finishAutomaticPostViewerCloseIfNeeded() -> Bool {
        let viewer = viewerUI
        guard viewer.rules.phase == .closing, viewer.isClosingAutomatically else { return false }
        viewer.generation += 1
        viewer.view?.layer.removeAllAnimations()
        postViewerDidClose()
        return true
    }

    /// The viewer rests in its card: its page pauses and waits, warm, in case the same card is
    /// opened again (`FixedChoices.postViewerWarmSeconds`).
    private func postViewerDidClose() {
        let viewer = viewerUI
        let tab = viewer.tab
        let wasAutomatic = viewer.isClosingAutomatically
        let openedTicket = viewer.openedTicket
        let closeTicket = viewer.automaticCloseTicket
        endPostViewerReady("left")
        viewer.rules.closeEnded(closed: true, now: Date())
        clearPostViewer()
        UIAccessibility.post(notification: .screenChanged, argument: nil)
        guard let tab, viewer.rules.warm != nil else {
            viewer.warmClosedAutomatically = false
            viewer.warmOpenedTicket = nil
            viewer.warmAutomaticCloseTicket = nil
            #if DEBUG
            viewer.debugOnPhaseChange?(.closed)
            #endif
            return releasePostViewerPage(tab)
        }
        // Nothing plays off screen.
        session.pool.pausePostViewerPage(tab)
        let holder = viewer.warmHolder ?? {
            let holder = UIView()
            holder.isHidden = true
            holder.isUserInteractionEnabled = false
            holder.accessibilityElementsHidden = true
            viewer.warmHolder = holder
            return holder
        }()
        holder.frame = viewer.view?.pageContainer.bounds ?? view.bounds
        if holder.superview !== view { view.insertSubview(holder, at: 0) }
        session.pool.attach(tab, to: holder)
        viewer.warmTab = tab
        viewer.warmClosedAutomatically = wasAutomatic
        viewer.warmOpenedTicket = wasAutomatic ? openedTicket : nil
        viewer.warmAutomaticCloseTicket = wasAutomatic ? closeTicket : nil
        viewer.warmExpiry?.cancel()
        viewer.warmExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(FixedChoices.postViewerWarmSeconds))
            guard !Task.isCancelled, let self else { return }
            if self.viewerUI.rules.expire(now: Date()) { self.releaseWarmPostViewerPage("expired") }
        }
        #if DEBUG
        viewer.debugOnPhaseChange?(.closed)
        #endif
    }

    /// Memory is short, the window goes, or another card opened: the warm page goes now.
    func dropWarmPostViewerPage(_ why: String) {
        viewerUI.rules.dropWarm()
        releaseWarmPostViewerPage(why)
    }

    private func releaseWarmPostViewerPage(_ why: String) {
        let viewer = viewerUI
        viewer.warmExpiry?.cancel()
        viewer.warmExpiry = nil
        viewer.warmClosedAutomatically = false
        viewer.warmOpenedTicket = nil
        viewer.warmAutomaticCloseTicket = nil
        guard let tab = viewer.warmTab else { return }
        viewer.warmTab = nil
        Signposts.signposter.emitEvent(Signposts.postViewerWarmDrop, "\(why, privacy: .public)")
        releasePostViewerPage(tab)
        viewer.warmHolder?.removeFromSuperview()
    }

    /// The viewer's page asked to close, or cannot stay: the viewer leaves with no zoom.
    func dismissPostViewer() {
        let viewer = viewerUI
        guard viewer.rules.phase != .closed else { return }
        if let zoom = messagesUI.zoom, viewer.closing === zoom || viewer.rules.phase == .opening {
            zoom.cancel()
            messagesUI.zoom = nil
            messagesUI.zoomSource = nil
        }
        viewer.generation += 1
        endPostViewerReady("left")
        let tab = viewer.tab
        viewer.rules.dropShown()
        clearPostViewer()
        releasePostViewerPage(tab)
    }

    /// A swipe down on the viewer's header: the closing zoom under the finger.
    @objc func postViewerPanned(_ pan: UIPanGestureRecognizer) {
        let viewer = viewerUI
        guard let viewerView = viewer.view else { return }
        let height = Double(viewerView.bounds.height)
        switch pan.state {
        case .began:
            closePostViewer(driven: true)
        case .changed:
            let progress = PostViewerSwipe.progress(translation: Double(pan.translation(in: view).y), height: height)
            viewer.closing?.update(progress: CGFloat(progress))
        case .ended, .cancelled, .failed:
            guard let transition = viewer.closing else { return }
            let progress = PostViewerSwipe.progress(translation: Double(pan.translation(in: view).y), height: height)
            let closes = pan.state == .ended && PostViewerSwipe.closes(progress: progress, velocity: Double(pan.velocity(in: view).y))
            if closes { Haptic.close.play(in: view) }
            transition.finish(at: closes ? .gallery : .page)
        default:
            break
        }
    }

    // MARK: Open as Tab

    /// Show Website in the viewer over a chat: the page someone asked to see leaves Messages, so
    /// the viewer's page becomes a tab first (Messages over the page closes with it; beside the
    /// page it stays), then the website loads there. Post View itself stays inside Messages.
    ///
    /// The only opening a finger can reach is the fade beside the pane (over Messages the live
    /// viewer waits hidden under its zoom): a tap there ends the opening at once, and the page
    /// becomes a tab in the same turn. Nothing waits for a later moment, so no request can
    /// outlive its viewer. Where the page cannot become a tab (a zoom or the switcher has the
    /// screen), nothing loads: the website never opens inside the viewer over a chat.
    /// - Returns: whether the website loads (in the tab it became).
    func postFrameWillShowWebsite(_ tab: Tab, cause: PaneCause) -> Bool {
        let viewer = viewerUI
        guard tab === viewer.tab else { return true }
        // Mid-fade the picture to leave from is the screen as drawn, not the viewer alone.
        let onScreen = postViewerFadingPicture()
        postViewerEndOpeningNow()
        if promotePostViewer(from: onScreen, cause: cause) { return true }
        Haptic.nothingThere.play(in: view)
        return false
    }

    /// The viewer's fade in beside the pane ends now, where a tap asked for more of it. Only the
    /// phase ends: the fade itself runs on from the opacity it has, so nothing jumps. Promoted,
    /// the viewer leaves under the picture of the screen (`postViewerFadingPicture`); refused,
    /// it finishes fading in (codex review, 2026-12-10: forcing the opacity to 1 popped).
    private func postViewerEndOpeningNow() {
        let viewer = viewerUI
        guard viewer.rules.phase == .opening, messagesUI.zoom == nil, let viewerView = viewer.view, !viewerView.isHidden else { return }
        // The fade's own end, called as its animation comes off, then does nothing.
        viewer.rules.openEnded(landed: true)
        UIAccessibility.post(notification: .screenChanged, argument: viewerView)
    }

    /// The viewer still fading in beside the pane: a picture of the screen where it sits, as
    /// drawn this frame (the page under the viewer as far as it has faded in). nil otherwise.
    private func postViewerFadingPicture() -> UIView? {
        let viewer = viewerUI
        guard viewer.rules.phase == .opening, messagesUI.zoom == nil, let viewerView = viewer.view, !viewerView.isHidden,
              viewerView.superview === view, viewerView.layer.animation(forKey: "opacity") != nil else { return nil }
        let picture = view.resizableSnapshotView(from: viewerView.frame, afterScreenUpdates: false, withCapInsets: .zero)
        picture?.frame = viewerView.frame
        return picture
    }

    /// "Open as Tab": the viewer's page becomes a tab of the window, with the web view it has
    /// (the pool moves it to the page's place; nothing loads, and what plays goes on playing).
    /// From here it is a tab like any other: in the list, in History, kept across a relaunch.
    /// - Parameter onScreen: the picture the change of place leaves from, when the viewer alone
    ///   is not what shows (its fade in had not ended); the viewer's own picture otherwise.
    /// - Returns: whether the page became a tab.
    @discardableResult
    func promotePostViewer(from onScreen: UIView? = nil, cause: PaneCause) -> Bool {
        let state = messagesUI
        let viewer = viewerUI
        guard state.zoom == nil, !isShowingGallery, presentedViewController == nil,
              let tab = viewer.tab, let viewerView = viewer.view, viewer.rules.promote() else { return false }
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.postViewerPromote, id: signposter.makeSignpostID())
        defer { signposter.endInterval(Signposts.postViewerPromote, interval) }
        Haptic.tap.play(in: view)
        viewer.generation += 1
        endPostViewerReady("left")
        #if DEBUG
        let navigationsBefore = tab.navigationCount
        #endif
        // The viewer's picture stays over the change of place for one crossfade. A picture of
        // the viewer alone keeps its place among the views: beside the pane, under the bar and
        // the pane, as the viewer was (`stackPostViewer`). The screen's picture is all of it.
        let picture = onScreen ?? viewerView.snapshotView(afterScreenUpdates: false)
        if onScreen == nil { picture?.frame = viewerView.frame }
        let pictureUnderBar = onScreen == nil && viewer.placement == .pageArea
        viewer.tab = nil
        clearPostViewer()
        tab.onProgress = nil
        PostFrames.detached.remove(tab.id)
        session.tabs.adoptDetached(tab)
        show(tab)
        PostFrames.note(tab)
        // The viewer kept the page out of History; a tab's page belongs in it. A load still
        // running reports itself when it ends (`Tab.onVisit`, set by `show`).
        if !tab.showsPostFrame, !tab.isLoading, tab.loadError == nil, let url = tab.url { tab.onVisit?(url, tab.title) }
        // Read from the state, not from where the viewer opened: a fold since may have put it
        // over Messages (`layoutPostViewer`).
        if let surface = state.surface, isMessagesSurfaceOpen {
            // The tab is the screen; Messages leaves, and the bar comes back.
            if setMessagesOpen(false, motion: .placed, cause: cause) {
                surface.view.isHidden = true
                setChromeHiddenForGallery(false, animated: true)
            }
        } else if isMessagesInPane {
            givePageItsRoom(for: .post, cause: cause)
        }
        if let picture {
            if pictureUnderBar, panes.view.superview === view {
                view.insertSubview(picture, aboveSubview: panes.view)
            } else {
                view.addSubview(picture)
            }
            UIView.animate(withDuration: Motion.crossfadeDuration, delay: 0, options: [.beginFromCurrentState]) {
                picture.alpha = 0
            } completion: { _ in picture.removeFromSuperview() }
        }
        #if DEBUG
        viewer.promotedNavigations = (navigationsBefore, tab.navigationCount)
        postViewerNotePromotion()
        postViewerMarker("debug.showWebsite.picture").accessibilityValue = onScreen != nil ? "screen" : "viewer"
        #endif
        UIAccessibility.post(notification: .screenChanged, argument: nil)
        return true
    }

    /// Promotes a viewer tab whose viewer closed automatically when Messages left the side pane
    /// (during the fade or already resting warm), so an already-authorized pop-up replay requested
    /// before that close can insert and show its child tab after its opener without reopening
    /// Messages or changing the newer pane choice. Explicit user closes and fresh pop-up requests
    /// made after the automatic close return false.
    func adoptAutomaticallyClosedPostViewerTab(
        _ tab: Tab, ticket: IntentGate.Ticket?, cause: PaneCause
    ) -> Bool {
        let viewer = viewerUI
        guard let ticket else { return false }
        let eligibleWindow: (opened: IntentGate.Ticket, closed: IntentGate.Ticket)
        if viewer.rules.phase == .closing, viewer.isClosingAutomatically, tab === viewer.tab,
           let opened = viewer.openedTicket, let closed = viewer.automaticCloseTicket {
            eligibleWindow = (opened, closed)
        } else if viewer.warmClosedAutomatically, tab === viewer.warmTab,
                  let opened = viewer.warmOpenedTicket, let closed = viewer.warmAutomaticCloseTicket {
            eligibleWindow = (opened, closed)
        } else {
            return false
        }
        guard !ticket.predates(eligibleWindow.opened), ticket.predates(eligibleWindow.closed) else { return false }
        if viewer.rules.phase == .closing, viewer.isClosingAutomatically, tab === viewer.tab {
            _ = finishAutomaticPostViewerCloseIfNeeded()
        }
        guard viewer.warmClosedAutomatically, tab === viewer.warmTab else { return false }
        viewer.warmExpiry?.cancel()
        viewer.warmExpiry = nil
        viewer.warmTab = nil
        viewer.warmClosedAutomatically = false
        viewer.warmOpenedTicket = nil
        viewer.warmAutomaticCloseTicket = nil
        viewer.rules.dropWarm()
        viewer.warmHolder?.removeFromSuperview()
        tab.onProgress = nil
        PostFrames.detached.remove(tab.id)
        session.tabs.adoptDetached(tab)
        if !session.tabs.isOfOtherProfile(tab) { show(tab) }
        PostFrames.note(tab)
        if !tab.showsPostFrame, !tab.isLoading, tab.loadError == nil, let url = tab.url { tab.onVisit?(url, tab.title) }
        if let surface = messagesUI.surface, isMessagesSurfaceOpen {
            if setMessagesOpen(false, motion: .placed, cause: cause) {
                surface.view.isHidden = true
                setChromeHiddenForGallery(false, animated: true)
            }
        } else if isMessagesInPane {
            givePageItsRoom(for: .post, cause: cause)
        }
        return true
    }

    // MARK: The menu

    private func sharePostViewer(from source: UIView) {
        guard let url = viewerUI.tab?.url ?? viewerUI.content?.url else { return }
        Signposts.signposter.emitEvent(Signposts.postViewerMenu, "share")
        let title = viewerUI.tab.flatMap { $0.title.isEmpty ? nil : $0.title }
        let item = PageShareItem(url: LinkTracking.cleanedNoting(url, for: .sharing, at: "share"), title: title)
        let sheet = UIActivityViewController(activityItems: [item], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceItem = source
        present(sheet, animated: true)
    }

    private func copyPostViewerLink() {
        guard let url = viewerUI.tab?.url ?? viewerUI.content?.url else { return }
        Signposts.signposter.emitEvent(Signposts.postViewerMenu, "copy")
        UIPasteboard.plain.url = LinkTracking.cleanedNoting(url, for: .sharing, at: "copy")
        Haptic.success.play(in: view)
        UIAccessibility.post(notification: .announcement, argument: String(localized: "Link copied"))
    }

    #if DEBUG
    /// For the UI test: an element whose value says whether "Open as Tab" loaded anything
    /// ("same" when the page's navigation count did not change).
    private func postViewerNotePromotion() {
        guard let navigations = viewerUI.promotedNavigations else { return }
        postViewerMarker("postViewer.promoted").accessibilityValue = navigations.before == navigations.after ? "same" : "reloaded"
    }

    /// `-PlainShowWebsiteAfter <ms>` (isolated UI test runs): the viewer's Show Website pressed
    /// that long after a card opened it, through the button itself, once a finger could reach it
    /// (the window's hit test finds it: beside the page during the fade, over a chat once the
    /// zoom has landed). XCUITest waits for an idle app before a tap, so it cannot press mid-fade.
    /// The marker `debug.showWebsite` says the viewer's phase and opacity at the press, and the form.
    private func debugShowWebsiteAfterOpening(_ generation: Int) {
        guard TestIsolation.isActive, let after = Self.debugNumber("-PlainShowWebsiteAfter") else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(after)))
            for _ in 0..<500 {
                guard let self, viewerUI.generation == generation, let viewerView = viewerUI.view, let window = view.window else { return }
                if !viewerView.isHidden, messagesUI.zoom == nil,
                   let button = Self.debugReachable("postFrame.open", in: viewerView, window: window) {
                    let opacity = (viewerView.layer.presentation() ?? viewerView.layer).opacity
                    let said = "phase=\(viewerUI.rules.phase) opacity=\(String(format: "%.2f", opacity)) "
                        + "form=\(messagesShowsInPane ? "pane" : "surface")"
                    button.sendActions(for: .primaryActionTriggered)
                    postViewerMarker("debug.showWebsite").accessibilityValue = said
                    return
                }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    /// `-PlainStartNarrow`: the window is laid out narrow (Messages over all of it) until
    /// `-PlainWidenWhen zoom|rest` widens it, once a post opens: while the card's zoom runs, or
    /// once the viewer is at rest (with `-PlainPaneTakesOver`, the pane left at the whole width
    /// comes back with it). The stand-in for an unfold or an iPad resize, which a test
    /// cannot make at a chosen moment; the layout and everything after it are the real ones.
    static var debugNarrowLayout = TestIsolation.isActive && ProcessInfo.processInfo.arguments.contains("-PlainStartNarrow")

    private func debugWidenAfterOpening(_ generation: Int) {
        let arguments = ProcessInfo.processInfo.arguments
        guard TestIsolation.isActive, Self.debugNarrowLayout, let index = arguments.firstIndex(of: "-PlainWidenWhen"),
              index + 1 < arguments.count
        else { return }
        let atRest = arguments[index + 1] == "rest"
        Task { [weak self] in
            for _ in 0..<1000 {
                guard let self, viewerUI.generation == generation else { return }
                let zooming = messagesUI.zoom != nil
                if atRest ? !zooming && viewerUI.rules.phase == .shown : zooming {
                    let said = "phase=\(viewerUI.rules.phase) zoom=\(zooming ? 1 : 0)"
                    // `-PlainPaneTakesOver`: the pane was left at the whole width before the fold.
                    if arguments.contains("-PlainPaneTakesOver") { sidePaneUI.reconcileForLayout(takesOver: true) }
                    Self.debugNarrowLayout = false
                    updateDuoLayout()
                    view.setNeedsLayout()
                    postViewerMarker("debug.widen").accessibilityValue = said
                    return
                }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    /// `-PlainNarrowUnderSheet` (a wide window): once a post rests beside the chat and a sheet is
    /// up over it (its Share), the window is laid out narrow, as a fold or an iPad resize would
    /// (a layout pass first, then Messages follows it), and the sheet goes once Messages has
    /// followed. The marker `debug.narrow` says what was left: whether Messages is open, and the
    /// viewer's phase. The stand-in for a fold under a sheet, which a test cannot make.
    private func debugNarrowUnderSheet(_ generation: Int) {
        guard TestIsolation.isActive, ProcessInfo.processInfo.arguments.contains("-PlainNarrowUnderSheet") else { return }
        Task { [weak self] in
            for _ in 0..<12000 {
                guard let self, viewerUI.generation == generation else { return }
                if viewerUI.placement == .pageArea, viewerUI.rules.phase == .shown, messagesUI.zoom == nil,
                   presentedViewController is UIActivityViewController {
                    Self.debugNarrowLayout = true
                    view.setNeedsLayout()
                    view.layoutIfNeeded()
                    var waited = 0
                    while isMessagesOpen, waited < 400 {
                        try? await Task.sleep(for: .milliseconds(5))
                        waited += 1
                    }
                    presentedViewController?.dismiss(animated: false)
                    try? await Task.sleep(for: .milliseconds(300))
                    postViewerMarker("debug.narrow").accessibilityValue = "open=\(isMessagesOpen) viewer=\(viewerUI.rules.phase)"
                    return
                }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    /// The control named `identifier` under `root` that a finger at its center would reach.
    private static func debugReachable(_ identifier: String, in root: UIView, window: UIWindow) -> UIControl? {
        var stack = [root]
        while let next = stack.popLast() {
            if next.accessibilityIdentifier == identifier, let control = next as? UIControl, control.window === window {
                let center = control.convert(CGPoint(x: control.bounds.midX, y: control.bounds.midY), to: window)
                if let hit = window.hitTest(center, with: nil), hit === control || hit.isDescendant(of: control) { return control }
            }
            stack.append(contentsOf: next.subviews)
        }
        return nil
    }

    /// An invisible element a UI test reads a value from (isolated runs only; elsewhere a view
    /// that is never added).
    private func postViewerMarker(_ identifier: String) -> UIView {
        guard TestIsolation.isActive else { return UIView() }
        if let marker = viewerUI.markers[identifier] {
            view.bringSubviewToFront(marker)
            return marker
        }
        let marker = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        marker.isAccessibilityElement = true
        marker.accessibilityIdentifier = identifier
        marker.isUserInteractionEnabled = false
        view.addSubview(marker)
        viewerUI.markers[identifier] = marker
        return marker
    }
    #endif
}

extension WebViewPool {
    /// The viewer's page left the screen but stays alive for a moment: whatever plays in it (its
    /// own web view, or its post frame's embed) pauses.
    func pausePostViewerPage(_ tab: Tab) {
        webView(for: tab)?.pauseAllMediaPlayback()
        tab.postFrame?.webView?.pauseAllMediaPlayback()
    }
}
#endif
