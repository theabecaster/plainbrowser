#if canImport(UIKit)
import BrowserCore
import DesignSystem
@testable import ShellUI
import Testing
import UIKit

/// The pill's lead word never loses its head (store screenshots, 2026-12-07: "…ader —
/// longwalk.example" beside the Messages glyph). Where "Reader — host", "Translated — host" or
/// "Not Secure — host" does not fit, the word becomes its symbol and the host stays whole; where
/// it fits, the words stay.
@MainActor
struct AddressPillLeadFitTests {
    private func pill(
        width: CGFloat, url: String = "https://longwalk.example/twelve-miles", reader: Bool = false,
        translated: Bool = false, notSecure: Bool = false, isPrivate: Bool = false
    ) -> AddressPill {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width + 40, height: 200))
        let pill = AddressPill(frame: CGRect(x: 20, y: 80, width: width, height: ChromeGeometry.pillHeight))
        window.addSubview(pill)
        if isPrivate { pill.setPrivate(true) }
        pill.display(url: URL(string: url), notSecure: notSecure)
        pill.setMode(reader: reader, translated: translated)
        pill.setReload(.reload)
        pill.setMessages(.shown, unread: .none)
        pill.setNeedsLayout()
        pill.layoutIfNeeded()
        return pill
    }

    /// What the pill draws, and whether its first word was cut ("…ader").
    private func shown(_ pill: AddressPill) throws -> String {
        try #require(pill.restingHostText).string
    }

    @Test func aNarrowReaderPillKeepsItsSymbolAndTheWholeHost() throws {
        for width in [CGFloat(230), 260, 290] {
            let pill = pill(width: width, reader: true)
            let text = try shown(pill)
            // The words whole, or the reader's symbol (an attachment) then the host.
            #expect(text.hasPrefix("Reader — ") || text.hasPrefix("\u{FFFC} "), "\(width): \(text)")
            #expect(text.hasSuffix(".example"), "the host keeps its end at \(width)")
            #expect(!text.contains("ader —") || text.hasPrefix("Reader —"), "\(width): \(text)")
            #expect(pill.restingHostFits, "\(width): \(text)")
        }
    }

    /// Room for the symbol and the whole host: the host is not cut.
    @Test func aMidReaderPillKeepsTheWholeHost() throws {
        let pill = pill(width: 300, reader: true)
        let text = try shown(pill)
        #expect(text.hasSuffix(" longwalk.example") && !text.contains("…"), "\(text)")
    }

    @Test func aWideReaderPillKeepsTheWords() throws {
        let pill = pill(width: 420, reader: true)
        #expect(try shown(pill) == "Reader — longwalk.example")
    }

    @Test func translatedAndNotSecureGiveWayTheSameWay() throws {
        for (translated, notSecure) in [(true, false), (false, true)] {
            let pill = pill(width: 230, url: "http://longwalk.example/a", translated: translated, notSecure: notSecure)
            let text = try shown(pill)
            #expect(text.hasSuffix(".example"), "the host keeps its end: \(text)")
            #expect(text.hasPrefix("Translated — ") || text.hasPrefix("Not Secure — ") || text.hasPrefix("\u{FFFC} "), "\(text)")
            #expect(pill.restingHostFits, "\(text)")
        }
    }

    /// The short form is the lead's own symbol, the one its menu item shows.
    @Test func theShortFormIsTheLeadsSymbol() throws {
        let font = UIFont.preferredFont(forTextStyle: .body)
        let url = URL(string: "https://longwalk.example")
        for lead in [PillLead.reader, .translated, .notSecure] {
            let text = try #require(AddressPill.compactLeadText(for: url, lead: lead, font: font))
            #expect(text.string.hasSuffix(" longwalk.example"))
            #expect(text.attribute(.attachment, at: 0, effectiveRange: nil) is NSTextAttachment)
        }
        #expect(AddressPill.compactLeadText(for: url, lead: nil, font: font) == nil)
    }

    /// The head cut keeps the whole lead (the private mark, the word Private and the lead's
    /// symbol) and only ever cuts the host (Codex review: a prefix of only "✋ " could cut "Private").
    @Test func theHeadCutKeepsTheWholeLead() throws {
        let font = UIFont.preferredFont(forTextStyle: .body)
        let text = NSMutableAttributedString(attachment: NSTextAttachment(image: try #require(UIImage(systemName: "hand.raised.fill"))))
        text.append(NSAttributedString(string: " Private "))
        text.append(NSAttributedString(attachment: NSTextAttachment(image: try #require(UIImage(systemName: "doc.plaintext")))))
        text.append(NSAttributedString(string: " a-rather-long-host-name.example"))
        let keep = AddressPill.leadPrefixLength(text)
        let lead = (text.string as NSString).substring(to: keep)
        #expect(lead.hasSuffix("\u{FFFC} ") && lead.contains("Private"))
        for room in stride(from: CGFloat(140), through: 320, by: 20) {
            let cut = AddressPill.headFitted(text, keeping: keep, room: room, font: font).string
            #expect(cut.hasPrefix(lead), "\(room): \(cut)")
            // The host's end, as much of it as the room holds.
            #expect(cut.hasSuffix("ple") && "a-rather-long-host-name.example".hasSuffix(cut.components(separatedBy: "…").last ?? "-"), "\(room): \(cut)")
        }
    }

    @Test func aPrivateReaderPillNeverCutsTheWordPrivateOrTheMode() throws {
        let pill = pill(width: 260, reader: true, isPrivate: true)
        let text = try shown(pill)
        #expect(!text.contains("…ader"), "\(text)")
        #expect(text.hasSuffix("longwalk.example") || text.contains("…"), "the host keeps its end")
        #expect(pill.restingHostFits, "\(text)")
    }
}
#endif
