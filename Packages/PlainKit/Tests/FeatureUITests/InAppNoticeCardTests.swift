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
        card.park()
        return (window, under, card)
    }

    /// A finger already on its way to the page lands on the page; once the card lies still it is
    /// the card's.
    @Test(.timeLimit(.minutes(1))) func aTouchBeforeItSettlesIsThePages() async {
        let (window, under, card) = shown()
        let point = CGPoint(x: 200, y: 100)
        #expect(window.hitTest(point, with: nil) === under)
        card.arrive()
        #expect(!card.isSettled)
        #expect(window.hitTest(point, with: nil) === under)
        // Awaited, not a run loop inside the test: the main queue, which settles it, waits for the test.
        await withCheckedContinuation { done in card.onSettled = { done.resume() } }
        #expect(card.isSettled)
        // On the card or anything in it: its gestures hear those too.
        #expect(window.hitTest(point, with: nil)?.isDescendant(of: card) == true)
        // Outside it, always the page's.
        #expect(window.hitTest(CGPoint(x: 200, y: 300), with: nil) === under)
        card.leave(.time) {}
        #expect(window.hitTest(point, with: nil) === under)
    }

    /// The splash's light: flat paper is exactly 1, so the card at rest is its own picture.
    @Test func flatPaperIsLitExactlyOnce() {
        #expect(InAppNoticeCard.light(x: 0, y: 0) == 1)
        #expect(InAppNoticeCard.light(x: -52, y: 0) < 0.7)
        #expect(abs(InAppNoticeCard.light(x: 7, y: 0) - 1) < 0.05)
    }
}
#endif
