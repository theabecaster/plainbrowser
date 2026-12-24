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

    /// The text's lines as the label lays them out: each line's characters and its height.
    private func lines(of row: ChatRowLayout) throws -> [(text: String, height: CGFloat)] {
        let text = try #require(row.attributedText)
        let frame = try #require(row.text)
        let storage = NSTextStorage(attributedString: text)
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: frame.width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        var lines: [(String, CGFloat)] = []
        manager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: manager.numberOfGlyphs)) { rect, _, _, glyphs, _ in
            let characters = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            lines.append(((text.string as NSString).substring(with: characters), rect.height))
        }
        return lines
    }

    /// Punctuation that touches a chip stays on the chip's line, as it does after a word
    /// (fix-chip-punctuation-wrap: the iPad mini's side pane put the "," after a chip on a line of
    /// its own). No line starts with it, at any narrow width, and the lines keep their height.
    @Test func punctuationAfterAChipNeverStartsALine() throws {
        let texts = [
            "Mine: USPS RB123456785US, Amazon TBA123456789012 and PQ4F6P0703673180128001A.",
            "Both (RB123456785US) and TBA123456789012; then 1Z999AA10123456784!",
        ]
        let starters: Set<Character> = [",", ".", ";", ":", "!", "?", ")", "]", "}"]
        let plain = try lines(of: try layout("Mine: USPS and Amazon")).first?.height
        for text in texts {
            for width in stride(from: CGFloat(160), through: 420, by: 4) {
                let row = try layout(text, width: width)
                #expect(row.packageStrips.count == 3, "\(width)")
                let shown = try lines(of: row)
                for line in shown {
                    let first = line.text.first { $0 != "\u{2060}" && $0 != " " }
                    #expect(first.map { !starters.contains($0) } ?? true, "\(width): a line starts with \(line.text.debugDescription)")
                    #expect(!line.text.hasSuffix("("), "\(width): a line ends with an opening bracket")
                    #expect(line.height == plain, "\(width): line height \(line.height), words alone \(String(describing: plain))")
                }
                // The chips are drawn where their characters are: on the lines that hold them.
                for strip in row.packageStrips {
                    let bubble = try #require(row.bubble)
                    #expect(bubble.contains(strip.frame), "\(width) \(strip.code.key)")
                }
            }
        }
    }

    /// The glue is never spoken and never moves what comes after it: a link after glued
    /// punctuation still names its words, and the chips' indexes are their attachments.
    @Test func glueKeepsRangesAndSpeech() throws {
        let row = try layout("(RB123456785US), TBA123456789012. See https://example.com/z")
        let shown = try #require(row.attributedText?.string as NSString?)
        let link = try #require(row.links.first)
        #expect(shown.substring(with: link.range) == "https://example.com/z")
        for code in row.packageCodes { #expect(shown.character(at: code.range.location) == 0xFFFC, "\(code.key)") }
        #expect(ChatMessageCell.spokenWithCodes(shown as String, strips: row.packageStrips) == "(RB123456785US), TBA123456789012. See https://example.com/z")
    }

    @Test func aCodeWithOtherWordsOrAQuoteKeepsItsBubble() throws {
        #expect(!(try layout("1Z999AA10123456784 thanks").packageOnly))
        #expect(!(try layout("Call me on 986578788855").packageOnly), "no code at all")
        #expect(try layout("Call me on 986578788855").packageStrips.isEmpty)
    }
}
#endif
