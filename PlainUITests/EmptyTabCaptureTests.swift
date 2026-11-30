import XCTest

/// Empty tabs as tabs (docs/decisions.md, "An empty tab is a tab"), paced for a screen recording
/// and frame strips: a New Tab into the switcher and back, three New Tab cards, a private New Tab
/// card. `PLAIN_CAPTURE=1` only (`TEST_RUNNER_PLAIN_CAPTURE=1` from xcodebuild).
@MainActor
final class EmptyTabCaptureTests: XCTestCase {
    private var server: TestServer!

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = false
        server = try TestServer()
        try server.start()
        addTeardownBlock { [server] in server?.stop() }
    }

    private func launch() -> XCUIApplication {
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        return app
    }

    private func go(_ app: XCUIApplication, to path: String, heading: String) {
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].tap()
            XCTAssertTrue(field.waitForExistence(timeout: 2))
        }
        field.typeText(server.address(path) + "\n")
        XCTAssertTrue(app.webViews.staticTexts[heading].firstMatch.waitForExistence(timeout: 10))
    }

    private func closeSheet(_ app: XCUIApplication) {
        let grabber = app.buttons["search.close"], cancel = app.buttons["search.cancel"]
        let ready = NSPredicate { _, _ in (grabber.exists && grabber.isHittable) || cancel.exists }
        _ = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: ready, object: nil)], timeout: 3)
        (grabber.exists && grabber.isHittable ? grabber : cancel).tap()
        Thread.sleep(forTimeInterval: 0.8)
    }

    private func newTabCard(_ app: XCUIApplication, private isPrivate: Bool = false) -> XCUIElement {
        app.scrollViews["tabGallery"].descendants(matching: .any).matching(identifier: "tabCard")
            .matching(NSPredicate(format: "label == %@", isPrivate ? "New Tab, Private" : "New Tab")).firstMatch
    }

    /// A New Tab (the switcher's "+", closed untouched onto its start screen), Tabs: the start
    /// screen shrinks into its card; a tap on the card grows it back.
    func testCaptureNewTabIntoTheSwitcherAndBack() throws {
        let app = launch()
        go(app, to: "/a", heading: "Page A")
        app.buttons["tabs"].firstMatch.tap()
        XCTAssertTrue(app.scrollViews["tabGallery"].waitForExistence(timeout: 3))
        app.buttons["galleryNewTab"].tap()
        closeSheet(app)
        Thread.sleep(forTimeInterval: 1.5)
        app.buttons["tabs"].firstMatch.tap()
        XCTAssertTrue(newTabCard(app).waitForExistence(timeout: 3))
        Thread.sleep(forTimeInterval: 1.5)
        newTabCard(app).tap()
        XCTAssertTrue(app.scrollViews["tabGallery"].waitForNonExistence(timeout: 3))
        Thread.sleep(forTimeInterval: 1.5)
    }

    /// ⌘⇧\ from a New Tab's open field: the field closes at once and the resting start screen
    /// zooms into its card. The last motion of the recording.
    func testCaptureShowAllTabsFromTheOpenField() throws {
        let app = launch()
        go(app, to: "/a", heading: "Page A")
        app.typeKey("t", modifierFlags: .command)
        XCTAssertTrue(app.textFields["searchField"].waitForExistence(timeout: 3))
        Thread.sleep(forTimeInterval: 2)
        app.typeKey("\\", modifierFlags: [.command, .shift])
        XCTAssertTrue(newTabCard(app).waitForExistence(timeout: 3))
        Thread.sleep(forTimeInterval: 2)
    }

    /// After a relaunch, the first tap on a New Tab card: its start screen grows out of the card.
    /// The last motion of the recording.
    func testCaptureFirstGrowAfterRelaunch() throws {
        var app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainTestStore", "-PlainResetStore"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        go(app, to: "/a", heading: "Page A")
        app.buttons["tabs"].firstMatch.tap()
        XCTAssertTrue(app.scrollViews["tabGallery"].waitForExistence(timeout: 3))
        app.buttons["galleryNewTab"].tap()
        app.textFields["searchField"].typeText("x")
        closeSheet(app)
        app.buttons["tabs"].firstMatch.tap()
        let page = app.scrollViews["tabGallery"].descendants(matching: .any).matching(identifier: "tabCard")
            .matching(NSPredicate(format: "label BEGINSWITH 'Plain Test A'")).firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: 3))
        // Mostly under the selected New Tab in the cascade: its uncovered edge.
        page.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: 0.5)).tap()
        XCTAssertTrue(app.webViews.staticTexts["Page A"].firstMatch.waitForExistence(timeout: 5))
        XCUIApplication.leaveForAnotherApp()
        Thread.sleep(forTimeInterval: 2)
        app.terminate()

        app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainTestStore"]
        app.launch()
        XCTAssertTrue(app.webViews.staticTexts["Page A"].firstMatch.waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 2)
        app.buttons["tabs"].firstMatch.tap()
        XCTAssertTrue(newTabCard(app).waitForExistence(timeout: 3))
        Thread.sleep(forTimeInterval: 2)
        newTabCard(app).tap()
        XCTAssertTrue(app.scrollViews["tabGallery"].waitForNonExistence(timeout: 3))
        Thread.sleep(forTimeInterval: 2)
    }

    /// Three New Tabs: three New Tab cards beside a page.
    func testCaptureThreeNewTabCards() throws {
        let app = launch()
        go(app, to: "/a", heading: "Page A")
        for _ in 0..<3 {
            app.buttons["tabs"].firstMatch.tap()
            XCTAssertTrue(app.scrollViews["tabGallery"].waitForExistence(timeout: 3))
            app.buttons["galleryNewTab"].tap()
            closeSheet(app)
        }
        app.buttons["tabs"].firstMatch.tap()
        XCTAssertTrue(newTabCard(app).waitForExistence(timeout: 3))
        Thread.sleep(forTimeInterval: 2)
    }

    /// New Private Tab over a page, closed untouched (it stays: another mode), Tabs: its private
    /// New Tab card on Night, then back into it.
    func testCapturePrivateNewTabCard() throws {
        let app = launch()
        go(app, to: "/a", heading: "Page A")
        app.tapNewTabOfOtherKind(toPrivate: true)
        closeSheet(app)
        Thread.sleep(forTimeInterval: 1.5)
        app.buttons["tabs"].firstMatch.tap()
        XCTAssertTrue(newTabCard(app, private: true).waitForExistence(timeout: 3))
        Thread.sleep(forTimeInterval: 1.5)
        newTabCard(app, private: true).tap()
        XCTAssertTrue(app.scrollViews["tabGallery"].waitForNonExistence(timeout: 3))
        Thread.sleep(forTimeInterval: 1.5)
    }
}
