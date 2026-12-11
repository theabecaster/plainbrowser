import BrowserCore
import Foundation
import Testing
@testable import FeatureUI
#if canImport(UIKit)
import UIKit
#endif

/// A sideways swipe in a conversation: a reply only from the message itself; off it, Back
/// (owner 2026-12-07: "it should only happen if I swipe the bubble of that message").
@MainActor
@Suite struct ChatSwipeStartTests {
    private static let onMessage = ChatSwipeStart.Touch(onMessage: true, onPile: false, at: IndexPath(item: 0, section: 0))
    private static let offMessage = ChatSwipeStart.Touch(onMessage: false, onPile: false, at: IndexPath(item: 0, section: 0))
    private static let between = ChatSwipeStart.Touch(onMessage: false, onPile: false, at: nil)
    private static let pile = ChatSwipeStart.Touch(onMessage: true, onPile: true, at: IndexPath(item: 0, section: 0))

    @Test func towardTheTrailingEdgeIsAReplyOnlyOnTheMessage() {
        #expect(ChatSwipeStart.decide(towardTrailing: 400, vertical: 20, at: Self.onMessage) == .reply)
        // Beside the bubble, between rows: the pan never begins, Back takes it.
        #expect(ChatSwipeStart.decide(towardTrailing: 400, vertical: 20, at: Self.offMessage) == nil)
        #expect(ChatSwipeStart.decide(towardTrailing: 400, vertical: 20, at: Self.between) == nil)
    }

    @Test func towardTheLeadingEdgeIsTheTimesAnywhere() {
        for touch in [Self.onMessage, Self.offMessage, Self.between] {
            #expect(ChatSwipeStart.decide(towardTrailing: -400, vertical: 0, at: touch) == .times)
        }
    }

    @Test func aPileOfPhotosTakesEitherWay() {
        #expect(ChatSwipeStart.decide(towardTrailing: 400, vertical: 0, at: Self.pile) == .stack)
        #expect(ChatSwipeStart.decide(towardTrailing: -400, vertical: 0, at: Self.pile) == .stack)
    }

    @Test func mostlyUpOrDownScrolls() {
        for touch in [Self.onMessage, Self.offMessage, Self.pile] {
            #expect(ChatSwipeStart.decide(towardTrailing: 300, vertical: 300, at: touch) == nil)
            #expect(ChatSwipeStart.decide(towardTrailing: -100, vertical: 600, at: touch) == nil)
        }
    }

    /// Only a touch on a message (or a pile) is kept from Back; off one Back gets it at once.
    @Test func onlyAMessageKeepsTheTouchFromBack() {
        #expect(ChatSwipeStart.keepsFromBack(Self.onMessage))
        #expect(ChatSwipeStart.keepsFromBack(Self.pile))
        #expect(!ChatSwipeStart.keepsFromBack(Self.offMessage))
        #expect(!ChatSwipeStart.keepsFromBack(Self.between))
    }

    #if canImport(UIKit)
    /// The message's own frame (with its small slop) counts, the empty side of its row does not,
    /// for theirs on the leading side and mine on the trailing side.
    @Test func onlyTheBubbleCountsAsTheMessage() throws {
        let ana = ChatPerson(id: MessagesFixtureModel.id(1), name: "Ana", handle: "ana")
        let me = ChatPerson(id: MessagesFixtureModel.id(0), name: "Abe", handle: "abe")
        let date = Date(timeIntervalSince1970: 1_796_472_000)
        let messages = [
            ChatMessage(id: MessagesFixtureModel.id(601), kind: .message, sender: ana, isOwn: false, text: "hi", date: date, delivery: nil),
            ChatMessage(id: MessagesFixtureModel.id(602), kind: .message, sender: me, isOwn: true, text: "hey", date: date, delivery: .read),
        ]
        let fonts = ChatFonts(category: .large)
        let rows = ChatMeasurer.measure(
            ChatTimeline(messages: messages, isGroup: false, now: date).rows, width: 390, isGroup: false, fonts: fonts
        ).filter { if case .bubble = $0.row { true } else { false } }
        try #require(rows.count == 2)
        let slop = CGFloat(FixedChoices.messagesReplySwipeSlop)
        for (layout, own) in zip(rows, [false, true]) {
            let cell = ChatMessageCell(frame: CGRect(x: 0, y: 0, width: 390, height: layout.height))
            cell.configure(layout, fonts: fonts, pictures: ChatPictures())
            let bubble = try #require(layout.bubble)
            #expect(cell.isOnMessage(at: CGPoint(x: bubble.midX, y: bubble.midY)))
            #expect(cell.isOnMessage(at: CGPoint(x: own ? bubble.minX - slop + 1 : bubble.maxX + slop - 1, y: bubble.midY)))
            // The empty side of the row: past the slop, and the far side of the screen.
            #expect(!cell.isOnMessage(at: CGPoint(x: own ? bubble.minX - slop - 2 : bubble.maxX + slop + 2, y: bubble.midY)))
            #expect(!cell.isOnMessage(at: CGPoint(x: own ? 40 : 350, y: bubble.midY)))
            // Under the bubble (its footer line, the gap to the next).
            #expect(!cell.isOnMessage(at: CGPoint(x: bubble.midX, y: bubble.maxY + slop + 2)))
        }
    }
    #endif
}
