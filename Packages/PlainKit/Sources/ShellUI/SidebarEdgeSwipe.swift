#if canImport(UIKit)
import BrowserCore
import UIKit

/// The swipe in from the sidebar's edge shows a hidden sidebar where the page has no history
/// that way (owner, 2026-12-01: "swiping from the side the tabs pane is on should show it", then
/// "Go back"): Tab Layout Left takes the leading edge, Right the trailing one (mirrored in
/// right-to-left, as the column is). With history that way the edge is the page's, as without
/// the sidebar: WebKit's swipe back (or the opener swipe) or forward runs, and this one does not
/// begin. Where it begins, WebKit's swipes and the side pane's on the same edge wait for it to
/// fail. Shown, the sidebar's own drag hides it again. The edge follows the finger 1:1 through
/// the sidebar's drag (Hidden, Rail, Expanded) and springs to rest with it
/// (docs/state-rules.md, "The sidebar"; docs/decisions.md, "The skinny bar and the full sidebar").
final class SidebarEdgeSwipe: NSObject, UIGestureRecognizerDelegate {
    weak var browser: BrowserViewController?
    let pan = UIScreenEdgePanGestureRecognizer()

    func install(on view: UIView, browser: BrowserViewController) {
        self.browser = browser
        pan.name = "sidebar edge"
        pan.delegate = self
        pan.addTarget(self, action: #selector(panned(_:)))
        view.addGestureRecognizer(pan)
        updateEdge()
    }

    /// The screen edge the sidebar sits on now (`sidebarScreenEdge`); none without a sidebar.
    func updateEdge() {
        let edge = browser?.sidebarScreenEdge ?? []
        if pan.edges != edge { pan.edges = edge }
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        browser?.sidebarEdgeSwipeMayBegin ?? false
    }

    /// WebKit's own edge swipes and the side pane's on the same edge wait for this one to fail,
    /// only while it may begin: with history that way the page's swipe never waits for it.
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer
    ) -> Bool {
        guard let browser, browser.sidebarEdgeSwipeMayBegin,
              let edge = other as? UIScreenEdgePanGestureRecognizer, edge !== pan,
              !pan.edges.isEmpty, !edge.edges.isDisjoint(with: pan.edges), let view = edge.view else { return false }
        return view.isDescendant(of: browser.view)
    }

    @objc private func panned(_ pan: UIScreenEdgePanGestureRecognizer) {
        guard let browser, let view = pan.view else { return }
        // Toward the page is positive whichever edge the sidebar is on.
        let inward: CGFloat = pan.edges.contains(.left) ? 1 : -1
        let travel = inward * pan.translation(in: view).x
        let velocity = inward * pan.velocity(in: view).x
        switch pan.state {
        case .began: browser.sidebarEdgeSwiped(.began, widening: travel, velocity: velocity)
        case .changed: browser.sidebarEdgeSwiped(.changed, widening: travel, velocity: velocity)
        case .ended: browser.sidebarEdgeSwiped(.ended, widening: travel, velocity: velocity)
        case .cancelled, .failed: browser.sidebarEdgeSwiped(.ended, widening: travel, velocity: 0)
        default: break
        }
    }
}
#endif
