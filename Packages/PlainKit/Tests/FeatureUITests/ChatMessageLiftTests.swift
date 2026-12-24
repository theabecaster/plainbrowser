#if os(iOS)
import BrowserCore
import Foundation
import MessagesCore
import Testing
import UIKit
@testable import FeatureUI

/// A hold lifts the message and nothing else (owner, 2026-12-09: "when I hold a message in a
/// group the person's profile pic bubble disappears"). The whole row used to lift, cut to the
/// bubble's outline, so the sender's face and name, the footer and the faces of who read it
/// vanished under the menu. What lifts is `liftView`; the row's furniture is outside it.
@MainActor
@Suite struct ChatMessageLiftTests {
    private let me = ChatPerson(id: MessagesFixtureModel.id(0), name: "Abe", handle: "abe")
    private let ivy = ChatPerson(id: MessagesFixtureModel.id(5), name: "Ivy Tran", handle: "ivy")
    private let sam = ChatPerson(id: MessagesFixtureModel.id(6), name: "Sam Okafor", handle: "sam")
    private let date = Date(timeIntervalSince1970: 1_796_472_000)
    private let fonts = ChatFonts(category: .large)

    private func cells(_ messages: [ChatMessage], isGroup: Bool, width: CGFloat = 390) throws -> [ChatMessageCell] {
        let rows = ChatMeasurer.measure(
            ChatTimeline(messages: messages, isGroup: isGroup, now: date).rows, width: width, isGroup: isGroup, fonts: fonts
        ).filter { if case .bubble = $0.row { true } else { false } }
        try #require(rows.count == messages.count)
        return rows.map { layout in
            let cell = ChatMessageCell(frame: CGRect(x: 0, y: 0, width: width, height: layout.height))
            cell.configure(layout, fonts: fonts, pictures: ChatPictures())
            return cell
        }
    }

    /// A group: someone's last message of a run, with their face beside it, their name over it,
    /// a reaction on it and the faces of who read it under it.
    @Test func theSendersFaceNameAndSeenFacesStayInTheRow() throws {
        var first = ChatMessage(id: MessagesFixtureModel.id(801), sender: ivy, isOwn: false, text: "Who's in for Sunday?", date: date)
        first.seenBy = []
        var last = ChatMessage(
            id: MessagesFixtureModel.id(802), sender: ivy, isOwn: false, text: "See you at the bridge", date: date.addingTimeInterval(20),
            reactions: [ChatReaction(emoji: "👍", count: 2, isMine: true)]
        )
        last.seenBy = [sam]
        let cells = try cells([first, last], isGroup: true)
        let top = cells[0], bottom = cells[1]

        // The first of the run carries the name; the last carries the face and who read it.
        let avatar = try #require(bottom.avatarView)
        #expect(top.avatarView == nil)
        #expect(bottom.seenViewIfLoaded != nil)
        for cell in cells {
            #expect(!cell.furnitureViews.isEmpty)
            for view in cell.furnitureViews {
                #expect(!view.isDescendant(of: cell.liftView), "\(type(of: view)) stays in the row")
                #expect(view.isDescendant(of: cell.contentView))
            }
        }
        #expect(bottom.furnitureViews.contains { $0 === avatar })

        // What lifts is the bubble with its reactions, in the bubble's own outline.
        let shape = try #require(bottom.liftPath())
        let layout = try #require(bottom.layout)
        let bubble = try #require(layout.bubble), pill = try #require(layout.reactions)
        #expect(shape.hasPlate)
        #expect(shape.path.bounds.integral == bubble.union(pill).integral)
        #expect(!shape.path.bounds.intersects(avatar.convert(avatar.bounds, to: bottom.liftView)))
        #expect(bottom.bubbleView.isDescendant(of: bottom.liftView))
        #expect(bottom.reactionsView?.isDescendant(of: bottom.liftView) == true)
        // The lift view fills the row at its origin: every part keeps the row's coordinates.
        #expect(bottom.liftView.frame == CGRect(x: 0, y: 0, width: 390, height: layout.height))
    }

    /// The user's own message and a direct conversation: the footer ("Read") stays in the row.
    @Test func anOwnMessagesFooterStaysInTheRow() throws {
        let theirs = ChatMessage(id: MessagesFixtureModel.id(811), sender: ivy, isOwn: false, text: "Sending you the recording now", date: date)
        let own = ChatMessage(
            id: MessagesFixtureModel.id(812), sender: me, isOwn: true, text: "Thanks. I'll listen on the train.",
            date: date.addingTimeInterval(60), delivery: .read
        )
        let cells = try cells([theirs, own], isGroup: false)
        #expect(cells[0].avatarView == nil, "a direct conversation shows no faces")
        let cell = cells[1]
        let layout = try #require(cell.layout)
        #expect(layout.footer != nil)
        #expect(!cell.furnitureViews.isEmpty)
        for view in cell.furnitureViews { #expect(!view.isDescendant(of: cell.liftView)) }
        let shape = try #require(cell.liftPath())
        let bubble = try #require(layout.bubble)
        #expect(shape.path.bounds.integral == bubble.integral)
    }

    /// A link's card over its words is the same message: the outline holds both, so the card
    /// does not go blank under the menu (only the bubble lifted, 2026-12-15).
    @Test func aLinksCardLiftsWithItsWords() throws {
        let card = PostCard(
            url: URL(string: "https://www.alltrails.com/trail/us/california/mist-trail")!, platform: nil, authorName: nil,
            title: "Mist Trail to Vernal Fall", imageAspect: 1.5
        )
        let link = ChatMessage(
            id: MessagesFixtureModel.id(871), sender: me, isOwn: true, text: "Meet at the trailhead", card: card, date: date, delivery: .read
        )
        let cell = try #require(try cells([link], isGroup: false).first)
        let layout = try #require(cell.layout)
        let bubble = try #require(layout.bubble), cardFrame = try #require(layout.card)
        let shape = try #require(cell.liftPath())
        #expect(shape.path.contains(CGPoint(x: cardFrame.midX, y: cardFrame.midY)), "the card is inside the lifted outline")
        #expect(shape.path.contains(CGPoint(x: bubble.midX, y: bubble.midY)))
        #expect(shape.path.bounds.integral == bubble.union(cardFrame).integral)
    }

    /// Emoji alone has no bubble: it lifts as it is, with no plate to cast a shadow from.
    @Test func textWithNoBubbleLiftsWithNoPlate() throws {
        let emoji = ChatMessage(id: MessagesFixtureModel.id(821), sender: me, isOwn: true, text: "🎉", date: date, delivery: .read)
        let cell = try #require(try cells([emoji], isGroup: false).first)
        let shape = try #require(cell.liftPath())
        #expect(cell.layout?.bubble == nil ? !shape.hasPlate : shape.hasPlate)
    }

    // MARK: Countdowns (owner, 2026-12-15: "when i hold a message with a countdown the countdown
    // text acts weird and disappears")

    private func countdown(_ phase: ChatCountdown.Phase = .running, mine: Bool, answers: [ChatCountdown.Answer] = []) -> ChatCountdown {
        let start = Date().addingTimeInterval(-60)
        return ChatCountdown(key: "lift", phase: phase, start: start, end: start.addingTimeInterval(600), answers: answers, isMine: mine)
    }

    /// The ring and the time (or the settled record) are drawn inside the bubble: they are the
    /// message, so they lift with it and sit inside its outline. The answers row under the bubble
    /// (someone else's capsules, the user's faces) stays in the row, as the footer does.
    @Test func aCountdownLiftsWithItsMessageAndItsAnswersStay() throws {
        var theirs = ChatMessage(id: MessagesFixtureModel.id(841), sender: ivy, isOwn: false, text: "Squads in 10", date: date)
        theirs.countdown = countdown(mine: false, answers: [.init(person: sam, answer: .going)])
        var own = ChatMessage(id: MessagesFixtureModel.id(842), sender: me, isOwn: true, text: "I'm on", date: date.addingTimeInterval(10), delivery: .read)
        own.countdown = countdown(mine: true, answers: [.init(person: ivy, answer: .going), .init(person: sam, answer: .late)])
        var ended = ChatMessage(id: MessagesFixtureModel.id(843), sender: ivy, isOwn: false, text: "Movie at 8", date: date.addingTimeInterval(20))
        ended.countdown = countdown(.cancelled, mine: false)
        // Answered: its answers are the reactions' pill, under the bubble's corner. The outline
        // is one shape with it, no hole where the two meet.
        var answered = ChatMessage(id: MessagesFixtureModel.id(844), sender: ivy, isOwn: false, text: "Game night", date: date.addingTimeInterval(30))
        answered.countdown = countdown(mine: false, answers: [.init(person: sam, answer: .going)])
        answered.reactions = [ChatReaction(emoji: "👍", count: 1, isMine: false), ChatReaction(emoji: "⏳", count: 1, isMine: true)]
        for cell in try cells([theirs, own, ended, answered], isGroup: true) {
            let parts = try #require(cell.countdownPartsForTest)
            let shape = try #require(cell.liftPath())
            var inBubble: [UIView] = [parts.time]
            if !parts.ring.isHidden { inBubble.append(parts.ring) }
            for view in inBubble {
                #expect(view.isDescendant(of: cell.liftView), "\(type(of: view)) lifts with the message")
                let frame = view.convert(view.bounds, to: cell.liftView)
                #expect(shape.path.contains(CGPoint(x: frame.midX, y: frame.midY)), "\(type(of: view)) is inside the lifted outline")
                // Over the bubble, under the reactions' pill and any cover.
                #expect(cell.liftView.subviews.firstIndex(of: view)! > cell.liftView.subviews.firstIndex(of: cell.bubbleView)!)
            }
            let answers = parts.answers.filter { !$0.isHidden }
            for view in answers {
                #expect(!view.isDescendant(of: cell.liftView), "\(type(of: view)) stays in the row")
                #expect(view.isDescendant(of: cell.contentView))
            }
            #expect(cell.furnitureViews.filter { answers.contains($0) }.count == answers.count, "the answers are the row's furniture")
        }
    }

    /// The system takes the lifted view into the menu's own window for the length of the menu.
    /// There the time goes on counting each second, the ring goes on filling, and back in its
    /// row both are where they were.
    @Test func aLiftedCountdownKeepsCountingInTheMenusWindow() throws {
        var theirs = ChatMessage(id: MessagesFixtureModel.id(851), sender: ivy, isOwn: false, text: "Squads in 10", date: date)
        theirs.countdown = countdown(mine: false)
        let cell = try #require(try cells([theirs], isGroup: false).first)
        let chat = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        chat.addSubview(cell)
        chat.isHidden = false
        let parts = try #require(cell.countdownPartsForTest)
        let home = try #require(cell.liftView.superview)
        let timeFrame = parts.time.frame
        // Under Reduce Motion the ring steps by the minute and never animates (§14 A3).
        let fills = !UIAccessibility.isReduceMotionEnabled
        #expect(parts.ring.isFilling == fills, "the ring fills on screen")

        let menu = UIWindow(frame: chat.frame)
        menu.isHidden = false
        menu.addSubview(cell.liftView)
        #expect(parts.time.window === menu)
        #expect(parts.ring.isFilling == fills, "the ring goes on filling in the menu's window")
        let now = Date()
        cell.tickCountdown(now: now)
        let first = parts.time.text
        cell.tickCountdown(now: now.addingTimeInterval(2))
        #expect(parts.time.text != first, "the time counts under the menu")
        #expect(parts.time.text == CountdownWording.clock(theirs.countdown!.end.timeIntervalSince(now.addingTimeInterval(2))))
        #expect(parts.time.frame == timeFrame, "in the same place")
        #expect(!parts.time.isHidden && parts.time.alpha == 1)

        home.addSubview(cell.liftView)
        #expect(cell.liftView.frame == home.bounds)
        #expect(parts.time.window === chat && parts.ring.isFilling == fills)
        #expect(parts.time.frame == timeFrame)
        chat.isHidden = true
        menu.isHidden = true
    }

    /// Zero reached while the message is held in its menu: the time turns to "Now" and the
    /// bubble does not pulse (the menu shows it cut to its outline at rest).
    @Test func zeroUnderTheMenuFlipsWithoutAPulse() throws {
        var theirs = ChatMessage(id: MessagesFixtureModel.id(861), sender: ivy, isOwn: false, text: "On in 1 min", date: date)
        theirs.countdown = countdown(mine: false)
        let cell = try #require(try cells([theirs], isGroup: false).first)
        let chat = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        chat.addSubview(cell)
        chat.isHidden = false
        let end = try #require(theirs.countdown?.end)
        #expect(cell.tickCountdown(now: end.addingTimeInterval(0.5), held: true))
        #expect(cell.bubbleView.transform == .identity, "no pulse under the menu")
        chat.isHidden = true
    }

    /// A row reused for a day line, then for a message again, shows its message.
    @Test func aReusedRowShowsItsMessageAgain() throws {
        let message = ChatMessage(id: MessagesFixtureModel.id(831), sender: ivy, isOwn: false, text: "hi", date: date)
        let all = ChatMeasurer.measure(
            ChatTimeline(messages: [message], isGroup: true, now: date).rows, width: 390, isGroup: true, fonts: fonts
        )
        let line = try #require(all.first { if case .bubble = $0.row { false } else { true } })
        let bubble = try #require(all.first { if case .bubble = $0.row { true } else { false } })
        let cell = ChatMessageCell(frame: CGRect(x: 0, y: 0, width: 390, height: bubble.height))
        cell.configure(bubble, fonts: fonts, pictures: ChatPictures())
        cell.configure(line, fonts: fonts, pictures: ChatPictures())
        #expect(cell.liftView.isHidden)
        cell.configure(bubble, fonts: fonts, pictures: ChatPictures())
        #expect(!cell.liftView.isHidden)
        #expect(!cell.bubbleView.isHidden)
    }
}
#endif
