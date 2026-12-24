#if os(iOS)
import BrowserCore
import DesignSystem
@testable import FeatureUI
import Foundation
import MessagesCore
import Testing
import UIKit

/// An answer tapped in the chat waits visibly until the bubble shows it (countdown-answer-pending,
/// owner 2026-12-19): the tapped button waits from the tap, taps meanwhile do nothing, the bubble's
/// answer ends the wait, and an answer never shown goes back with the failed cue.
@MainActor
struct CountdownAnswerWaitTests {
    private func setUp() throws -> (MessagesFixtureModel, ConversationViewController, () throws -> ChatMessage) {
        let model = MessagesFixtureModel(.countdown)
        let chat = MessagesFixtureModel.id(113)
        let controller = ConversationViewController(conversation: chat, model: model, host: WaitHost())
        let anas = {
            try #require(model.messages(in: chat).last { $0.text.hasPrefix("Squads in 10") && $0.countdown?.isMine == false })
        }
        return (model, controller, anas)
    }

    @Test func theTappedAnswerWaitsAtOnceAndRepeatTapsDoNothing() throws {
        let (model, controller, anas) = try setUp()
        // The made-up server holds the answer: the bubble has not shown it yet.
        model.countdownAnswerRefuses = true
        let open = try anas()
        #expect(open.countdown?.myAnswer == nil)
        controller.answerCountdown(.late, on: open)
        #expect(controller.countdownAnswersWaiting[open.id]?.answer == .late, "waiting from the tap")
        #expect(controller.countdownAnswerWaiting(on: try anas()) == .late, "a row drawn now shows it waiting")
        // The same again and another answer, while it waits: nothing changes.
        model.countdownAnswerRefuses = false
        controller.answerCountdown(.late, on: open)
        controller.answerCountdown(.going, on: open)
        #expect(try anas().countdown?.myAnswer == nil, "taps during the wait never reach the model")
        #expect(controller.countdownAnswersWaiting[open.id]?.answer == .late)
    }

    @Test func theBubblesAnswerEndsTheWait() throws {
        let (model, controller, anas) = try setUp()
        model.countdownAnswerRefuses = true
        let open = try anas()
        controller.answerCountdown(.going, on: open)
        // The answer arrives, as the server's would.
        model.countdownAnswerRefuses = false
        model.answerCountdown(.going, on: open.id, in: MessagesFixtureModel.id(113))
        #expect(controller.countdownAnswerWaiting(on: try anas()) == nil, "the bubble has it: no wait drawn")
        #expect(controller.countdownAnswersWaiting[open.id] == nil)
    }

    @Test func anAnswerNeverShownGoesBackAndCanBeTappedAgain() throws {
        let (model, controller, anas) = try setUp()
        model.countdownAnswerRefuses = true
        let open = try anas()
        controller.answerCountdown(.out, on: open)
        // The limit passes with no answer on the bubble.
        controller.endCountdownAnswerWait(on: open.id, shown: false)
        #expect(controller.countdownAnswersWaiting[open.id] == nil, "the answers came back")
        #expect(controller.countdownAnswerWaiting(on: try anas()) == nil)
        model.countdownAnswerRefuses = false
        controller.answerCountdown(.going, on: open)
        #expect(try anas().countdown?.myAnswer == .going, "a new tap answers")
    }

    @Test func aCapsuleWaitsAndTheOthersStepBack() {
        let waiting = CountdownCapsule(type: .custom)
        waiting.frame = CGRect(x: 0, y: 0, width: 100, height: 36)
        waiting.show(.late, font: .systemFont(ofSize: 15))
        let calm = CountdownCapsule(type: .custom)
        calm.show(.going, font: .systemFont(ofSize: 15))
        waiting.setWaiting(.waiting)
        calm.setWaiting(.calm)
        #expect(waiting.waiting == .waiting && waiting.accessibilityTraits.contains(.selected))
        #expect(waiting.backgroundColor == Palette.pressed, "the press's tint holds")
        // A configure while it waits keeps the tint.
        waiting.show(.late, font: .systemFont(ofSize: 15))
        #expect(waiting.backgroundColor == Palette.pressed)
        if !Motion.prefersCrossfade {
            #expect(waiting.emojiView.layer.animation(forKey: "answer.wait") != nil, "the emoji breathes")
        }
        #expect(calm.waiting == .calm)
        waiting.setWaiting(.none)
        #expect(waiting.emojiView.layer.animation(forKey: "answer.wait") == nil)
        #expect(!waiting.accessibilityTraits.contains(.selected))
    }
}

private final class WaitHost: ConversationHost {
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
