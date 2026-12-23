#if os(iOS)
@testable import FeatureUI
import Testing
import UIKit

/// The in-app notice's card (docs/research/in-app-notices.md).
@MainActor
@Suite struct InAppNoticeCardTests {
    private func shown() -> (window: UIWindow, under: UIView, card: InAppNoticeCard) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let under = UIView(frame: window.bounds)
        window.addSubview(under)
        window.isHidden = false
        let card = InAppNoticeCard(isPrivate: false)
        card.show(.init(title: "Ana", body: "See you at 7", chat: nil))
        window.addSubview(card)
        card.frame = CGRect(x: 8, y: 66, width: 386, height: 72)
        return (window, under, card)
    }

    /// Its own from the first moment it is seen, so a finger can catch it on its way in; before
    /// that, after it and beside it, the page's.
    @Test func itsTouchesAreItsOwnOnlyWhileItIsThere() {
        let (window, under, card) = shown()
        let point = CGPoint(x: 200, y: 100)
        #expect(window.hitTest(point, with: nil) === under)
        card.arrive()
        // On the card or anything in it: its gestures hear those too.
        #expect(window.hitTest(point, with: nil)?.isDescendant(of: card) == true)
        #expect(window.hitTest(CGPoint(x: 200, y: 300), with: nil) === under)
        card.leave(.time) {}
        #expect(window.hitTest(point, with: nil) === under)
    }

    /// A private tab came up: no fade with its words in it.
    @Test func atOnceIsAtOnce() {
        let (_, _, card) = shown()
        card.arrive()
        var isDone = false
        card.leave(.atOnce) { isDone = true }
        #expect(isDone)
        #expect(card.isHidden)
    }
}
#endif
