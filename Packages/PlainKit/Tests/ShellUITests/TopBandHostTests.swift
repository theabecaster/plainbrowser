#if os(iOS)
import BrowserCore
@testable import ShellUI
import Testing
import UIKit

/// The address through the top bar's collapse (owner, 2026-12-26: "the URL text can sometimes
/// overflow behind and then in front of the address field"). The pill rests on the site alone
/// where the whole host has no room (the Duo upright: "apple.com"), and the band's small capsule
/// under it drew the whole host, wider than the capsule. One text now, at one place, inside the
/// capsule on every step, out and back.
@MainActor
@Suite(.serialized)
struct TopBandHostTests {
    struct Page: CustomTestStringConvertible {
        let url: String
        var notSecure = false, isPrivate = false, reader = false
        var testDescription: String { "\(url)\(notSecure ? " not secure" : "")\(isPrivate ? " private" : "")\(reader ? " reader" : "")" }
    }

    nonisolated static let pages: [Page] = [
        Page(url: "https://appstoreconnect.apple.com/apps"),
        Page(url: "https://appstoreconnect.apple.com/apps", isPrivate: true),
        Page(url: "https://appstoreconnect.apple.com/apps", reader: true),
        Page(url: "http://appstoreconnect.apple.com/apps", notSecure: true, isPrivate: true),
        Page(url: "https://apple.com"),
        Page(url: "http://localhost:8080/a", notSecure: true),
        Page(url: "https://a-very-long-site-name-that-never-fits-the-capsule.com/a"),
        Page(url: "https://a-very-long-site-name-that-never-fits-the-capsule.com/a", isPrivate: true),
        Page(url: "http://192.168.100.200/a", notSecure: true),
    ]

    @Test(arguments: [TopBarPairsTests.portrait, TopBarPairsTests.landscape], pages)
    func oneTextInsideTheCapsuleOnEveryStep(_ size: CGSize, _ page: Page) throws {
        let (browser, window) = try TopBarPairsTests.host(size, corner: TopBarPairsTests.corner(size))
        defer { TopBarPairsTests.tearDown(browser, in: window) }
        show(page, in: browser)
        let steps = (0...100).map { CGFloat($0) / 100 }
        // Down, all the way back, and a turn midway.
        for p in steps + steps.reversed() + steps.prefix(56) + steps.prefix(56).reversed() { try check(browser, at: p, page) }
    }

    /// The way back up after a page changed under the small capsule says the new page only.
    @Test func goingBackUpShowsNoOldText() throws {
        let size = TopBarPairsTests.portrait
        let (browser, window) = try TopBarPairsTests.host(size, corner: TopBarPairsTests.corner(size))
        defer { TopBarPairsTests.tearDown(browser, in: window) }
        for (old, new) in zip(Self.pages, Self.pages.dropFirst()) {
            show(old, in: browser)
            try check(browser, at: 1, old)
            show(new, in: browser)
            for step in (0...50).reversed() { try check(browser, at: CGFloat(step) / 50, new) }
        }
    }

    /// The small capsule is tapped and read as before: the band's whole glass, the whole host.
    @Test func theBandReadsAndTakesTapsAsBefore() throws {
        let size = TopBarPairsTests.portrait
        let (browser, window) = try TopBarPairsTests.host(size, corner: TopBarPairsTests.corner(size))
        defer { TopBarPairsTests.tearDown(browser, in: window) }
        let band = browser.duo.top.band
        for (page, value) in [
            (Self.pages[0], "appstoreconnect.apple.com"), (Self.pages[1], "Private  appstoreconnect.apple.com"),
            (Self.pages[2], "Reader — appstoreconnect.apple.com"), (Self.pages[3], "Private  Not Secure — appstoreconnect.apple.com"),
        ] {
            show(page, in: browser)
            try check(browser, at: 1, page)
            #expect(band.accessibilityValue == value)
            #expect(band.isAccessibilityElement && band.isCollapsed)
        }
        for x in [CGFloat(2), size.width / 2, size.width - 2] {
            // The band's glass takes the touch, and the band's own recognizer gets it from there.
            let hit = band.hitTest(CGPoint(x: x, y: band.glass.frame.maxY - 2), with: nil)
            #expect(hit?.isDescendant(of: band) == true, "\(x): \(String(describing: hit))")
            #expect(!band.point(inside: CGPoint(x: x, y: band.glass.frame.maxY + 2), with: nil))
        }
    }

    /// A private page that is not secure keeps the warning's symbol on a top bar's narrowest pill.
    @Test(arguments: [CGFloat(110), 130, 150, 217]) func aTopBarsPrivatePillKeepsTheWarning(_ width: CGFloat) throws {
        let pill = AddressPill(frame: CGRect(x: 0, y: 0, width: width, height: 44))
        pill.fitsNarrowRow = true
        pill.keepsWarning = true
        pill.isPrivateTint = true
        pill.setPrivate(true)
        for host in ["appstoreconnect.apple.com", "stackoverflow.com", "192.168.100.200"] {
            pill.display(url: URL(string: "http://\(host)/"), notSecure: true)
            pill.setNeedsLayout()
            pill.layoutIfNeeded()
            #expect(warns(pill.restingHostText, isPrivate: true), "\(host) at \(width)")
        }
    }

    /// The host changes, and the text size too, while the bar is part way or collapsed.
    @Test func aNewHostMidwayStaysInside() throws {
        let size = TopBarPairsTests.portrait
        let (browser, window) = try TopBarPairsTests.host(size, corner: TopBarPairsTests.corner(size))
        defer { TopBarPairsTests.tearDown(browser, in: window) }
        for p in [CGFloat(0.3), 0.45, 0.7, 1] {
            show(Self.pages[4], in: browser)
            try check(browser, at: p, Self.pages[4])
            for page in Self.pages {
                show(page, in: browser)
                // As the finger holds the bar there: no step of the collapse has run since.
                try check(browser, at: p, page, applying: false)
                try check(browser, at: p, page)
            }
            let last = try #require(Self.pages.last)
            window.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            window.updateTraitsIfNeeded()
            browser.view.layoutIfNeeded()
            try check(browser, at: p, last)
            window.traitOverrides.preferredContentSizeCategory = .large
            window.updateTraitsIfNeeded()
            browser.view.layoutIfNeeded()
            try check(browser, at: p, last)
        }
    }

    private func show(_ page: Page, in browser: BrowserViewController) {
        browser.pill.isPrivateTint = page.isPrivate
        browser.pill.setPrivate(page.isPrivate)
        browser.duo.top.band.setPrivate(page.isPrivate)
        browser.pill.setReload(.reload)
        browser.pill.display(url: URL(string: page.url), notSecure: page.notSecure)
        browser.pill.setMode(reader: page.reader, translated: false)
        // What the next frame does, nothing more: no layout is asked for here.
        browser.view.layoutIfNeeded()
    }

    /// The text says Not Secure, in words or as its symbol (beside a private page's own mark).
    private func warns(_ text: NSAttributedString?, isPrivate: Bool) -> Bool {
        guard let text else { return false }
        return text.string.contains("Not Secure") || text.string.filter { $0 == "\u{FFFC}" }.count >= (isPrivate ? 2 : 1)
    }

    private func check(_ browser: BrowserViewController, at p: CGFloat, _ page: Page, applying: Bool = true) throws {
        let note = "\(page)"
        let geometry = try #require(browser.duo.topGeometry)
        if applying { browser.applyTopBarCollapse(p, geometry: geometry) }
        browser.duo.top.band.layoutIfNeeded()
        let band = browser.duo.top.band, pill = browser.pill
        let pillText = pill.hostLabelView, bandText = band.hostLabel
        func frame(_ view: UIView) -> CGRect { view.convert(view.bounds, to: browser.view) }
        // The page on screen, in the pill and the band alike, whichever shows; its warning too.
        let said = try #require(bandText.attributedText)
        #expect(said.string == pillText.attributedText?.string, "one text, \(note) at \(p)")
        let host = try #require(URL(string: page.url)?.host())
        #expect(host.hasSuffix(said.string.split(separator: " ").last.map(String.init) ?? "-"), "\(said.string), \(note) at \(p)")
        if page.notSecure { #expect(warns(said, isPrivate: page.isPrivate), "\(said.string), \(note) at \(p)") }
        let pillShows = pill.alpha > 0.01, bandShows = bandText.alpha > 0.01
        #expect(pillShows || bandShows, "the address never goes, \(note) at \(p)")
        // The least shape drawn around the text: the pill's glass, the band's capsule, or both.
        var shapes: [CGRect] = []
        if pillShows { shapes.append(frame(pill)) }
        if band.hostCapsule.alpha > 0.01 { shapes.append(frame(band.hostCapsule)) }
        for (name, label, shown) in [("pill", pillText, pillShows), ("band", bandText, bandShows)] where shown {
            for shape in shapes {
                let text = frame(label)
                #expect(text.minX >= shape.minX - 0.5 && text.maxX <= shape.maxX + 0.5, "\(name)'s text \(text) in \(shape), \(note) at \(p)")
            }
        }
        if pillShows, bandShows {
            let a = frame(pillText), b = frame(bandText)
            #expect(abs(a.midX - b.midX) <= 0.5 && abs(a.midY - b.midY) <= 0.5 && abs(a.width - b.width) <= 0.5, "\(a) on \(b), \(note) at \(p)")
        }
    }
}
#endif
