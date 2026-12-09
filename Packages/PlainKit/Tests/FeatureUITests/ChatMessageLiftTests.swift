#if os(iOS)
import BrowserCore
import Foundation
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

    /// Emoji alone has no bubble: it lifts as it is, with no plate to cast a shadow from.
    @Test func textWithNoBubbleLiftsWithNoPlate() throws {
        let emoji = ChatMessage(id: MessagesFixtureModel.id(821), sender: me, isOwn: true, text: "🎉", date: date, delivery: .read)
        let cell = try #require(try cells([emoji], isGroup: false).first)
        let shape = try #require(cell.liftPath())
        #expect(cell.layout?.bubble == nil ? !shape.hasPlate : shape.hasPlate)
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
