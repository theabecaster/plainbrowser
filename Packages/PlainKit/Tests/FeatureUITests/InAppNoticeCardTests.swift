#if os(iOS)
@testable import FeatureUI
import QuartzCore
import Testing
import UIKit
import simd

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

    /// It dries only once it lies flat, and says so once when its glue fails; a finger before that
    /// makes it fresh, and it can dry anew; then it falls and its stay is over. Its frames are read
    /// by a clock of the test's.
    @Test func itAgesAndAFingerMakesItFresh() async throws {
        let kit = try await readyKit()
        let sheet = SIMD2<Float>(386, 72), pixels = SIMD2<Float>(1206, 984)
        let picture = try #require(NoticeStickerPicture(
            ink: Data(count: 386 * 72 * 4), width: 386, height: 72, bytesPerRow: 386 * 4, scale: 1,
            radius: InAppNoticeCard.radius, paper: SIMD3(1, 1, 1), outlined: false, kit: kit
        ))
        let sticker = NoticeStickerRenderer(
            kit: kit, motion: NoticeStickerMotion(area: SIMD2(402, 328), sheet: sheet, radius: 20, middle: .zero, seed: 3), picture: picture,
            onPress: { _ in }, onGone: {}
        )
        let paper = NoticeStickerPaper(sheet: sheet, room: 770, mirrored: false, seed: 3)
        var time = CACurrentMediaTime()
        func go(for length: Double) -> [NoticeStickerRenderer.Frame] {
            let end = time + length
            var frames: [NoticeStickerRenderer.Frame] = []
            while time < end {
                if let frame = sticker.frame(at: time, pixels: pixels) { frames.append(frame) }
                time += 1 / 60
            }
            return frames
        }

        sticker.press()
        #expect(go(for: 0.1).first?.began == true)
        // Asked outside `#expect`, which takes no closure that is Sendable.
        func leaves() -> Bool { sticker.leave(paper, onDry: {}) }
        #expect(!leaves(), "not while it is put on")
        _ = go(for: 2)
        #expect(leaves())
        let drying = go(for: NoticeStickerPaper.dries / 2)
        #expect(!drying.isEmpty && drying.allSatisfy { $0.isAging && $0.onDry == nil })

        sticker.smooth(at: time)
        _ = go(for: 0.5)
        #expect(sticker.frame(at: time, pixels: pixels) == nil, "it lies still again")

        #expect(leaves())
        let last = go(for: paper.end + 0.1)
        #expect(last.count { $0.onDry != nil } == 1)
        let dried = try #require(last.firstIndex { $0.onDry != nil })
        #expect(last[..<dried].allSatisfy(\.isAging) && !last[dried...].contains(where: \.isAging))
        #expect(last.last?.isLast == true && last.count { $0.isLast } == 1)
    }

    /// Its frames may stop as it leaves (no window of this test's is on a screen, so they do): it
    /// lets go of the page and is gone by the clock.
    @Test func itsStayEndsWithoutFrames() async throws {
        _ = try await readyKit()
        // A card ages only in a window, and nothing else keeps this one.
        let (window, _, card) = shown()
        defer { window.isHidden = true }
        // A card whose picture is late shows still, and never ages: here it waits for it.
        await card.prepareToArrive(within: 30)
        card.arrive()
        #expect(card.age() && card.isAging)
        card.freshen()
        #expect(!card.isAging)
        #expect(card.age())
        var isDone = false
        card.leave(.time) { isDone = true }
        #expect(card.holdsOn && !isDone)
        try await until { !card.holdsOn }
        try await until { isDone }
    }

    private func readyKit() async throws -> NoticeStickerKit {
        await NoticeStickerKit.load(within: 20)
        let kit = try #require(NoticeStickerKit.ready)
        try await until { kit.canLeave }
        return kit
    }

    /// A poll's interval, not a wait.
    private func until(_ isTrue: () -> Bool, at place: SourceLocation = #_sourceLocation) async throws {
        let end = ContinuousClock.now + .seconds(20)
        while !isTrue() {
            try #require(ContinuousClock.now < end, "within 20 s", sourceLocation: place)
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
