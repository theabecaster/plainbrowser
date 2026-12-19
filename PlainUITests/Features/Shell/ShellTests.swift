import XCTest

/// The shell's interactions against local pages (TestServer): type and go, suggestion tap,
/// back and forward, pull to refresh, and the toolbar collapsing on scroll.
@MainActor
final class ShellTests: XCTestCase {
    private var server: TestServer!

    private func launch() throws -> XCUIApplication {
        continueAfterFailure = false
        server = try startTestServer()
        let app = XCUIApplication.isolated()
        // A fresh, empty database: no history from earlier runs.
        app.launchArguments += ["-PlainInMemoryStore"]
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
        return app
    }


    /// A long tracking address never pushes the pill past the screen, resting or editing.
    func testLongAddressStaysInsideTheScreen() throws {
        let app = try launch()
        let screen = app.windows.firstMatch.frame
        app.submit(server.address("/a?cjdata=MXxOfDB8WXww&cjevent=9dfc9ae0e9b011f1811706670a82b836&utm_source=CJ&utm_medium=101597760&utm_campaign=4500501&utm_term=17187241"))
        app.waitForPage("Page A")
        let pill = app.buttons["addressPill"]
        XCTAssertTrue(pill.waitFor(timeout: 2))
        XCTAssertGreaterThanOrEqual(pill.frame.minX, screen.minX)
        XCTAssertLessThanOrEqual(pill.frame.maxX, screen.maxX)

        pill.tap()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 2))
        XCTAssertGreaterThanOrEqual(field.frame.minX, screen.minX)
        XCTAssertLessThanOrEqual(field.frame.maxX, screen.maxX)
    }

    func testTypeAndGo() throws {
        let app = try launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")

        let pill = app.buttons["addressPill"]
        XCTAssertTrue(pill.waitFor(timeout: 2))
        XCTAssertEqual(pill.addressShown, "http://" + server.address("/a"))
        XCTAssertFalse(app.textFields["searchField"].exists, "the field should rest as the pill after submit")
    }

    func testSuggestionTap() throws {
        let app = try launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        app.submit(server.address("/b"))
        app.waitForPage("Page B")
        // History is written in batches (FixedChoices.historyFlushInterval, 2 s).
        pause(2.5)

        app.buttons["addressPill"].tap()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 2))
        field.typeText("Plain Test")
        let row = app.buttons["Plain Test A"]
        XCTAssertTrue(row.waitFor(timeout: 5), "history suggestion for page A did not show")
        row.tap()
        app.waitForPage("Page A")
        XCTAssertEqual(app.buttons["addressPill"].addressShown, "http://" + server.address("/a"))
    }

    func testBackAndForward() throws {
        let app = try launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        app.webViews.links["Go to B"].tap()
        app.waitForPage("Page B")

        let back = app.buttons["back"]
        XCTAssertTrue(back.waitFor(timeout: 2))
        back.tap()
        app.waitForPage("Page A")
        XCTAssertEqual(app.buttons["addressPill"].addressShown, "http://" + server.address("/a"))

        let forward = app.buttons["forward"]
        XCTAssertTrue(forward.isEnabled)
        forward.tap()
        app.waitForPage("Page B")

        // The edge swipe (allowsBackForwardNavigationGestures) starts and tracks under XCUITest,
        // but a synthesized release never commits it, so it is checked by hand on the device.
    }

    func testPullToRefresh() throws {
        let app = try launch()
        app.submit(server.address("/count"))
        app.waitForPage("Load 1")

        let webView = app.webViews.firstMatch
        let start = webView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        let end = webView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
        start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)
        app.waitForPage("Load 2")
    }

    /// Waits for `condition`, polling the app.
    private func waitUntil(
        _ what: String, timeout: TimeInterval = 4, file: StaticString = #filePath, line: UInt = #line,
        _ condition: @escaping () -> Bool
    ) {
        let predicate = NSPredicate { _, _ in condition() }
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: nil)
        expectation.expectationDescription = what
        let result = fastWait(for: [expectation], timeout: timeout)
        XCTAssertEqual(result, .completed, "timed out waiting for: \(what)", file: file, line: line)
    }

    /// A drag on the page that stops before the finger lifts, so the page does not coast:
    /// `from` and `to` are heights in the web view (0 top, 1 bottom).
    private func drag(_ app: XCUIApplication, from: CGFloat, to: CGFloat) {
        let webView = app.webViews.firstMatch
        let start = webView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: from))
        let end = webView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: to))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)
    }

    /// The pill is gone: the bar is hidden (it sinks away and leaves the accessibility tree).
    private func isHidden(_ pill: XCUIElement) -> Bool {
        !pill.exists || !pill.isHittable
    }

    /// These tests are the bottom bar's: one that hides while reading, with the page's last line
    /// and a fixed footer above it and its home-indicator edge to tap. Where the bar is at the top
    /// (a top band: the iPad, the Duo's inner screen), read from the app on screen and never from
    /// the device, they skip: the top bar's own are testTopBarCollapsesWhileReadingAndComesBackWhole, StickyHeaderTests and TopBarOrderTests.
    private func skipWhereTheBarIsAtTheTop(_ app: XCUIApplication) throws {
        try XCTSkipIf(app.buttons["topBand"].exists, "the bar is at the top here: no bottom bar to hide, clear or tap")
    }

    func testToolbarCollapsesOnScrollAndComesBackAtTheTop() throws {
        let app = try launch()
        app.submit(server.address("/long"))
        app.waitForPage("Long Read")
        let pill = app.buttons["addressPill"]
        let expanded = pill.frame.height

        // A short drag: the bar becomes the pill, and stays there.
        drag(app, from: 0.6, to: 0.5)
        waitUntil("bar collapsed") { pill.exists && pill.frame.height < expanded - 4 }

        // A tap on the collapsed pill brings the bar back instead of editing.
        pill.tap()
        waitUntil("bar back") { abs(pill.frame.height - expanded) < 1 }
        XCTAssertFalse(app.textFields["searchField"].exists)
    }

    /// Reading on: past the pill the bar hides, and a move up brings the whole bar back.
    func testBarHidesWhileReadingAndComesBackOnScrollUp() throws {
        let app = try launch()
        app.submit(server.address("/long"))
        app.waitForPage("Long Read")
        try skipWhereTheBarIsAtTheTop(app)
        let pill = app.buttons["addressPill"]
        let expanded = pill.frame.height

        app.webViews.firstMatch.swipeUp(velocity: .slow)
        waitUntil("bar hidden") { self.isHidden(pill) }

        // A small nudge up (rereading a line) leaves it hidden.
        drag(app, from: 0.5, to: 0.51)
        XCTAssertTrue(isHidden(pill))

        drag(app, from: 0.4, to: 0.5)
        waitUntil("bar back whole") { pill.exists && abs(pill.frame.height - expanded) < 1 }
    }

    /// The top bar's own version (the Duo's inner screen, the iPad): reading on, it collapses (the
    /// pill and the band shrink; it never hides), a move up brings the pill back whole. No nudge
    /// rule here: between expanded and collapsed the bar follows the finger 1:1 (`ChromeRest`), so
    /// a nudge regrows it by its own length (the iPad's 10 pt collapse came back whole on a 10 pt
    /// nudge); the 24 pt reveal is the hidden bar's (`chromeRevealDistance`), which a top bar never
    /// is. Mid-page the strip comes back with it once the move up passes 8 pt (owner, 2026-12-18).
    /// The bottom bar's hide test passed on the Duo's inner screen only
    /// because XCUITest calls the collapsed pill not hittable (2026-12-16: pill 44 to 33.6 pt,
    /// band 74 to 45 pt, still on screen).
    func testTopBarCollapsesWhileReadingAndComesBackWhole() throws {
        let app = try launch()
        app.submit(server.address("/long"))
        app.waitForPage("Long Read")
        let band = app.buttons["topBand"]
        try XCTSkipUnless(band.exists, "no top bar here: the bottom bar's tests cover it")
        let pill = app.buttons["addressPill"]
        pill.waitForStableFrame()
        let expanded = pill.frame.height
        let bandHeight = band.frame.height

        app.webViews.firstMatch.swipeUp(velocity: .slow)
        waitUntil("bar collapsed") { pill.exists && pill.frame.height < expanded - 4 && band.frame.height < bandHeight - 4 }
        pill.waitForStableFrame()
        XCTAssertTrue(band.exists && band.frame.height > 0, "collapsed, never hidden: the band stays")

        let collapsedBand = band.frame.height

        drag(app, from: 0.4, to: 0.5)
        waitUntil("bar back whole") { abs(pill.frame.height - expanded) < 1 && band.frame.height > collapsedBand + 4 }
    }

    /// A tap on the bottom edge (the home-indicator zone) brings a hidden bar back.
    func testTapOnTheBottomEdgeBringsAHiddenBarBack() throws {
        let app = try launch()
        app.submit(server.address("/long"))
        app.waitForPage("Long Read")
        try skipWhereTheBarIsAtTheTop(app)
        let pill = app.buttons["addressPill"]
        let expanded = pill.frame.height

        app.webViews.firstMatch.swipeUp(velocity: .slow)
        waitUntil("bar hidden") { self.isHidden(pill) }

        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.995)).tap()
        waitUntil("bar back whole") { pill.exists && abs(pill.frame.height - expanded) < 1 }
        XCTAssertFalse(app.textFields["searchField"].exists)
    }

    /// Reaching the end of the page brings the bar back, and the page's last line clears it.
    func testPageEndBringsTheBarBack() throws {
        let app = try launch()
        app.submit(server.address("/long"))
        app.waitForPage("Long Read")
        try skipWhereTheBarIsAtTheTop(app)
        let pill = app.buttons["addressPill"]
        let expanded = pill.frame.height
        let webView = app.webViews.firstMatch

        webView.swipeUp(velocity: .slow)
        waitUntil("bar hidden") { self.isHidden(pill) }
        let last = webView.staticTexts.containing(NSPredicate(format: "label BEGINSWITH 'Paragraph 80.'")).firstMatch
        for _ in 0..<12 where !(last.exists && last.isHittable) {
            webView.swipeUp(velocity: .fast)
        }
        waitUntil("bar back at the end", timeout: 6) { pill.exists && abs(pill.frame.height - expanded) < 1 }
        waitUntil("last line above the bar") { last.exists && last.frame.maxY <= pill.frame.minY + 1 }
    }

    /// The page's bottom inset follows the bar's resting state: a fixed footer sits above the
    /// expanded bar, moves down with the pill, further down to the home indicator when the bar
    /// hides, and comes back up with the bar.
    func testFixedFooterClearsTheRestingBar() throws {
        let app = try launch()
        app.submit(server.address("/footer"))
        app.waitForPage("Footer Page")
        try skipWhereTheBarIsAtTheTop(app)
        let pill = app.buttons["addressPill"]
        let footer = app.webViews.staticTexts["Fixed Footer"]
        XCTAssertTrue(footer.waitFor(timeout: 5))
        let expandedHeight = pill.frame.height

        waitUntil("footer above the expanded bar") { footer.frame.maxY <= pill.frame.minY + 1 }
        let expandedFooterBottom = footer.frame.maxY

        drag(app, from: 0.6, to: 0.5)
        waitUntil("bar collapsed") { pill.exists && pill.frame.height < expandedHeight - 4 }
        waitUntil("footer down to the collapsed bar") {
            footer.frame.maxY > expandedFooterBottom + 20 && footer.frame.maxY <= pill.frame.minY + 1
        }
        let pillFooterBottom = footer.frame.maxY

        app.webViews.firstMatch.swipeUp(velocity: .slow)
        waitUntil("bar hidden") { self.isHidden(pill) }
        let screenBottom = app.windows.firstMatch.frame.maxY
        waitUntil("footer down to the home indicator") {
            footer.frame.maxY > pillFooterBottom + 10 && footer.frame.maxY < screenBottom
        }

        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.995)).tap()
        waitUntil("bar back") { pill.exists && abs(pill.frame.height - expandedHeight) < 1 }
        waitUntil("footer back above the expanded bar") { footer.frame.maxY <= pill.frame.minY + 1 }
    }
}
