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
        try skipUnlessAWideWindowIsPossible()
        continueAfterFailure = false
        if server == nil {
            server = try startTestServer()
        }
        let app = XCUIApplication.isolated()
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
        let width = app.windows.firstMatch.frame.width
        try XCTSkipUnless(width >= 600, "needs the Duo's inner screen (window is \(Int(width)) pt wide)")
        return app
    }

    /// More, then `item`.
    private func more(_ app: XCUIApplication, pick item: String, file: StaticString = #filePath, line: UInt = #line) {
        app.buttons["more"].firstMatch.tap()
        let action = app.buttons[item]
        XCTAssertTrue(action.waitFor(timeout: 3), "\"\(item)\" is not in More", file: file, line: line)
        action.tap()
    }

    private func wait(_ condition: @escaping () -> Bool, timeout: TimeInterval = 5, _ message: String,
                      file: StaticString = #filePath, line: UInt = #line) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(fastWait(for: [expectation], timeout: timeout), .completed, message, file: file, line: line)
    }

    func testSidePaneOpensFromMoreFindsOnThePageAndCloses() throws {
        let app = try launch()
        app.go(to: server.address("/long"), heading: "Long Read")
        let window = app.windows.firstMatch.frame
        more(app, pick: "menu.sidePane")
        let pane = app.otherElements["sidePane"]
        XCTAssertTrue(pane.waitFor(timeout: 3))
        // About 30% at the trailing edge, at least 250 pt; the page keeps the rest.
        wait({ pane.frame.maxX >= window.maxX - 1 && pane.frame.width >= 249 && pane.frame.width < window.width * 0.45 },
             "the pane sits at the trailing edge, 30% wide (\(pane.frame))")
        let heading = app.webViews.staticTexts["Long Read"]
        XCTAssertLessThan(heading.frame.maxX, pane.frame.minX + 1, "the page is beside the pane, not under it")

        // Every segment has its name for VoiceOver, the selected one in words too.
        let picker = app.descendants(matching: .any)["sidePane.picker"].firstMatch
        XCTAssertEqual((0..<3).map { picker.buttons.element(boundBy: $0).label }, ["Reader", "Find", "History"])

        // Find: a list of matches.
        app.descendants(matching: .any)["sidePane.picker"].firstMatch.buttons.element(boundBy: 1).tap()
        let field = app.descendants(matching: .any)["sidePane.findField"]
        XCTAssertTrue(field.waitFor(timeout: 2))
        field.tap()
        field.typeText("paragraph")
        let count = app.staticTexts["sidePane.findCount"]
        wait({ (count.label).contains("match") && !count.label.hasPrefix("No") }, "Find lists matches (\(count.label))")
        XCTAssertTrue(app.cells["sidePane.match.0"].waitFor(timeout: 2))
        app.cells["sidePane.match.0"].tap()

        // Closing gives the page its width back.
        app.buttons["sidePane.close"].tap()
        wait({ !pane.exists }, "the pane closed")
        more(app, pick: "menu.sidePane")
        XCTAssertTrue(pane.waitFor(timeout: 3), "it opens again from More")
        app.buttons["more"].firstMatch.tap()
        let hide = app.buttons["menu.sidePane"]
        XCTAssertTrue(hide.waitFor(timeout: 3))
        XCTAssertEqual(hide.label, "Hide Side Pane")
        hide.tap()
        wait({ !pane.exists }, "Hide Side Pane closes it")
    }

    /// Show the page (owner, 2026-12-10): with the pane over the whole width, an address typed in
    /// the bar brings its page into view: the pane steps back to its width beside it.
    func testAnAddressTypedUnderFullWidthShowsThePage() throws {
        let app = try launch()
        app.go(to: server.address("/a"), heading: "Page A")
        let window = app.windows.firstMatch.frame
        more(app, pick: "menu.sidePane")
        let pane = app.otherElements["sidePane"]
        XCTAssertTrue(pane.waitFor(timeout: 3))
        let expand = app.buttons["sidePane.expand"].firstMatch
        XCTAssertTrue(expand.waitFor(timeout: 3))
        expand.tap()
        wait({ expand.label == "Show Page" && abs(pane.frame.width - window.width) <= 1 }, "the pane took the whole width (\(pane.frame))")
        attachEveryScreen("show-page-1-full-width")

        app.buttons["addressPill"].firstMatch.tap()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 3))
        field.typeText(server.address("/b") + "\n")

        wait({ expand.label == "Full Width" && pane.frame.width < window.width * 0.6 }, "the pane stepped back beside the page (\(pane.frame))")
        let heading = app.webViews.staticTexts["Page B"]
        wait({ heading.exists && heading.isHittable && heading.frame.maxX <= pane.frame.minX + 1 }, "Page B shows beside the pane")
        pane.waitForStableFrame()
        attachEveryScreen("show-page-2-page-back")
    }

    /// A page with no article: the pane never opens on Reader (it could only say it has nothing);
    /// it opens on Find, and Reader's segment is dimmed, its state saying it cannot read this page.
    func testThePaneOpensOnAToolThatWorksForThePage() throws {
        let app = try launch()
        app.go(to: server.address("/a"), heading: "Page A")
        more(app, pick: "menu.sidePane")
        let pane = app.otherElements["sidePane"]
        XCTAssertTrue(pane.waitFor(timeout: 3))
        let reader = app.buttons["sidePane.section.reader"].firstMatch
        wait({ reader.exists && !reader.isEnabled }, "Reader is dimmed on a page with no article")
        XCTAssertTrue(app.descendants(matching: .any)["sidePane.findField"].waitFor(timeout: 3), "the pane opened on Find")
        XCTAssertFalse(app.staticTexts["This page has no article to read."].exists, "no empty Reader")
        // At rest, not a frame of the slide in: the whole header row is on screen, Close included.
        pane.waitForStableFrame()
        let close = app.buttons["sidePane.close"].firstMatch
        XCTAssertTrue(close.exists && close.isHittable, "the pane's Close is on screen")
        let width = pane.frame.width
        attachEveryScreen("pane-reader-1-no-article")

        // A page with an article: Reader comes back by itself, its segment no longer dimmed.
        app.go(to: server.address("/article"), heading: "The Quiet Page")
        wait({ reader.isEnabled }, "Reader is offered again on a page with an article")
        XCTAssertTrue(app.descendants(matching: .any)["sidePane.readerView"].waitFor(timeout: 10), "the pane went back to Reader")
        pane.waitForStableFrame()
        XCTAssertTrue(close.exists && close.isHittable, "the pane's Close is on screen")
        XCTAssertEqual(pane.frame.width, width, accuracy: 1, "the pane keeps its width between the tools")
        attachEveryScreen("pane-reader-2-article")
    }

    func testHistoryAndFindOnPageOpenBesideThePage() throws {
        let app = try launch()
        app.go(to: server.address("/a"), heading: "Page A")
        more(app, pick: "menu.history")
        let pane = app.otherElements["sidePane"]
        XCTAssertTrue(pane.waitFor(timeout: 3), "History opens in the side pane, not a sheet")
        XCTAssertFalse(app.otherElements["historySheet"].exists)
        XCTAssertTrue(app.webViews.staticTexts["Page A"].exists, "the page stays on screen beside History")
        more(app, pick: "menu.find")
        XCTAssertTrue(app.descendants(matching: .any)["sidePane.findField"].waitFor(timeout: 3), "Find on Page opens the pane's Find")
    }

    /// History's and Find's search fields are one field in the pane: the same height, the same
    /// leading edge, and History's Clear… ends on the margin its field starts on.
    func testHistoryAndFindFieldsMatchAndClearKeepsTheMargin() throws {
        let app = try launch()
        app.go(to: server.address("/a"), heading: "Page A")
        more(app, pick: "menu.history")
        let pane = app.otherElements["sidePane"]
        XCTAssertTrue(pane.waitFor(timeout: 3))
        let historyField = pane.textFields["Search History"]
        XCTAssertTrue(historyField.waitFor(timeout: 5), "History has its search field")
        let clear = pane.buttons["Clear…"]
        XCTAssertTrue(clear.waitFor(timeout: 3))
        clear.waitForStableFrame()
        let trailing = pane.frame.maxX - clear.frame.maxX
        XCTAssertEqual(trailing, 16, accuracy: 1.5, "Clear… ends on the pane's margin")
        attachEveryScreen("pane-history")
        let historyFrame = historyField.frame

        app.descendants(matching: .any)["sidePane.picker"].firstMatch.buttons.element(boundBy: 1).tap()
        let findField = app.descendants(matching: .any)["sidePane.findField"]
        XCTAssertTrue(findField.waitFor(timeout: 3))
        findField.waitForStableFrame()
        // Both text fields sit after a magnifying glass inside a 36 pt capsule 16 pt from the edge.
        XCTAssertEqual(findField.frame.minX, historyFrame.minX, accuracy: 2, "the two fields' text starts at the same place")
        XCTAssertEqual(findField.frame.midY, historyFrame.midY, accuracy: 2, "the two fields sit at the same height")
        attachEveryScreen("pane-find")
    }

    func testReaderShowsThePagesArticleBesideIt() throws {
        let app = try launch()
        app.go(to: server.address("/article"), heading: "The Quiet Page")
        more(app, pick: "menu.sidePane")
        // The pane at rest first: while it slides its controls take no touch (b91: a tap on the
        // moving Reader landed as the pane went on, on Messages).
        let pane = app.otherElements["sidePane"]
        XCTAssertTrue(pane.waitFor(timeout: 3))
        pane.waitForStableFrame()
        app.descendants(matching: .any)["sidePane.picker"].firstMatch.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.webViews["sidePane.readerView"].waitFor(timeout: 10), "the article shows in the pane")
    }

    func testNewWindowOpensASecondSceneAndTheTabsMenuSwitches() throws {
        let app = try launch()
        app.go(to: server.address("/a"), heading: "Page A")
        // The tabs menu's New Window (the link menu's Open in New Window is the same request; its
        // live preview keeps XCTest waiting for idle, so it is checked in LinkMenuRulesTests).
        app.openTabsMenu()
        let open = app.buttons["menu.newWindow"]
        try XCTSkipUnless(open.waitFor(timeout: 3), "the system takes no new window here")
        open.tap()
        // The new window opens on search; the system puts it over the first (or beside it in
        // Split View).
        let field = app.textFields["searchField"]
        wait({ field.exists && field.hasKeyboardFocus && !app.webViews.staticTexts["Page A"].exists }, timeout: 10,
             "the new window opened on search")
        field.typeText(server.address("/b") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 10), "the new window loads its own page")
        // More lists the other window (the tabs menu too, once this window has a second tab).
        app.buttons["more"].firstMatch.tap()
        let others = app.buttons["menu.otherWindows"]
        XCTAssertTrue(others.waitFor(timeout: 3), "More lists the other windows")
        others.tap()
        let first = app.buttons["menu.window.0"]
        XCTAssertTrue(first.waitFor(timeout: 3), "the first window is in the list")
        first.tap()
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 10), "the first window came forward")
    }

    /// Walks two windows for screenshots taken from outside (`simctl io screenshot`, the inner
    /// display): it pauses in each state. Runs on request only (`TEST_RUNNER_PLAIN_CAPTURE=1`).
    func testCaptureTwoWindows() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = try launch()
        app.go(to: server.address("/article"), heading: "The Quiet Page")
        app.openTabsMenu()
        XCTAssertTrue(app.buttons["menu.newWindow"].waitFor(timeout: 3))
        // Held for an outside capture: the tabs menu with New Window
        pause(4)
        app.buttons["menu.newWindow"].tap()
        let field = app.textFields["searchField"]
        wait({ field.exists && field.hasKeyboardFocus && !app.webViews.staticTexts["The Quiet Page"].exists }, timeout: 10,
             "the new window opened on search")
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 10))
        // Held for an outside capture: the second window
        pause(4)
        app.buttons["more"].firstMatch.tap()
        app.buttons["menu.otherWindows"].tap()
        XCTAssertTrue(app.buttons["menu.window.0"].waitFor(timeout: 3))
        // Held for an outside capture: Other Windows
        pause(4)
        app.buttons["menu.window.0"].tap()
        XCTAssertTrue(app.webViews.staticTexts["The Quiet Page"].waitFor(timeout: 10))
        // Held for an outside capture: back in the first window
        pause(4)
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
        app.swipeRow(row, towardTrailing: true)
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertTrue(app.showsInWindow(list), "the pane stays open")
        // Its leading actions: Pin or Unpin, Mark Read or Mark Unread.
        let leading = app.buttons.matching(NSPredicate(format: "label IN %@", ["Pin", "Unpin", "Mark Read", "Mark Unread"])).firstMatch
        XCTAssertTrue(leading.waitForExistence(timeout: 3) && app.showsInWindow(leading), "the row's leading actions show")
        // The capture's order: the other way, a tap that puts the actions away, then this way again.
        app.putRowActionsAway(row, in: list, leading: true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        app.swipeRow(row, towardTrailing: false)
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertTrue(app.showsInWindow(list), "the pane stays open after the trailing swipe")
        app.putRowActionsAway(row, in: list, leading: false)
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        XCTAssertTrue(app.showsInWindow(list), "the pane stays open after the tap")
        app.swipeRow(row, towardTrailing: true)
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertTrue(app.showsInWindow(list), "the pane stays open after the second leading swipe")
        XCTAssertTrue(leading.waitForExistence(timeout: 3) && app.showsInWindow(leading), "the row's leading actions show again")
        // The check can fail: closed, the pane's list is gone from the window.
        app.putRowActionsAway(row, in: list, leading: true)
        app.tapMiddle(of: app.buttons["bar.messages"].firstMatch)
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !app.showsInWindow(list) }, object: nil)
        XCTAssertEqual(fastWait(for: [closed], timeout: 5), .completed, "closed, the pane's list no longer shows")
    }
}
