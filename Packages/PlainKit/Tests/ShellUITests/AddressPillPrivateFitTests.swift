#if canImport(UIKit)
import BrowserCore
@testable import DesignSystem
@testable import ShellUI
import Testing
import UIKit

/// The phone bar's narrow pill in a private tab (state rules §3, "A host too long for the pill";
/// design review 2026-12-01): the mark and the whole word "Private" lead, the host is cut at its
/// head, and the word gives way only when fewer than `privatePillKeepsHostCharacters` host
/// characters would be left. Never "Private…" or "Priva…". Reload is `Palette.privateGlyph`.
@MainActor
struct AddressPillPrivateFitTests {
    private func pill(width: CGFloat, url: URL, notSecure: Bool = false) -> AddressPill {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width + 40, height: 200))
        let pill = AddressPill(frame: CGRect(x: 20, y: 80, width: width, height: ChromeGeometry.pillHeight))
        window.addSubview(pill)
        pill.isPrivateTint = true
        pill.setPrivate(true)
        pill.fitsNarrowRow = true
        pill.display(url: url, notSecure: notSecure)
        pill.setReload(.reload)
        pill.setNeedsLayout()
        pill.layoutIfNeeded()
        return pill
    }

    /// The lift and the edge line cover the whole capsule, also when private came before the pill had its
    /// width: they stood short of its trailing end (2026-12-26).
    @Test func thePrivateEdgeEndsWithTheCapsule() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 900, height: 200))
        let pill = AddressPill(frame: CGRect(x: 20, y: 80, width: 180, height: ChromeGeometry.pillHeight))
        window.addSubview(pill)
        pill.isPrivateTint = true
        pill.setPrivate(true)
        for width in [CGFloat(300), 500, 240] {
            pill.frame.size.width = width
            pill.layoutIfNeeded()
            let content = try #require(pill.hostLabelView.superview)
            let edge = try #require(content.subviews.first { $0 is GlassEdge })
            content.layoutIfNeeded()
            #expect(content.bounds.width > 0)
            #expect(edge.frame == content.bounds, "at \(width)")
        }
    }

    /// What follows the word (or the mark), without the ellipsis: the host's kept end.
    private func keptHost(_ text: String, host: String) -> Int {
        guard let cut = text.range(of: "…") else { return host.count }
        return text[cut.upperBound...].count
    }

    nonisolated private static let hosts = [
        "https://developer.apple.com/design",
        "https://developer.mozilla.org/en-US/docs/Web/HTML",
        "https://a-very-long-subdomain.of-an-even-longer-host-name.example.com/path",
        "https://example.com",
    ]

    /// Every width from the SE's pill to the Pro Max's: the text the pill shows always fits whole
    /// (the label never cuts it), Private is whole or gone, and gone only below the floor.
    @Test(arguments: hosts)
    func privateIsWholeOrGivesWay(address: String) throws {
        let url = try #require(URL(string: address))
        let host = try #require(url.host())
        for width in stride(from: CGFloat(160), through: 360, by: 10) {
            let pill = pill(width: width, url: url)
            let text = try #require(pill.restingHostText).string
            #expect(pill.restingHostFits, "cut by the label at \(width): \(text)")
            #expect(text.contains("Private") || !text.contains("Priv"), "a cut word at \(width): \(text)")
            #expect(text.hasSuffix(host.hasPrefix("www.") ? String(host.dropFirst(4)).suffix(4) : host.suffix(4)), "the host's end at \(width): \(text)")
            if text.contains("Private") {
                #expect(keptHost(text, host: host) >= min(FixedChoices.privatePillKeepsHostCharacters, host.count), "too little host beside the word at \(width): \(text)")
            }
        }
    }

    /// A page that is not secure: the warning becomes its symbol, the word stays, and the host is
    /// cut at its head behind the symbol, never in the middle of the word ("Priva….1.nip.io").
    /// A private search for words with a line break in them (a link's "%0A") reads on one line:
    /// the pill draws them side by side, never a second line below its own, cut.
    @Test func aSearchWithALineBreakReadsOnOneLine() throws {
        for width: CGFloat in [226, 360] {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width + 40, height: 200))
            let pill = AddressPill(frame: CGRect(x: 20, y: 80, width: width, height: ChromeGeometry.pillHeight))
            window.addSubview(pill)
            pill.isPrivateTint = true
            pill.setPrivate(true)
            pill.searchQuery = { _ in "cats\ndogs\r\nbirds\u{2028}fish" }
            pill.display(url: URL(string: "https://www.google.com/search?q=cats%0Adogs"))
            pill.setReload(.reload)
            pill.setNeedsLayout()
            pill.layoutIfNeeded()
            let label = try #require(pill.hostLabelView as? HostLabel)
            let text = try #require(label.attributedText?.string)
            #expect(text.contains("cats dogs birds fish"), "\(text)")
            let lineBreaks = text.filter { $0.isNewline }.count
            #expect(lineBreaks == 0, "\(text)")
            // One line high: no taller than the same label's text with its words on one line.
            if let drawing = label.drawing, let font = label.font {
                #expect(drawing.height <= font.lineHeight * 1.5, "drawn \(drawing.height) high, a line is \(font.lineHeight)")
            }
        }
    }

    /// A very long search (here in Hebrew, whose words may set the line right to left) costs a
    /// few comparisons of the two lines as the small pill takes over, not one per character.
    @Test func aLongSearchIsComparedAFewTimes() throws {
        let words = String(repeating: "שלום עולם ", count: 300)
        for isPrivate in [true, false] {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 266, height: 200))
            let pill = AddressPill(frame: CGRect(x: 20, y: 80, width: 226, height: ChromeGeometry.pillHeight))
            window.addSubview(pill)
            pill.isPrivateTint = isPrivate
            pill.setPrivate(isPrivate)
            pill.fitsNarrowRow = true
            pill.searchQuery = { _ in words }
            pill.display(url: URL(string: "https://www.google.com/search?q=x"))
            pill.setReload(.reload)
            pill.setNeedsLayout()
            pill.layoutIfNeeded()
            pill.setCollapse(1)
            for e: CGFloat in [0.2, 0.5, 1] {
                pill.setCollapseOutset(240 * e, widening: e, wideWidth: 706)
            }
            // Search words never share (they return before halving and cross over whole).
            #expect(pill.hostShareComparisonsForTest == 0, "\(pill.hostShareComparisonsForTest) comparisons for search words (private: \(isPrivate))")
            #expect(!pill.hostSharedForTest, "search words must not share (private: \(isPrivate))")
        }
        // A share-eligible fixture: a very long (~3,000-character) LTR host with a lead exercises
        // the halving algorithm (> 0 comparisons) and stays within the logarithmic bound.
        let longHost = String(repeating: "subdomain-label-segment-0123456789.", count: 86) + "example.com"
        try #require(longHost.count >= 3000)
        let longURL = try #require(URL(string: "http://\(longHost)/"))
        for isPrivate in [true, false] {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 266, height: 200))
            let pill = AddressPill(frame: CGRect(x: 20, y: 80, width: 226, height: ChromeGeometry.pillHeight))
            window.addSubview(pill)
            pill.isPrivateTint = isPrivate
            pill.setPrivate(isPrivate)
            pill.fitsNarrowRow = true
            pill.display(url: longURL, notSecure: true)
            pill.setReload(.reload)
            pill.setNeedsLayout()
            pill.layoutIfNeeded()
            pill.setCollapse(1)
            for e: CGFloat in [0.2, 0.5, 1] {
                pill.setCollapseOutset(240 * e, widening: e, wideWidth: 706)
            }
            // Halving over 3,000 characters: at most a dozen comparisons per widening's width.
            #expect(pill.hostSharedForTest, "the long LTR host did not share (private: \(isPrivate))")
            #expect(pill.hostShareComparisonsForTest > 0, "the long LTR host ran zero share comparisons (private: \(isPrivate))")
            #expect(pill.hostShareComparisonsForTest <= 3 * 13, "\(pill.hostShareComparisonsForTest) comparisons (private: \(isPrivate))")
        }
    }

    @Test func notSecureKeepsTheWordAndTheSymbol() throws {
        let url = try #require(URL(string: "http://www.a-rather-long-host-name-for-plain.127.0.0.1.nip.io:8080/a"))
        for width in stride(from: CGFloat(160), through: 360, by: 10) {
            let pill = pill(width: width, url: url, notSecure: true)
            let text = try #require(pill.restingHostText).string
            #expect(pill.restingHostFits, "cut by the label at \(width): \(text)")
            #expect(text.contains("Private") || !text.contains("Priv"), "a cut word at \(width): \(text)")
            #expect(text.hasSuffix("p.io"), "the host's end at \(width): \(text)")
            // The private mark and the warning's symbol are both attachments, until the pill is so
            // narrow that the host would keep fewer than ten characters behind the symbol: then the
            // symbol gives its room to the host (the SE's phone bar; Not Secure stays in the page
            // sheet), and the mark stays.
            let attachments = text.filter { $0 == "\u{FFFC}" }.count
            #expect(attachments >= 1, "the private mark at \(width): \(text)")
            // (One attachment with the words too: the site alone, "nip.io", leaves room for "Not
            // Secure —" where the whole host did not.)
            if attachments == 1, !text.contains("Not Secure") {
                #expect(!text.contains("Private"), "the word went before the symbol at \(width): \(text)")
            }
        }
        // Wide enough: "Not Secure —" in words.
        let wide = pill(width: 900, url: url, notSecure: true)
        #expect(try #require(wide.restingHostText).string.contains("Not Secure"))
    }

    /// On the SE's narrow pill a private page that is not secure keeps more of its host by
    /// dropping the warning's symbol (it was "✋ ⚠ …lhost"); a pill that is not private never drops it.
    /// 116 pt: the host's room the SE's 150 pt pill had beside Reload, which gives its room there
    /// since 2026-12-08 (the name does not fit beside it).
    @Test func onlyAPrivatePillDropsTheWarningSymbolToKeepTheHost() throws {
        let url = try #require(URL(string: "http://localhost:8080/a"))
        let narrow = pill(width: 116, url: url, notSecure: true)
        let text = try #require(narrow.restingHostText).string
        #expect(text.filter { $0 == "\u{FFFC}" }.count == 1, "the mark alone: \(text)")
        #expect(text.hasSuffix("alhost"), "more of the host than beside the symbol (it kept \"lhost\"): \(text)")

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 190, height: 200))
        let regular = AddressPill(frame: CGRect(x: 20, y: 80, width: 116, height: ChromeGeometry.pillHeight))
        window.addSubview(regular)
        regular.fitsNarrowRow = true
        regular.display(url: url, notSecure: true)
        regular.setReload(.reload)
        regular.layoutIfNeeded()
        let shown = try #require(regular.restingHostText).string
        #expect(shown.contains("\u{FFFC}") || shown.contains("Not Secure"), "never without Not Secure: \(shown)")
    }

    /// The short local host the design review saw as "Pr…lhost".
    @Test func aShortNotSecureHostKeepsTheWord() throws {
        let url = try #require(URL(string: "http://localhost:8080/a"))
        let pill = pill(width: 250, url: url, notSecure: true)
        let text = try #require(pill.restingHostText).string
        #expect(text.contains("Private"), "\(text)")
        #expect(text.hasSuffix("localhost"), "\(text)")
        #expect(pill.restingHostFits)
    }

    /// A host too short to cut (four characters or fewer) that does not fit beside the word: the
    /// word gives way, never cut by the label.
    @Test func aTinyHostThatCannotFitDropsTheWord() throws {
        let url = try #require(URL(string: "https://a.co"))
        for width in stride(from: CGFloat(120), through: 220, by: 5) {
            let pill = pill(width: width, url: url)
            let text = try #require(pill.restingHostText).string
            #expect(text.contains("Private") || !text.contains("Priv"), "a cut word at \(width): \(text)")
            if text.contains("Private") { #expect(pill.restingHostFits, "cut by the label at \(width): \(text)") }
        }
    }

    /// One pill resized narrower and wider, with the Page Appearance glyph at its leading end (the
    /// moon, the narrowest case): the fit follows every width, the word once there is room stays
    /// there for every wider width, and a wide pill shows the whole host beside the word.
    @Test func oneResizedPillBesidePageAppearance() throws {
        let url = try #require(URL(string: "https://developer.apple.com/design"))
        let pill = pill(width: 360, url: url)
        pill.setPageAppearance(.shown(.dark), isOwn: false, menu: nil, animated: false)
        var wordFrom: CGFloat?
        for width in Array(stride(from: CGFloat(360), through: 160, by: -10)) + Array(stride(from: CGFloat(160), through: 420, by: 10)) {
            pill.frame.size.width = width
            pill.setNeedsLayout()
            pill.layoutIfNeeded()
            let text = try #require(pill.restingHostText).string
            #expect(text.contains("Private") || !text.contains("Priv"), "a cut word at \(width): \(text)")
            #expect(text.hasSuffix(".com"), "the host's end at \(width): \(text)")
            if text.contains("Private") {
                #expect(pill.restingHostFits, "cut by the label at \(width): \(text)")
                #expect(keptHost(text, host: "developer.apple.com") >= FixedChoices.privatePillKeepsHostCharacters, "\(width): \(text)")
                if wordFrom == nil || width < wordFrom! { wordFrom = width }
            } else if let from = wordFrom, width > from {
                Issue.record("the word went at \(width) though it showed at \(from): \(text)")
            }
        }
        pill.frame.size.width = 900
        pill.setNeedsLayout()
        pill.layoutIfNeeded()
        #expect(try #require(pill.restingHostText).string.hasSuffix("Private  developer.apple.com"))
    }

    /// Reload on Coal is the bar's live glyph colour in every state the button can be in.
    @Test func reloadIsThePrivateGlyph() throws {
        let url = try #require(URL(string: "https://example.com"))
        let pill = pill(width: 300, url: url)
        let button = try #require(pill.firstSubview { $0.accessibilityIdentifier == "pill.reload" } as? UIButton)
        button.updateConfiguration()
        let transformer = try #require(button.configuration?.imageColorTransformer)
        #expect(transformer(.red) == Palette.privateGlyph)
        #expect(button.configuration?.baseForegroundColor == Palette.privateGlyph)
        // Back to a regular tab: ink, the system's own states.
        pill.isPrivateTint = false
        pill.setPrivate(false)
        // The configuration updates in the next layout pass, as the next frame does in the app.
        button.layoutIfNeeded()
        pill.layoutIfNeeded()
        let light = UITraitCollection(userInterfaceStyle: .light)
        let ink = try #require(button.configuration?.baseForegroundColor).resolvedColor(with: light)
        #expect(ink == Palette.textPrimary.resolvedColor(with: light))
        #expect(button.configuration?.imageColorTransformer?(.red) != Palette.privateGlyph, "no private transformer left")
    }

    /// The skinny bar's compact pill (subheadline host): the word Private and the mark are drawn
    /// at the host's size, not the body's, so the word takes no more room than the host's own
    /// letters there; back on the full pill they are the body's again.
    @Test func compactPillDrawsTheWordAtTheHostSize() throws {
        let url = try #require(URL(string: "https://developer.apple.com/design"))
        let pill = pill(width: 400, url: url)
        pill.fitsNarrowRow = false
        func wordSize() throws -> CGFloat {
            let text = try #require(pill.restingHostText)
            let word = (text.string as NSString).range(of: "Private")
            #expect(word.location != NSNotFound)
            return try #require(text.attribute(.font, at: word.location, effectiveRange: nil) as? UIFont).pointSize
        }
        let body = UIFont.preferredFont(forTextStyle: .body).pointSize
        #expect(try wordSize() == body)
        pill.setCompact(true)
        pill.layoutIfNeeded()
        #expect(try wordSize() == UIFont.preferredFont(forTextStyle: .subheadline).pointSize)
        pill.setCompact(false)
        pill.layoutIfNeeded()
        #expect(try wordSize() == body)
    }
}

private extension UIView {
    func firstSubview(where match: (UIView) -> Bool) -> UIView? {
        for view in subviews {
            if match(view) { return view }
            if let found = view.firstSubview(where: match) { return found }
        }
        return nil
    }
}
#endif
