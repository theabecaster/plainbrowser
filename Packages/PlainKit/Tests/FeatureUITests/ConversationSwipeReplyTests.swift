#if os(iOS)
import Foundation
import Testing
import UIKit
@testable import FeatureUI

/// The reply swipe holds the message it started on, not its row (bug audit W2): a row above
/// deleted while the finger is down moves every row below up by one, and the swipe still quotes
/// the message it began on.
@MainActor @Suite(.serialized) struct ConversationSwipeReplyTests: ChatGalleryTestSupport {
    @Test func aRowDeletedAboveKeepsTheSwipesMessage() async throws {
        let model = MessagesFixtureModel(.standard)
        let chat = MessagesFixtureModel.Conversation.runClub
        let messages = MessagesViewController(model: model, style: .pane)
        try await withWindow(root: messages) { window in
            let conversation = ConversationViewController(conversation: chat, model: model, host: messages)
            embedChild(conversation, in: messages)
            defer { removeChild(conversation) }
            conversation.view.frame = window.bounds
            conversation.view.layoutIfNeeded()
            let history = model.messages(in: chat).filter { $0.kind == .message && !$0.isCovered && $0.delivery != .failed }
            #expect(history.count >= 3)
            let target = history[history.count - 1]
            let above = history[history.count - 2]

            @MainActor func onScreen(_ id: UUID) async throws {
                try await untilEachTurn("the row on screen") {
                    conversation.view.layoutIfNeeded()
                    guard let index = conversation.indexByMessage[id] else { return false }
                    let path = IndexPath(item: index, section: 0)
                    if conversation.collectionView.cellForItem(at: path) == nil {
                        conversation.collectionView.scrollToItem(at: path, at: .centeredVertically, animated: false)
                        conversation.collectionView.layoutIfNeeded()
                    }
                    return (conversation.collectionView.cellForItem(at: path) as? ChatMessageCell)?.message?.id == id
                }
            }

            try await onScreen(target.id)
            let startRow = try #require(conversation.indexByMessage[target.id])
            #expect(conversation.beginSwipe(.reply, on: target.id))
            #expect(conversation.swipe == .reply(target.id))

            // While the finger is down, the row above goes: the target's row moves up.
            model.deleteForMeNow(above.id, in: chat)
            try await untilEachTurn("the rows move") {
                conversation.view.layoutIfNeeded()
                return conversation.indexByMessage[above.id] == nil && conversation.indexByMessage[target.id] != startRow
            }
            try await onScreen(target.id)

            let quoted = conversation.endSwipe(committed: true)
            #expect(quoted?.id == target.id, "the swipe quotes the message it began on, not the one now in its old row")
            #expect(conversation.swipe == nil)
        }
    }

    @Test func aSwipeLetGoBeforeItArmsQuotesNothing() async throws {
        let model = MessagesFixtureModel(.standard)
        let chat = MessagesFixtureModel.Conversation.runClub
        let messages = MessagesViewController(model: model, style: .pane)
        try await withWindow(root: messages) { window in
            let conversation = ConversationViewController(conversation: chat, model: model, host: messages)
            embedChild(conversation, in: messages)
            defer { removeChild(conversation) }
            conversation.view.frame = window.bounds
            conversation.view.layoutIfNeeded()
            let target = try #require(model.messages(in: chat).last { $0.kind == .message && !$0.isCovered })
            #expect(conversation.beginSwipe(.reply, on: target.id))
            #expect(conversation.endSwipe(committed: false) == nil)
            #expect(!conversation.beginSwipe(.reply, on: nil), "a reply needs a message under the finger")
        }
    }
}
#endif
