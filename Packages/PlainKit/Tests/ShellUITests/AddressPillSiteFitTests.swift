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
        // The pill's width for `room` of host: 16 pt at each end. A site with no room to be whole
        // has had Reload and the glyphs give theirs first.
        func pillWidth(room: CGFloat) -> CGFloat { room + 32 }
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
                    #expect(pill.reloadYields, "Reload yields first. \(note)")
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
        #expect(pill.reloadYields, "Reload gave its room first")
        #expect(pill.messagesButton?.alpha == 0, "then Messages")
        #expect(pill.commentsButton?.alpha == 1, "Site Comments keeps the one place left")
        let tighter = try self.pill(width: site + 40, host: "stackoverflow.com")
        #expect(!tighter.restingHostFades && tighter.restingHostScale == 1, "the site is whole")
        #expect(tighter.commentsButton?.alpha == 0, "Site Comments gave its room")
    }

    /// Reload (and Stop) give their room exactly when the site's name would not fit whole beside
    /// them, and come back when it fits: hidden, out of VoiceOver's list, the host's room grown by
    /// their 50 pt. Decided by the name and the pill's own width, so "x.com" keeps Reload on every
    /// phone's pill and "stackoverflow.com" has the whole room on the SE's and the 402 pt phones'.
    /// The collapse and the open field keep the resting choice; Stop and Reload share it.
    @Test func reloadYieldsWhenTheNameDoesNotFit() throws {
        let font = UIFont.preferredFont(forTextStyle: .body)
        func width(_ host: String) -> CGFloat { ceil((host as NSString).size(withAttributes: [.font: font]).width) }
        func button(_ pill: AddressPill) -> UIButton? {
            pill.allSubviews.compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == "pill.reload" || $0.accessibilityIdentifier == "pill.stop" }
        }
        for host in ["stackoverflow.com", "x.com", "nationaltrust.org.uk"] {
            for pillWidth in Self.widths {
                for face in [PillReloadFace.reload, .stop] {
                    let pill = try pill(width: pillWidth, host: host, glyphs: false)
                    pill.setReload(face)
                    pill.layoutIfNeeded()
                    // 16 pt at the leading end, Reload's 50 at the trailing one.
                    let yields = width(host) > pillWidth - 16 - 50
                    #expect(pill.reloadYields == yields, "\(host) at \(pillWidth)")
                    let reload = try #require(button(pill))
                    #expect((reload.alpha == 0) == yields, "\(face) \(host) at \(pillWidth)")
                    #expect(reload.isUserInteractionEnabled != yields, "\(face) \(host) at \(pillWidth)")
                    let elements = pill.accessibilityElements as? [NSObject] ?? []
                    #expect(elements.contains(reload) != yields, "VoiceOver lists it only where it shows, \(host) at \(pillWidth)")
                    if !yields { #expect(!pill.restingHostFades && pill.restingHostScale == 1, "beside Reload only whole") }
                }
            }
        }
        // The SE's pill (about 163 pt) and the 402 pt phones' (about 190 pt): the site gets
        // Reload's room and shows whole ("…overflow.com", "tackoverflow.com" before).
        for pillWidth in [CGFloat(163), 190] {
            let pill = try pill(width: pillWidth, host: "stackoverflow.com", glyphs: false)
            #expect(pill.reloadYields && pill.restingHostFits && !pill.restingHostFades, "\(pillWidth)")
            #expect(pill.restingHostScale == 1 || pillWidth < 190, "full size on the 402 pt phones, \(pillWidth)")
        }
        // A short name keeps Reload on a pill narrower than any phone's; the next page's long one takes its room,
        // and a short one gives it back.
        let short = try pill(width: 120, host: "x.com", glyphs: false)
        #expect(!short.reloadYields)
        short.display(url: URL(string: "https://stackoverflow.com/questions"))
        short.layoutIfNeeded()
        #expect(short.reloadYields)
        short.display(url: URL(string: "https://x.com/home"))
        short.layoutIfNeeded()
        #expect(!short.reloadYields)
        // Stable: more layout passes and Stop's turn never change it.
        let steady = try pill(width: 190, host: "stackoverflow.com", glyphs: false)
        for face in [PillReloadFace.stop, .reload, .stop, .reload] {
            steady.setReload(face)
            steady.setNeedsLayout()
            steady.layoutIfNeeded()
            #expect(steady.reloadYields)
        }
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
