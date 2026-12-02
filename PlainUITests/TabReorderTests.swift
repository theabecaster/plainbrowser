import XCTest

/// Drag to reorder in the Duo's tab strip: across other tabs and quick drags one after another,
/// among the regular tabs and then among the private ones. The strip lists one mode's tabs
/// (docs/state-rules.md, "Tab Layout Above, private (wide)"), so a drag never crosses the lists:
/// each part checks that the strip still lists that mode's tabs, every one once.
/// TestFlight 2611280102 crashed here ("holding a tab and moved it around").
///
/// Needs the iPhone Duo simulator unfolded (`scripts/duo-fold.sh <sim> Open`); elsewhere it skips.
@MainActor
final class TabReorderTests: XCTestCase {
    private var server: TestServer!

    private func launch() throws -> XCUIApplication {
        continueAfterFailure = false
        // Six pages typed and a dozen held drags: over the default allowance on a slow simulator.
        executionTimeAllowance = 300
        server = try TestServer()
        try server.start()
        addTeardownBlock { [server] in server?.stop() }
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore"]
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitForExistence(timeout: 5))
        try XCTSkipUnless(app.windows.firstMatch.frame.width >= 900, "needs the Duo's inner screen (window is \(Int(app.windows.firstMatch.frame.width)) pt wide)")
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

    private func tabsMenu(_ app: XCUIApplication, pick item: String) {
        let tabs = app.buttons["tabs"]
        XCTAssertTrue(tabs.waitForExistence(timeout: 2))
        tabs.press(forDuration: 1.0)
        let action = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", item)).firstMatch
        XCTAssertTrue(action.waitForExistence(timeout: 3), "\"\(item)\" is not in the tabs menu")
        action.tap()
    }

    private func stripTabs(_ app: XCUIApplication) -> XCUIElementQuery {
        app.otherElements["tabStrip"].descendants(matching: .any).matching(identifier: "stripTab")
    }

    private func tab(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        stripTabs(app).matching(NSPredicate(format: "label == %@", title)).firstMatch
    }

    /// The strip's titles left to right, once all `count` tabs are where they settle.
    private func order(_ app: XCUIApplication, count: Int) -> [String] {
        var last: [String] = []
        for _ in 0..<15 {
            let now = stripTabs(app).allElementsBoundByIndex.sorted { $0.frame.minX < $1.frame.minX }.map(\.label)
            if now.count == count, now == last { return now }
            last = now
            Thread.sleep(forTimeInterval: 0.3)
        }
        return last
    }

    /// Holds `title`'s tab, then moves it past `target`'s middle, to its far edge, and lets go.
    /// Resting on a tab's middle would make one split with it (`StripSplitDragTests`).
    private func drag(_ app: XCUIApplication, _ title: String, onto target: String, hold: TimeInterval = 0.8,
                      velocity: XCUIGestureVelocity = .default, settle: TimeInterval = 0.4) {
        let from = tab(app, title), to = tab(app, target)
        XCTAssertTrue(from.waitForExistence(timeout: 3), "\(title) is not in the strip")
        XCTAssertTrue(to.exists, "\(target) is not in the strip")
        let edge: CGFloat = to.frame.midX > from.frame.midX ? 0.92 : 0.08
        from.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: hold, thenDragTo: to.coordinate(withNormalizedOffset: CGVector(dx: edge, dy: 0.5)),
                   withVelocity: velocity, thenHoldForDuration: settle)
    }

    private func assertAlive(_ app: XCUIApplication, _ step: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(app.state, .runningForeground, "Plain stopped after: \(step)", file: file, line: line)
    }

    private let regular = ["Plain Test A", "Plain Test B", "Plain Test C"]
    /// A private tab's label says so ("Private, <title>").
    private let privateTitles = ["Private, Plain Long Read", "Private, Plain Files", "Private, Plain Test A"]

    /// The strip lists exactly `titles` (one mode's tabs), every tab once, in any order.
    private func assertLists(_ app: XCUIApplication, _ titles: [String], _ step: String, file: StaticString = #filePath, line: UInt = #line) {
        let shown = order(app, count: titles.count)
        XCTAssertEqual(shown.sorted(), titles.sorted(), "after \(step): \(shown)", file: file, line: line)
    }

    private func waitForStrip(_ app: XCUIApplication, toList titles: [String], file: StaticString = #filePath, line: UInt = #line) {
        let listed = NSPredicate { _, _ in self.stripTabs(app).allElementsBoundByIndex.map(\.label).sorted() == titles.sorted() }
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: listed, object: nil)], timeout: 8), .completed,
                       "the strip lists \(titles)", file: file, line: line)
    }

    private func waitForPill(_ app: XCUIApplication, toShow path: String, file: StaticString = #filePath, line: UInt = #line) {
        let pill = app.buttons["addressPill"]
        let shows = NSPredicate { _, _ in (pill.value as? String)?.hasSuffix(path) == true }
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: shows, object: nil)], timeout: 5), .completed,
                       "the page at \(path) shows", file: file, line: line)
    }

    func testDraggingStripTabsAcrossOthersKeepsPlainRunningInEachMode() throws {
        let app = try launch()
        go(app, to: "/a", heading: "Page A")
        tabsMenu(app, pick: "New Tab")
        go(app, to: "/b", heading: "Page B")
        tabsMenu(app, pick: "New Tab")
        go(app, to: "/c", heading: "Page C")
        waitForStrip(app, toList: regular)
        XCTAssertEqual(order(app, count: regular.count), regular)

        // Across the others, to the end of the list, and back.
        drag(app, "Plain Test A", onto: "Plain Test C")
        assertAlive(app, "A onto C")
        assertLists(app, regular, "A onto C")
        XCTAssertNotEqual(order(app, count: regular.count).first, "Plain Test A", "A moved along")
        drag(app, "Plain Test C", onto: order(app, count: regular.count)[0])
        assertAlive(app, "C to the front")
        assertLists(app, regular, "C to the front")
        XCTAssertEqual(order(app, count: regular.count).first, "Plain Test C", "C is first")

        // Quick drags, one straight after another.
        for (index, step) in [("Plain Test A", "Plain Test B"), ("Plain Test B", "Plain Test C"), ("Plain Test C", "Plain Test A")].enumerated() {
            // A short hover before letting go: a release with no hover at all can leave the
            // simulator's drag session waiting, so XCTest never sees the app idle.
            drag(app, step.0, onto: step.1, hold: 0.6, velocity: .fast, settle: 0.15)
            assertAlive(app, "quick drag \(index + 1)")
        }
        assertLists(app, regular, "quick drags")

        // The strip still switches tabs.
        tab(app, "Plain Test B").tap()
        waitForPill(app, toShow: "/b")

        // The private tabs: the strip lists them alone (no regular tab to drag onto, none joins).
        tabsMenu(app, pick: "New Private Tab")
        go(app, to: "/long", heading: "Long Read")
        tabsMenu(app, pick: "New Private Tab")
        go(app, to: "/files", heading: "Files")
        tabsMenu(app, pick: "New Private Tab")
        go(app, to: "/a", heading: "Page A")
        waitForStrip(app, toList: privateTitles)
        XCTAssertEqual(order(app, count: privateTitles.count), privateTitles)
        drag(app, "Private, Plain Long Read", onto: "Private, Plain Test A")
        assertAlive(app, "private across the others")
        assertLists(app, privateTitles, "private across the others")
        XCTAssertNotEqual(order(app, count: privateTitles.count).first, "Private, Plain Long Read", "Long Read moved along")
        for (index, step) in [("Private, Plain Files", "Private, Plain Long Read"), ("Private, Plain Test A", "Private, Plain Files")].enumerated() {
            drag(app, step.0, onto: step.1, hold: 0.6, velocity: .fast, settle: 0.15)
            assertAlive(app, "quick private drag \(index + 1)")
        }
        assertLists(app, privateTitles, "quick private drags")
        tab(app, "Private, Plain Files").tap()
        waitForPill(app, toShow: "/files")
    }
}
