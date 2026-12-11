#if os(iOS)
import BrowserCore
import Foundation
import Testing
import UIKit
@testable import FeatureUI

/// A mention of the user in someone else's bubble is semibold, in the accent, with no wash behind
/// it (owner, 2026-12-10: "keep the styling except the highlighted part").
@MainActor
@Suite struct MentionBubbleStyleTests {
    private let me = ChatPerson(id: MessagesFixtureModel.id(0), name: "Abe", handle: "abe")
    private let ivy = ChatPerson(id: MessagesFixtureModel.id(5), name: "Ivy Tran", handle: "ivy")
    private let sam = ChatPerson(id: MessagesFixtureModel.id(6), name: "Sam Okafor", handle: "sam")
    private let date = Date(timeIntervalSince1970: 1_796_472_000)
    private let fonts = ChatFonts(category: .large)

    private func attributed(_ message: ChatMessage) throws -> NSAttributedString {
        let rows = ChatMeasurer.measure(
            ChatTimeline(messages: [message], isGroup: true, now: date).rows, width: 390, isGroup: true, fonts: fonts
        )
        let layout = try #require(rows.first { if case .bubble = $0.row { true } else { false } })
        return try #require(layout.attributedText)
    }

    private func message(mentioning person: ChatPerson, isMe: Bool) -> ChatMessage {
        var message = ChatMessage(id: MessagesFixtureModel.id(901), sender: ivy, isOwn: false, text: "\(person.name) see you there", date: date)
        let range = NSRange(location: 0, length: (person.name as NSString).length)
        message.mentions = [ChatMention(person: person.id, handle: person.handle, range: range, name: person.name, isMe: isMe)]
        return message
    }

    @Test func aMentionOfTheUserHasNoWashButKeepsItsFontAndAccent() throws {
        let text = try attributed(message(mentioning: me, isMe: true))
        #expect(text.attribute(.backgroundColor, at: 0, effectiveRange: nil) == nil, "no wash behind the name")
        #expect(text.attribute(.font, at: 0, effectiveRange: nil) as? UIFont == fonts.mention)
        #expect(text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor == fonts.mentionText)
        var wash = false
        text.enumerateAttribute(.backgroundColor, in: NSRange(location: 0, length: text.length)) { value, _, _ in if value != nil { wash = true } }
        #expect(!wash, "no wash anywhere in the bubble")
    }

    @Test func aMentionOfSomeoneElseLooksTheSame() throws {
        let text = try attributed(message(mentioning: sam, isMe: false))
        #expect(text.attribute(.backgroundColor, at: 0, effectiveRange: nil) == nil)
        #expect(text.attribute(.font, at: 0, effectiveRange: nil) as? UIFont == fonts.mention)
        #expect(text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor == fonts.mentionText)
    }
}
#endif
