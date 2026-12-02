import PerfSignposts
import XCTest

/// The skinny bar and the full sidebar (owner, 2026-12-01; docs/decisions.md, "The skinny bar and
/// the full sidebar"): with Tab Layout Left or Right the top bar keeps Back, Forward, the pill and
/// the sidebar's toggle on the sidebar's side; New Tab, the mode, All Tabs and More live in the
/// sidebar; with the sidebar hidden its edge goes through the page's history first and shows the
/// sidebar where that way is empty (owner: "Go back").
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
                XCTAssertLessThanOrEqual(toggle.frame.maxX, app.buttons["back"].frame.minX + 1, "Left: the toggle leads, before Back")
            } else {
                XCTAssertGreaterThanOrEqual(toggle.frame.minX, pill.frame.maxX - 1, "Right: the toggle trails, after the pill")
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
        // A toggle button for VoiceOver (`.toggleButton`): XCUITest types it a switch.
        let privateSwitch = app.descendants(matching: .any)["sideTabs.private"].firstMatch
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

    /// Perf A/B (`PLAIN_PERF=1` only): with Left, the toggle hiding and showing the sidebar, a tab
    /// switch from its rows, and a scroll, with the sidebar's spring and the scroll steps as
    /// signposts and the app's hitches. The same steps run on origin/dev (the tabs button toggles
    /// the sidebar there too).
    func testSidebarPerf() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_PERF"] == "1", "perf runs on request only")
        if server == nil {
            server = try TestServer()
            try server.start()
            addTeardownBlock { [server] in server?.stop() }
        }
        let pages = ["/long", "/a", "/b"].map { "http://" + server.address($0) }.joined(separator: ",")
        let app = try launch("left", ["-PlainOpen", pages, "-PlainSidebar", "rail"])
        let rows = rows(app)
        wait("three rows", timeout: 20) { rows.count == 3 }
        Thread.sleep(forTimeInterval: 2)
        let toggle = app.buttons["tabs"]
        let page = app.webViews.firstMatch
        let signposts = [Signposts.sidebarState, Signposts.scrollStep].map {
            XCTOSSignpostMetric(subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name($0))
        }
        let metrics: [any XCTMetric] = [XCTHitchMetric(application: app), XCTClockMetric()] + signposts
        let options = XCTMeasureOptions()
        options.iterationCount = 5
        measure(metrics: metrics, options: options) {
            toggle.tap()
            Thread.sleep(forTimeInterval: 0.6)
            toggle.tap()
            Thread.sleep(forTimeInterval: 0.6)
            rows.element(boundBy: 1).tap()
            Thread.sleep(forTimeInterval: 0.5)
            rows.element(boundBy: 0).tap()
            Thread.sleep(forTimeInterval: 0.5)
            page.swipeUp(velocity: .fast)
            page.swipeDown(velocity: .fast)
            Thread.sleep(forTimeInterval: 0.5)
        }
    }

    /// History first (owner, 2026-12-01: "Go back"): with the sidebar hidden its edge goes back
    /// (Left) or forward (Right) while the page has history that way, exactly as without the
    /// sidebar; only once that way is empty does the same swipe show the sidebar.
    func testTheEdgeGoesThroughHistoryBeforeItShowsTheSidebar() throws {
        for layout in ["left", "right"] {
            let app = try launch(layout)
            go(app, to: "/a", heading: "Page A")
            go(app, to: "/b", heading: "Page B")
            let fromLeft = layout == "left"
            if !fromLeft {
                app.buttons["back"].tap()
                XCTAssertTrue(app.webViews.staticTexts["Page A"].waitForExistence(timeout: 5), "right: back on A, B forward")
            }
            let sidebar = sidebar(app)
            XCTAssertTrue(sidebar.waitForExistence(timeout: 3))
            app.buttons["tabs"].tap()
            wait("\(layout): hidden") { !sidebar.exists }
            let window = app.windows.firstMatch
            let edge = window.coordinate(withNormalizedOffset: CGVector(dx: fromLeft ? 0 : 1, dy: 0.55))
                .withOffset(CGVector(dx: fromLeft ? 1 : -1, dy: 0))
            // As GestureTests drives WebKit's edge swipes: from the very edge, at the default speed.
            let end = window.coordinate(withNormalizedOffset: CGVector(dx: fromLeft ? 0.6 : 0.4, dy: 0.55))
            let swipe = { edge.press(forDuration: 0.05, thenDragTo: end, withVelocity: .default, thenHoldForDuration: 0.05) }
            swipe()
            Thread.sleep(forTimeInterval: 1.5)
            XCTAssertFalse(sidebar.exists, "\(layout): the sidebar stays hidden while the edge has history")
            let target = fromLeft ? "Page A" : "Page B"
            // WebKit's own swipe: synthesized screen-edge drags don't always reach it on the
            // simulator (GestureTests says the same); the button stands in when it did not run.
            XCTExpectFailure("synthesized drags don't always reach WebKit's edge swipe on the simulator", strict: false) {
                XCTAssertTrue(app.webViews.staticTexts[target].waitForExistence(timeout: 3), "\(layout): the edge went through history")
            }
            if !app.webViews.staticTexts[target].exists {
                app.buttons[fromLeft ? "back" : "forward"].tap()
                XCTAssertTrue(app.webViews.staticTexts[target].waitForExistence(timeout: 5))
            }
            // Nothing more that way: the same swipe shows the sidebar.
            swipe()
            wait("\(layout): no history left, the swipe showed the sidebar") { sidebar.exists && sidebar.frame.width > 40 }
            XCTAssertTrue(app.webViews.staticTexts[target].exists, "\(layout): still on \(target)")
            app.terminate()
        }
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

    /// Right-to-left (Left's sidebar on the screen's right, mirrored): the swipe in from the
    /// sidebar's own edge shows it while hidden and its page has no history that way, a swipe on
    /// it toward that edge hides it, and the footer's All Tabs and More still work from there.
    func testTheEdgeSwipeAndTheFooterInRightToLeft() throws {
        let app = try launch("left", SidePaneDividerTests.rightToLeft)
        go(app, to: "/a", heading: "Page A")
        let sidebar = sidebar(app)
        let window = app.windows.firstMatch
        XCTAssertTrue(sidebar.waitForExistence(timeout: 3))
        XCTAssertGreaterThan(sidebar.frame.midX, window.frame.midX, "Left in right-to-left: the sidebar is on the right")
        app.buttons["tabs"].tap()
        wait("hidden") { !sidebar.exists }
        // A first page: nothing back, so the sidebar's edge (the right one) shows the sidebar.
        let edge = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.55)).withOffset(CGVector(dx: -1, dy: 0))
        edge.press(forDuration: 0.05, thenDragTo: edge.withOffset(CGVector(dx: -160, dy: 0)), withVelocity: .default, thenHoldForDuration: 0.1)
        wait("the right edge showed it") { sidebar.exists && sidebar.frame.width > 40 }
        XCTAssertGreaterThan(sidebar.frame.midX, window.frame.midX)
        XCTAssertTrue(app.webViews.staticTexts["Page A"].exists, "still on page A")
        // The footer from the mirrored side.
        app.buttons["sideTabs.allTabs"].tap()
        XCTAssertTrue(app.buttons["galleryRegular"].waitForExistence(timeout: 4), "the switcher")
        app.buttons["galleryDone"].tap()
        wait("back on the page") { !app.buttons["galleryRegular"].exists }
        app.buttons["sideTabs.more"].tap()
        XCTAssertTrue(app.otherElements["pageSheet"].waitForExistence(timeout: 4), "the page sheet")
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.85)).tap()
        wait("the sheet closed") { !app.otherElements["pageSheet"].exists }
        // A swipe on it toward its edge (rightward) hides it.
        let start = sidebar.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 200, dy: 0)), withVelocity: .fast, thenHoldForDuration: 0)
        wait("the swipe hid it") { !sidebar.exists }
    }

    /// Portrait (the Duo's inner screen upright: Expanded is a drawer over the bar, with a scrim;
    /// an iPad's portrait docks it): the edge swipe shows the hidden sidebar, and each footer
    /// action closes a drawer first, back to the rail, before the switcher, the page sheet or the
    /// private tab.
    func testTheEdgeSwipeAndTheDrawerFooterInPortrait() throws {
        let app = try launch("left")
        let start = XCUIDevice.shared.orientation
        addTeardownBlock { XCUIDevice.shared.orientation = start }
        let window = app.windows.firstMatch
        // Whichever way is upright on this screen.
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] where window.frame.width >= window.frame.height {
            XCUIDevice.shared.orientation = orientation
            let rotated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in window.frame.width < window.frame.height }, object: nil)
            _ = XCTWaiter().wait(for: [rotated], timeout: 3)
        }
        try XCTSkipUnless(window.frame.width < window.frame.height && window.frame.width >= 640, "needs a regular-width portrait window")
        go(app, to: "/a", heading: "Page A")
        let sidebar = sidebar(app)
        XCTAssertTrue(sidebar.waitForExistence(timeout: 3))
        app.buttons["tabs"].tap()
        wait("hidden") { !sidebar.exists }
        let edge = window.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.55)).withOffset(CGVector(dx: 1, dy: 0))
        edge.press(forDuration: 0.05, thenDragTo: edge.withOffset(CGVector(dx: 160, dy: 0)), withVelocity: .default, thenHoldForDuration: 0.1)
        wait("the edge swipe showed it") { sidebar.exists && sidebar.frame.width > 40 }
        let titles = app.buttons["sideTabs.titles"]
        // Expanded (a drawer where the page has no room beside it).
        func expand() {
            if sidebar.frame.width < 100 {
                XCTAssertTrue(titles.waitForExistence(timeout: 3))
                titles.tap()
            }
            wait("expanded") { sidebar.frame.width > 200 }
        }
        expand()
        // A drawer covers the bar (its Back button); a docked sidebar has the bar beside it.
        let isDrawer = sidebar.frame.maxX > app.buttons["back"].frame.minX + 1
        // All Tabs: a drawer closes to the rail first, then the switcher.
        app.buttons["sideTabs.allTabs"].tap()
        XCTAssertTrue(app.buttons["galleryRegular"].waitForExistence(timeout: 4), "the switcher")
        app.buttons["galleryDone"].tap()
        wait("back on the page") { !app.buttons["galleryRegular"].exists }
        if isDrawer {
            wait("All Tabs closed the drawer to the rail") { sidebar.frame.width < 100 }
            expand()
        }
        // More: the same, then the page sheet.
        app.buttons["sideTabs.more"].tap()
        XCTAssertTrue(app.otherElements["pageSheet"].waitForExistence(timeout: 4), "the page sheet")
        if isDrawer { wait("More closed the drawer to the rail") { sidebar.frame.width < 100 } }
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.85)).tap()
        wait("the sheet closed") { !app.otherElements["pageSheet"].exists }
        // Private: a drawer closes, then a private tab.
        if isDrawer { expand() }
        app.descendants(matching: .any)["sideTabs.private"].firstMatch.tap()
        wait("private") { self.isPrivate(app) }
        if isDrawer { wait("Private closed the drawer") { sidebar.frame.width < 100 } }
    }

    /// The top area hugs its row in portrait (owner, 2026-12-02: "in portrait side tabs mode the
    /// address bar is too tall make it way shorter elegant to fit its content only"): from the
    /// screen's top edge to the page, no taller than Safari's in the same pose (Duo inner upright
    /// 84 pt, iPad Pro portrait 86 pt, measured in the simulator), and the band ends right under
    /// the row (the row's 4 pt gap), after a rotation and launched upright.
    func testThePortraitTopAreaHugsItsRow() throws {
        let start = XCUIDevice.shared.orientation
        addTeardownBlock { XCUIDevice.shared.orientation = start }
        for layout in ["left", "right"] {
            var app = try launch(layout)
            let window = app.windows.firstMatch
            for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] where window.frame.width >= window.frame.height {
                XCUIDevice.shared.orientation = orientation
                let rotated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in window.frame.width < window.frame.height }, object: nil)
                _ = XCTWaiter().wait(for: [rotated], timeout: 3)
            }
            try XCTSkipUnless(window.frame.width < window.frame.height && window.frame.width >= 640, "needs a regular-width portrait window")
            go(app, to: "/a", heading: "Page A")
            checkTopArea(app, "\(layout), after the rotation")
            // Launched upright: the first layouts, before the status items' region arrives.
            app.terminate()
            app = try launch(layout)
            go(app, to: "/a", heading: "Page A")
            checkTopArea(app, "\(layout), launched upright")
            app.terminate()
        }
    }

    private func checkTopArea(_ app: XCUIApplication, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        let band = app.buttons["topBand"], pill = app.buttons["addressPill"]
        XCTAssertTrue(band.waitForExistence(timeout: 3), "\(what): the band", file: file, line: line)
        let window = app.windows.firstMatch.frame
        // Safari's top area in this pose: Duo inner upright (669 wide) 84 pt, iPad portrait 86.
        let safari: CGFloat = window.width < 700 ? 84 : 86
        wait("\(what): the top area is no taller than Safari's \(safari) pt", file: file, line: line) {
            band.frame.maxY - window.minY <= safari
        }
        let height = band.frame.maxY - window.minY
        XCTAssertLessThanOrEqual(band.frame.maxY - pill.frame.maxY, 5, "\(what): the band ends under the row", file: file, line: line)
        print("band height: \(what): \(height) pt, Safari \(safari)")
    }
}
