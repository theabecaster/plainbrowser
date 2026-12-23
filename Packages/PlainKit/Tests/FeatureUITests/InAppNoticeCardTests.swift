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

    /// Held, at the largest text size as at the usual one: every message is whole inside the chat,
    /// and Mute and Open are on the screen.
    @Test(arguments: [UIContentSizeCategory.large, .accessibilityExtraExtraExtraLarge])
    func theHeldChatIsWhole(_ size: UIContentSizeCategory) async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874)), browser = UIViewController()
        window.traitOverrides.preferredContentSizeCategory = size
        window.rootViewController = browser
        window.isHidden = false
        window.layoutIfNeeded()
        let model = MessagesFixtureModel(.standard), chat = MessagesFixtureModel.Conversation.runClub
        let messages = MessagesViewController(model: model, style: .held)
        let held = InAppNoticeHeld(
            messages: messages, model: model, conversation: chat, from: CGRect(x: 8, y: 66, width: 386, height: 120), isPrivate: false
        )
        #expect(held.show(over: browser))
        let controller = try #require(messages.openConversationControllerForTests)
        let list = controller.collectionView
        // Its way in is over and its rows are there, however long that takes here.
        try await until {
            window.layoutIfNeeded()
            return !list.visibleCells.isEmpty && messages.view.superview?.layer.animationKeys()?.isEmpty != false
        }
        #expect(list.bounds.width == 386)
        #expect(controller.measuredWidth == list.bounds.width)
        var seen = 0
        for case let cell as ChatMessageCell in list.visibleCells {
            guard let index = list.indexPath(for: cell)?.item, let bubble = cell.layout?.bubble else { continue }
            seen += 1
            #expect(bubble == controller.rows[index].bubble, "row \(index) shows its newest layout; the list is \(list.bounds.size), measured \(controller.measuredWidth)")
            #expect(bubble.minX >= 0 && bubble.maxX <= list.bounds.width, "row \(index): \(bubble) in \(list.bounds.width)")
        }
        #expect(seen > 0)
        for id in ["inAppNotice.mute", "inAppNotice.open"] {
            let button = try #require(held.view.firstForTest(id))
            #expect(window.bounds.contains(button.convert(button.bounds, to: window)))
        }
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

    /// In the last of its time it ages, says so when its glue fails, and falls out of the page's way;
    /// a finger or newer words before that make it fresh again.
    @Test func itAgesAndAFingerMakesItFresh() async throws {
        await NoticeStickerKit.load(within: 20)
        let kit = try #require(NoticeStickerKit.ready)
        try await until { kit.canLeave }
        // A card ages only in a window, and nothing else keeps this one.
        let (window, _, card) = shown()
        defer { window.isHidden = true }
        await card.prepareToArrive()
        var aged = 0
        card.onAged = { aged += 1 }
        card.arrive()
        #expect(card.age() && card.isAging)
        card.freshen()
        #expect(!card.isAging)
        // Refused while it is still being put on: asked again, as the browser does at its next look.
        try await until {
            if !card.isAging { _ = card.age() }
            return aged > 0
        }
        #expect(card.isAging && !card.holdsOn)
        var isDone = false
        card.leave(.time) { isDone = true }
        #expect(card.holdsOn)
        try await until { !card.holdsOn }
        #expect(!isDone)
        try await until { isDone }
    }

    /// A poll's interval, not a wait.
    private func until(_ isTrue: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(20)
        while !isTrue() {
            try #require(ContinuousClock.now < end, "within 20 s")
            try await Task.sleep(for: .milliseconds(20))
        }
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

private extension UIView {
    func firstForTest(_ id: String) -> UIView? {
        if accessibilityIdentifier == id { return self }
        for view in subviews { if let found = view.firstForTest(id) { return found } }
        return nil
    }
}
#endif
