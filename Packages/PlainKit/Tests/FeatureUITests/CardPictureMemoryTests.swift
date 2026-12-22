#if os(iOS)
import BrowserCore
import Foundation
import Testing
import UIKit
@testable import FeatureUI

/// A memory warning empties a conversation's card pictures, but nothing on screen changes: the
/// cards that show keep their picture (and the zoom finds it), and one scrolled back to shows its
/// stand-in at once and its picture after the usual decode.
@MainActor @Suite(.serialized) struct CardPictureMemoryTests {
    @Test func aWarningKeepsTheCardsOnScreenAndTheRestComeBack() async throws {
        let conversation = MessagesFixtureModel.Conversation.runClub
        let messages = Self.cards(12)
        let model = MessagesFixtureModel(.standard, sendDelay: .seconds(600))
        model.replaceHistory(messages, in: conversation)
        let host = CardPictureHost()
        let controller = ConversationViewController(conversation: conversation, model: model, host: host)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        controller.view.frame = window.bounds
        controller.view.layoutIfNeeded()
        try await wait("the rows") { controller.rowCount >= messages.count }

        // Up to the oldest card, then back down to the newest: both ends are decoded.
        let oldest = messages[0].id
        scroll(controller, to: 0)
        try await wait("the oldest card's picture") { controller.postPicture(for: oldest) != nil }
        scroll(controller, to: controller.layout.contentHeight - controller.collectionView.bounds.height)
        try await wait("the pictures on screen") {
            let shown = Self.shown(controller)
            return !shown.isEmpty && shown.allSatisfy { controller.postPicture(for: $0.key) != nil && $0.value === controller.postPicture(for: $0.key) }
        }
        let before = Self.shown(controller)
        try #require(before[oldest] == nil, "the oldest card is off screen")
        try #require(controller.postPicture(for: oldest) != nil, "and still kept")

        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)

        #expect(controller.postPicture(for: oldest) == nil, "a card off screen gives its picture back")
        let after = Self.shown(controller)
        #expect(after.count == before.count)
        for (id, image) in before {
            #expect(after[id] === image, "a card on screen keeps its picture")
            #expect(controller.postPicture(for: id) === image, "and its zoom still finds it")
        }

        scroll(controller, to: 0)
        let back = Self.shown(controller)
        #expect(back[oldest] != nil, "scrolled back to, it shows its stand-in at once, never an empty place")
        let start = ContinuousClock.now
        try await wait("the oldest card's picture again") {
            controller.postPicture(for: oldest).map { $0 === Self.shown(controller)[oldest] } ?? false
        }
        print("CARD-PICTURE-BACK \(ContinuousClock.now - start)")
    }

    /// The pictures the cards on screen show, by message.
    private static func shown(_ controller: ConversationViewController) -> [UUID: UIImage] {
        var shown: [UUID: UIImage] = [:]
        for case let cell as ChatMessageCell in controller.collectionView.visibleCells {
            if let id = cell.message?.id, let image = cell.cardView.pictureView.image { shown[id] = image }
        }
        return shown
    }

    private func scroll(_ controller: ConversationViewController, to y: CGFloat) {
        let list = controller.collectionView
        controller.scrollViewWillBeginDragging(list)
        list.contentOffset.y = max(0, y)
        controller.scrollViewDidScroll(list)
        controller.scrollViewDidEndDragging(list, willDecelerate: false)
        controller.view.layoutIfNeeded()
    }

    private func wait(_ what: String, until done: () -> Bool) async throws {
        // A poll inside a bounded wait; 30 s only guards a hang.
        let deadline = ContinuousClock.now + .seconds(30)
        while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(done(), "\(what) did not come")
    }

    private static func cards(_ count: Int) -> [ChatMessage] {
        let sam = ChatPerson(id: MessagesFixtureModel.id(5), name: "Sam Okafor", handle: "sam")
        let start = MessagesFixtureModel.referenceNow.addingTimeInterval(-90 * Double(count + 10))
        return (0..<count).map { index in
            let color = UIColor(hue: CGFloat(index) / CGFloat(count), saturation: 0.8, brightness: 0.8, alpha: 1)
            var card = PostCard(url: URL(string: "https://example.com/\(index)")!, platform: nil, title: "Card \(index)", imageAspect: 1)
            card.imageData = picture(color, side: 900)
            return ChatMessage(
                id: MessagesFixtureModel.id(60_000 + index), sender: sam, isOwn: false, text: "", card: card,
                cardThumb: picture(color, side: 24), date: start.addingTimeInterval(90 * Double(index))
            )
        }
    }

    private static func picture(_ color: UIColor, side: CGFloat) -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: side, height: side)
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }.jpegData(compressionQuality: 0.8)
    }
}

private final class CardPictureHost: ConversationHost {
    func conversation(_ conversation: ConversationViewController, openPost message: ChatMessage) {}
    func conversation(_ conversation: ConversationViewController, openLink url: URL) {}
    func conversationShowInfo(_ conversation: ConversationViewController) {}
    func conversationGoBack(_ conversation: ConversationViewController) {}
    func conversation(_ conversation: ConversationViewController, say text: String) {}
    func conversationDidDeliverSend(_ conversation: ConversationViewController) {}
    func conversation(_ conversation: ConversationViewController, menuItemsFor message: ChatMessage) -> [UIMenuElement] { [] }
    var conversationCanCheckCode: Bool { false }
    func conversation(_ conversation: ConversationViewController, checkCodeOf person: ChatPerson) {}
}
#endif
