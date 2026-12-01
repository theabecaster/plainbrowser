import XCTest

/// The skinny bar and the full sidebar (owner, 2026-12-01; docs/decisions.md, "The skinny bar and
/// the full sidebar"): with Tab Layout Left or Right the top bar keeps Back, Forward, the pill and
/// the sidebar's toggle on the sidebar's side; New Tab, the mode, All Tabs and More live in the
/// sidebar; a swipe in from the sidebar's edge shows it while hidden.
///
/// They need a regular-width window: the Duo's inner screen unfolded (`scripts/duo-fold.sh <sim>
/// Open`) or an iPad. Elsewhere they skip.
@MainActor
final class SidebarBarTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ layout: String, _ arguments: [String] = []) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil {
            server = try TestServer()
            try server.start()
            addTeardownBlock { [server] in server?.stop() }
        }
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainTabLayout", layout] + arguments
        app.launch()
        XCTAssertTrue(app.buttons["addressPill"].waitForExistence(timeout: 8))
        let width = app.windows.firstMatch.frame.width
        try XCTSkipUnless(width >= 640, "needs a regular-width window (window is \(Int(width)) pt wide)")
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

    private func wait(
        _ what: String, timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line, until condition: @escaping () -> Bool
    ) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [expectation], timeout: timeout), .completed, what, file: file, line: line)
    }

    private func sidebar(_ app: XCUIApplication) -> XCUIElement { app.otherElements["sideTabs"] }

    private func rows(_ app: XCUIApplication) -> XCUIElementQuery {
        sidebar(app).descendants(matching: .any).matching(identifier: "sideTab")
    }

    private func isPrivate(_ app: XCUIApplication) -> Bool {
        app.buttons["addressPill"].label == "Private Address"
    }

    /// The bar holds Back, Forward, the pill and the toggle; Tabs' place is the toggle, on the
    /// sidebar's side; New Tab and More are gone. The toggle hides and shows the sidebar, the page
    /// taking the width back, and says what a tap does.
    func testTheSkinnyBarHasTheToggleOnTheSidebarsSide() throws {
        for layout in ["left", "right"] {
            let app = try launch(layout)
            go(app, to: "/a", heading: "Page A")
            let toggle = app.buttons["tabs"]
            let pill = app.buttons["addressPill"]
            XCTAssertTrue(toggle.waitForExistence(timeout: 3))
            XCTAssertTrue(app.buttons["back"].exists && app.buttons["forward"].exists, "\(layout): Back and Forward stay")
            XCTAssertFalse(app.buttons["newTab"].exists, "\(layout): no + on the bar")
            XCTAssertFalse(app.buttons["more"].exists, "\(layout): no More on the bar")
            if layout == "left" {
                XCTAssertLessThan(toggle.frame.maxX, app.buttons["back"].frame.minX, "Left: the toggle leads, before Back")
            } else {
                XCTAssertGreaterThan(toggle.frame.minX, pill.frame.maxX, "Right: the toggle trails, after the pill")
            }
            let sidebar = sidebar(app)
            XCTAssertTrue(sidebar.waitForExistence(timeout: 3))
            XCTAssertEqual(toggle.label, "Hide Sidebar")
            let window = app.windows.firstMatch
            toggle.tap()
            wait("\(layout): hidden") { !sidebar.exists }
            wait("\(layout): the page has the whole width") { abs(app.webViews.firstMatch.frame.width - window.frame.width) < 2 }
            XCTAssertEqual(toggle.label, "Show Sidebar")
            toggle.tap()
            wait("\(layout): back") { sidebar.exists && sidebar.frame.width > 40 }
            XCTAssertEqual(toggle.label, "Hide Sidebar")
            // Its long press is still the tabs menu.
            toggle.press(forDuration: 1.0)
            XCTAssertTrue(app.buttons["menu.newPrivateTab"].waitForExistence(timeout: 3), "\(layout): the tabs menu")
            app.terminate()
        }
    }

    /// Every function the bar gave up has its place in the sidebar: New Tab (header), All Tabs
    /// (the switcher), More (the page sheet) and the Private switch.
    func testTheSidebarHoldsWhatLeftTheBar() throws {
        let app = try launch("left")
        go(app, to: "/a", heading: "Page A")
        // New Tab: a new tab, the field up.
        app.buttons["sideTabs.newTab"].tap()
        go(app, to: "/b", heading: "Page B")
        wait("two rows") { self.rows(app).count == 2 }

        // All Tabs: the switcher, on the shown mode.
        app.buttons["sideTabs.allTabs"].tap()
        XCTAssertTrue(app.buttons["galleryRegular"].waitForExistence(timeout: 4), "the switcher")
        XCTAssertTrue(app.buttons["galleryRegular"].isSelected)
        app.buttons["galleryDone"].tap()
        wait("back on the page") { !app.buttons["galleryRegular"].exists }

        // More: the page sheet.
        app.buttons["sideTabs.more"].tap()
        XCTAssertTrue(app.otherElements["pageSheet"].waitForExistence(timeout: 4), "the page sheet")
        // A touch on the page, away from the sheet, closes it.
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.85)).tap()
        wait("the sheet closed") { !app.otherElements["pageSheet"].exists }

        // Private: into private (a new private tab, field up), then back to page B, which stayed.
        let privateSwitch = app.buttons["sideTabs.private"]
        XCTAssertFalse(privateSwitch.isSelected)
        privateSwitch.tap()
        go(app, to: "/c", heading: "Page C")
        wait("private") { self.isPrivate(app) }
        XCTAssertTrue(privateSwitch.isSelected, "the switch is on while private")
        wait("the sidebar lists the private page only") { self.rows(app).count == 1 }
        privateSwitch.tap()
        wait("regular again, on B") { !self.isPrivate(app) && app.webViews.staticTexts["Page B"].exists }
        wait("the regular rows") { self.rows(app).count == 2 }
        // And into private again: the private page seen last, not a new tab.
        privateSwitch.tap()
        wait("private on C") { self.isPrivate(app) && app.webViews.staticTexts["Page C"].exists }
        XCTAssertFalse(app.textFields["searchField"].exists && app.textFields["searchField"].hasKeyboardFocus)
    }

    /// The swipe in from the sidebar's edge shows it while hidden, on either side; a swipe on it
    /// toward its edge hides it again.
    func testTheEdgeSwipeShowsTheHiddenSidebar() throws {
        for layout in ["left", "right"] {
            let app = try launch(layout)
            go(app, to: "/a", heading: "Page A")
            let sidebar = sidebar(app)
            XCTAssertTrue(sidebar.waitForExistence(timeout: 3))
            app.buttons["tabs"].tap()
            wait("\(layout): hidden") { !sidebar.exists }
            let window = app.windows.firstMatch
            let fromLeft = layout == "left"
            let y = 0.55
            let edge = window.coordinate(withNormalizedOffset: CGVector(dx: fromLeft ? 0 : 1, dy: y))
                .withOffset(CGVector(dx: fromLeft ? 1 : -1, dy: 0))
            let inward = edge.withOffset(CGVector(dx: fromLeft ? 160 : -160, dy: 0))
            edge.press(forDuration: 0.05, thenDragTo: inward, withVelocity: .default, thenHoldForDuration: 0.1)
            wait("\(layout): the edge swipe showed it") { sidebar.exists && sidebar.frame.width > 40 }
            XCTAssertTrue(app.webViews.staticTexts["Page A"].exists, "\(layout): still on page A")
            // A swipe on it toward its edge hides it.
            let start = sidebar.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: fromLeft ? -200 : 200, dy: 0)),
                        withVelocity: .fast, thenHoldForDuration: 0)
            wait("\(layout): the swipe hid it") { !sidebar.exists }
            app.terminate()
        }
    }
}
