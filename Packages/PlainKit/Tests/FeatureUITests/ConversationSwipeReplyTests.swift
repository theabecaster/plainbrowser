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
        // A short history all in the window: a deletion never pulls an older message in at the top.
        model.replaceHistory(Array(model.messages(in: chat).suffix(10)), in: chat)
        let conversation = ConversationViewController(conversation: chat, model: model, host: SwipeHost())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = conversation
        window.isHidden = false
        defer { window.isHidden = true }
        conversation.view.frame = window.bounds
        conversation.view.layoutIfNeeded()

        /// The rows are applied on the conversation's own turns: each look follows its rows shown
        /// or measured (`onRowsShownForTests`, `onMeasureSettledForTests`), 30 s at most.
        @MainActor func settle(_ what: String, _ done: @escaping @MainActor () -> Bool) async throws {
            conversation.view.layoutIfNeeded()
            if !done() {
                let waiter = SwipeSettleWaiter(conversation, done)
                await withCheckedContinuation { waiter.start($0) }
            }
            #expect(done(), "\(what)")
        }
        @MainActor func onScreen(_ id: UUID) -> Bool {
            guard let index = conversation.indexByMessage[id] else { return false }
            return (conversation.collectionView.cellForItem(at: IndexPath(item: index, section: 0)) as? ChatMessageCell)?.message?.id == id
        }

        let history = model.messages(in: chat).filter { $0.kind == .message && !$0.isCovered && $0.delivery != .failed }
        try #require(history.count >= 5)
        let target = history[history.count - 1]
        // A few messages up: the one just above may leave a name or time row in its place, which
        // would keep the target in its row.
        let above = history[history.count - 4]
        try await settle("the newest message on screen") { onScreen(target.id) && conversation.indexByMessage[above.id] != nil }
        let startRow = try #require(conversation.indexByMessage[target.id])
        #expect(conversation.beginSwipe(.reply, on: target.id))
        #expect(conversation.swipe == .reply(target.id))

        // While the finger is down, the row above goes: the target's row moves.
        model.deleteForMeNow(above.id, in: chat)
        try await settle("the row above is gone and the swiped message moved") {
            conversation.indexByMessage[above.id] == nil && conversation.indexByMessage[target.id] != startRow && onScreen(target.id)
        }
        let old = conversation.collectionView.cellForItem(at: IndexPath(item: startRow, section: 0)) as? ChatMessageCell
        #expect(old?.message?.id != target.id, "its old row holds something else now")

        let quoted = conversation.endSwipe(committed: true)
        #expect(quoted?.id == target.id, "the swipe quotes the message it began on, not the one now in its old row")
        #expect(conversation.swipe == nil)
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
/// Resumes once `done` holds, looking after each rows shown or measured; 30 s at most.
@MainActor
private final class SwipeSettleWaiter {
    private let conversation: ConversationViewController
    private let done: @MainActor () -> Bool
    private var continuation: CheckedContinuation<Void, Never>?
    private var deadline: Timer?

    init(_ conversation: ConversationViewController, _ done: @escaping @MainActor () -> Bool) {
        self.conversation = conversation
        self.done = done
    }

    func start(_ continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
        conversation.onRowsShownForTests = { [weak self] _ in Task { @MainActor in self?.look() } }
        conversation.onMeasureSettledForTests = { [weak self] in Task { @MainActor in self?.look() } }
        let timer = Timer(timeInterval: 30, repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.finish() } }
        RunLoop.main.add(timer, forMode: .common)
        deadline = timer
        look()
    }

    private func look() {
        conversation.view.layoutIfNeeded()
        if done() { finish() }
    }

    private func finish() {
        guard let continuation else { return }
        self.continuation = nil
        deadline?.invalidate()
        conversation.onRowsShownForTests = nil
        conversation.onMeasureSettledForTests = nil
        continuation.resume()
    }
}

private final class SwipeHost: ConversationHost {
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
