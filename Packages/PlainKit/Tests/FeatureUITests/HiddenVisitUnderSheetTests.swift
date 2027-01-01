#if os(iOS)
import Foundation
import Testing
import UIKit
@testable import FeatureUI

/// Something full screen over a chat (Quick Look, the camera) takes it off screen without anyone
/// leaving it: its visit goes on until the chat is really left. The test host has no window scene to
/// finish a presentation in, so UIKit's appearance calls are made here; the real Quick Look is in
/// `ChatFileOpenTests`.
@MainActor
@Suite(.serialized) struct HiddenVisitUnderSheetTests {
    private let conversation = MessagesFixtureModel.Conversation.runClub

    @Test func theVisitGoesOnUnderASheetAndAfterIt() async throws {
        let chat = try await Chat(conversation)
        defer { chat.end() }
        try chat.cover()
        #expect(!chat.controller.isShowing, "out of sight it reads nothing")
        #expect(chat.controller.hiddenVisit.mayShow)
        #expect(chat.controller.hiddenVisit.shown == [chat.shown], "what was shown stays shown, and nothing more is")
        chat.uncover()
        #expect(chat.controller.isShowing, "the chat is back")
        #expect(chat.controller.hiddenVisit.shown == [chat.shown])
        #expect(chat.isCovered(chat.other), "the one never shown is still covered")
    }

    @Test func leavingTheChatStillEndsTheVisit() async throws {
        let chat = try await Chat(conversation)
        defer { chat.end() }
        chat.navigation.popToRootViewController(animated: false)
        await chat.until("the chat is off screen") { !chat.controller.isShowing }
        #expect(!chat.controller.hiddenVisit.mayShow && !chat.controller.hiddenVisit.showsAny)
    }

    @Test func aChatLeftUnderASheetEndsItsVisit() async throws {
        let popped = try await Chat(conversation)
        try popped.cover()
        popped.controller.raiseSwitcherCover()
        #expect(popped.controller.switcherCover != nil, "the app switcher shows nothing of the open file")
        popped.navigation.setViewControllers([popped.list], animated: false)
        await popped.until("the visit's end") { !popped.controller.hiddenVisit.showsAny }
        #expect(popped.controller.switcherCover == nil, "no cover outlives its chat")
        #expect(!popped.controller.hiddenVisit.mayShow && !popped.controller.hiddenVisit.showsAny, "another screen took its place")
        popped.end()

        let hidden = try await Chat(conversation)
        try hidden.cover()
        hidden.controller.isSurfaceShown = false
        #expect(!hidden.controller.hiddenVisit.mayShow && !hidden.controller.hiddenVisit.showsAny, "Messages closed")
        hidden.end()
    }

    @Test func aChatGoneUnderASheetEndsItsVisit() async throws {
        let chat = try await Chat(conversation)
        defer { chat.end() }
        try chat.cover()
        // As a sign-out does: nothing of it is left in the model.
        chat.model.leave(conversation)
        await chat.until("the visit's end") { !chat.controller.hiddenVisit.showsAny }
        #expect(!chat.controller.hiddenVisit.mayShow && !chat.controller.hiddenVisit.showsAny)
    }

    /// A chat with two hidden messages, one of them shown.
    @MainActor private final class Chat {
        let model = MessagesFixtureModel(.standard, sendDelay: .seconds(600))
        let host = SheetHost()
        let controller: ConversationViewController
        let navigation = UINavigationController()
        let list = UIViewController()
        let root = UIViewController()
        let window: UIWindow
        let shown = MessagesFixtureModel.id(81_000)
        let other = MessagesFixtureModel.id(81_001)

        init(_ conversation: UUID) async throws {
            let sam = ChatPerson(id: MessagesFixtureModel.id(5), name: "Sam Okafor", handle: "sam")
            let history = [shown, other].enumerated().map { index, id in
                var message = ChatMessage(
                    id: id, sender: sam, isOwn: false, text: "Line \(index)",
                    date: MessagesFixtureModel.referenceNow.addingTimeInterval(Double(index - 10) * 60)
                )
                message.isHidden = true
                return message
            }
            model.replaceHistory(history, in: conversation)
            controller = ConversationViewController(conversation: conversation, model: model, host: host)
            let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: .zero)
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            window.rootViewController = root
            navigation.setViewControllers([list, controller], animated: false)
            root.addChild(navigation)
            navigation.view.frame = window.bounds
            root.view.addSubview(navigation.view)
            navigation.didMove(toParent: root)
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
            await until("the chat on screen") { self.controller.isShowing && self.controller.rows.count >= 2 }
            controller.hiddenVisit.confirm()
            controller.hiddenVisit.show([shown], in: model.messages(in: conversation))
            try #require(controller.hiddenVisit.shown == [shown])
        }

        func isCovered(_ id: UUID) -> Bool {
            controller.shownMessages().first { $0.id == id }?.isCovered == true
        }

        func cover() throws {
            let sheet = UIViewController()
            sheet.modalPresentationStyle = .fullScreen
            controller.present(sheet, animated: false)
            try #require(controller.presentedViewController === sheet)
            root.beginAppearanceTransition(false, animated: false)
            root.endAppearanceTransition()
            try #require(!controller.isShowing)
            #expect(controller.hiddenVisit.showsAny, "the visit goes on under the sheet")
        }

        func uncover() {
            root.dismiss(animated: false)
            root.beginAppearanceTransition(true, animated: false)
            root.endAppearanceTransition()
        }

        /// A poll inside a bounded wait (docs/testing.md).
        func until(_ what: String, _ done: () -> Bool) async {
            let deadline = ContinuousClock.now + .seconds(30)
            while !done(), ContinuousClock.now < deadline {
                await Task.yield()
                window.layoutIfNeeded()
            }
            #expect(done(), "\(what)")
        }

        func end() {
            root.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }
    }
}

@MainActor
private final class SheetHost: ConversationHost {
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
