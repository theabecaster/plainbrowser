import XCTest

/// The Privacy Report through the app: a tracker blocked on a page shows in Site Settings and its
/// sheet, and in Settings' last 30 days; a private tab's never does. The matching is tested in
/// ContentBlockingTests (TrackerIndexTests), the page side in WebEngineTests (BlockedLoadsTests).
@MainActor
final class PrivacyReportTests: XCTestCase {
    private var server: TestServer!

    private func launch() throws -> XCUIApplication {
        continueAfterFailure = false
        server = try TestServer()
        try server.start()
        addTeardownBlock { [server] in server?.stop() }
        let app = XCUIApplication.isolated()
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitForExistence(timeout: 5))
        return app
    }

    private func go(_ app: XCUIApplication, to path: String) {
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].tap()
            XCTAssertTrue(field.waitForExistence(timeout: 2))
        }
        field.typeText(server.address(path) + "\n")
    }

    private func openPageMenu(_ app: XCUIApplication) {
        let more = app.buttons["more"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 2))
        more.tap()
        XCTAssertTrue(app.buttons["menu.settings"].waitForExistence(timeout: 3))
    }

    private var siteSettings: NSPredicate { NSPredicate(format: "label BEGINSWITH 'Site Settings'") }

    /// Loads `/trackers` until a tracker is counted: the first launch on a simulator compiles the
    /// rule lists in the background, and a page counts only once every list is attached. Leaves
    /// Site Settings open on the item.
    private func loadUntilCounted(_ app: XCUIApplication) -> XCUIElement {
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline {
            go(app, to: "/trackers")
            _ = app.webViews.staticTexts["Tracker blocked"].waitForExistence(timeout: 15)
            // The page's report arrives a moment after the load (batched).
            Thread.sleep(forTimeInterval: 1.5)
            openPageMenu(app)
            let site = app.buttons.matching(siteSettings).firstMatch
            XCTAssertTrue(site.waitForExistence(timeout: 2))
            site.tap()
            let item = app.buttons["menu.privacyReport"]
            if item.waitForExistence(timeout: 2) { return item }
            app.tapOutsideOverlay()
            Thread.sleep(forTimeInterval: 3)
        }
        XCTFail("no tracker was ever counted")
        return app.buttons["menu.privacyReport"]
    }

    func testABlockedTrackerShowsOnThePageAndInTheLast30Days() throws {
        let app = try launch()
        let item = loadUntilCounted(app)
        XCTAssertEqual(item.label, "Privacy Report, 1 tracker blocked")
        item.tap()
        let sheet = app.otherElements["privacyReportSheet"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["googletagmanager.com"].waitForExistence(timeout: 2))
        let last30 = app.buttons["privacyReport.last30Days"]
        XCTAssertTrue(last30.waitForExistence(timeout: 2))
        last30.tap()
        XCTAssertTrue(app.staticTexts["googletagmanager.com"].waitForExistence(timeout: 3), "the tracker, in the last 30 days")
        XCTAssertTrue(app.staticTexts["127.0.0.1"].exists, "the site it was blocked on")
    }

    func testAPrivateTabsTrackersAreNeverStored() throws {
        let app = try launch()
        app.tapNewTabOfOtherKind(toPrivate: true)
        let item = loadUntilCounted(app)
        item.tap()
        XCTAssertTrue(app.otherElements["privacyReportSheet"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["googletagmanager.com"].waitForExistence(timeout: 2))
        XCTAssertFalse(app.buttons["privacyReport.last30Days"].exists, "a private tab never shows the last 30 days")
        app.buttons["Done"].firstMatch.tap()

        openPageMenu(app)
        app.buttons["menu.settings"].tap()
        let row = app.buttons["settings.privacyReport"]
        XCTAssertTrue(row.waitForExistence(timeout: 3))
        row.tap()
        XCTAssertTrue(app.otherElements["sheetEmptyState"].waitForExistence(timeout: 3), "nothing was stored")
    }
}
