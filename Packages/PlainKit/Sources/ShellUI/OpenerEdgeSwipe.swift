#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import TabGalleryUI
import UIKit
import WebEngine

/// The edge swipe back on a link-opened tab's first page: it closes the tab and returns to its
/// opener, as the Back button does there, so button and gesture agree (docs/state-rules.md §8,
/// notes). WebKit's own swipe back runs whenever the page has history; this one only when it has
/// none and the tab has an opener, so the two never compete.
///
/// In Reader it is Back's first step too: the reader slides off with the finger, the page it was
/// over already under it, and a release past the pop's line closes it (`readerPanned`). The
/// reader's web view has no swipe of its own, so nothing else wants that edge.
///
/// As the swipe begins the opener goes under the page, live (`beginOpenerUnderlay`), so the
/// finger uncovers the page it returns to, with the pop's parallax and shadow, and a commit hands
/// the opener the pane with nothing more to move. A summary's source has no tab under it: its
/// page slides over paper and the summary comes back after.
final class OpenerEdgeSwipe: NSObject, UIGestureRecognizerDelegate {
    weak var browser: BrowserViewController?
    private let pan = UIScreenEdgePanGestureRecognizer()
    /// The swipe in progress: the tab it would close and what is under its page.
    private var closing: Tab?
    private var underlay: OpenerUnderlay?
    /// The page container the swipe moves, kept from its start: the focus may move to another
    /// pane while it settles, and this one must still come back to rest.
    private weak var movedPage: UIView?
    /// A post tab's zoom back into its card, driven by this swipe (`Messages/`, and the proofs').
    private var proofBack: TabGalleryTransition?

    /// Reader's own: a pan from the leading edge's zone (`FixedChoices.readerSwipeEdgeZone`),
    /// which answers a slow swipe as the system's swipe back does.
    private let readerPan = UIPanGestureRecognizer()

    func install(on view: UIView, browser: BrowserViewController) {
        self.browser = browser
        readerPan.name = "Reader back"
        readerPan.delegate = self
        readerPan.maximumNumberOfTouches = 1
        readerPan.addTarget(self, action: #selector(panned(_:)))
        view.addGestureRecognizer(readerPan)
        // The leading edge, as the system's swipe back: the right one in right-to-left, where the
        // side pane takes the left (`sidePaneEdge`), so the two never share an edge.
        pan.edges = Self.leadingEdge(of: view)
        view.registerForTraitChanges([UITraitLayoutDirection.self]) { [weak self] (view: UIView, _) in
            self?.pan.edges = Self.leadingEdge(of: view)
        }
        pan.name = "opener back"
        pan.delegate = self
        pan.addTarget(self, action: #selector(panned(_:)))
        view.addGestureRecognizer(pan)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let browser, let tab = browser.currentTab, !browser.isEditingAddress, !browser.isShowingGallery,
              browser.presentedViewController == nil, closing == nil, reader == nil,
              !browser.isMessagesSurfaceOpen, !browser.isShowingPostViewer else { return false }
        // The post viewer over the page area leaves the edge to its own page's Back (WebKit's).
        // Messages over the page owns the edge (its own Back); Reader goes first, as Back does,
        // with its own pan: toward the trailing edge, from the leading edge's zone.
        if browser.isShowingReader {
            // The zone is checked as the touch comes down (`shouldReceive`); here the direction.
            guard gestureRecognizer === readerPan, let view = readerPan.view else { return false }
            let direction: CGFloat = view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? -1 : 1
            let velocity = readerPan.velocity(in: view)
            return direction * velocity.x > abs(velocity.y)
        }
        guard gestureRecognizer === pan else { return false }
        // A source opened from a summary goes back to the summary, as its Back button does.
        var returns = browser.returnsToOpener(tab) || browser.summaryUI.returnTab === tab
        returns = returns || browser.postReturnsToConversation(tab)
        return returns && !tab.canGoBack && !browser.isShowingReader
    }

    /// Reader's pan takes only touches that start in the edge's zone, and the reader page's own
    /// gestures wait for it there (its scrolling, and the text loupe a slow drag starts, which
    /// took a slow swipe from the edge before): it fails at once unless the finger goes sideways.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === readerPan else { return true }
        guard let browser, browser.isShowingReader, let view = readerPan.view else { return false }
        let x = touch.location(in: view).x
        let fromEdge = view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? view.bounds.width - x : x
        guard fromEdge <= CGFloat(FixedChoices.readerSwipeEdgeZone) else { return false }
        // A finger held still at the edge is a press, not a swipe: the pan steps aside before a
        // long press is due (0.5 s), so the page's text selection and link menus still come.
        readerTouch += 1
        let token = readerTouch
        DispatchQueue.main.asyncAfter(deadline: .now() + FixedChoices.readerSwipeHoldLimit) { [weak self] in
            guard let self, token == self.readerTouch, self.readerPan.state == .possible else { return }
            self.readerPan.isEnabled = false
            self.readerPan.isEnabled = true
        }
        return true
    }

    /// Counts the touches Reader's pan took, so a late step-aside never cancels a newer one.
    private var readerTouch = 0

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer === readerPan, !(other is UITapGestureRecognizer),
              let reader = browser?.engineUI.reader.webView, let view = other.view else { return false }
        return view.isDescendant(of: reader)
    }

    static func leadingEdge(of view: UIView) -> UIRectEdge {
        view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? .right : .left
    }

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        guard let browser, let view = pan.view else { return }
        if readerPanned(pan, browser: browser, view: view) { return }
        if proofPanned(pan, browser: browser, view: view) { return }
        if pan.state == .began { movedPage = browser.webContainer }
        guard let page = movedPage else { return }
        let width = max(page.bounds.width, 1)
        // Travel toward the trailing edge, where the page leaves; on screen it moves by `direction`.
        let direction: CGFloat = view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? -1 : 1
        let travel = max(0, direction * pan.translation(in: view).x)
        switch pan.state {
        case .began:
            closing = browser.currentTab
            underlay = closing.flatMap { browser.beginOpenerUnderlay(for: $0) }
        case .changed:
            page.transform = CGAffineTransform(translationX: direction * travel, y: 0)
            if let underlay { browser.moveOpenerUnderlay(underlay, pageOffset: travel) }
        case .ended, .cancelled, .failed:
            let velocity = direction * pan.velocity(in: view).x
            let commits = pan.state == .ended
                && (travel > width * CGFloat(FixedChoices.openerSwipeCommit) || velocity > CGFloat(FixedChoices.openerSwipeFlickSpeed))
            let underlay = self.underlay
            let tab = closing
            guard commits, let tab, tab === browser.currentTab else {
                // Cancelled, or its tab gone from the screen: back from rest, not on along the finger.
                let speed = pan.state == .ended && !commits ? -velocity : 0
                let back = Motion.releaseVelocity(speed: speed, distance: travel, spring: Motion.tabSwitchSpring)
                Motion.animate(Motion.even(Motion.tabSwitchSpring, velocity: back), changes: {
                    page.transform = .identity
                    if let underlay { browser.moveOpenerUnderlay(underlay, pageOffset: 0) }
                }, completion: Motion.ensured(Motion.tabSwitchSpring) { [weak self, weak browser] in
                    guard let self else { return }
                    if let underlay { browser?.cancelOpenerUnderlay(underlay) }
                    self.end()
                })
                return
            }
            if underlay == nil { Signposts.signposter.emitEvent(Signposts.navBack, "closes child tab") }
            // The leaving page clears the edge with its shadow, as Back's pop does.
            let spring = underlay == nil ? Motion.tabSwitchSpring : Motion.backToOpenerSpring
            let pace = Motion.releaseVelocity(speed: velocity, distance: width + 24 - travel, spring: spring)
            Motion.animate(Motion.even(spring, velocity: pace), changes: {
                page.transform = CGAffineTransform(translationX: direction * (width + 24), y: 0)
                if let underlay { browser.moveOpenerUnderlay(underlay, pageOffset: width + 24) }
            }, completion: Motion.ensured(spring) { [weak self, weak browser, weak tab] in
                defer { self?.end() }
                guard let browser else { return }
                // Still the same tab, in the same pane, with nothing to go back to in its own
                // history: otherwise (a page that navigated meanwhile) the page just comes back.
                guard let tab, tab === browser.currentTab, browser.webContainer === page, !tab.canGoBack,
                      !browser.isShowingReader else {
                    page.transform = .identity
                    if let underlay { browser.cancelOpenerUnderlay(underlay) }
                    return
                }
                // Back's own path: it closes the tab, then shows the opener or the summary.
                browser.finishOpenerSwipe(closing: tab, underlay: underlay)
            })
        default:
            break
        }
    }

    private func end() {
        closing = nil
        underlay = nil
        movedPage = nil
    }

    /// A post tab opened from a card (`Messages/`; the proofs' too): the swipe drives the switcher's zoom back into
    /// the card instead of the pop, the page shrinking with the finger's travel. The release
    /// commits by the pop's own rule (`FixedChoices.openerSwipeCommit`, the flick speed); a page
    /// that changed meanwhile (navigated, Reader, another tab) goes back to its place instead.
    /// - Returns: whether the swipe was the proof's.
    private func proofPanned(_ pan: UIPanGestureRecognizer, browser: BrowserViewController, view: UIView) -> Bool {
        if pan.state == .began {
            guard let tab = browser.currentTab, browser.postReturnsToConversation(tab) else {
                isProofSwipe = false
                return false
            }
            isProofSwipe = true
            closing = tab
            proofBack = browser.postBeginBack(tab)
            // The zoom could not start (another one runs): Back's own path.
            if proofBack == nil { browser.postBackToConversation(tab, cause: .user) }
            return true
        }
        guard isProofSwipe else { return false }
        let finished = pan.state == .ended || pan.state == .cancelled || pan.state == .failed
        guard let transition = proofBack else {
            if finished { isProofSwipe = false; end() }
            return true
        }
        let width = max(view.bounds.width, 1)
        let direction: CGFloat = view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? -1 : 1
        let travel = max(0, direction * pan.translation(in: view).x)
        if pan.state == .changed {
            let progress = min(travel / width, 1)
            transition.update(progress: progress)
            browser.setChromeGalleryProgress(progress)
        } else if finished {
            let velocity = direction * pan.velocity(in: view).x
            let commits = pan.state == .ended
                && (travel > width * CGFloat(FixedChoices.openerSwipeCommit) || velocity > CGFloat(FixedChoices.openerSwipeFlickSpeed))
            let stillValid = closing.map { browser.messagesMayCloseForBack($0) } ?? false
            let landing: TabGalleryTransition.End = commits && stillValid ? .gallery : .page
            transition.finish(at: landing)
            browser.setChromeHiddenForGallery(landing == .gallery, animated: true, staggered: false)
            proofBack = nil
            isProofSwipe = false
            end()
        }
        return true
    }

    /// The swipe under way is a post tab's.
    private var isProofSwipe = false

    // MARK: Reader

    /// The reader web view the swipe under way moves, and the pop's shadow under it.
    private weak var reader: UIView?
    private var readerShade: UIView?

    /// Reader over the page: the reader follows the finger toward the trailing edge, casting the
    /// pop's shadow on the page under it, and a release past the pop's line (or a flick) slides it
    /// off and closes it as Back does; a short one springs back. A reader that closed or changed
    /// meanwhile is left to whatever closed it.
    /// - Returns: whether the swipe was Reader's.
    private func readerPanned(_ pan: UIPanGestureRecognizer, browser: BrowserViewController, view: UIView) -> Bool {
        if pan.state == .began {
            guard browser.isShowingReader, let webView = browser.engineUI.reader.webView, let container = webView.superview else {
                return false
            }
            reader = webView
            let shade = UIView()
            shade.isUserInteractionEnabled = false
            shade.bounds = webView.bounds
            shade.center = webView.center
            shade.layer.shadowColor = Palette.floatingShadow.resolvedColor(with: view.traitCollection).cgColor
            shade.layer.shadowOpacity = 0.18
            shade.layer.shadowRadius = 12
            shade.layer.shadowOffset = .zero
            shade.layer.shadowPath = UIBezierPath(rect: shade.bounds).cgPath
            container.insertSubview(shade, belowSubview: webView)
            readerShade = shade
            Signposts.signposter.emitEvent(Signposts.readerSwipe, "began")
            return true
        }
        guard let webView = reader else {
            if readerShade != nil, pan.state != .changed { endReader() }
            return readerShade != nil
        }
        let width = max(webView.bounds.width, 1)
        let direction: CGFloat = view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? -1 : 1
        let travel = max(0, direction * pan.translation(in: view).x)
        let move = { (offset: CGFloat) in
            let shift = CGAffineTransform(translationX: direction * offset, y: 0)
            webView.transform = shift
            self.readerShade?.transform = shift
        }
        switch pan.state {
        case .changed:
            move(travel)
        case .ended, .cancelled, .failed:
            let velocity = direction * pan.velocity(in: view).x
            let commits = pan.state == .ended
                && (travel > width * CGFloat(FixedChoices.openerSwipeCommit) || velocity > CGFloat(FixedChoices.openerSwipeFlickSpeed))
            guard commits else {
                let back = Motion.releaseVelocity(speed: pan.state == .ended ? -velocity : 0, distance: travel, spring: Motion.tabSwitchSpring)
                Motion.animate(Motion.even(Motion.tabSwitchSpring, velocity: back), changes: { move(0) }, completion: Motion.ensured(Motion.tabSwitchSpring) { [weak self] in self?.endReader() })
                Signposts.signposter.emitEvent(Signposts.readerSwipe, "cancelled")
                return true
            }
            Signposts.signposter.emitEvent(Signposts.navBack, "closes reader")
            let pace = Motion.releaseVelocity(speed: velocity, distance: width + 24 - travel, spring: Motion.backToOpenerSpring)
            Motion.animate(Motion.even(Motion.backToOpenerSpring, velocity: pace), changes: { move(width + 24) }, completion: Motion.ensured(Motion.backToOpenerSpring) { [weak self, weak browser, weak webView] in
                defer { self?.endReader() }
                guard let browser, let webView else { return }
                // Still the same reader: Back's own close, with nothing more to move.
                if browser.engineUI.reader.webView === webView { browser.closeReader(animated: false) }
                webView.transform = .identity
            })
        default:
            break
        }
        return true
    }

    private func endReader() {
        reader?.transform = .identity
        readerShade?.removeFromSuperview()
        readerShade = nil
        reader = nil
    }
}
#endif
