import XCTest

/// The Duo's inner screen: the side pane (Reader, Find, History beside the page) and windows
/// (Open in New Window, New Window, switching).
///
/// They need the iPhone Duo simulator unfolded (`scripts/duo-fold.sh <sim> Open`). Elsewhere (an
/// iPhone, the Duo's outer screen) they skip. Every window a test opens is a scene of the isolated
/// run: the app marks it, and a normal launch removes it (`SceneState.isTestSession`).
@MainActor
final class SidePaneTests: XCTestCase {
    private var server: TestServer!

    private func launch() throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil {
            server = try TestServer()
            try server.start()
            addTeardownBlock { [server] in server?.stop() }
        }
        let app = XCUIApplication.isolated()
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitForExistence(timeout: 5))
        let width = app.windows.firstMatch.frame.width
        try XCTSkipUnless(width >= 600, "needs the Duo's inner screen (window is \(Int(width)) pt wide)")
        return app
    }

    private func go(_ app: XCUIApplication, to path: String, heading: String) {
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].firstMatch.tap()
            XCTAssertTrue(field.waitForExistence(timeout: 2))
        }
        field.typeText(server.address(path) + "\n")
        XCTAssertTrue(app.webViews.staticTexts[heading].waitForExistence(timeout: 10), "page \"\(heading)\" did not show")
    }

    /// More, then `item`.
    private func more(_ app: XCUIApplication, pick item: String, file: StaticString = #filePath, line: UInt = #line) {
        app.buttons["more"].firstMatch.tap()
        let action = app.buttons[item]
        XCTAssertTrue(action.waitForExistence(timeout: 3), "\"\(item)\" is not in More", file: file, line: line)
        action.tap()
    }

    private func wait(_ condition: @escaping () -> Bool, timeout: TimeInterval = 5, _ message: String,
                      file: StaticString = #filePath, line: UInt = #line) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [expectation], timeout: timeout), .completed, message, file: file, line: line)
    }

    func testSidePaneOpensFromMoreFindsOnThePageAndCloses() throws {
        let app = try launch()
        go(app, to: "/long", heading: "Long Read")
        let window = app.windows.firstMatch.frame
        more(app, pick: "menu.sidePane")
        let pane = app.otherElements["sidePane"]
        XCTAssertTrue(pane.waitForExistence(timeout: 3))
        // About 30% at the trailing edge, at least 250 pt; the page keeps the rest.
        wait({ pane.frame.maxX >= window.maxX - 1 && pane.frame.width >= 249 && pane.frame.width < window.width * 0.45 },
             "the pane sits at the trailing edge, 30% wide (\(pane.frame))")
        let heading = app.webViews.staticTexts["Long Read"]
        XCTAssertLessThan(heading.frame.maxX, pane.frame.minX + 1, "the page is beside the pane, not under it")

        // Every segment has its name for VoiceOver, the selected one in words too.
        let picker = app.segmentedControls["sidePane.picker"]
        XCTAssertEqual((0..<3).map { picker.buttons.element(boundBy: $0).label }, ["Reader", "Find", "History"])

        // Find: a list of matches.
        app.segmentedControls["sidePane.picker"].buttons.element(boundBy: 1).tap()
        let field = app.descendants(matching: .any)["sidePane.findField"]
        XCTAssertTrue(field.waitForExistence(timeout: 2))
        field.tap()
        field.typeText("paragraph")
        let count = app.staticTexts["sidePane.findCount"]
        wait({ (count.label).contains("match") && !count.label.hasPrefix("No") }, "Find lists matches (\(count.label))")
        XCTAssertTrue(app.cells["sidePane.match.0"].waitForExistence(timeout: 2))
        app.cells["sidePane.match.0"].tap()

        // Closing gives the page its width back.
        app.buttons["sidePane.close"].tap()
        wait({ !pane.exists || !pane.isHittable }, "the pane closed")
        more(app, pick: "menu.sidePane")
        XCTAssertTrue(pane.waitForExistence(timeout: 3), "it opens again from More")
        app.buttons["more"].firstMatch.tap()
        let hide = app.buttons["menu.sidePane"]
        XCTAssertTrue(hide.waitForExistence(timeout: 3))
        XCTAssertEqual(hide.label, "Hide Side Pane")
        hide.tap()
        wait({ !pane.exists || !pane.isHittable }, "Hide Side Pane closes it")
    }

    func testHistoryAndFindOnPageOpenBesideThePage() throws {
        let app = try launch()
        go(app, to: "/a", heading: "Page A")
        more(app, pick: "menu.history")
        let pane = app.otherElements["sidePane"]
        XCTAssertTrue(pane.waitForExistence(timeout: 3), "History opens in the side pane, not a sheet")
        XCTAssertFalse(app.otherElements["historySheet"].exists)
        XCTAssertTrue(app.webViews.staticTexts["Page A"].exists, "the page stays on screen beside History")
        more(app, pick: "menu.find")
        XCTAssertTrue(app.descendants(matching: .any)["sidePane.findField"].waitForExistence(timeout: 3), "Find on Page opens the pane's Find")
    }

    /// History's and Find's search fields are one field in the pane: the same height, the same
    /// leading edge, and History's Clear… ends on the margin its field starts on.
    func testHistoryAndFindFieldsMatchAndClearKeepsTheMargin() throws {
        let app = try launch()
        go(app, to: "/a", heading: "Page A")
        more(app, pick: "menu.history")
        let pane = app.otherElements["sidePane"]
        XCTAssertTrue(pane.waitForExistence(timeout: 3))
        let historyField = pane.textFields["Search History"]
        XCTAssertTrue(historyField.waitForExistence(timeout: 5), "History has its search field")
        let clear = pane.buttons["Clear…"]
        XCTAssertTrue(clear.waitForExistence(timeout: 3))
        Thread.sleep(forTimeInterval: 0.6)
        let trailing = pane.frame.maxX - clear.frame.maxX
        XCTAssertEqual(trailing, 16, accuracy: 1.5, "Clear… ends on the pane's margin")
        attachEveryScreen("pane-history")
        let historyFrame = historyField.frame

        app.segmentedControls["sidePane.picker"].buttons.element(boundBy: 1).tap()
        let findField = app.descendants(matching: .any)["sidePane.findField"]
        XCTAssertTrue(findField.waitForExistence(timeout: 3))
        Thread.sleep(forTimeInterval: 0.4)
        // Both text fields sit after a magnifying glass inside a 36 pt capsule 16 pt from the edge.
        XCTAssertEqual(findField.frame.minX, historyFrame.minX, accuracy: 2, "the two fields' text starts at the same place")
        XCTAssertEqual(findField.frame.midY, historyFrame.midY, accuracy: 2, "the two fields sit at the same height")
        attachEveryScreen("pane-find")
    }

    /// Book pose (the Duo partly open, the fold between the page and the pane): the pane's paper
    /// runs from the page's edge across the fold, and its controls keep off the fold. Skips while
    /// the screen is flat (`scripts/duo-fold.sh <sim> "Partially Open"`).
    func testBookPosePanePaperRunsToThePage() throws {
        let app = try launch()
        go(app, to: "/a", heading: "Page A")
        more(app, pick: "menu.history")
        let pane = app.otherElements["sidePane"]
        XCTAssertTrue(pane.waitForExistence(timeout: 3))
        Thread.sleep(forTimeInterval: 0.8)
        let page = app.webViews.firstMatch
        let picker = app.segmentedControls["sidePane.picker"]
        XCTAssertLessThanOrEqual(pane.frame.minX, page.frame.maxX + 1, "no blank column between the page and the pane's paper")
        let inset = picker.frame.minX - pane.frame.minX
        // The job that set the fold says so (`TEST_RUNNER_PLAIN_BOOK_POSE=1`): then a missing
        // inset fails. Without it the test skips on a flat screen.
        if ProcessInfo.processInfo.environment["PLAIN_BOOK_POSE"] != "1" {
            try XCTSkipUnless(inset > 30, "needs the Duo partly open (the pane's controls start \(Int(inset)) pt in)")
        }
        XCTAssertGreaterThan(inset, 30, "the pane's controls start after the fold")
        XCTAssertGreaterThanOrEqual(app.buttons["sidePane.close"].frame.maxX, pane.frame.maxX - 8, "close stays at the trailing edge")
        attachEveryScreen("pane-book-pose")
    }

    func testReaderShowsThePagesArticleBesideIt() throws {
        let app = try launch()
        go(app, to: "/article", heading: "The Quiet Page")
        more(app, pick: "menu.sidePane")
        app.segmentedControls["sidePane.picker"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.webViews["sidePane.readerView"].waitForExistence(timeout: 10), "the article shows in the pane")
    }

    func testNewWindowOpensASecondSceneAndTheTabsMenuSwitches() throws {
        let app = try launch()
        go(app, to: "/a", heading: "Page A")
        // The tabs menu's New Window (the link menu's Open in New Window is the same request; its
        // live preview keeps XCTest waiting for idle, so it is checked in LinkMenuRulesTests).
        app.buttons["tabs"].firstMatch.press(forDuration: 1.0)
        let open = app.buttons["menu.newWindow"]
        try XCTSkipUnless(open.waitForExistence(timeout: 3), "the system takes no new window here")
        open.tap()
        // The new window opens on search; the system puts it over the first (or beside it in
        // Split View).
        let field = app.textFields["searchField"]
        wait({ field.exists && field.hasKeyboardFocus && !app.webViews.staticTexts["Page A"].exists }, timeout: 10,
             "the new window opened on search")
        field.typeText(server.address("/b") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitForExistence(timeout: 10), "the new window loads its own page")
        // More lists the other window (the tabs menu too, once this window has a second tab).
        app.buttons["more"].firstMatch.tap()
        let others = app.buttons["menu.otherWindows"]
        XCTAssertTrue(others.waitForExistence(timeout: 3), "More lists the other windows")
        others.tap()
        let first = app.buttons["menu.window.0"]
        XCTAssertTrue(first.waitForExistence(timeout: 3), "the first window is in the list")
        first.tap()
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitForExistence(timeout: 10), "the first window came forward")
    }

    /// Walks two windows for screenshots taken from outside (`simctl io screenshot`, the inner
    /// display): it pauses in each state. Runs on request only (`TEST_RUNNER_PLAIN_CAPTURE=1`).
    func testCaptureTwoWindows() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = try launch()
        go(app, to: "/article", heading: "The Quiet Page")
        app.buttons["tabs"].firstMatch.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["menu.newWindow"].waitForExistence(timeout: 3))
        sleep(4)  // capture: the tabs menu with New Window
        app.buttons["menu.newWindow"].tap()
        let field = app.textFields["searchField"]
        wait({ field.exists && field.hasKeyboardFocus && !app.webViews.staticTexts["The Quiet Page"].exists }, timeout: 10,
             "the new window opened on search")
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitForExistence(timeout: 10))
        sleep(4)  // capture: the second window
        app.buttons["more"].firstMatch.tap()
        app.buttons["menu.otherWindows"].tap()
        XCTAssertTrue(app.buttons["menu.window.0"].waitForExistence(timeout: 3))
        sleep(4)  // capture: Other Windows
        app.buttons["menu.window.0"].tap()
        XCTAssertTrue(app.webViews.staticTexts["The Quiet Page"].waitForExistence(timeout: 10))
        sleep(4)  // capture: back in the first window
    }

    /// A swipe toward the edge on a Messages row shows the row's leading actions; the pane stays
    /// (it closed the whole pane, final batch 2026-12-06). Elsewhere on the pane the swipe closes it.
    func testARowsSwipeTowardTheEdgeKeepsThePane() throws {
        continueAfterFailure = false
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "list"]
        app.launch()
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        XCTAssertTrue(list.waitForExistence(timeout: 30))
        try XCTSkipUnless(app.windows.firstMatch.frame.width >= 600, "needs the Duo's inner screen, where Messages is the side pane")
        if app.keyboards.firstMatch.exists {
            app.closeSearchSheet()
            RunLoop.current.run(until: Date().addingTimeInterval(1))
        }
        let row = app.descendants(matching: .any).matching(identifier: "messages.row").element(boundBy: 0)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.swipeRight()
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertTrue(list.exists && list.isHittable, "the pane stays open")
        // Its leading actions: Pin or Unpin, Mark Read or Mark Unread.
        let leading = app.buttons.matching(NSPredicate(format: "label IN %@", ["Pin", "Unpin", "Mark Read", "Mark Unread"])).firstMatch
        XCTAssertTrue(leading.waitForExistence(timeout: 3) && leading.isHittable, "the row's leading actions show")
        // The capture's order: the other way, a tap that puts the actions away, then this way again.
        app.putRowActionsAway(row, in: list, leading: true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        app.swipeRow(row, in: list, leading: false)
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertTrue(list.exists && list.isHittable, "the pane stays open after the trailing swipe")
        app.putRowActionsAway(row, in: list, leading: false)
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        XCTAssertTrue(list.exists && list.isHittable, "the pane stays open after the tap")
        app.swipeRow(row, in: list, leading: true)
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertTrue(list.exists && list.isHittable, "the pane stays open after the second leading swipe")
        XCTAssertTrue(leading.waitForExistence(timeout: 3) && leading.isHittable, "the row's leading actions show again")
    }

    /// The pane's seam is the divider along its whole length, over a row too (iPadOS: a column's
    /// divider is grabbed anywhere on it): a drag from there toward the edge closes the pane,
    /// while the row's own swipe starts inside it.
    func testADragFromTheSeamOverARowClosesThePane() throws {
        continueAfterFailure = false
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "list"]
        app.launch()
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        XCTAssertTrue(list.waitForExistence(timeout: 30))
        try XCTSkipUnless(app.windows.firstMatch.frame.width >= 600, "needs the Duo's inner screen, where Messages is the side pane")
        if app.keyboards.firstMatch.exists {
            app.closeSearchSheet()
            RunLoop.current.run(until: Date().addingTimeInterval(1))
        }
        let row = app.descendants(matching: .any).matching(identifier: "messages.row").element(boundBy: 0)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        // On the seam (the divider's handle's x), at the row's height.
        let divider = app.descendants(matching: .any)["sidePane.divider"].firstMatch
        XCTAssertTrue(divider.waitForExistence(timeout: 3), "the divider is on the seam")
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: divider.frame.midX, dy: row.frame.midY))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: list.frame.width - 60, dy: 0)),
                    withVelocity: XCUIGestureVelocity(700), thenHoldForDuration: 0.4)
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !list.exists || !list.isHittable }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [closed], timeout: 5), .completed,
                       "a drag from the seam closes the pane (row \(row.frame), divider \(divider.frame), \(app.windows.firstMatch.identifier))")
    }
}
