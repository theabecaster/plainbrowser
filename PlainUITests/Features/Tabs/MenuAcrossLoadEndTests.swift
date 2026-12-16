import XCTest

/// A bar's menu that is open when the page finishes loading stays open (fix-relaunch-white's runs
/// on the iPhone Duo, 2026-12-16: Tabs held while Page A loaded; its menu showed, then closed by
/// itself as the load ended, before "New Tab" could be tapped). The page's answer is held by the
/// test server until the menu is up, then sent.
@MainActor
final class MenuAcrossLoadEndTests: XCTestCase {
    private var server: TestServer!

    private func launch() throws -> XCUIApplication {
        continueAfterFailure = false
        server = try startTestServer()
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainUITestNoMenuDrag"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        return app
    }

    /// Tabs' menu (on the phone bar: More's long press) stays while the page finishes.
    func testTheTabsMenuStaysOpenAsThePageFinishesLoading() throws {
        try menuStaysOpenAsTheLoadEnds(item: "menu.newTab") { $0.openTabsMenu() }
    }

    /// More's menu (on the phone bar: its page sheet) stays while the page finishes.
    func testMoreStaysOpenAsThePageFinishesLoading() throws {
        try menuStaysOpenAsTheLoadEnds(item: "menu.settings") { app in
            let more = app.buttons["more"].firstMatch
            XCTAssertTrue(more.waitFor(timeout: 3), "More is on the bar")
            more.tap()
        }
    }

    private func menuStaysOpenAsTheLoadEnds(item identifier: String, open: (XCUIApplication) -> Void,
                                            file: StaticString = #filePath, line: UInt = #line) throws {
        let app = try launch()
        // A page first, so the bar is a page's bar, then one whose answer the server holds.
        app.go(to: server.address("/a"), heading: "Page A")
        app.submit(server.address("/held"))
        defer { server.releaseHeld() }
        XCTAssertFalse(app.webViews.staticTexts["Slow Page"].exists, "the page is still loading", file: file, line: line)

        open(app)
        let item = app.buttons[identifier].firstMatch
        XCTAssertTrue(item.waitFor(timeout: 3), "\"\(identifier)\" shows while the page loads", file: file, line: line)

        server.releaseHeld()
        app.waitForPage("Slow Page", file: file, line: line)
        // The load's end has been through the bar: the menu is still there, and stays.
        XCTAssertFalse(item.waitForNonExistence(timeout: 2), "the menu closed as the page finished loading",
                       file: file, line: line)
        XCTAssertTrue(item.isHittable, "\"\(identifier)\" can still be tapped", file: file, line: line)
    }
}
