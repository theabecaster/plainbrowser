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
    #if DEBUG
    /// The Messages proofs' zoom back into a card, driven by this swipe (`+Proofs`).
    private var proofBack: TabGalleryTransition?
    #endif

    func install(on view: UIView, browser: BrowserViewController) {
        self.browser = browser
        // The leading edge, as the system's swipe back: the right one in right-to-left, where the
        // side pane takes the left (`sidePaneEdge`), so the two never share an edge.
        pan.edges = Self.leadingEdge(of: view)
        view.registerForTraitChanges([UITraitLayoutDirection.self]) { [weak self] (view: UIView, _) in
            self?.pan.edges = Self.leadingEdge(of: view)
        }
        pan.delegate = self
        pan.addTarget(self, action: #selector(panned(_:)))
        view.addGestureRecognizer(pan)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let browser, let tab = browser.currentTab, !browser.isEditingAddress, !browser.isShowingGallery,
              browser.presentedViewController == nil, closing == nil else { return false }
        // A source opened from a summary goes back to the summary, as its Back button does.
        var returns = browser.returnsToOpener(tab) || browser.summaryUI.returnTab === tab
        #if DEBUG
        returns = returns || browser.proofReturnsToConversation(tab)
        #endif
        return returns && !tab.canGoBack && !browser.isShowingReader
    }

    static func leadingEdge(of view: UIView) -> UIRectEdge {
        view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? .right : .left
    }

    @objc private func panned(_ pan: UIScreenEdgePanGestureRecognizer) {
        guard let browser, let view = pan.view else { return }
        #if DEBUG
        if proofPanned(pan, browser: browser, view: view) { return }
        #endif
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
                Motion.animate(Motion.tabSwitch, changes: {
                    page.transform = .identity
                    if let underlay { browser.moveOpenerUnderlay(underlay, pageOffset: 0) }
                }, completion: { [weak self, weak browser] in
                    guard let self else { return }
                    if let underlay { browser?.cancelOpenerUnderlay(underlay) }
                    self.end()
                })
                return
            }
            if underlay == nil { Signposts.signposter.emitEvent(Signposts.navBack, "closes child tab") }
            // The leaving page clears the edge with its shadow, as Back's pop does.
            Motion.animate(underlay == nil ? Motion.tabSwitch : Motion.backToOpener, changes: {
                page.transform = CGAffineTransform(translationX: direction * (width + 24), y: 0)
                if let underlay { browser.moveOpenerUnderlay(underlay, pageOffset: width + 24) }
            }, completion: { [weak self, weak browser, weak tab] in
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

    #if DEBUG
    /// The Messages proofs' post tab (`+Proofs`): the swipe drives the switcher's zoom back into
    /// the card instead of the pop, the page shrinking with the finger's travel. The release
    /// commits by the pop's own rule (`FixedChoices.openerSwipeCommit`, the flick speed); a page
    /// that changed meanwhile (navigated, Reader, another tab) goes back to its place instead.
    /// - Returns: whether the swipe was the proof's.
    private func proofPanned(_ pan: UIScreenEdgePanGestureRecognizer, browser: BrowserViewController, view: UIView) -> Bool {
        if pan.state == .began {
            guard let tab = browser.currentTab, browser.proofReturnsToConversation(tab) else {
                isProofSwipe = false
                return false
            }
            isProofSwipe = true
            closing = tab
            proofBack = browser.proofBeginBack(tab)
            // The zoom could not start (another one runs): Back's own path.
            if proofBack == nil { browser.proofBackToConversation(tab) }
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
            let stillValid = closing.map { browser.proofMayCloseForBack($0) } ?? false
            let landing: TabGalleryTransition.End = commits && stillValid ? .gallery : .page
            transition.finish(at: landing)
            browser.setChromeHiddenForGallery(landing == .gallery, animated: true, staggered: false)
            proofBack = nil
            isProofSwipe = false
            end()
        }
        return true
    }

    /// The swipe under way is the proof's.
    private var isProofSwipe = false
    #endif
}
#endif
