#if os(iOS)
import BrowserCore
import Foundation
import Testing
import UIKit
@testable import FeatureUI

/// Hide and Hide Again cover a message's row in the same pass, whatever the message holds
/// (fix-emoji-hide-cover, found by the chat-send-scroll lane's tests). In a long chat the covered
/// layout is measured off the main thread; until it comes, the row covers in place
/// (`ChatRowLayout.coveredInPlace`), over what the message showed. An emoji-only message has no
/// bubble, only its text: its row was left as it was, readable until the next measure.
@MainActor
@Suite(.serialized) struct HideCoverInPlaceTests {
    private let conversation = MessagesFixtureModel.Conversation.runClub
    private let sam = ChatPerson(id: MessagesFixtureModel.id(5), name: "Sam Okafor", handle: "sam")

    private func message(_ index: Int, text: String) -> ChatMessage {
        ChatMessage(
            id: MessagesFixtureModel.id(80_000 + index), sender: sam, isOwn: false, text: text,
            date: MessagesFixtureModel.referenceNow.addingTimeInterval(-90 * Double(400 - index))
        )
    }

    /// Every kind of message whose rows have no bubble, or more than a bubble: emoji only, a photo
    /// with an emoji caption, a card with an emoji line, a photo alone, a card alone; and a plain
    /// line for comparison.
    private func kinds() -> [(String, ChatMessage)] {
        var photoEmoji = message(1, text: "😂")
        photoEmoji.media = [ChatMedia(id: "cover/1", index: 0, kind: .photo, aspect: 1.5)]
        var cardEmoji = message(2, text: "🔥")
        cardEmoji.card = PostCard(url: URL(string: "https://example.com/p")!, platform: nil, authorName: "Ivy", caption: "c", title: "Trail map")
        var photo = message(3, text: "")
        photo.media = [ChatMedia(id: "cover/3", index: 0, kind: .photo, aspect: 1)]
        var card = message(4, text: "")
        card.card = PostCard(url: URL(string: "https://example.com/q")!, platform: nil, authorName: "Ivy", caption: "c", title: "Route")
        return [
            ("emoji only", message(0, text: "👍")), ("a photo with an emoji caption", photoEmoji), ("a card with an emoji line", cardEmoji),
            ("a photo alone", photo), ("a card alone", card), ("a line of text", message(5, text: "On my way")),
        ]
    }

    /// Each row covered in place: a cover over everything the row showed, and nothing of the
    /// message left in it.
    @Test func everyKindCoversInPlace() throws {
        let fonts = ChatFonts(category: .large)
        for (name, message) in kinds() {
            let timeline = ChatTimeline(messages: [message], isGroup: true, now: MessagesFixtureModel.referenceNow)
            let rows = ChatMeasurer.measure(timeline.rows, width: 390, isGroup: true, fonts: fonts)
            let row = try #require(rows.last { $0.id.message == message.id && $0.id.part == .message })
            let shown = [row.media, row.card, row.bubble, row.text].compactMap { $0 }
            let covered = row.coveredInPlace()
            let cover = try #require(covered.cover, "\(name): the row did not cover")
            for frame in shown {
                #expect(cover.contains(frame), "\(name): \(frame) shows outside the cover \(cover)")
            }
            #expect(covered.text == nil && covered.attributedText == nil && covered.media == nil && covered.card == nil, "\(name): content left")
            guard case .bubble(_, let bubble) = covered.row else { Issue.record("\(name): not a bubble"); continue }
            #expect(bubble.message.text.isEmpty && bubble.message.media.isEmpty && bubble.message.card == nil, "\(name): the copy holds content")
        }
    }

    /// The screen: a long chat (its rows measured off the main thread), each kind hidden and shown
    /// on this visit; Hide on one, then Hide Again on the rest: each row is covered when the call
    /// returns, before any measure comes back.
    @Test func hideAndHideAgainCoverEveryKindAtOnce() async throws {
        let kinds = kinds()
        var history = (0..<250).map { message(100 + $0, text: "Line \($0)") }
        for (_, kind) in kinds {
            var hidden = kind
            hidden.isHidden = true
            history.append(hidden)
        }
        let model = MessagesFixtureModel(.standard, sendDelay: .seconds(600))
        model.replaceHistory(history, in: conversation)
        let controller = ConversationViewController(conversation: conversation, model: model, host: CoverHost())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.isHidden = false
        controller.view.frame = window.bounds
        controller.view.layoutIfNeeded()
        let ids = kinds.map(\.1.id)
        func coveredNow(_ id: UUID) -> Bool {
            controller.indexByMessage[id].map { controller.rows[$0].cover != nil } ?? false
        }
        func waitFor(_ done: () -> Bool) async {
            // A poll inside a bounded wait (docs/testing.md, 30 s for Plain's own pipelines).
            let deadline = ContinuousClock.now + .seconds(30)
            while !done(), ContinuousClock.now < deadline {
                await Task.yield()
                controller.view.layoutIfNeeded()
            }
        }
        await waitFor { ids.allSatisfy { coveredNow($0) } }
        #expect(ids.allSatisfy { coveredNow($0) }, "hidden messages open covered")
        // Shown on this visit: their rows uncover.
        controller.hiddenVisit.confirm()
        controller.hiddenVisit.show(ids, in: model.messages(in: conversation))
        controller.measure(controller.shownMessages(), width: controller.columnWidth)
        await waitFor { ids.allSatisfy { !coveredNow($0) } }
        #expect(ids.allSatisfy { !coveredNow($0) }, "shown messages uncover")
        // Hide on the first (emoji only): covered when the call returns.
        let first = try #require(controller.shownMessages().first { $0.id == ids[0] })
        controller.hide(first)
        #expect(coveredNow(ids[0]), "Hide left the emoji-only message readable")
        // Hide Again on the rest: each covered when the call returns.
        controller.endHiddenVisit("again")
        for (name, kind) in kinds.dropFirst() {
            #expect(coveredNow(kind.id), "Hide Again left \(name) uncovered")
        }
    }
}

@MainActor
private final class CoverHost: ConversationHost {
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
