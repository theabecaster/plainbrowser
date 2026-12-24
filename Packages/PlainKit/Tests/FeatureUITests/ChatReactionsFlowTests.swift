#if os(iOS)
import Foundation
import Testing
import UIKit
@testable import FeatureUI

/// Who reacted, in a real conversation on the made-up data, with no simulated taps (reaction-who):
/// open the card from the row's own pill, take the reaction back from it, and open it again. After
/// the take-back the row's new pill still answers as the reactions, the closing card lets touches
/// through, and nothing is left set that would keep the next card from opening.
@MainActor @Suite(.serialized) struct ChatReactionsFlowTests: ChatGalleryTestSupport {
    @Test func openTakeBackOpenAgain() async throws {
        let model = MessagesFixtureModel(.standard)
        let chat = MessagesFixtureModel.Conversation.runClub
        let messages = MessagesViewController(model: model, style: .pane)
        try await withWindow(root: messages) { window in
            let conversation = ConversationViewController(conversation: chat, model: model, host: messages)
            embedChild(conversation, in: messages)
            defer { removeChild(conversation) }
            conversation.view.frame = window.bounds
            conversation.view.layoutIfNeeded()
            let id = try #require(model.messages(in: chat).first { $0.text == "Okay even if it is" }?.id)

            @MainActor func cell() async throws -> ChatMessageCell {
                var found: ChatMessageCell?
                try await untilEachTurn("the row of Noor's message on screen") {
                    conversation.view.layoutIfNeeded()
                    guard let index = conversation.indexByMessage[id] else { return false }
                    let path = IndexPath(item: index, section: 0)
                    if conversation.collectionView.cellForItem(at: path) == nil {
                        conversation.collectionView.scrollToItem(at: path, at: .centeredVertically, animated: false)
                        conversation.collectionView.layoutIfNeeded()
                    }
                    found = conversation.collectionView.cellForItem(at: path) as? ChatMessageCell
                    return found?.message?.id == id && found?.reactionsView != nil
                }
                return try #require(found)
            }

            /// What a tap on the pill's middle does: the row says it is the reactions, and the
            /// conversation opens the card from that pill.
            @MainActor func tapPill() async throws -> ChatReactionsCard {
                let row = try await cell()
                let pill = try #require(row.reactionsView)
                let point = pill.convert(CGPoint(x: pill.bounds.midX, y: pill.bounds.midY), to: row)
                guard case .reactions = row.part(at: point) else {
                    Issue.record("the pill's middle is not the reactions")
                    throw ChatGalleryTestSupportTypes.TimedOut(what: "pill")
                }
                // Nothing over the pill takes the touch (a closing card's backdrop included).
                let inWindow = pill.convert(CGPoint(x: pill.bounds.midX, y: pill.bounds.midY), to: window)
                let hit = window.hitTest(inWindow, with: nil)
                #expect(hit.map { $0 === row || $0.isDescendant(of: row) } == true, "the touch reaches the row: \(String(describing: hit))")
                let message = try #require(row.message)
                let focus = try #require(row.focusFrame)
                conversation.showReactions(
                    for: message, pill: pill.convert(pill.bounds, to: conversation.view), focus: row.convert(focus, to: conversation.view)
                )
                var shown: ChatReactionsCard?
                try await untilEachTurn("the card shows") {
                    shown = conversation.reactionsCard
                    return shown?.superview != nil
                }
                return try #require(shown)
            }

            let first = try await tapPill()
            // While it shows, a touch anywhere else (the header, the history, the composer) lands
            // on its backdrop, and VoiceOver reaches only the card.
            for point in [CGPoint(x: window.bounds.midX, y: 90), CGPoint(x: window.bounds.midX, y: 180), CGPoint(x: window.bounds.midX, y: window.bounds.maxY - 60)] {
                let hit = window.hitTest(point, with: nil)
                #expect(hit.map { $0 === first || $0.isDescendant(of: first) } == true, "a touch at \(point) reaches the card's backdrop: \(String(describing: hit))")
            }
            #expect((conversation.view.accessibilityElements as? [UIView])?.contains { $0 === first } == true)
            #expect(conversation.view.accessibilityElements?.count == 1)
            #expect(first.reactors.rows.first?.isMine == true)
            #expect(first.reactors.rows.count == 3)
            let mine = try #require(Self.find("chat.reactions.mine", in: first) as? UIControl)
            mine.sendActions(for: .touchUpInside)
            #expect(first.closed)
            #expect(conversation.reactionsCard == nil, "nothing left set by a take-back")
            // While it fades, it takes no touch.
            #expect(first.isUserInteractionEnabled == false)
            try await untilEachTurn("the count drops to two") {
                let now = model.messages(in: chat).first { $0.id == id }?.reactions.first
                return now?.count == 2 && now?.isMine == false
            }

            let again = try await tapPill()
            #expect(again !== first)
            #expect(again.reactors.rows.count == 2)
            #expect(again.reactors.rows.allSatisfy { !$0.isMine })
            again.dismiss(animated: false)
            #expect(conversation.reactionsCard == nil)
        }
    }

    static func find(_ id: String, in view: UIView) -> UIView? {
        if view.accessibilityIdentifier == id { return view }
        for sub in view.subviews { if let hit = find(id, in: sub) { return hit } }
        return nil
    }
}
#endif
