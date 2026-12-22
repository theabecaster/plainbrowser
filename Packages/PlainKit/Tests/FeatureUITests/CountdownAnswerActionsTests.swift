#if os(iOS)
import BrowserCore
@testable import FeatureUI
import Foundation
import MessagesCore
import Testing
import UIKit

/// VoiceOver's countdown actions on someone else's running countdown (countdown-answers-clear,
/// answers-followup-2): unanswered, the three buttons are its own elements and the message has no
/// answer actions; answered, the actions change it, and the chosen one's, "Remove I'm in", takes it
/// back.
@MainActor
struct CountdownAnswerActionsTests {
    @Test func theChosenAnswersActionTakesItBack() throws {
        let model = MessagesFixtureModel(.countdown)
        let chat = MessagesFixtureModel.id(113)
        let controller = ConversationViewController(conversation: chat, model: model, host: ActionsHost())
        func anas() throws -> ChatMessage {
            try #require(model.messages(in: chat).last { $0.text.hasPrefix("Squads in 10") && $0.countdown?.isMine == false })
        }
        let names = { (m: ChatMessage) in controller.countdownAccessibilityActions(for: m).map(\.name) }
        let open = try anas()
        #expect(open.countdown?.myAnswer == nil)
        #expect(!names(open).contains("I'm in"), "unanswered: the buttons answer, not an action")

        controller.answerCountdown(.going, on: open)
        let answered = try anas()
        #expect(answered.countdown?.myAnswer == .going)
        #expect(names(answered).contains("Remove I'm in"))
        #expect(names(answered).contains("Late") && names(answered).contains("Can't"))

        let remove = try #require(controller.countdownAccessibilityActions(for: answered).first { $0.name == "Remove I'm in" })
        #expect(remove.actionHandler?(remove) == true)
        #expect(try anas().countdown?.myAnswer == nil, "the answer is taken back")
    }
}

private final class ActionsHost: ConversationHost {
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
