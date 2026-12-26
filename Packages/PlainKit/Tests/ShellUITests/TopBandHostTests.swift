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
        for p in steps + steps.reversed() + steps.prefix(56) + steps.prefix(56).reversed() { try check(browser, at: p, "\(page)") }
    }

    /// The host changes, and the text size too, while the bar is part way or collapsed.
    @Test func aNewHostMidwayStaysInside() throws {
        let size = TopBarPairsTests.portrait
        let (browser, window) = try TopBarPairsTests.host(size, corner: TopBarPairsTests.corner(size))
        defer { TopBarPairsTests.tearDown(browser, in: window) }
        for p in [CGFloat(0.3), 0.45, 0.7, 1] {
            for page in Self.pages {
                show(page, in: browser)
                try check(browser, at: p, "\(page)")
            }
            window.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            window.updateTraitsIfNeeded()
            browser.view.layoutIfNeeded()
            try check(browser, at: p, "largest text")
            window.traitOverrides.preferredContentSizeCategory = .large
            window.updateTraitsIfNeeded()
            browser.view.layoutIfNeeded()
            try check(browser, at: p, "text back")
        }
    }

    private func show(_ page: Page, in browser: BrowserViewController) {
        browser.pill.isPrivateTint = page.isPrivate
        browser.pill.setPrivate(page.isPrivate)
        browser.duo.top.band.setPrivate(page.isPrivate)
        browser.pill.setReload(.reload)
        browser.pill.display(url: URL(string: page.url), notSecure: page.notSecure)
        browser.pill.setMode(reader: page.reader, translated: false)
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        browser.pill.layoutIfNeeded()
    }

    private func check(_ browser: BrowserViewController, at p: CGFloat, _ note: String) throws {
        let geometry = try #require(browser.duo.topGeometry)
        browser.applyTopBarCollapse(p, geometry: geometry)
        browser.duo.top.band.layoutIfNeeded()
        let band = browser.duo.top.band, pill = browser.pill
        let pillText = pill.hostLabelView, bandText = band.hostLabel
        func frame(_ view: UIView) -> CGRect { view.convert(view.bounds, to: browser.view) }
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
            #expect(pillText.attributedText?.string == bandText.attributedText?.string, "one text, \(note) at \(p)")
            let a = frame(pillText), b = frame(bandText)
            #expect(abs(a.midX - b.midX) <= 0.5 && abs(a.midY - b.midY) <= 0.5 && abs(a.width - b.width) <= 0.5, "\(a) on \(b), \(note) at \(p)")
        }
    }
}
#endif
