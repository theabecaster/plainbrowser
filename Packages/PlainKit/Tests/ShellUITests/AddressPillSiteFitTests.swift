#if canImport(UIKit)
import BrowserCore
import DesignSystem
@testable import ShellUI
import Testing
import UIKit

/// The pill shows the site (owner, 2026-12-07: "the url gets truncated weird"): the whole host
/// while it fits, its subdomain dimmed; else the site alone ("developer.apple.com" becomes
/// "apple.com"), never a cut subdomain ("…loper.apple.com"). A site's own name is cut only when
/// nothing else can give way, and nothing in a subdomain can make the pill read as another site.
@MainActor
struct AddressPillSiteFitTests {
    private func pill(
        width: CGFloat, host: String, scheme: String = "https", reader: Bool = false, notSecure: Bool = false,
        isPrivate: Bool = false, glyphs: Bool = true
    ) throws -> AddressPill {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width + 40, height: 200))
        let pill = AddressPill(frame: CGRect(x: 20, y: 80, width: width, height: ChromeGeometry.pillHeight))
        window.addSubview(pill)
        if isPrivate {
            pill.isPrivateTint = true
            pill.setPrivate(true)
        }
        pill.fitsNarrowRow = true
        pill.display(url: try #require(URL(string: "\(scheme)://\(host)/a/path?q=1")), notSecure: notSecure)
        pill.setMode(reader: reader, translated: false)
        pill.setReload(.reload)
        if glyphs {
            pill.setMessages(.shown, unread: .none)
            pill.setComments(true)
        }
        pill.setNeedsLayout()
        pill.layoutIfNeeded()
        return pill
    }

    /// The host the pill draws: its text after the lead (the private mark and word, a lead word or
    /// its symbol), and whether the label shows all of it.
    private func shownHost(_ pill: AddressPill) throws -> String {
        var text = try #require(pill.restingHostText).string
        for lead in ["Private  ", "Reader — ", "Not Secure — "] {
            if let range = text.range(of: lead) { text = String(text[range.upperBound...]) }
        }
        if let symbol = text.range(of: "\u{FFFC} ", options: .backwards) { text = String(text[symbol.upperBound...]) }
        return text
    }

    private static let widths = Array(stride(from: CGFloat(110), through: 430, by: 8))

    nonisolated private static let hosts: [(host: String, site: String)] = [
        ("developer.apple.com", "apple.com"),
        ("www.developer.apple.com", "apple.com"),
        ("en.m.wikipedia.org", "wikipedia.org"),
        ("news.bbc.co.uk", "bbc.co.uk"),
        ("a-very-long-subdomain.of-an-even-longer-host-name.example.com", "example.com"),
        // Attack hosts: a trusted name in the subdomain.
        ("apple.com.evil-site.co.uk", "evil-site.co.uk"),
        ("accounts.google.com.signin.attacker.net", "attacker.net"),
        ("www.paypal.com.secure-login.badsite.org", "badsite.org"),
        ("apple.com.alice.github.io", "alice.github.io"),
    ]

    @Test func theWholeHostWhileItFitsWithTheSubdomainDimmed() throws {
        let pill = try pill(width: 420, host: "developer.apple.com", glyphs: false)
        let text = try #require(pill.restingHostText)
        #expect(text.string == "developer.apple.com")
        #expect(text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor == Palette.textSecondary)
        var range = NSRange()
        #expect(text.attribute(.foregroundColor, at: text.length - 1, effectiveRange: &range) as? UIColor == Palette.textPrimary)
        #expect((text.string as NSString).substring(with: range) == "apple.com", "the site stands out, all of it")
    }

    @Test func theSiteAloneWhereTheHostHasNoRoom() throws {
        let pill = try pill(width: 215, host: "developer.apple.com", glyphs: false)
        #expect(try #require(pill.restingHostText).string == "apple.com")
        #expect(pill.restingHostFits && !pill.restingHostFades && pill.restingHostScale == 1)
    }

    /// The SE's pill: a site a little too long is drawn smaller, never under 90%; one still too
    /// long keeps its end and fades at its head. No ellipsis either way.
    @Test func aSiteTooLongIsDrawnSmallerThenFades() throws {
        let font = UIFont.preferredFont(forTextStyle: .body)
        func width(_ host: String) -> CGFloat { ceil((host as NSString).size(withAttributes: [.font: font]).width) }
        // The pill's width for `room` of host: 16 pt at the leading end; at the trailing one
        // Reload's room, or 16 pt on a pill too narrow for Reload (`pillReloadMinWidth`).
        func pillWidth(room: CGFloat) -> CGFloat {
            room + 32 < CGFloat(FixedChoices.pillReloadMinWidth) ? room + 32 : room + 16 + 50
        }
        // Between the site's width and 90% of it: smaller and whole.
        var sawSmaller = false
        for narrower in stride(from: CGFloat(0), through: 16, by: 2) {
            let small = try pill(width: pillWidth(room: width("wikipedia.org") - narrower), host: "en.wikipedia.org")
            #expect(try #require(small.restingHostText).string == "wikipedia.org")
            #expect(small.restingHostScale >= 0.9)
            if small.restingHostScale < 1, !small.restingHostFades { sawSmaller = true }
            if small.restingHostFades { #expect(small.restingHostScale == 0.9, "the fade only at the smallest size") }
        }
        #expect(sawSmaller)
        let faded = try pill(width: pillWidth(room: width("stackoverflow.com") * 0.7), host: "stackoverflow.com")
        #expect(try #require(faded.restingHostText).string == "stackoverflow.com", "the text is whole: no ellipsis")
        #expect(faded.restingHostFades && faded.restingHostScale == 0.9)
        #expect(faded.messagesButton?.alpha == 0 && faded.commentsButton?.alpha == 0)
        let whole = try pill(width: pillWidth(room: width("stackoverflow.com") + 2), host: "stackoverflow.com")
        #expect(!whole.restingHostFades && whole.restingHostScale == 1)
    }

    /// At every width and in every state the pill draws the whole host, the site alone, or (with
    /// no room even for that) the site cut at its head. Never part of a subdomain, so never a
    /// trusted name from one beside a cut ("…apple.com.evil-site.co.uk" cut to "apple.com…").
    @Test(arguments: [
        (false, false, false), (true, false, false), (false, true, false),
        (false, false, true), (true, false, true), (false, true, true),
    ])
    func neverPartOfASubdomain(reader: Bool, notSecure: Bool, isPrivate: Bool) throws {
        for (host, site) in Self.hosts {
            let whole = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
            var sawSiteAlone = false
            for width in Self.widths {
                let pill = try pill(width: width, host: host, reader: reader, notSecure: notSecure, isPrivate: isPrivate)
                let shown = try shownHost(pill)
                let note = "\(host) at \(width): \(try #require(pill.restingHostText).string)"
                // Never an ellipsis, never part of a subdomain: the whole host or the site.
                #expect(shown == whole || shown == site, "\(note)")
                if shown == site { sawSiteAlone = true }
                if shown == whole, whole != site {
                    #expect(!pill.restingHostFades && pill.restingHostScale == 1, "the whole host is chosen only where it fits. \(note)")
                }
                // A site is drawn smaller or faded only after the glyphs gave way.
                if pill.restingHostFades || pill.restingHostScale < 1 {
                    #expect(pill.messagesButton?.alpha == 0 && pill.commentsButton?.alpha == 0, "the glyphs yield first. \(note)")
                    #expect(pill.restingHostScale >= CGFloat(FixedChoices.pillHostMinimumScale), "\(note)")
                }
                // The lead (the private mark, a symbol) is whole whenever there is room for it.
                if width >= 150 { #expect(pill.restingHostFits, "\(note)") }
            }
            #expect(sawSiteAlone, "\(host): some width shows \(site) alone")
        }
    }

    /// The trusted name an attacker put in a subdomain is dimmed where it shows and gone where
    /// the room is short; the site is in the ink in both.
    @Test func anAttackHostReadsAsItsSite() throws {
        let host = "apple.com.evil-site.co.uk"
        let wide = try #require(try pill(width: 430, host: host, glyphs: false).restingHostText)
        #expect(wide.string == host)
        var dim = NSRange()
        #expect(wide.attribute(.foregroundColor, at: 0, effectiveRange: &dim) as? UIColor == Palette.textSecondary)
        #expect((wide.string as NSString).substring(with: dim) == "apple.com.")
        let tight = try pill(width: 240, host: host)
        #expect(try #require(tight.restingHostText).string == "evil-site.co.uk")
        #expect(tight.restingHostFits && !tight.restingHostFades)
    }

    /// A glyph gives way before a site's name is cut: Messages, then Site Comments.
    @Test func theGlyphsYieldBeforeTheSiteIsCut() throws {
        // Wide enough for the site and nothing else: whole, no glyphs.
        let font = UIFont.preferredFont(forTextStyle: .body)
        let site = ceil(("stackoverflow.com" as NSString).size(withAttributes: [.font: font]).width)
        let pill = try pill(width: site + 90, host: "stackoverflow.com")
        #expect(try shownHost(pill) == "stackoverflow.com")
        #expect(!pill.restingHostFades && pill.restingHostScale == 1, "the site is whole")
        #expect(pill.commentsButton?.alpha == 0, "Site Comments gave its room")
    }

    /// Reload (and Stop) give their room to the site on a pill narrower than
    /// `FixedChoices.pillReloadMinWidth`, by the pill's own width: hidden, out of VoiceOver's list
    /// and the host's room grown by their 50 pt. From that width up they are there as before. The
    /// collapse keeps the resting choice, whatever the compact pill's width.
    @Test func reloadYieldsOnANarrowPill() throws {
        let threshold = CGFloat(FixedChoices.pillReloadMinWidth)
        func button(_ pill: AddressPill) -> UIButton? {
            pill.allSubviews.compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == "pill.reload" || $0.accessibilityIdentifier == "pill.stop" }
        }
        for width in Self.widths {
            for face in [PillReloadFace.reload, .stop] {
                let pill = try pill(width: width, host: "stackoverflow.com", glyphs: false)
                pill.setReload(face)
                pill.layoutIfNeeded()
                let yields = width < threshold
                #expect(pill.reloadYields == yields, "\(width)")
                let reload = try #require(button(pill))
                #expect((reload.alpha == 0) == yields, "\(face) at \(width)")
                #expect(reload.isUserInteractionEnabled != yields, "\(face) at \(width)")
                let elements = pill.accessibilityElements as? [NSObject] ?? []
                #expect(elements.contains(reload) != yields, "VoiceOver lists it only where it shows, \(width)")
            }
        }
        // The SE's pill (about 163 pt): the site gets Reload's room and shows whole, no fade
        // ("…overflow.com" before).
        let se = try pill(width: 163, host: "stackoverflow.com", glyphs: false)
        #expect(se.reloadYields && se.restingHostFits && !se.restingHostFades)
        // The standard phone's (about 190 pt) keeps Reload.
        let standard = try pill(width: 190, host: "stackoverflow.com", glyphs: false)
        #expect(!standard.reloadYields)
        // Collapsing, the compact pill takes the row's width: the resting choice stays.
        let collapsing = try pill(width: 163, host: "stackoverflow.com", glyphs: false)
        collapsing.isCompact = true
        collapsing.setCollapse(1)
        collapsing.frame.size.width = 330
        collapsing.layoutIfNeeded()
        #expect(collapsing.reloadYields, "a collapse never brings Reload's room back")
        collapsing.isCompact = false
        collapsing.setCollapse(0)
        collapsing.layoutIfNeeded()
        #expect(!collapsing.reloadYields, "at rest on a wide pill, Reload is back")
    }

    /// Hosts with no known site keep the older rule: whole, cut at the head by the label.
    @Test(arguments: ["192.168.1.159", "localhost", "printer.lan", "longwalk.example", "alice.github.io"])
    func hostsWithoutASubdomainAreUnchanged(host: String) throws {
        for width in [CGFloat(150), 260, 420] {
            let pill = try pill(width: width, host: host, scheme: "http")
            #expect(try #require(pill.restingHostText).string == host)
        }
    }

    /// The private pill keeps the word Private only while the site's whole name fits beside it.
    @Test func privateGivesWayBeforeTheSiteIsCut() throws {
        var dropped = false
        for width in Self.widths {
            let pill = try pill(width: width, host: "developer.apple.com", isPrivate: true)
            let text = try #require(pill.restingHostText).string
            guard !text.contains("Private") else {
                #expect(text.hasSuffix("apple.com") && !pill.restingHostFades && pill.restingHostScale == 1, "\(width): \(text)")
                continue
            }
            dropped = true
            // Narrower than the site itself, its head is cut: never a subdomain in its place.
            #expect(!text.contains("developer"), "\(width): \(text)")
        }
        #expect(dropped)
    }

    /// The host sliding in on a bar swipe is the form it will rest in.
    @Test func theIncomingHostTakesTheRestingForm() throws {
        let pill = try pill(width: 215, host: "example.com", glyphs: false)
        pill.beginHostSlide(to: URL(string: "https://developer.apple.com/design"))
        #expect(pill.incomingHost?.attributedText?.string == "apple.com")
        pill.endHostSlide()
        let wide = try self.pill(width: 420, host: "example.com", glyphs: false)
        wide.beginHostSlide(to: URL(string: "https://developer.apple.com/design"))
        #expect(wide.incomingHost?.attributedText?.string == "developer.apple.com")
    }
}
private extension UIView {
    var allSubviews: [UIView] { subviews + subviews.flatMap(\.allSubviews) }
}
#endif
