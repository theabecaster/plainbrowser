#if os(iOS)
@testable import FeatureUI
import Foundation
import Testing
import UIKit

/// A menu opened while someone else's countdown runs (bug audit M11): at zero its countdown
/// section is built again, so I'm In, Late and Can't leave the open menu instead of staying as
/// taps that do nothing; the rest of the menu stays as it was.
@MainActor
struct CountdownMenuZeroTests {
    @Test func theAnswersLeaveTheMenuAtZero() throws {
        let model = MessagesFixtureModel(.countdown)
        let chat = MessagesFixtureModel.id(113)
        let controller = ConversationViewController(conversation: chat, model: model, host: MenuHost())
        let message = try #require(model.messages(in: chat).last { $0.countdown?.isMine == false && $0.countdown?.isRunning(at: Date()) == true })
        let end = try #require(message.countdown?.end)

        let running = controller.countdownMenuItems(for: message, at: end.addingTimeInterval(-10))
        let section = try #require(running.first as? UIMenu)
        #expect(section.identifier == ConversationViewController.countdownMenuIdentifier)
        #expect(section.children.count == 3, "In, Late and Can't while it runs")

        let other = UIAction(title: "Copy") { _ in }
        let open = UIMenu(children: [UIMenu(options: .displayInline, children: [other]), section])
        let atZero = controller.countdownMenuRefreshed(open, for: message, at: end.addingTimeInterval(1))
        #expect(atZero.children.count == 1, "the answers' section is gone")
        #expect((atZero.children.first as? UIMenu)?.children.first === other, "the rest stays")

        let early = controller.countdownMenuRefreshed(open, for: message, at: end.addingTimeInterval(-5))
        #expect(((early.children.last as? UIMenu)?.children.count) == 3, "before zero it is built the same")
    }
}

private final class MenuHost: ConversationHost {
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
