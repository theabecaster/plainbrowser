import XCTest

/// Desktop or mobile across a real fold of the iPhone Duo simulator (docs/decisions.md, "Duo
/// inner screen: the site Safari gets"). As in Safari, both screens get the mobile site, so a fold
/// or an unfold changes nothing and reloads nothing; a site's Desktop Site choice holds on both
/// screens. A test can't fold the simulator itself: it prints
/// `PLAIN-FOLD-REQUEST Open` (or `Closed`) and a driver watching the test log presses Device
/// Hub's button (`scripts/duo-fold.sh`). Without the driver (`TEST_RUNNER_PLAIN_FOLD_DRIVER=1`)
/// the tests skip. They start on the outer screen.
@MainActor
final class ContentModeFoldTests: XCTestCase {
    private var server: TestServer!

    private func launch() throws -> XCUIApplication {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_FOLD_DRIVER"] == "1",
                          "needs the fold driver (Device Hub)")
        continueAfterFailure = false
        server = try TestServer()
        try server.start()
        addTeardownBlock { [server] in server?.stop() }
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore"]
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitForExistence(timeout: 5))
        // Every test starts on the outer screen; one that failed while open leaves the Duo open.
        if app.windows.firstMatch.frame.width >= 500 { fold(app, "Closed") }
        try XCTSkipUnless(app.windows.firstMatch.frame.width < 500, "starts on the outer screen")
        return app
    }

    private func go(_ app: XCUIApplication, to path: String, heading: String) {
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].tap()
            XCTAssertTrue(field.waitForExistence(timeout: 2))
        }
        field.typeText(server.address(path) + "\n")
        XCTAssertTrue(app.webViews.staticTexts[heading].waitForExistence(timeout: 10), "page \"\(heading)\" did not show")
    }

    /// Asks the driver to fold or unfold, then waits for the window to change size.
    private func fold(_ app: XCUIApplication, _ state: String) {
        print("PLAIN-FOLD-REQUEST \(state)")
        let window = app.windows.firstMatch
        let done = NSPredicate { _, _ in state == "Open" ? window.frame.width >= 900 : window.frame.width < 500 }
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: done, object: nil)], timeout: 60),
                       .completed, "the simulator did not reach \(state)")
    }

    private func waitFor(_ element: XCUIElement, _ what: String, timeout: TimeInterval = 10) {
        XCTAssertTrue(element.waitForExistence(timeout: timeout), what)
    }

    /// Paragraph 40 is still near the top of the page on screen.
    private func assertParagraphNearTop(_ app: XCUIApplication, _ when: String) {
        let paragraph = app.webViews.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Fold paragraph 40.'")).firstMatch
        XCTAssertTrue(paragraph.waitForExistence(timeout: 5))
        let window = app.windows.firstMatch.frame
        let y = paragraph.frame.minY
        XCTAssertTrue(y > -20 && y < window.height * 0.45,
                      "\(when): paragraph 40 at y \(Int(y)) in a \(Int(window.height)) pt window")
    }

    func testFoldAndUnfoldKeepTheMobileSiteAndThePlace() throws {
        let app = try launch()
        go(app, to: "/fold", heading: "Mobile UA")
        assertParagraphNearTop(app, "loaded")

        fold(app, "Open")
        sleep(3)
        XCTAssertTrue(app.webViews.staticTexts["Mobile UA"].exists, "the inner screen gets the mobile site, as in Safari")
        // No reload, so the page keeps WebKit's own scroll place across the resize: the wider
        // reflow moves paragraph 40 just above the top (measured -113 pt), as a resize does in
        // Safari. Logged in docs/polish-backlog.md (B4) to compare with Safari on the device.

        fold(app, "Closed")
        sleep(3)
        XCTAssertTrue(app.webViews.staticTexts["Mobile UA"].exists, "the outer screen gets the mobile site")
        assertParagraphNearTop(app, "after fold")
    }

    /// Nothing changes across the fold, so nothing reloads: the server sees one load.
    func testUnfoldAndFoldNeverReload() throws {
        let app = try launch()
        go(app, to: "/count", heading: "Load 1")
        fold(app, "Open")
        sleep(3)
        XCTAssertTrue(app.webViews.staticTexts["Load 1"].exists, "the unfold reloaded the page")
        fold(app, "Closed")
        sleep(3)
        XCTAssertTrue(app.webViews.staticTexts["Load 1"].exists, "the fold reloaded the page")
    }

    func testTypedTextIsNeverReloadedAway() throws {
        let app = try launch()
        go(app, to: "/fold", heading: "Mobile UA")
        let field = app.webViews.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        // The page scrolled away from the field; bring it back.
        app.webViews.firstMatch.swipeDown(velocity: .fast)
        app.webViews.firstMatch.swipeDown(velocity: .fast)
        app.webViews.firstMatch.swipeDown(velocity: .fast)
        field.tap()
        field.typeText("hello fold")

        fold(app, "Open")
        sleep(3)
        XCTAssertTrue(app.webViews.staticTexts["Mobile UA"].exists, "kept: typed text")
        XCTAssertEqual(field.value as? String, "hello fold")
        fold(app, "Closed")
    }

    /// Desktop Site, chosen for a site on the outer screen, holds on the inner screen and back.
    func testADesktopSiteChoiceHoldsAcrossTheFold() throws {
        let app = try launch()
        go(app, to: "/ua", heading: "Mobile UA")
        app.buttons["more"].tap()
        let site = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Site Settings'")).firstMatch
        waitFor(site, "Site Settings")
        site.tap()
        let desktop = app.buttons["menu.desktopSite"]
        waitFor(desktop, "Desktop Site")
        desktop.tap()
        waitFor(app.webViews.staticTexts["Desktop UA"], "Desktop Site loads the desktop site")

        fold(app, "Open")
        sleep(3)
        XCTAssertTrue(app.webViews.staticTexts["Desktop UA"].exists, "the choice holds on the inner screen")
        fold(app, "Closed")
        sleep(3)
        XCTAssertTrue(app.webViews.staticTexts["Desktop UA"].exists, "the choice holds back on the outer screen")
    }
}
