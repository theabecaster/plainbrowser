#if os(iOS)
import BrowserCore
import Foundation
import Testing
import UIKit
@testable import FeatureUI

/// How a chat lays out tracking codes (packages-polish, owner 2026-12-19): a message that is only a
/// code is the strip alone, its bubble the strip's capsule, no text; a code among other words is a
/// chip inside the bubble's text, where the code is written, and nothing sits under the bubble.
@MainActor
@Suite struct PackageLayoutTests {
    private let leo = ChatPerson(id: MessagesFixtureModel.id(7), name: "Leo Park", handle: "leo")

    private func layout(_ text: String, own: Bool = false, width: CGFloat = 390) throws -> ChatRowLayout {
        let message = ChatMessage(
            id: MessagesFixtureModel.id(90_100), sender: leo, isOwn: own, text: text, date: MessagesFixtureModel.referenceNow, delivery: own ? .read : nil
        )
        let timeline = ChatTimeline(messages: [message], isGroup: false, now: MessagesFixtureModel.referenceNow)
        let rows = ChatMeasurer.measure(timeline.rows, width: width, isGroup: false, fonts: ChatFonts(category: .large))
        return try #require(rows.last { $0.id.message == message.id && $0.id.part == .message })
    }

    @Test func aCodeAloneIsTheStripWithNoTextBubble() throws {
        for text in ["1Z999AA10123456784", "RR123456785GB\n", "  9400 1112 0108 0805 4830 16 "] {
            let row = try layout(text)
            #expect(row.packageOnly, "\(text)")
            #expect(row.text == nil && row.attributedText == nil, "\(text): no words drawn")
            let bubble = try #require(row.bubble)
            #expect(row.packageStrips.count == 1)
            #expect(row.packageStrips.first?.frame == bubble, "\(text): the strip is the bubble")
            #expect(bubble.height == ChatRowLayout.packageStripHeight(ChatFonts(category: .large)))
        }
    }

    @Test func aCodeAmongWordsIsAChipInsideTheBubble() throws {
        let row = try layout("The speakers shipped! Tracking: 1Z999AA10123456784")
        #expect(!row.packageOnly)
        let bubble = try #require(row.bubble)
        let text = try #require(row.text)
        #expect(row.packageStrips.count == 1)
        let chip = try #require(row.packageStrips.first?.frame)
        #expect(bubble.contains(chip), "the chip \(chip) is inside the bubble \(bubble)")
        #expect(text.insetBy(dx: -1, dy: -1).contains(chip), "on the text's lines")
        #expect(chip.height == ChatRowLayout.packageChipHeight(ChatFonts(category: .large)))
        // The words before it stay; the code itself is the chip's one character.
        let shown = try #require(row.attributedText?.string)
        #expect(shown.hasPrefix("The speakers shipped! Tracking: "))
        #expect(!shown.contains("1Z999AA10123456784"))
        // Nothing hangs under the bubble: the row ends at its foot.
        #expect(row.packageStrips.allSatisfy { $0.frame.maxY <= bubble.maxY })
    }

    @Test func everyCodeIsAChipAndLinksAfterThemStillPointAtTheirWords() throws {
        let text = "Mine: RB123456785US, TBA123456789012 and PQ4F6P0703673180128001A, see https://example.com/order"
        let row = try layout(text, own: true)
        #expect(row.packageStrips.map(\.code.carrier) == [.usps, .amazon, .correos])
        let shown = try #require(row.attributedText?.string as NSString?)
        let link = try #require(row.links.first)
        #expect(shown.substring(with: link.range) == "https://example.com/order", "the link's range moved with the chips")
        let bubble = try #require(row.bubble)
        for strip in row.packageStrips { #expect(bubble.contains(strip.frame), "\(strip.code.key)") }
    }

    /// VoiceOver says a chip's code where it is written; the strip alone says its code.
    @Test func voiceOverSaysTheCodesAsWritten() throws {
        let row = try layout("Mine: RB123456785US and TBA123456789012 👍🏽 ok")
        let shown = try #require(row.attributedText?.string)
        #expect(ChatMessageCell.spokenWithCodes(shown, strips: row.packageStrips) == "Mine: RB123456785US and TBA123456789012 👍🏽 ok")
    }

    /// Emoji before a chip: ranges are UTF-16, so a link after it still points at its words.
    @Test func emojiBeforeAChipKeepTheLinkAfterIt() throws {
        let row = try layout("📦👨‍👩‍👧 1Z999AA10123456784 https://example.com/x")
        let shown = try #require(row.attributedText?.string as NSString?)
        let link = try #require(row.links.first)
        #expect(shown.substring(with: link.range) == "https://example.com/x")
    }

    /// Past the cap, codes stay underlined text, and the link after them still lines up.
    @Test func codesPastTheCapStayText() throws {
        let codes = (0..<9).map { _ in "TBA123456789012" }.joined(separator: " ")
        let row = try layout(codes + " https://example.com/y")
        #expect(row.packageStrips.count == FixedChoices.packageChipsPerMessage)
        let shown = try #require(row.attributedText?.string as NSString?)
        #expect(shown.contains("TBA123456789012"), "the ninth stays text")
        let link = try #require(row.links.first)
        #expect(shown.substring(with: link.range) == "https://example.com/y")
    }

    @Test func aCodeWithOtherWordsOrAQuoteKeepsItsBubble() throws {
        #expect(!(try layout("1Z999AA10123456784 thanks").packageOnly))
        #expect(!(try layout("Call me on 986578788855").packageOnly), "no code at all")
        #expect(try layout("Call me on 986578788855").packageStrips.isEmpty)
    }
}
#endif
