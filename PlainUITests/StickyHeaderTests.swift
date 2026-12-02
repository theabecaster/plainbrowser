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
        continueAfterFailure = false
        server = try TestServer()
        try server.start()
        addTeardownBlock { [server] in server?.stop() }
        let app = XCUIApplication.isolated()
        let pages = ["/a", page].map { "http://" + server.address($0) }.joined(separator: ",")
        app.launchArguments += ["-PlainIntroSeen", "YES", "-PlainTabLayout", layout, "-PlainOpen", pages]
        if let corner = ProcessInfo.processInfo.environment["PLAIN_STATUS_CORNER"] {
            app.launchArguments += ["-PlainStatusCorner", corner]
        }
        if ProcessInfo.processInfo.environment["PLAIN_MATRIX_ORIENTATION"] == "landscape" {
            XCUIDevice.shared.orientation = .landscapeLeft
        }
        app.launch()
        XCTAssertTrue(app.webViews.staticTexts[title].waitForExistence(timeout: 20), "the page did not load")
        try XCTSkipUnless(app.buttons["topBand"].waitForExistence(timeout: 5), "no top bar here")
        pause(1.5)
        return app
    }

    /// The bar's visible bottom: the band's glass as drawn (`TopBand.accessibilityFrame`).
    private func barBottom(_ app: XCUIApplication) -> CGFloat {
        app.buttons["topBand"].frame.maxY
    }

    private func headerTop(_ app: XCUIApplication) -> CGFloat {
        app.webViews.images["headerBox"].firstMatch.frame.minY
    }

    /// The header's top is the bar's visible bottom (±1 pt).
    private func assertHeaderUnderBar(_ app: XCUIApplication, _ state: String, file: StaticString = #filePath, line: UInt = #line) {
        let bar = barBottom(app), header = headerTop(app)
        print("sticky-header: \(state): bar \(bar), header \(header)")
        XCTAssertEqual(header, bar, accuracy: 1, "\(state): the header sits just under the bar", file: file, line: line)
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
        let result = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: state, object: nil)], timeout: 4)
        XCTAssertEqual(result, .completed, message, file: file, line: line)
    }

    /// Reading, a move up mid-page, the band's tap: the header follows the bar each time.
    private func followTheBar(_ app: XCUIApplication, hidesOnScroll: Bool = false) {
        drag(app, from: 0.75, to: 0.35)
        drag(app, from: 0.75, to: 0.35)
        pause(1.5)
        waitForBar(app, collapsed: true, "reading")
        if !hidesOnScroll { assertHeaderUnderBar(app, "reading") }
        // A short move up: the bar comes back in its spring, the strip stays tucked.
        let pill = app.buttons["addressPill"].firstMatch
        let page = app.webViews.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        for move in [30.0, 45, 60, 90] {
            page.press(forDuration: 0.05, thenDragTo: page.withOffset(CGVector(dx: 0, dy: move)), withVelocity: .slow, thenHoldForDuration: 0)
            pause(1.2)
            if pill.frame.height > 42 { break }
        }
        waitForBar(app, collapsed: false, "a move up brings the bar back")
        pause(0.8)
        assertHeaderUnderBar(app, "bar back mid-page")
        drag(app, from: 0.75, to: 0.4)
        pause(1.5)
        waitForBar(app, collapsed: true, "reading again")
        app.buttons["topBand"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).tap()
        pause(1.5)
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

    private func pause(_ seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }
}
