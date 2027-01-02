#if os(iOS)
import Foundation
import Testing
import UIKit
@testable import FeatureUI

/// An empty list or chat on a phone whose history is still to come (docs/state-rules.md).
@MainActor
@Suite struct HistoryWaitTests {
    private let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))

    private func show(_ controller: UIViewController) async {
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        await settle()
    }

    /// An observed change reaches the screen in a task of its own.
    private func settle() async {
        for _ in 0..<3 {
            await Task.yield()
            await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        }
        window.layoutIfNeeded()
    }

    private func tearDown() {
        window.isHidden = true
        window.rootViewController = nil
    }

    private func seen(_ id: String, in view: UIView) -> UIView? {
        guard !view.isHidden else { return nil }
        if view.accessibilityIdentifier == id { return view }
        for child in view.subviews { if let found = seen(id, in: child) { return found } }
        return nil
    }

    private func spins(in view: UIView) -> Bool {
        guard let spinner = seen("messages.busy", in: view) as? UIActivityIndicatorView else { return false }
        return spinner.isAnimating && spinner.accessibilityLabel == MessagesWording.loading
    }

    private func words(_ id: String, in view: UIView) -> String? { (seen(id, in: view) as? UILabel)?.text }

    @Test func anEmptyListWaitsForItsHistoryThenSaysItIsEmpty() async {
        defer { tearDown() }
        let model = MessagesFixtureModel(.empty), host = WaitHost()
        model.historyWait = .coming
        let list = ConversationListViewController(model: model, host: host)
        await show(list)
        #expect(spins(in: list.view))
        #expect(seen("messages.empty", in: list.view) == nil, "it says that there are no chats")
        #expect(seen("messages.addFriend", in: list.view) == nil)

        model.historyWait = .held(.offline)
        await settle()
        #expect(!spins(in: list.view))
        #expect(words("messages.historyHeld", in: list.view) == MessagesWording.offline)

        model.historyWait = .held(.unreachable)
        await settle()
        #expect(words("messages.historyHeld", in: list.view) == MessagesWording.unreachable)

        model.historyWait = nil
        await settle()
        #expect(!spins(in: list.view))
        #expect(words("messages.empty", in: list.view) == MessagesWording.emptyList)
        #expect(seen("messages.addFriend", in: list.view) != nil)
    }

    @Test func aPhoneThatIsNotNewShowsNoWait() async {
        defer { tearDown() }
        let model = MessagesFixtureModel(.empty), host = WaitHost()
        let list = ConversationListViewController(model: model, host: host)
        await show(list)
        #expect(!spins(in: list.view))
        #expect(words("messages.empty", in: list.view) == MessagesWording.emptyList)
    }

    /// Setting up says more than the wait behind it.
    @Test func theSetupGoesBeforeTheWait() {
        let view = ListEmptyView(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        view.show(setup: .keyMissing, wait: .coming)
        #expect(words("messages.setup", in: view) == MessagesWording.setupDetail(.keyMissing))
    }

    @Test func aBlankChatWaitsUntilItsMessagesCome() async throws {
        defer { tearDown() }
        let model = MessagesFixtureModel(.standard), host = WaitHost()
        let id = try #require(model.conversations.first?.id)
        let messages = try #require(model.history[id])
        model.history[id] = []
        model.historyWait = .coming
        let chat = ConversationViewController(conversation: id, model: model, host: host)
        await show(chat)
        #expect(spins(in: chat.view))

        model.historyWait = .held(.offline)
        await settle()
        #expect(!spins(in: chat.view))
        #expect(words("messages.historyHeld", in: chat.view) == MessagesWording.offline)

        // The rest of the history still comes: this chat has something to show.
        model.historyWait = .coming
        model.history[id] = messages
        await settle()
        #expect(chat.historyWaitView == nil)
    }

    @Test func aChatWithMessagesOrWithoutHistoryToComeShowsNoWait() async throws {
        defer { tearDown() }
        let model = MessagesFixtureModel(.standard), host = WaitHost()
        let id = try #require(model.conversations.first?.id)
        model.historyWait = .coming
        let full = ConversationViewController(conversation: id, model: model, host: host)
        await show(full)
        #expect(full.historyWaitView == nil)

        model.history[id] = []
        model.historyWait = nil
        let empty = ConversationViewController(conversation: id, model: model, host: host)
        await show(empty)
        #expect(empty.historyWaitView == nil)
    }
}

@MainActor
private final class WaitHost: ConversationListHost, ConversationHost {
    func listOpen(_ conversation: UUID) {}
    func listNewMessage() {}
    func listDone() {}
    func listAddFriend() {}
    func listShowPassport() {}
    func listStartFresh() {}
    func listUseAnotherDevice() {}
    func listScanJoinCode() {}
    func listShowRequests() {}
    func listMenuItems(for conversation: UUID) -> [UIMenuElement] { [] }
    var listShowsDone: Bool { false }
    var listCanAddFriend: Bool { true }
    var listCanShowPassport: Bool { false }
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
