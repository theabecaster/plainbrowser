#if os(iOS)
import BrowserCore
import DesignSystem
import Foundation
import Testing
import UIKit
@testable import FeatureUI

/// A reaction on the real screen in a window, frame by frame (`ReactionProbe`): the pill arrives,
/// changes and leaves in one move, and the rows beside it move with it.
@MainActor
@Suite(.serialized) struct ReactionMotionTests: ChatGalleryTestSupport {
    private let chat = MessagesFixtureModel.Conversation.runClub
    private let sam = ChatPerson(id: MessagesFixtureModel.id(5), name: "Sam Okafor", handle: "sam")
    private let me = ChatPerson(id: MessagesFixtureModel.id(0), name: "Abe", handle: "abe")

    private func history(_ count: Int) -> [ChatMessage] {
        let lines = ["On my way", "Did you see the route?", "Not yet, tonight", "Okay", "Two minutes away"]
        let start = MessagesFixtureModel.referenceNow.addingTimeInterval(-90 * Double(count + 10))
        return (0..<count).map { index in
            let person = index % 2 == 0 ? sam : me
            return ChatMessage(
                id: MessagesFixtureModel.id(50_000 + index), sender: person, isOwn: person == me, text: lines[index % lines.count],
                date: start.addingTimeInterval(90 * Double(index)), delivery: person == me ? .read : nil
            )
        }
    }

    private struct Screen {
        let controller: ConversationViewController
        let model: MessagesFixtureModel
        let messages: [ChatMessage]
    }

    private func withChat(_ count: Int = 40, _ body: @MainActor (Screen) async throws -> Void) async throws {
        let model = MessagesFixtureModel(.standard, sendDelay: .seconds(600))
        let messages = history(count)
        model.replaceHistory(messages, in: chat)
        let host = MessagesViewController(model: model, style: .pane)
        let controller = ConversationViewController(conversation: chat, model: model, host: host)
        try await withWindow(root: controller) { _ in
            try await untilEachTurn("the rows show") {
                controller.view.layoutIfNeeded()
                return controller.rowCount >= count
            }
            await waitDisplayFrames(10)
            try await body(Screen(controller: controller, model: model, messages: messages))
        }
    }

    private func film(_ name: String, _ screen: Screen, on message: ChatMessage, _ act: () async -> Void) async throws -> ReactionProbe {
        let probe = ReactionProbe(screen.controller, message: message.id, seconds: 1)
        screen.controller.reactionProbe = probe
        await waitDisplayFrames(3)
        await act()
        try await untilEachTurn("the film ends") { !probe.isRunning }
        print("REACTION-FILM \(name) measures \(probe.count("measure")) applies \(probe.count("applied"))\n\(probe.report)\nREACTION-END")
        return probe
    }

    private func shown(_ screen: Screen, _ message: ChatMessage) -> ChatMessage {
        screen.model.messages(in: chat).first { $0.id == message.id } ?? message
    }

    @Test func filmEveryKind() async throws {
        for count in [40, 600] {
            try await withChat(count) { screen in
                let newest = screen.messages[count - 1], middle = screen.messages[count - 5]
                _ = try await film("\(count) newest add", screen, on: newest) { screen.controller.react("❤️", to: shown(screen, newest)) }
                _ = try await film("\(count) newest change", screen, on: newest) { screen.controller.react("👍", to: shown(screen, newest)) }
                _ = try await film("\(count) newest take back", screen, on: newest) { screen.controller.react("👍", to: shown(screen, newest)) }
                _ = try await film("\(count) middle add", screen, on: middle) { screen.controller.react("❤️", to: shown(screen, middle)) }
                _ = try await film("\(count) two quick", screen, on: middle) {
                    screen.controller.react("😂", to: shown(screen, middle))
                    await waitDisplayFrames(6)
                    screen.controller.react("👍", to: shown(screen, middle))
                }
                _ = try await film("\(count) theirs comes in", screen, on: newest) {
                    var window = screen.model.messages(in: chat)
                    window[window.count - 1].reactions = [ChatReaction(emoji: "🔥", count: 1, isMine: false)]
                    screen.model.replaceHistory(window, in: chat)
                }
            }
        }
    }
}
#endif
