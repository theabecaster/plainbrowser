import XCTest

/// A site's own fixed or sticky header sits just under Plain's top bar as drawn, never under it:
/// at the page's top, while reading (the bar collapsed), with the bar back mid-page (the strip
/// tucked) and with the whole bar asked back (owner, 2026-12-02: "the scrolling sometimes does
/// leave the page's top bar under our address bar"). The page's obscured top follows the band's
/// visible bottom (`TopChromeGeometry.pageObscuredTop`). Skips without a top bar (phones, the
/// Duo's outer screen), where the page's top is the status bar's in every state.
@MainActor
final class StickyHeaderTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ page: String, title: String, layout: String = "above") throws -> XCUIApplication {
        try skipUnlessAWideWindowIsPossible()
        continueAfterFailure = false
        server = try startTestServer()
        let app = XCUIApplication.isolated()
        let pages = ["/a", page].map { "http://" + server.address($0) }.joined(separator: ",")
        app.launchArguments += ["-PlainIntroSeen", "YES", "-PlainTabLayout", layout, "-PlainOpen", pages]
        app.launchArguments += ["-PlainObscuredProbe"]
        if let corner = ProcessInfo.processInfo.environment["PLAIN_STATUS_CORNER"] {
            app.launchArguments += ["-PlainStatusCorner", corner]
        }
        if ProcessInfo.processInfo.environment["PLAIN_MATRIX_ORIENTATION"] == "landscape" {
            XCUIDevice.shared.orientation = .landscapeLeft
        }
        app.launch()
        XCTAssertTrue(app.webViews.staticTexts[title].waitFor(timeout: 20), "the page did not load")
        try XCTSkipUnless(app.buttons["topBand"].waitFor(timeout: 5), "no top bar here")
        app.buttons["topBand"].waitForStableFrame()
        return app
    }

    /// The bar's visible bottom: the band's glass as drawn (`TopBand.accessibilityFrame`).
    private func barBottom(_ app: XCUIApplication) -> CGFloat {
        app.buttons["topBand"].frame.maxY
    }

    private func headerTop(_ app: XCUIApplication) -> CGFloat {
        app.webViews.images["headerBox"].firstMatch.frame.minY
    }

    /// The header's top is the bar's visible bottom (±1 pt). One known exception is reported, not
    /// failed: Plain's obscured top and the web view's are both the bar's bottom, and only the
    /// page's fixed layer is drawn from an earlier frame of the follow, below the bar by at most
    /// `webKitFixedLayerLag` (WebKit, docs/feedback.md; docs/research/webkit-fixed-layer-lag.md).
    /// Anything else (Plain's or the web view's value off, a larger gap, a header above the bar)
    /// fails as before.
    private func assertHeaderUnderBar(_ app: XCUIApplication, _ state: String, file: StaticString = #filePath, line: UInt = #line) {
        let bar = barBottom(app), header = headerTop(app)
        let readout = obscuredReadout(app)
        print("sticky-header: \(state): bar \(bar), header \(header), Plain \(readout?.plain ?? -1), web view \(readout?.webView ?? -1)")
        if abs(header - bar) > 1, let readout, abs(readout.plain - bar) < 0.01, abs(readout.webView - bar) < 0.01,
           header > bar, header - bar <= Self.webKitFixedLayerLag {
            let note = "Known WebKit issue, the fixed layer one step behind the obscured top: \(state): bar \(bar), "
                + "header \(header), Plain \(readout.plain), web view \(readout.webView)"
            XCTContext.runActivity(named: note) { _ in }
            print("sticky-header: " + note)
            return
        }
        XCTAssertEqual(header, bar, accuracy: 1, "\(state): the header sits just under the bar", file: file, line: line)
    }

    /// One frame of the band's follow at the end of a collapse: the lag seen was 1.047 to 1.054 pt
    /// (7 of 21 runs on a loaded test Mac, none on an idle one, 2026-12-16).
    private static let webKitFixedLayerLag: CGFloat = 1.5

    /// The obscured top Plain last set and the web view's own (`-PlainObscuredProbe`, Debug).
    private func obscuredReadout(_ app: XCUIApplication) -> (plain: CGFloat, webView: CGFloat)? {
        let words = app.descendants(matching: .any)["obscured.probe"].firstMatch.label.split(separator: " ")
        guard words.count == 4, let plain = Double(words[1]), let webView = Double(words[3]) else { return nil }
        return (CGFloat(plain), CGFloat(webView))
    }

    private func drag(_ app: XCUIApplication, from: CGFloat, to: CGFloat, hold: TimeInterval = 0.3) {
        let page = app.webViews.firstMatch
        page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: from))
            .press(forDuration: 0.05, thenDragTo: page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: to)),
                   withVelocity: .slow, thenHoldForDuration: hold)
    }

    private func waitForBar(_ app: XCUIApplication, collapsed: Bool, _ message: String,
                            file: StaticString = #filePath, line: UInt = #line) {
        let pill = app.buttons["addressPill"].firstMatch
        let state = NSPredicate { _, _ in
            guard pill.exists else { return collapsed }
            return collapsed ? pill.frame.height < 40 : pill.frame.height > 42
        }
        let result = fastWait(for: [XCTNSPredicateExpectation(predicate: state, object: nil)], timeout: 4)
        XCTAssertEqual(result, .completed, message, file: file, line: line)
        // At rest: the checks after this read frames.
        pill.waitForStableFrame()
    }

    /// Reading, a move up mid-page, the band's tap: the header follows the bar each time.
    private func followTheBar(_ app: XCUIApplication, hidesOnScroll: Bool = false) {
        drag(app, from: 0.75, to: 0.35)
        drag(app, from: 0.75, to: 0.35)
        waitForBar(app, collapsed: true, "reading")
        if !hidesOnScroll { assertHeaderUnderBar(app, "reading") }
        // A move up: the bar comes back, the strip with it, and the header follows the band.
        let pill = app.buttons["addressPill"].firstMatch
        let page = app.webViews.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        for move in [30.0, 45, 60, 90] {
            page.press(forDuration: 0.05, thenDragTo: page.withOffset(CGVector(dx: 0, dy: move)), withVelocity: .slow, thenHoldForDuration: 0)
            if waitUntil(timeout: 1.2, { pill.frame.height > 42 }) { break }
        }
        waitForBar(app, collapsed: false, "a move up brings the bar back")
        pill.waitForStableFrame()
        assertHeaderUnderBar(app, "bar back mid-page")
        drag(app, from: 0.75, to: 0.4)
        waitForBar(app, collapsed: true, "reading again")
        app.buttons["topBand"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).tap()
        waitForBar(app, collapsed: false, "the band's tap brings the whole bar back")
        // The app bar stays away: the page did not scroll up.
        if !hidesOnScroll { assertHeaderUnderBar(app, "whole bar back mid-page") }
    }

    func testFixedHeaderFollowsTheBar() throws {
        let app = try launch("/fixed-header", title: "Fixed Header Page")
        assertHeaderUnderBar(app, "page top")
        followTheBar(app)
    }

    func testStickyHeaderFollowsTheBar() throws {
        let app = try launch("/sticky-header", title: "Sticky Header Page")
        followTheBar(app)
    }

    /// The common app bar: away while scrolling down, back with the bar on the way up.
    func testAppBarFollowsTheBar() throws {
        let app = try launch("/app-bar", title: "App Bar Page")
        assertHeaderUnderBar(app, "page top")
        followTheBar(app, hidesOnScroll: true)
    }

    /// Tab Layout Left: the bar's row and band without a strip.
    func testFixedHeaderFollowsTheBarBesideTheSidebar() throws {
        let app = try launch("/fixed-header", title: "Fixed Header Page", layout: "left")
        assertHeaderUnderBar(app, "page top")
        followTheBar(app)
    }

}
