#if canImport(UIKit)
import BrowserCore
import PerfSignposts
import UIKit
import WebKit
import os

/// The view a post frame shows in its tab's place: Plain's header around the embed's web view,
/// and what stands in for the embed (the fallback, "Tap to reload"). The shell makes it
/// (`WebViewPool.makePostFrameSurface`); the pool puts it where it puts the tab's web view.
public protocol PostFrameSurface: UIView {
    /// The frame's phase or its embed's web view changed.
    func postFrameDidChange()
    /// What the bars cover of the tab's page, so of this view.
    func setObscured(_ insets: UIEdgeInsets)
    /// A tap in the embed went to the post already on screen: the way to the website draws the
    /// eye (Post View stays; the platform's wall does not take over).
    func drawAttentionToWebsite()
    /// The size the embed's web view shows at: the stage under the header, for a player the part
    /// of it clear of the bars.
    var embedSize: CGSize { get }
}

/// A shared post's frame in its tab (docs/research/messages.md §4, "Opening a shared post", and
/// §6, "Rules for the post frame"): the platform's official embed, hosted in Plain's own page
/// (`EmbedHostPage`), in a web view of the pool's with nothing of the user's in it
/// (`WebViewPool.embedWebView`). Plain never presses play, restyles or scripts the embed.
///
/// Nothing is asked of the platform until the tab is on screen (`WebViewPool.attach`), and the
/// embed is released when the tab leaves it: a post loads because the user opened it, never
/// ahead. At most `FixedChoices.postFrameMaxLiveEmbeds` embeds live at once; one whose web
/// view went (a newer embed took its place, or its process ended) shows "Tap to reload".
public final class PostFrame: EmbedObserver {
    public let post: FramedPost
    public let page: EmbedHostPage
    /// What the frame shows now.
    public var phase: PostFramePhase { watch.phase }
    /// The embed's web view while it lives (the pool's; the surface only places it).
    public private(set) weak var webView: WKWebView?
    /// The tab the frame is in.
    public private(set) weak var tab: Tab?
    /// Post View shows over the page the post's link was tapped on (`WebViewPool.showPostView`):
    /// Back shows that page; Show Website leaves nothing to return to.
    public internal(set) var coversPage = false
    /// Post View took a page's place for this post: its first showing is a visit
    /// (`WebViewPool.recordPostViewVisit`). A card's frame and a restored one record none.
    var recordsVisit = false
    var surface: (any PostFrameSurface)?

    private weak var pool: WebViewPool?
    private let slot = EmbedSlot()
    private var watch: PostFrameWatch
    private var loadWait: Task<Void, Never>?
    private var measureWait: Task<Void, Never>?
    /// The read of the embed's document (`EmbedDocumentCheck`), while it runs.
    private var documentCheck: Task<Void, Never>?
    private var loadInterval: OSSignpostIntervalState?
    /// Post View decided until the post can be played (`Signposts.postViewPlayable`).
    private var playableInterval: OSSignpostIntervalState?

    init(post: FramedPost, tab: Tab, pool: WebViewPool) {
        self.post = post
        page = EmbedHostPage(post.link)
        watch = PostFrameWatch(page)
        self.tab = tab
        self.pool = pool
        let signposter = Signposts.signposter
        playableInterval = signposter.beginInterval(
            Signposts.postViewPlayable, id: signposter.makeSignpostID(), "\(post.link.platform.rawValue, privacy: .public)"
        )
    }

    private func endPlayable(_ how: String) {
        guard let interval = playableInterval else { return }
        playableInterval = nil
        Signposts.signposter.endInterval(Signposts.postViewPlayable, interval, "\(how, privacy: .public)")
    }

    /// The embed loads again: Reload, "Tap to reload", the fallback's Try Again (`why`, for the
    /// signpost). Only while the frame is on screen.
    public func reload(_ why: String = "reload") {
        guard let tab, tab.showsPostFrame, surface?.superview != nil else { return }
        Signposts.signposter.emitEvent(Signposts.postFrameReload, "\(why)")
        start()
    }

    /// Asks the platform for the embed. The frame is on screen: the user opened this post.
    func start() {
        guard let pool, let tab else { return }
        endWaits()
        endLoadInterval("replaced")
        watch.begin()
        let signposter = Signposts.signposter
        let platform = post.link.platform.rawValue
        loadInterval = signposter.beginInterval(Signposts.postFrameLoad, id: signposter.makeSignpostID(), "\(platform)")
        // X's embed takes Plain's light or dark look; the others have one look.
        let dark = surface?.traitCollection.userInterfaceStyle == .dark
        webView = pool.embedWebView(
            for: page, dark: dark, in: slot, observer: self, framed: true, size: surface?.embedSize ?? .zero
        )
        tab.set(\.loadError, nil)
        tab.set(\.isLoading, true)
        tab.setProgress(EngineChoices.postFrameStartProgress)
        if EmbedDocumentCheck.applies(to: post.link) {
            let url = URL(string: page.source(dark: dark)) ?? page.embedURL
            let platform = post.link.platform
            documentCheck = Task { [weak self] in
                let signposter = Signposts.signposter
                let interval = signposter.beginInterval(
                    Signposts.postViewDocument, id: signposter.makeSignpostID(), "\(platform.rawValue, privacy: .public)"
                )
                let shows = await EmbedDocumentFetch.showsPost(url, platform: platform)
                signposter.endInterval(Signposts.postViewDocument, interval, "\(shows ? "shows" : "refused", privacy: .public)")
                guard !Task.isCancelled, let self else { return }
                self.change { $0.noteDocument(showsPost: shows) }
            }
        }
        loadWait = Task { [weak self] in
            #if DEBUG
            let wait = TestIsolation.isActive ? TestIsolation.postFrameLoadWaitUnderTest : FixedChoices.postFrameLoadWait
            #else
            let wait = FixedChoices.postFrameLoadWait
            #endif
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self else { return }
            self.change { $0.noteNoAnswer() }
        }
        surface?.postFrameDidChange()
    }

    /// The tab left the screen (or the frame its tab): the embed goes, and nothing is asked
    /// again until the frame is back on screen.
    func rest() {
        endWaits()
        endLoadInterval("left")
        endPlayable("left")
        pool?.releaseEmbedWebView(in: slot)
        webView = nil
        let wasLoading = watch.phase == .loading
        watch.rest()
        if wasLoading { endTabLoad() }
        surface?.postFrameDidChange()
    }

    /// Stop in the bar: it stops waiting. The embed is the platform's to finish.
    func stopWaiting() {
        guard watch.phase == .loading else { return }
        endTabLoad()
    }

    public func embed(_ slot: EmbedSlot, did event: EmbedEvent) {
        guard slot == self.slot else { return }
        switch event {
        case .hostLoaded, .refusedScheme, .probe:
            break
        case .message(let message):
            change { $0.note(message) }
            if case .frameLoad = message, page.measuresItself, watch.phase == .loading, measureWait == nil {
                measureWait = Task { [weak self] in
                    try? await Task.sleep(for: FixedChoices.postFrameMeasureWait)
                    guard !Task.isCancelled, let self else { return }
                    self.change { $0.noteMeasureWaitEnded() }
                }
            }
        case .frameNavigation(let url):
            change { $0.noteFrameNavigation(url) }
        case .failed:
            change { $0.noteNoAnswer() }
        case .processTerminated:
            change { $0.noteStopped() }
        case .evicted:
            webView = nil
            change { $0.noteStopped() }
        case .leftEmbed(let url, let tapped):
            // Only the user's own tap leaves the embed; anything else was refused there.
            if tapped { leave(to: url) }
        case .refusedWindow(let url):
            // A new window opens only on a tap (`javaScriptCanOpenWindowsAutomatically` is off).
            leave(to: url)
        }
    }

    /// The post on screen is the one the tap went to (Instagram's picture, "View more on
    /// Instagram"): Post View stays, and Show Website draws the eye. Anything else leaves.
    private func leave(to url: URL?) {
        if PostViewRules.isSamePost(url, as: post.link) {
            Signposts.signposter.emitEvent(Signposts.postViewSamePost)
            TestIsolation.note("postFrameSamePost")
            surface?.drawAttentionToWebsite()
            return
        }
        leaveToPage(url)
    }

    /// A link out of the embed (the author, another post): the app that claims it gets it
    /// first, as a tapped link in a page does; otherwise that page, in this tab, through
    /// Plain's normal navigation. Only web addresses.
    private func leaveToPage(_ url: URL?) {
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http", let tab,
              tab.showsPostFrame else { return }
        Signposts.signposter.emitEvent(Signposts.postFrameLeave, "link")
        if let host = pool?.host {
            host.tab(tab, leavesPostFrameTo: url)
        } else {
            tab.load(url)
        }
    }

    private func change(_ note: (inout PostFrameWatch) -> Void) {
        let before = watch.phase
        note(&watch)
        let phase = watch.phase
        guard phase != before else { return }
        if before == .loading {
            endWaits()
            endLoadInterval(phase.rawValue)
            endTabLoad()
        }
        if phase == .shown || phase == .unavailable { endPlayable(phase.rawValue) }
        if phase == .shown, recordsVisit {
            recordsVisit = false
            pool?.recordPostViewVisit(self)
        }
        if phase == .unavailable || phase == .stopped {
            // Nothing of a wall or a dead page stays behind the fallback.
            pool?.releaseEmbedWebView(in: slot)
            webView = nil
        }
        // The platform will not show the post here: its real page takes Post View's place, as
        // it would have without Post View (never a broken frame).
        if phase == .unavailable, let tab, tab.showsPostFrame, surface?.window != nil {
            pool?.showWebsite(in: tab, why: .unavailable)
            return
        }
        surface?.postFrameDidChange()
        if phase == .shown { TestIsolation.note("postFrameLoaded") }
    }

    private func endTabLoad() {
        guard let tab, tab.showsPostFrame else { return }
        tab.setProgress(1)
        tab.set(\.isLoading, false)
    }

    private func endWaits() {
        loadWait?.cancel()
        loadWait = nil
        measureWait?.cancel()
        measureWait = nil
        documentCheck?.cancel()
        documentCheck = nil
    }

    private func endLoadInterval(_ how: String) {
        guard let interval = loadInterval else { return }
        loadInterval = nil
        Signposts.signposter.endInterval(Signposts.postFrameLoad, interval, "\(how)")
    }

    #if DEBUG
    /// Ends the embed's web content process on purpose, to see the recovery ("Tap to reload"):
    /// Debug builds only (`WebViewPool.killEmbedProcess`).
    public func killEmbedProcess() async {
        _ = await pool?.killEmbedProcess(in: slot)
    }
    #endif
}

extension Tab {
    /// Back on the full site's first page shows the post frame again (the tab was opened for a
    /// shared post and the user went on to the site).
    public var returnsToPostFrame: Bool { postFrame != nil && !showsPostFrame }

    /// Shows the post frame again in place of the full site. False when the tab has none.
    @discardableResult
    public func returnToPostFrame() -> Bool {
        pool?.returnToPostFrame(in: self) ?? false
    }
}

extension WebViewPool {
    /// `tab` was opened for `post`: its page is the post frame. Call before the tab is first
    /// shown. Nothing loads until the tab is on screen.
    public func framePost(_ post: FramedPost, in tab: Tab) {
        guard tab.pool === self else { return }
        restPostFrame(of: tab)
        tab.postFrame = PostFrame(post: post, tab: tab, pool: self)
        showPostFrame(in: tab)
    }

    /// The post frames of the last launch, by tab: each comes back when its tab first gets a web
    /// view (or now, for a tab that already has one). A frame that was the tab's page is its
    /// page again, from the stored post; one the user had left for the full site waits behind
    /// that site's first page.
    public func restorePostFrames(_ saved: [UUID: SavedPostFrame]) {
        savedPostFrames = saved
        for tab in tabsWithWebViews() { adoptSavedPostFrame(for: tab) }
    }

    /// A picture of `tab`'s post frame as it is on screen, at `width` points and
    /// `EngineChoices.swipeSnapshotPixelsPerPoint` (`snapshot(of:)`). Nil when it is not in a window.
    func postFrameSnapshot(of tab: Tab, width: CGFloat) -> UIImage? {
        guard let surface = tab.postFrame?.surface, surface.window != nil, width > 0, surface.bounds.width > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = EngineChoices.swipeSnapshotPixelsPerPoint * width / surface.bounds.width
        format.opaque = true
        return UIGraphicsImageRenderer(bounds: surface.bounds, format: format).image { _ in
            _ = surface.drawHierarchy(in: surface.bounds, afterScreenUpdates: false)
        }
    }

    func adoptSavedPostFrame(for tab: Tab) {
        guard let saved = savedPostFrames.removeValue(forKey: tab.id), tab.postFrame == nil, !tab.isPrivate else { return }
        // The frame was the tab's page only while the tab was at the post's own address.
        guard !saved.isShown || tab.url == saved.post.url else { return }
        tab.postFrame = PostFrame(post: saved.post, tab: tab, pool: self)
        // A load the user asked for while the tab was coming back is the page, not the frame.
        if saved.isShown, slot(for: tab)?.hasCommandsWaiting != true { showPostFrame(in: tab) }
    }

    /// The frame is the tab's page (again): the tab says the post's address and title, its own
    /// web view goes quiet under the frame, and the embed loads once the tab is on screen.
    private func showPostFrame(in tab: Tab) {
        guard let frame = tab.postFrame else { return }
        endAppLinkWait(of: tab)
        tab.restoration = nil
        tab.readsSavedState = false
        let slot = slot(for: tab)
        if let slot {
            // A restore on its way would load the full site under the frame.
            if slot.isRestoring {
                slot.pendingRestore = nil
                slot.endRestoreInterval()
            }
            slot.webView.stopLoading()
            slot.webView.pauseAllMediaPlayback()
        }
        tab.set(\.showsPostFrame, true)
        tab.set(\.url, frame.post.url)
        tab.set(\.title, frame.post.title)
        tab.set(\.loadError, nil)
        tab.set(\.isAwaitingResubmit, false)
        tab.set(\.isLoading, false)
        // Plain's own page: no verdict on a connection, as on any page of Plain's.
        tab.set(\.security, .none)
        if let container = slot?.container { placePostFrame(of: tab, in: container) }
        postFrameDidChange?(tab)
    }

    /// Puts the frame's view over the tab's web view in `container` and, on screen for the first
    /// time since it rested, asks for the embed.
    func placePostFrame(of tab: Tab, in container: UIView) {
        guard tab.showsPostFrame, let frame = tab.postFrame else { return }
        if frame.surface == nil { frame.surface = makePostFrameSurface?(frame) }
        guard let surface = frame.surface else { return }
        let webView = slot(for: tab)?.webView
        if surface.superview !== container {
            surface.frame = container.bounds
            surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            if let webView, webView.superview === container {
                container.insertSubview(surface, aboveSubview: webView)
            } else {
                container.addSubview(surface)
            }
        }
        if let webView {
            surface.setObscured(webView.obscuredContentInsets)
            // The page under Post View is not on screen: VoiceOver does not read it.
            webView.accessibilityElementsHidden = true
        }
        if frame.phase == .idle { frame.start() }
    }

    /// The tab left the screen or closed: its embed goes with it.
    func restPostFrame(of tab: Tab) {
        guard let frame = tab.postFrame else { return }
        frame.rest()
        frame.surface?.removeFromSuperview()
    }

    func reloadPostFrame(of tab: Tab) {
        tab.postFrame?.reload()
    }

    /// A navigation started in the tab: its own web view is the page from here on. The frame
    /// stays with the tab, behind that page's history (`returnToPostFrame`).
    func leavePostFrame(in tab: Tab) {
        guard tab.showsPostFrame else { return }
        restPostFrame(of: tab)
        slot(for: tab)?.webView.accessibilityElementsHidden = false
        tab.set(\.showsPostFrame, false)
        tab.set(\.isLoading, false)
        if let webView = slot(for: tab)?.webView, let url = webView.url {
            // A page was already there (Back had returned to the frame over it).
            tab.set(\.url, url)
            tab.set(\.title, webView.title ?? "")
            tab.set(\.canGoBack, webView.canGoBack)
            tab.set(\.canGoForward, webView.canGoForward)
        }
        postFrameDidChange?(tab)
    }

    func returnToPostFrame(in tab: Tab) -> Bool {
        guard tab.pool === self, tab.returnsToPostFrame else { return false }
        Signposts.signposter.emitEvent(Signposts.postFrameReturn)
        showPostFrame(in: tab)
        return true
    }
}
#endif
