#if os(iOS)
import BrowserCore
@testable import DesignSystem
import Foundation
import Testing
import UIKit
@testable import FeatureUI

/// A reaction on the real screen in a window: the pill arrives, changes and leaves in one move, and the
/// rows beside it move with it.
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

    private func shown(_ screen: Screen, _ message: ChatMessage) -> ChatMessage {
        screen.model.messages(in: chat).first { $0.id == message.id } ?? message
    }

    private func cell(_ screen: Screen, _ message: ChatMessage) throws -> ChatMessageCell {
        let index = try #require(screen.controller.indexByMessage[message.id])
        return try #require(screen.controller.collectionView.cellForItem(at: IndexPath(item: index, section: 0)) as? ChatMessageCell)
    }

    private func pillText(_ screen: Screen, _ message: ChatMessage) throws -> String? {
        (try cell(screen, message).reactionsView as? UILabel)?.text
    }

    /// How far the rows on screen still are from where they go.
    private func rowsLeft(_ screen: Screen) -> CGFloat {
        let list = screen.controller.collectionView
        let offset = list.layer.presentation()?.bounds.minY ?? list.contentOffset.y
        return list.visibleCells.map { cell in
            abs((cell.layer.presentation()?.frame.minY ?? cell.frame.minY) - offset - (cell.frame.minY - list.contentOffset.y))
        }.max() ?? 0
    }

    private func settled(_ screen: Screen) async throws {
        try await untilEachTurn("the measures are over") { screen.controller.measuresAreOverForTests }
    }

    /// The pill is there before the tap's own turn ends, and it and the rows start from where they were.
    @Test(arguments: [1, 5]) func thePillAnswersInTheTapsOwnTurn(fromEnd: Int) async throws {
        try await withChat { screen in
            let message = screen.messages[screen.messages.count - fromEnd]
            screen.controller.react("❤️", to: message)
            #expect(try pillText(screen, message) == "❤️")
            let pill = try #require(try cell(screen, message).reactionsView)
            #expect(pill.layer.animation(forKey: "opacity") != nil && pill.layer.animation(forKey: "transform") != nil, "the pill arrives in a move")
            await waitDisplayFrames(1)
            #expect(rowsLeft(screen) > 1, "the rows jumped to their places")
        }
    }

    /// The store's word for the tap comes in the middle of the move, with the same reactions.
    @Test func aPublishWithTheSameContentLeavesTheMoveAlone() async throws {
        try await withChat { screen in
            let message = screen.messages[screen.messages.count - 1]
            screen.controller.view.window?.layer.speed = 0.05
            defer { screen.controller.view.window?.layer.speed = 1 }
            screen.model.holdsReactionsForTests = true
            screen.controller.react("❤️", to: message)
            await waitDisplayFrames(3)
            let pill = try #require(try cell(screen, message).reactionsView)
            let running = try #require(pill.layer.animation(forKey: "transform"))
            let before = rowsLeft(screen)
            #expect(before > 1)
            let shows = screen.controller.applyCountForTests
            var window = screen.messages
            window[window.count - 1].reactions = [ChatReaction(emoji: "❤️", count: 1, isMine: true, reactorsKey: 7)]
            screen.model.aheadForTests = [:]
            screen.model.replaceHistory(window, in: chat)
            try await untilEachTurn("the store's rows show") { screen.controller.applyCountForTests > shows }
            #expect(pill.layer.animation(forKey: "transform") === running, "the pill's move started again")
            await waitDisplayFrames(1)
            let after = rowsLeft(screen)
            #expect(after > 1 && after <= before + 0.5, "the rows snapped or went back: \(before) to \(after)")
        }
    }

    /// Changed and taken back: the old pill goes in place, and one is left at the end.
    @Test func aChangeAndATakeBackMoveToo() async throws {
        try await withChat { screen in
            let message = screen.messages[screen.messages.count - 1]
            screen.controller.react("❤️", to: message)
            try await settled(screen)
            screen.controller.react("👍", to: shown(screen, message))
            #expect(try pillText(screen, message) == "👍")
            #expect(try cell(screen, message).leavingReactionsForTests == "❤️")
            try await settled(screen)
            try await untilEachTurn("the rows are in place") { rowsLeft(screen) < 0.1 }
            screen.controller.react("👍", to: shown(screen, message))
            #expect(try pillText(screen, message) == nil)
            #expect(try cell(screen, message).leavingReactionsForTests == "👍")
            await waitDisplayFrames(1)
            #expect(rowsLeft(screen) > 1, "the rows jumped to their places")
            let left = try cell(screen, message)
            try await untilEachTurn("the old pill is gone") { left.leavingReactionsForTests == nil }
        }
    }

    @Test func aRefusedReactionGoesAway() async throws {
        try await withChat { screen in
            let message = screen.messages[screen.messages.count - 1]
            screen.model.holdsReactionsForTests = true
            screen.controller.react("❤️", to: message)
            #expect(try pillText(screen, message) == "❤️")
            // Everything measured since the tap still shows it.
            try await settled(screen)
            #expect(try pillText(screen, message) == "❤️")
            screen.model.aheadForTests = [:]
            try await untilEachTurn("the refused reaction goes") { (try? pillText(screen, message)) == .some(nil) }
        }
    }

    /// A measure that began before the tap is void: shown, it would take the pill away again.
    @Test func aMeasureFromBeforeTheTapNeverTakesThePillAway() async throws {
        try await withChat { screen in
            let message = screen.messages[screen.messages.count - 1]
            var open: CheckedContinuation<Void, Never>?
            screen.controller.measureBarrierForTests = { await withCheckedContinuation { open = $0 } }
            screen.controller.measure(screen.controller.shownMessages(), width: screen.controller.columnWidth)
            try await untilEachTurn("the measure waits") { open != nil }
            screen.controller.react("❤️", to: message)
            var lost = false
            screen.controller.onRowsShownForTests = { _ in if (try? pillText(screen, message)) != "❤️" { lost = true } }
            screen.controller.measureBarrierForTests = nil
            open?.resume()
            try await settled(screen)
            #expect(!lost)
            #expect(try pillText(screen, message) == "❤️")
        }
    }

    /// The menu asks for the landing place right after the tap: the outline holds the pill by then, and
    /// the message is where it stays.
    @Test func theMenuLandsTheMessageWithItsPill() async throws {
        try await withChat { screen in
            let message = screen.messages[screen.messages.count - 1], list = screen.controller.collectionView
            let index = try #require(screen.controller.indexByMessage[message.id])
            let menu = UIContextMenuConfiguration(identifier: message.id as NSUUID), path = IndexPath(item: index, section: 0)
            let held = try cell(screen, message).liftView.bounds
            _ = try #require(screen.controller.collectionView(list, contextMenuConfiguration: menu, highlightPreviewForItemAt: path))
            screen.controller.holdRowsForTests()
            screen.controller.react("❤️", to: message)
            let landing = try #require(screen.controller.collectionView(
                list, contextMenuConfiguration: menu, dismissalPreviewForItemAt: path
            ))
            let cell = try cell(screen, message), pill = try #require(cell.reactionsView)
            let outline = try #require(landing.parameters.visiblePath)
            #expect(outline.bounds.insetBy(dx: -0.5, dy: -0.5).contains(pill.convert(pill.bounds, to: cell.liftView)), "the pill is cut off")
            #expect(cell.liftView.bounds == held, "the lifted words shift and show twice")
            let place = cell.convert(cell.bounds, to: screen.controller.view).minY
            try await settled(screen)
            #expect(abs(cell.convert(cell.bounds, to: screen.controller.view).minY - place) < 0.5, "it lands on its old place")
            cell.holdsLiftSize = false
            #expect(cell.liftView.bounds.height > held.height)
        }
    }

    /// The words show once only while the lifted and the landing outline are as wide, whatever the tap does.
    @Test(arguments: [("Did you see the route?", 1), ("Ok", 2), ("Ok", 1)]) func theLiftedAndTheLandingOutlineAreAsWide(text: String, kinds: Int) async throws {
        try await withChat { screen in
            for own in [false, true] {
                var window = screen.messages
                let at = window.count - 1
                window[at] = ChatMessage(id: MessagesFixtureModel.id(own ? 60_001 : 60_002), sender: own ? me : sam, isOwn: own, text: text, date: window[at].date)
                window[at].reactions = ["🔥", "👍"].prefix(kinds - 1).map { ChatReaction(emoji: $0, count: 1, isMine: false) }
                screen.model.replaceHistory(window, in: chat)
                let message = window[at], list = screen.controller.collectionView
                try await untilEachTurn("it shows") { screen.controller.indexByMessage[message.id] != nil && screen.controller.measuresAreOverForTests }
                let menu = UIContextMenuConfiguration(identifier: message.id as NSUUID), path = IndexPath(item: screen.controller.rowCount - 1, section: 0)
                for emoji in ["❤️", "🔥", "🔥"] {
                    let lift = try #require(screen.controller.collectionView(list, contextMenuConfiguration: menu, highlightPreviewForItemAt: path))
                    screen.controller.react(emoji, to: shown(screen, message))
                    let landing = try #require(screen.controller.collectionView(list, contextMenuConfiguration: menu, dismissalPreviewForItemAt: path))
                    let a = try #require(lift.parameters.visiblePath).bounds, b = try #require(landing.parameters.visiblePath).bounds
                    #expect(abs(a.minX - b.minX) < 0.5 && abs(a.maxX - b.maxX) < 0.5, "\(own) \(emoji): \(a) and \(b)")
                    try await settled(screen)
                }
            }
        }
    }

    /// Under a menu one change takes the top row's reaction and pushes that row off the screen.
    @Test func aRowPushedOffTheScreenByItsOwnChangeComesBackChanged() async throws {
        try await withChat { screen in
            let list = screen.controller.collectionView
            let top = try #require(list.indexPathsForVisibleItems.min()).item
            let first = try #require(screen.controller.indexByMessage.first { $0.value >= top && $0.value <= top + 1 })
            let from = try #require(screen.messages.firstIndex { $0.id == first.key })
            var window = screen.messages
            for at in from..<window.count { window[at].reactions = [ChatReaction(emoji: "🔥", count: 1, isMine: false)] }
            screen.controller.holdRowsForTests()
            let shows = screen.controller.applyCountForTests
            screen.model.replaceHistory(window, in: chat)
            try await untilEachTurn("it shows") { screen.controller.applyCountForTests > shows }
            list.contentOffset.y -= 200
            list.layoutIfNeeded()
            #expect(try pillText(screen, screen.messages[from]) == "🔥")
        }
    }

    /// Someone else's comes in with the same move.
    @Test func theirsMovesInToo() async throws {
        try await withChat { screen in
            var window = screen.messages
            window[window.count - 1].reactions = [ChatReaction(emoji: "🔥", count: 1, isMine: false)]
            screen.model.replaceHistory(window, in: chat)
            try await untilEachTurn("it shows") { (try? pillText(screen, screen.messages[screen.messages.count - 1])) == "🔥" }
            await waitDisplayFrames(1)
            #expect(rowsLeft(screen) > 1, "the rows jumped to their places")
        }
    }

    /// Everything takes its place at once and only fades.
    @Test func reduceMotionMovesNothing() async throws {
        try await withChat { screen in
            Motion.debugReducesMotion = true
            defer { Motion.debugReducesMotion = false }
            let message = screen.messages[screen.messages.count - 1]
            screen.controller.react("❤️", to: message)
            let text = try pillText(screen, message), pill = try #require(try cell(screen, message).reactionsView)
            #expect(text == "❤️")
            #expect(pill.layer.animation(forKey: "transform") == nil)
            await waitDisplayFrames(1)
            #expect(rowsLeft(screen) < 0.5)
        }
    }
}
#endif
