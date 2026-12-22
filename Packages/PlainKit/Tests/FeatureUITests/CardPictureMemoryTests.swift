#if os(iOS)
import BrowserCore
import Foundation
import Testing
import UIKit
@testable import FeatureUI

/// A memory warning empties a conversation's card pictures, but nothing on screen changes: the
/// cards that show keep their picture (and the zoom finds it), and one scrolled back to loads as any
/// card does: its stand-in at once, its picture after the usual decode.
@MainActor @Suite(.serialized) struct CardPictureMemoryTests: ChatGalleryTestSupport {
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
        try await untilEachTurn("the rows") { controller.rowCount >= messages.count }

        // Up to the oldest card, then back down to the newest: both ends are decoded.
        let oldest = messages[0].id
        scroll(controller, to: 0)
        try await untilEachTurn("the oldest card's picture") { controller.postPicture(for: oldest) != nil }
        scroll(controller, to: controller.layout.contentHeight - controller.collectionView.bounds.height)
        try await untilEachTurn("the pictures on screen") {
            let shown = Self.shown(controller)
            return !shown.isEmpty && shown.count == controller.collectionView.visibleCells.count && shown.allSatisfy { controller.postPicture(for: $0.key) != nil && $0.value === controller.postPicture(for: $0.key) }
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
        let start = ContinuousClock.now
        try await untilEachTurn("the oldest card's picture again") {
            controller.postPicture(for: oldest).map { $0 === Self.shown(controller)[oldest] } ?? false
        }
        print("CARD-PICTURE-BACK \(ContinuousClock.now - start)")
    }

    /// A stand-in decoded before shows in the same call, not an empty place until the picture is
    /// decoded again.
    @Test func aDecodedStandInShowsAtOnce() async throws {
        let message = Self.cards(1)[0]
        let pictures = ChatPictures()
        let decoded: UIImage? = await withCheckedContinuation { done in
            pictures.loadThumb(message) { done.resume(returning: $0) }
        }
        let standIn = try #require(decoded)
        let fonts = ChatFonts(category: .large)
        let rows = ChatMeasurer.measure(
            ChatTimeline(messages: [message], isGroup: false, now: message.date).rows, width: 390, isGroup: false, fonts: fonts
        )
        let layout = try #require(rows.first { if case .bubble = $0.row { true } else { false } })
        let cell = ChatMessageCell(frame: CGRect(x: 0, y: 0, width: 390, height: layout.height))
        cell.configure(layout, fonts: fonts, pictures: pictures)
        #expect(cell.cardView.pictureView.image === standIn)
        try await untilEachTurn("the picture") { pictures.cached(message.id) != nil && cell.cardView.pictureView.image === pictures.cached(message.id) }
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
