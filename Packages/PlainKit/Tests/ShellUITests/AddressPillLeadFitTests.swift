#if canImport(UIKit)
import BrowserCore
import DesignSystem
@testable import ShellUI
import Testing
import UIKit

/// Where "Reader — host", "Translated — host" or "Not Secure — host" does not fit, the word becomes
/// its symbol and the host stays whole.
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

    private func shown(_ pill: AddressPill) throws -> String {
        try #require(pill.restingHostText).string
    }

    /// `https` here is a page opened past a certificate warning.
    @Test(arguments: ["http://longwalk.example/a", "https://longwalk.example/a"], [false, true])
    func voiceOverHearsNotSecure(url: String, isPrivate: Bool) {
        let pill = pill(width: 230, url: url, notSecure: true, isPrivate: isPrivate)
        #expect(pill.accessibilityValue == "Not Secure, \(url)")
        pill.setMode(reader: true, translated: false)
        #expect(pill.accessibilityValue == "Reader, \(url)", "the word the pill shows")
        pill.setMode(reader: false, translated: false)
        pill.display(url: URL(string: url), notSecure: false)
        #expect(pill.accessibilityValue == url)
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

    /// The one its menu item shows.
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

    @Test func aPrivateReaderPillNeverCutsTheWordPrivateOrTheMode() throws {
        let pill = pill(width: 260, reader: true, isPrivate: true)
        let text = try shown(pill)
        #expect(!text.contains("…ader"), "\(text)")
        #expect(text.hasSuffix("longwalk.example") || text.contains("…"), "the host keeps its end")
        #expect(pill.restingHostFits, "\(text)")
    }
}
#endif
