import XCTest

/// Screenshots of private's look (docs/decisions.md, "Private in Pine, with its own mark"): a
/// regular page and start screen for comparison, then the private search sheet, start screen,
/// page, page menu, tabs menu, switcher and lock, and, on a wide window, the sidebar. For design
/// review, not a test of behavior: it skips itself unless `PLAIN_CAPTURE=1` reaches the runner.
/// `scripts/matrix.sh --rows 17,17-dark,duo-inner -only-testing:PlainUITests/PrivateLookCaptureTests`.
@MainActor
final class PrivateLookCaptureTests: XCTestCase {
    func testCapturePrivateLook() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        executionTimeAllowance = 400
        let server = try startTestServer()

        let app = XCUIApplication.isolated()
        app.launchArguments += [
            "-PlainInMemoryStore", "-PlainOpen", "http://" + server.address("/a"),
            "-PlainPrivateLock", "faceID", "-PlainPrivateLockAnswer", "cancel",
        ]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen(timeout: 15))
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 10))
        pause(1)
        attachEveryScreen("pl-01-regular-page")

        app.pickInTabsMenu("menu.newPrivateTab")
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
        pause(1.2)
        attachEveryScreen("pl-02-search")
        app.closeSearchSheet()
        pause(1.2)
        attachEveryScreen("pl-03-start")

        app.submit("http://" + server.address("/titled1"))
        pause(1.5)
        attachEveryScreen("pl-04-page")
        app.buttons["more"].firstMatch.tap()
        XCTAssertTrue(app.buttons["more.leavePrivate"].waitFor(timeout: 3))
        pause(1)
        attachEveryScreen("pl-05-menu")
        app.closePageSheet()
        app.openTabsMenu()
        pause(1)
        attachEveryScreen("pl-06-tabs-menu")
        app.tapOutsideOverlay()
        pause(0.8)

        app.openSwitcher()
        pause(1.2)
        attachEveryScreen("pl-07-switcher")
        app.buttons["galleryRegular"].tap()
        pause(1.2)
        attachEveryScreen("pl-08-switcher-tabs")
        app.buttons["galleryPrivate"].tap()
        pause(0.8)
        app.buttons["galleryDone"].firstMatch.tap()
        pause(1)

        leaveAppAndReturn(app)
        XCTAssertTrue(app.buttons["privateLock.unlock"].waitFor(timeout: 4))
        pause(1.2)
        attachEveryScreen("pl-09-lock")
        app.terminate()
    }

    /// The private start screen at large text, and start and page in the dark app: beside a row of
    /// another size or appearance, in the same run.
    func testCapturePrivateLargeAndDark() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        let server = try startTestServer()
        let appearance = XCUIDevice.shared.appearance
        defer { XCUIDevice.shared.appearance = appearance }

        let large = XCUIApplication.isolated()
        large.launchArguments += [
            "-PlainInMemoryStore", "-PlainPrivate", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL",
        ]
        large.launch()
        XCTAssertTrue(large.buttons["start.regularTab"].waitFor(timeout: 15))
        pause(1.5)
        attachEveryScreen("pl-11-start-large-text")
        large.terminate()

        XCUIDevice.shared.appearance = .dark
        let dark = XCUIApplication.isolated()
        dark.launchArguments += ["-PlainInMemoryStore", "-PlainOpen", "http://" + server.address("/a")]
        dark.launch()
        XCTAssertTrue(dark.webViews.staticTexts["Page A"].waitFor(timeout: 15))
        pause(1)
        attachEveryScreen("pl-12-dark-regular-page")
        dark.pickInTabsMenu("menu.newPrivateTab")
        XCTAssertTrue(dark.textFields["searchField"].waitFor(timeout: 5))
        dark.closeSearchSheet()
        pause(1.2)
        attachEveryScreen("pl-13-dark-start")
        dark.submit("http://" + server.address("/titled1"))
        pause(1.5)
        attachEveryScreen("pl-14-dark-page")
        // A short notice, on private paper: a finished download brings one.
        dark.submit("http://" + server.address("/downloads"))
        let attachment = dark.webViews.links["Attachment"].firstMatch
        XCTAssertTrue(attachment.waitFor(timeout: 10))
        attachment.tap()
        XCTAssertTrue(dark.descendants(matching: .any).matching(identifier: "toast").firstMatch.waitFor(timeout: 15))
        pause(0.6)
        attachEveryScreen("pl-15-toast")
        dark.terminate()
    }

    /// The sidebar in private, and a regular page beside it for comparison.
    func testCapturePrivateSidebar() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        try skipUnlessAWideWindowIsPossible()
        continueAfterFailure = true
        let server = try startTestServer()
        for (name, open) in [("regular", "-PlainOpen"), ("private", "-PlainOpenPrivate")] {
            let app = XCUIApplication.isolated()
            app.launchArguments += [
                "-PlainInMemoryStore", "-PlainTabLayout", "left", "-PlainSidebar", "expanded",
                open, "http://" + server.address("/titled1") + ",http://" + server.address("/a"),
            ]
            app.launch()
            XCTAssertTrue(app.waitForFirstScreen(timeout: 15))
            pause(3)
            attachEveryScreen("pl-10-sidebar-\(name)")
            app.terminate()
        }
    }
}
