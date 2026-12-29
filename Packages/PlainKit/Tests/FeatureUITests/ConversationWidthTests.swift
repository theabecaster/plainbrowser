#if os(iOS)
import BrowserCore
import Foundation
import Testing
import UIKit
@testable import FeatureUI

/// The chat takes another width (the side pane to Full Width and back, its divider, a fold): every
/// row on screen is drawn as it was measured for that width. A line that is one line at both widths
/// keeps its height and moves only sideways, so a cell the collection view kept off screen has to
/// hear of the change too, or the user's own bubble comes back at the wide column's edge, out of
/// the narrow one.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(3))) struct ConversationWidthTests {
    private let conversation = MessagesFixtureModel.Conversation.runClub
    private static let me = ChatPerson(id: MessagesFixtureModel.id(0), name: "Abe", handle: "abe")
    private static let sam = ChatPerson(id: MessagesFixtureModel.id(5), name: "Sam Okafor", handle: "sam")
    /// The open Duo's pane beside the page, and over the whole width.
    private static let narrow: CGFloat = 250, wide: CGFloat = 668

    /// Short lines from both sides (one line at either width), now and then a long one, a photo or
    /// a reaction, and a friend's key change near the end.
    private static func history(_ count: Int) -> [ChatMessage] {
        (0..<count).map { index in
            let own = index % 5 < 3
            let text = index % 7 == 0
                ? "A longer line that takes several lines beside the page and only one or two over the whole width, number \(index)"
                : "Line \(index)"
            var message = ChatMessage(
                id: MessagesFixtureModel.id(90_000 + index), sender: own ? me : sam, isOwn: own, text: text,
                date: MessagesFixtureModel.referenceNow.addingTimeInterval(-20 * Double(count - index))
            )
            if index % 11 == 5 { message.media = [ChatMedia(id: "width/\(index)", index: 0, kind: .photo, aspect: 1.5)] }
            if index % 6 == 1 { message.reactions = [ChatReaction(emoji: "👍", count: 1, isMine: !own)] }
            if index == count - 6 {
                message = ChatMessage(id: message.id, kind: .keyChange, sender: sam, isOwn: false, text: "", date: message.date)
                message.keyChange = ChatKeyChange(isPending: true)
            }
            if index == count - 9 {
                message = ChatMessage(id: message.id, kind: .keyChange, sender: sam, isOwn: false, text: "", date: message.date)
                message.keyChange = ChatKeyChange(isPending: false)
            }
            return message
        }
    }

    private struct Screen {
        let controller: ConversationViewController
        let model: MessagesFixtureModel
        let window: UIWindow
    }

    private func open(_ messages: [ChatMessage], width: CGFloat = narrow) async -> Screen {
        let model = MessagesFixtureModel(.standard, sendDelay: .seconds(600))
        model.replaceHistory(messages, in: conversation)
        let controller = ConversationViewController(conversation: conversation, model: model, host: WidthHost())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 700, height: 800))
        let root = UIViewController()
        window.rootViewController = root
        window.isHidden = false
        root.addChild(controller)
        controller.view.frame = CGRect(x: 0, y: 0, width: width, height: 800)
        root.view.addSubview(controller.view)
        controller.didMove(toParent: root)
        let screen = Screen(controller: controller, model: model, window: window)
        controller.view.layoutIfNeeded()
        await settle(screen, count: messages.count)
        return screen
    }

    /// Waits until the rows shown are the ones measured for the width the chat has now, and no
    /// measure is under way: the rows of a width already left have come back and been dropped.
    private func settle(_ screen: Screen, count: Int) async {
        let controller = screen.controller
        func done() -> Bool {
            controller.measuredWidth == controller.columnWidth && controller.layout.width == controller.columnWidth
                && controller.indexByMessage.count == count && !controller.measureInFlight && !controller.measureQueuedForTests
        }
        // A poll inside a bounded wait: the deadline only guards against a hang (docs/testing.md).
        let deadline = ContinuousClock.now + .seconds(30)
        while !done(), ContinuousClock.now < deadline {
            await Task.yield()
            controller.view.layoutIfNeeded()
        }
        #expect(done(), "the rows for this width did not come")
    }

    /// The pane's width, set at once or inside an animation as the pane sets it.
    private func take(_ width: CGFloat, _ screen: Screen, animated: Bool) {
        let view = screen.controller.view!
        func change() {
            view.frame.size.width = width
            view.layoutIfNeeded()
        }
        if animated { UIView.animate(withDuration: 0.3, animations: change) } else { change() }
    }

    /// What is wrong with the rows in view: one without a cell, one standing elsewhere than the
    /// layout says, one drawn for another width.
    private func wrongRows(_ screen: Screen) -> [String] {
        let controller = screen.controller, list = controller.collectionView
        controller.view.layoutIfNeeded()
        var wrong: [String] = []
        if controller.layout.width != controller.columnWidth { wrong.append("the layout is \(controller.layout.width) wide, the column \(controller.columnWidth)") }
        for index in controller.rows.indices {
            guard let frame = controller.layout.frame(at: index), frame.intersects(list.bounds) else { continue }
            let row = controller.rows[index]
            if frame.minX < 0 || frame.maxX > list.bounds.width { wrong.append("\(index): its place \(frame) leaves the view") }
            let shown = list.cellForItem(at: IndexPath(item: index, section: 0))
            if let cell = shown as? ChatKeyChangeCell, let change = row.keyChange {
                if cell.frame != frame || cell.layout?.card != change.card || cell.layout?.width != change.width { wrong.append("\(index): key change drawn for another width") }
                continue
            }
            guard let cell = shown as? ChatMessageCell else {
                wrong.append("\(index): no cell")
                continue
            }
            if cell.frame != frame { wrong.append("\(index): stands at \(cell.frame), not \(frame)") }
            if cell.isHidden || cell.alpha < 1 { wrong.append("\(index): not seen") }
            if let body = cell.liftView.superview, body.bounds.width != list.bounds.width {
                wrong.append("\(index): laid out in \(body.bounds.width), not \(list.bounds.width)")
            }
            if let bubble = row.bubble {
                let drawn = cell.bubbleView.convert(cell.bubbleView.bounds, to: cell)
                if drawn.maxX > list.bounds.width {
                    wrong.append("\(index): \(row.shownMessage?.isOwn == true ? "own" : "received") bubble runs out of the view (\(drawn.minX) to \(drawn.maxX))")
                }
                if abs(drawn.minX - bubble.minX) > 0.5 || abs(drawn.width - bubble.width) > 0.5 {
                    wrong.append("\(index): bubble drawn at \(drawn), measured at \(bubble)")
                }
            } else if cell.layout?.line != row.line {
                wrong.append("\(index): line drawn at \(cell.layout?.line ?? .zero), measured at \(row.line)")
            }
        }
        return wrong
    }

    enum Way: String, CaseIterable {
        case atRest, animated, shrunkAtOnce, scrolledUp, messageMeanwhile, divider
        /// The shrink comes while the wide column's measure is held; the same with a message in it.
        case measureUnderWay, messageUnderWay
        /// The shrink is cut off by another expand, and then goes through.
        case cutOff
        /// The chat leaves its window and comes back at the other width, as a fold moves it.
        case fold
        /// Something in the rows moves in the same change (a read face, "Sent"), so the rows on
        /// screen are filled in before the layout pass that gives the cells their new width.
        case movingToo
        /// The chat opened at Full Width.
        case openedWide
        /// The wide column was scrolled a frame at a time, so the list made cells ahead of the
        /// screen, before the shrink.
        case prefetched
    }

    /// Full Width and back, with a short and a long history.
    @Test(arguments: Way.allCases, [30, 300])
    func everyRowIsDrawnForTheWidthItHas(way: Way, count: Int) async {
        let all = Self.history(count + 1)
        var shown = Array(all.prefix(count))
        let screen = await open(shown, width: way == .openedWide ? Self.wide : Self.narrow)
        let controller = screen.controller, list = controller.collectionView
        #expect(wrongRows(screen).isEmpty, "wrong before any change")
        if way == .scrolledUp {
            // By a finger, so the chat stays at the line being read.
            controller.scrollViewWillBeginDragging(list)
            list.contentOffset.y = max(0, list.contentOffset.y - 500)
            controller.scrollViewDidScroll(list)
            controller.scrollViewDidEndDragging(list, willDecelerate: false)
            controller.view.layoutIfNeeded()
            #expect(!controller.followsNewest)
        }
        let animated = way != .atRest
        if way == .divider {
            for width in stride(from: Self.narrow, through: Self.wide, by: 60) { take(width, screen, animated: false) }
        }
        let held = Gate()
        if way == .measureUnderWay || way == .messageUnderWay { controller.measureBarrierForTests = { await held.wait() } }
        if way == .fold { controller.view.removeFromSuperview() }
        take(Self.wide, screen, animated: animated)
        if way == .fold { screen.window.rootViewController?.view.addSubview(controller.view) }
        if way == .measureUnderWay || way == .messageUnderWay {
            // The wide rows are measured and wait to show.
            await held.reached()
            if way == .messageUnderWay {
                shown.append(all[count])
                screen.model.replaceHistory(shown, in: conversation)
            }
        } else if way != .shrunkAtOnce {
            await settle(screen, count: shown.count)
            let wrong = wrongRows(screen)
            #expect(wrong.isEmpty, "over the whole width: \(wrong.joined(separator: "; "))")
        }
        if way == .prefetched {
            for _ in 0..<40 {
                list.contentOffset.y = max(0, list.contentOffset.y - 12)
                controller.scrollViewDidScroll(list)
                // Prefetching works between frames: a frame's time each, nothing is judged by it.
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
        if way == .divider {
            for width in stride(from: Self.wide, through: Self.narrow, by: -60) { take(width, screen, animated: false) }
        }
        if way == .fold { controller.view.removeFromSuperview() }
        if way == .movingToo { controller.animateNextLayout = true }
        take(Self.narrow, screen, animated: animated)
        if way == .fold { screen.window.rootViewController?.view.addSubview(controller.view) }
        if way == .cutOff {
            take(Self.wide, screen, animated: true)
            await Task.yield()
            take(Self.narrow, screen, animated: true)
        }
        controller.measureBarrierForTests = nil
        held.open()
        if way == .messageMeanwhile {
            shown.append(all[count])
            screen.model.replaceHistory(shown, in: conversation)
        }
        await settle(screen, count: shown.count)
        if way == .measureUnderWay || way == .messageUnderWay {
            #expect(controller.measuresNotShownForTests.contains("stale"), "the wide rows came late and were dropped")
        }
        let wrong = wrongRows(screen)
        #expect(wrong.isEmpty, "back beside the page: \(wrong.joined(separator: "; "))")
        // The rows a scroll brings in are drawn for this width as well.
        let height = list.bounds.height
        for _ in 0..<4 {
            list.contentOffset.y = max(0, list.contentOffset.y - height / 2)
            let wrong = wrongRows(screen)
            #expect(wrong.isEmpty, "scrolled up after it: \(wrong.joined(separator: "; "))")
        }
        withExtendedLifetime(screen.window) {}
    }

    /// What runs in a row goes on through the change: a send's bar stands where its transfer is,
    /// never back at the start, and a countdown still counts.
    @Test func whatRunsInARowGoesOn() async throws {
        var messages = Self.history(30)
        let sending = messages.count - 2, counting = messages.count - 4
        messages[sending] = ChatMessage(
            id: messages[sending].id, sender: Self.me, isOwn: true, text: "", date: messages[sending].date, delivery: .sending
        )
        messages[sending].media = [ChatMedia(id: "width/sending", index: 0, kind: .photo, aspect: 1.5)]
        let now = Date()
        messages[counting] = ChatMessage(id: messages[counting].id, sender: Self.me, isOwn: true, text: "Leaving", date: messages[counting].date)
        messages[counting].countdown = ChatCountdown(
            key: "width", phase: .running, start: now, end: now.addingTimeInterval(600), answers: [], isMine: true
        )
        let screen = await open(messages)
        let controller = screen.controller, ids = (messages[sending].id, messages[counting].id)
        screen.model.transfers[ids.0] = 0.6
        func cell(_ id: UUID) throws -> ChatMessageCell {
            let index = try #require(controller.indexByMessage[id])
            return try #require(controller.collectionView.cellForItem(at: IndexPath(item: index, section: 0)) as? ChatMessageCell)
        }
        await until("the bar at 0.6") { (try? cell(ids.0))?.sendingBarForTest?.progress == 0.6 }
        for width in [Self.wide, Self.narrow] {
            take(width, screen, animated: true)
            await settle(screen, count: messages.count)
            controller.view.layoutIfNeeded()
            let sent = try cell(ids.0), row = try #require(controller.indexByMessage[ids.0].map { controller.rows[$0] })
            let bar = try #require(sent.sendingBarForTest)
            #expect(bar.progress == 0.6 && bar.alpha == 1 && !bar.isHidden, "the bar at \(width)")
            #expect(bar.frame == row.footerBar, "the bar's place at \(width)")
            let counts = try cell(ids.1), parts = try #require(counts.countdownPartsForTest)
            #expect(counts.countdown?.isRunning(at: Date()) == true, "the countdown at \(width)")
            let bubble = counts.bubbleView.convert(counts.bubbleView.bounds, to: counts)
            #expect(bubble.contains(parts.time.convert(parts.time.bounds, to: counts)), "the countdown's time is in its bubble at \(width)")
        }
        #expect(wrongRows(screen).isEmpty)
        withExtendedLifetime(screen.window) {}
    }

    private func until(_ what: String, _ done: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(30)
        while !done(), ContinuousClock.now < deadline { await Task.yield() }
        #expect(done(), "\(what) did not come")
    }
}

/// Holds a measure that is back until the test lets it show.
@MainActor
private final class Gate {
    private var isOpen = false, isReached = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var watching: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        isReached = true
        for one in watching { one.resume() }
        watching = []
        if !isOpen { await withCheckedContinuation { waiting.append($0) } }
    }

    func reached() async {
        if !isReached { await withCheckedContinuation { watching.append($0) } }
    }

    func open() {
        isOpen = true
        for one in waiting { one.resume() }
        waiting = []
    }
}

@MainActor
private final class WidthHost: ConversationHost {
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
