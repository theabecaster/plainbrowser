import XCTest

/// Captures for the gestures lane (docs/research/gestures.md): the history list on Back's long
/// press, the tabs menu with Close All, and a slow pull to refresh (record the screen alongside
/// for its color cycle: `simctl io <udid> recordVideo`). Not a test of behavior: it skips unless
/// `PLAIN_CAPTURE=1` reaches the runner; `scripts/matrix.sh` names it to get a sheet per screen.
@MainActor
final class GestureCaptureTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = false
        server = try startTestServer()
    }

    private func launch() -> XCUIApplication {
        let app = XCUIApplication.isolated()
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        return app
    }

    private func go(_ app: XCUIApplication, _ path: String, heading: String) {
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].firstMatch.tap()
            XCTAssertTrue(field.waitFor(timeout: 2))
        }
        field.typeText(server.address(path) + "\n")
        XCTAssertTrue(app.webViews.staticTexts[heading].waitFor(timeout: 15))
    }

    func testCaptureGestureMenus() {
        let app = launch()
        go(app, "/a", heading: "Page A")
        app.webViews.links["Go to B"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 10))
        // Back gets its list once the link's page has committed.
        let back = app.buttons["back"].firstMatch
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in back.exists && back.isEnabled }, object: nil)
        XCTAssertEqual(fastWait(for: [enabled], timeout: 6), .completed)
        pause(1)
        back.press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["history.-1"].waitFor(timeout: 4))
        pause(0.6)
        attachMainScreen("gestures-history")
        app.buttons["history.-1"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 10))

        app.typeKey("t", modifierFlags: .command)
        app.textFields["searchField"].typeText(server.address("/c") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Page C"].waitFor(timeout: 10))
        pause(0.5)
        app.buttons["tabs"].firstMatch.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["menu.closeAllTabs"].waitFor(timeout: 3))
        pause(0.6)
        attachMainScreen("gestures-tabsmenu")
        app.buttons["menu.closeAllTabs"].tap()
        XCTAssertTrue(app.buttons["confirm.closeAllTabs"].firstMatch.waitFor(timeout: 3))
        pause(0.6)
        attachMainScreen("gestures-closeall")
    }

    /// The edge swipe back to the opener, held halfway for 3 s: the opener's live page shows under
    /// the leaving one (with the pop's parallax and shadow), not paper. The hold is for frames
    /// taken from outside the test (`simctl io screenshot` in a loop, or a recording); the test's
    /// own shots are before and after.
    func testCaptureOpenerEdgeSwipe() {
        let app = launch()
        go(app, "/opener", heading: "Opener Page")
        app.webViews.links["Open B in a new tab"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 10))
        pause(1)
        attachMainScreen("gestures-opener-before")
        let window = app.windows.firstMatch
        let edge = window.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).withOffset(CGVector(dx: 1, dy: 0))
        edge.press(
            forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)),
            withVelocity: .slow, thenHoldForDuration: 3
        )
        pause(1.5)
        attachMainScreen("gestures-opener-after")
    }

    /// A slow pull, held past the threshold, then let go: the video shows the colors running
    /// faster toward the threshold, the fill and the spin. Then the same in a private tab.
    func testCapturePullSlowly() {
        let app = launch()
        // The long page, whose reload answers slowly: the arrow spins to its 1.5 s limit, long
        // enough to see that it turns on its own center.
        go(app, "/long?reload=slow", heading: "Long Read")
        pause(1)
        let page = app.webViews.firstMatch
        let start = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        let end = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.62))
        start.press(forDuration: 0.1, thenDragTo: end, withVelocity: XCUIGestureVelocity(160), thenHoldForDuration: 1.2)
        pause(2)
        attachMainScreen("gestures-pull-after")

        app.typeKey("n", modifierFlags: [.command, .shift])
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 6))
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 10))
        pause(1)
        start.press(forDuration: 0.1, thenDragTo: end, withVelocity: XCUIGestureVelocity(160), thenHoldForDuration: 1.2)
        pause(2)
    }
}
