import XCTest

/// Finding an open tab (docs/decisions.md, "Find an open tab"): "Switch to Tab" rows in the
/// address bar, and Search Tabs over the switcher (open tabs, then archived ones). Pages come from
/// the local TestServer ("Plain Test A", "Plain Test B", "Plain Test C").
@MainActor
final class TabSearchTests: XCTestCase {
    private var server: TestServer!
    /// Eight days: past every archive interval up to a week (the default is a day).
    private static let weekAway = ["-PlainAwayOffset", "691200"]

    private func launch(_ arguments: [String] = []) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil {
            server = try startTestServer()
        }
        let app = XCUIApplication.introSeen()
        app.launchArguments += arguments
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        return app
    }

    private func field(_ app: XCUIApplication) -> XCUIElement { app.textFields["searchField"] }

    /// Opens the field (if it is not up) and types `text` into it.
    private func type(_ app: XCUIApplication, _ text: String) {
        let field = field(app)
        if !(field.exists && field.hasKeyboardFocus) {
            let pill = app.buttons["addressPill"]
            XCTAssertTrue(pill.waitFor(timeout: 3))
            pill.tap()
            XCTAssertTrue(field.waitFor(timeout: 3))
            field.waitForStableFrame()
        }
        field.typeText(text)
    }

    private func go(_ app: XCUIApplication, to path: String, heading: String) {
        type(app, server.address(path) + "\n")
        XCTAssertTrue(app.webViews.staticTexts[heading].waitFor(timeout: 10), "page \"\(heading)\" did not show")
    }

    /// Picks `item` from the tabs button's menu (a long press).
    private func tabsMenu(_ app: XCUIApplication, pick item: String) {
        let tabs = app.buttons["tabs"]
        XCTAssertTrue(tabs.waitFor(timeout: 3))
        tabs.press(forDuration: 1.0)
        let inMenu = NSPredicate(
            format: "label BEGINSWITH %@ AND NOT (identifier IN %@)", item, ["tabStrip.newTab", "sideTabs.newTab"]
        )
        let action = app.buttons.matching(inMenu).firstMatch
        XCTAssertTrue(action.waitFor(timeout: 3), "\"\(item)\" is not in the tabs menu")
        action.tap()
    }

    private func openGallery(_ app: XCUIApplication) -> XCUIElement {
        let tabs = app.buttons["tabs"]
        XCTAssertTrue(tabs.waitFor(timeout: 3))
        let gallery = app.scrollViews["tabGallery"]
        for _ in 0..<2 {
            tabs.tap()
            if gallery.waitFor(timeout: 3) { break }
        }
        XCTAssertTrue(gallery.exists, "the switcher opened")
        // The zoom lands before the bar's controls take touches.
        pause(0.8)
        return gallery
    }

    private func cardCount(_ app: XCUIApplication) -> Int {
        app.descendants(matching: .any).matching(identifier: "tabCard").count
    }

    /// The switcher's More → Search Tabs; returns the sheet's field, focused.
    private func openSearchTabs(_ app: XCUIApplication) -> XCUIElement {
        let more = app.buttons["galleryMenu"]
        XCTAssertTrue(more.waitFor(timeout: 3))
        more.tap()
        let item = app.buttons["gallery.searchTabs"]
        XCTAssertTrue(item.waitFor(timeout: 3), "More offers Search Tabs")
        item.tap()
        let sheet = app.otherElements["tabSearchSheet"]
        XCTAssertTrue(sheet.waitFor(timeout: 4), "the Search Tabs sheet opened")
        let field = app.searchFields["tabSearchField"]
        XCTAssertTrue(field.waitFor(timeout: 3))
        let focused = NSPredicate { _, _ in field.hasKeyboardFocus }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: focused, object: nil)], timeout: 3), .completed,
                       "the field has the keyboard as the sheet opens")
        return field
    }

    /// Two regular tabs: Page A, then Page B on screen.
    private func twoTabs(_ app: XCUIApplication) {
        go(app, to: "/a", heading: "Page A")
        tabsMenu(app, pick: "New Tab")
        go(app, to: "/b", heading: "Page B")
    }

    // MARK: Address bar

    /// Typing an open tab's title offers "Switch to Tab"; a tap shows that tab and opens nothing
    /// new. The tab on screen is never offered.
    func testSwitchToAnOpenTabFromTheAddressBar() throws {
        let app = try launch()
        twoTabs(app)
        type(app, "Plain Test")
        let row = app.buttons["suggestion.tab.0"]
        XCTAssertTrue(row.waitFor(timeout: 3), "a Switch to Tab row shows")
        XCTAssertEqual(row.label, "Plain Test A", "it is page A's tab, never the one on screen")
        XCTAssertTrue((row.value as? String)?.hasPrefix("Switch to Tab") == true)
        XCTAssertFalse(app.buttons["suggestion.tab.1"].exists, "page B is on screen: not offered")
        mark("switch row tap")
        row.tap()
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 5), "page A's tab shows")
        _ = openGallery(app)
        XCTAssertEqual(cardCount(app), 2, "no tab was added")
    }

    /// Typing an already-open page's address in a fresh New Tab and picking "Switch to Tab" shows
    /// that page, closes the untouched empty tab, and moves the switcher's selection to it.
    func testSwitchToAnOpenTabFromANewTabMovesTheSelection() throws {
        let app = try launch()
        go(app, to: "/a", heading: "Page A")
        tabsMenu(app, pick: "New Tab")
        let searchField = field(app)
        let focused = NSPredicate { _, _ in searchField.exists && searchField.hasKeyboardFocus }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: focused, object: nil)], timeout: 3), .completed,
                       "the new tab's field has the keyboard")
        searchField.waitForStableFrame()
        searchField.typeText(server.address("/a"))
        let row = app.buttons["suggestion.tab.0"]
        XCTAssertTrue(row.waitFor(timeout: 3), "a Switch to Tab row shows")
        XCTAssertEqual(row.label, "Plain Test A")
        XCTAssertTrue((row.value as? String)?.hasPrefix("Switch to Tab") == true)
        mark("switch row tap")
        row.tap()
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 5), "page A's tab shows")
        let gallery = openGallery(app)
        XCTAssertEqual(cardCount(app), 1, "the empty New Tab closed")
        let card = gallery.descendants(matching: .any).matching(identifier: "tabCard")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Plain Test A")).firstMatch
        XCTAssertTrue(card.waitFor(timeout: 3), "page A's card shows")
        XCTAssertTrue(card.isSelected, "page A's card is selected")
    }

    /// Private tabs never show in a regular field, and a private field offers only private tabs.
    func testPrivateAndRegularTabsNeverMeetInTheAddressBar() throws {
        let app = try launch()
        twoTabs(app)
        tabsMenu(app, pick: "New Private Tab")
        go(app, to: "/c", heading: "Page C")
        tabsMenu(app, pick: "New Private Tab")
        // A private field: page C's private tab, never the regular A or B.
        type(app, "Plain Test")
        let row = app.buttons["suggestion.tab.0"]
        XCTAssertTrue(row.waitFor(timeout: 3))
        XCTAssertEqual(row.label, "Plain Test C")
        XCTAssertFalse(app.buttons["suggestion.tab.1"].exists, "regular tabs stay out of private")
        // Back to a regular tab: page C is never offered there.
        app.buttons["search.close"].firstMatch.tap()
        let gallery = openGallery(app)
        app.buttons["galleryRegular"].tap()
        let card = app.descendants(matching: .any).matching(identifier: "tabCard")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Plain Test B")).firstMatch
        XCTAssertTrue(card.waitFor(timeout: 3))
        card.tap()
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 4))
        type(app, "Plain Test C")
        // Proves no row appears: nothing to wait for.
        pause(1)
        XCTAssertFalse(app.buttons["suggestion.tab.0"].exists, "a private tab never shows in a regular field")
    }

    // MARK: The switcher

    /// More → Search Tabs: typing lists the open tab; a tap opens it from its card.
    func testSearchTabsInTheSwitcherOpensAnOpenTab() throws {
        let app = try launch()
        twoTabs(app)
        let gallery = openGallery(app)
        let field = openSearchTabs(app)
        XCTAssertTrue(app.otherElements["sheetEmptyState"].exists || app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Find an open or archived tab")).firstMatch.exists, "it says what it finds")
        field.typeText("test a")
        let row = app.buttons.matching(identifier: "tabSearch.open").firstMatch
        XCTAssertTrue(row.waitFor(timeout: 3))
        XCTAssertTrue(row.label.hasPrefix("Plain Test A"))
        XCTAssertEqual(app.buttons.matching(identifier: "tabSearch.open").count, 1)
        mark("sheet row tap")
        row.tap()
        XCTAssertTrue(app.otherElements["tabSearchSheet"].waitForNonExistence(timeout: 4))
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 4), "the card opened")
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 5))
    }

    /// An archived tab is found after the open ones, and a tap brings it back and opens it.
    func testSearchTabsFindsAndRestoresAnArchivedTab() throws {
        var app = try launch(["-PlainTestStore", "-PlainResetStore"])
        twoTabs(app)
        tabsMenu(app, pick: "New Tab")
        go(app, to: "/c", heading: "Page C")
        XCUIApplication.leaveForAnotherApp()
        // The app saves its tabs on leaving; nothing on screen shows when that is done.
        pause(2)
        app.terminate()

        // A week later: A and B are archived; C was on screen.
        app = try launch(["-PlainTestStore"] + Self.weekAway)
        let grabber = app.buttons["search.close"], cancel = app.buttons["search.cancel"]
        let ready = NSPredicate { _, _ in (grabber.exists && grabber.isHittable) || cancel.exists }
        if fastWait(for: [XCTNSPredicateExpectation(predicate: ready, object: nil)], timeout: 3) == .completed {
            (grabber.exists && grabber.isHittable ? grabber : cancel).tap()
        }
        XCTAssertTrue(app.webViews.staticTexts["Page C"].waitFor(timeout: 10))
        // The relaunched session finishes restoring its tabs before the switcher opens.
        pause(2)
        let gallery = openGallery(app)
        let field = openSearchTabs(app)
        field.typeText("plain test")
        let open = app.buttons.matching(identifier: "tabSearch.open").firstMatch
        XCTAssertTrue(open.waitFor(timeout: 3))
        XCTAssertTrue(open.label.hasPrefix("Plain Test C"))
        let archived = app.buttons.matching(identifier: "tabSearch.archived")
        XCTAssertTrue(archived.firstMatch.waitFor(timeout: 4), "archived tabs follow")
        XCTAssertEqual(archived.count, 2)
        // Open tabs come first.
        XCTAssertLessThan(open.frame.minY, archived.firstMatch.frame.minY)
        let b = archived.matching(NSPredicate(format: "label BEGINSWITH %@", "Plain Test B")).firstMatch
        XCTAssertTrue(b.exists)
        b.tap()
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 5), "the restored tab opened")
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 10))
    }

    // MARK: Captures

    /// The private list's Search Tabs finds private tabs only.
    func testSearchTabsOnThePrivateSideFindsOnlyPrivateTabs() throws {
        let app = try launch()
        twoTabs(app)
        tabsMenu(app, pick: "New Private Tab")
        go(app, to: "/c", heading: "Page C")
        tabsMenu(app, pick: "New Private Tab")
        go(app, to: "/a", heading: "Page A")
        _ = openGallery(app)
        let field = openSearchTabs(app)
        field.typeText("plain test")
        let rows = app.buttons.matching(identifier: "tabSearch.open")
        XCTAssertTrue(rows.firstMatch.waitFor(timeout: 3))
        XCTAssertEqual(rows.count, 2, "the two private tabs, never the regular ones")
        // By title: the private C and A, never the regular B (a regular list would also count 2).
        let labels = rows.allElementsBoundByIndex.map(\.label)
        XCTAssertTrue(labels.contains { $0.contains("Plain Test C") }, "the private C: \(labels)")
        XCTAssertTrue(labels.contains { $0.contains("Plain Test A") }, "the private A: \(labels)")
        XCTAssertFalse(labels.contains { $0.contains("Plain Test B") }, "never the regular B: \(labels)")
        XCTAssertFalse(app.buttons.matching(identifier: "tabSearch.archived").firstMatch.exists)
        XCTAssertTrue(app.staticTexts["Private Tabs"].exists)
    }

    /// Screens for the design review (PLAIN_CAPTURE=1, `scripts/matrix.sh`): Switch to Tab rows,
    /// the Search Tabs sheet before typing and with results, and its private side.
    func testCaptureTabFind() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = try launch()
        twoTabs(app)
        tabsMenu(app, pick: "New Tab")
        go(app, to: "/c", heading: "Page C")
        type(app, "plain test")
        XCTAssertTrue(app.buttons["suggestion.tab.0"].waitFor(timeout: 3))
        // Settle before the shot.
        pause(1)
        attachEveryScreen("tabfind-1-switch-rows")
        let close = app.buttons["search.close"], cancel = app.buttons["search.cancel"]
        (close.exists && close.isHittable ? close : cancel).tap()
        // The sheet slides away before the switcher opens.
        pause(1)
        _ = openGallery(app)
        let more = app.buttons["galleryMenu"]
        more.tap()
        XCTAssertTrue(app.buttons["gallery.searchTabs"].waitFor(timeout: 3))
        // Settle before the shot.
        pause(0.6)
        attachEveryScreen("tabfind-2-more-menu")
        app.buttons["gallery.searchTabs"].tap()
        let field = app.searchFields["tabSearchField"]
        XCTAssertTrue(field.waitFor(timeout: 4))
        // Settle before the shot.
        pause(1.2)
        attachEveryScreen("tabfind-3-sheet-empty")
        field.typeText("plain test")
        // Settle before the shot.
        pause(1.2)
        attachEveryScreen("tabfind-4-sheet-results")
        field.typeText(" zzz")
        // Settle before the shot.
        pause(1.2)
        attachEveryScreen("tabfind-5-sheet-none")
    }

    /// A wall-clock mark in the log, to find a touch in a screen recording (motion frame strips).
    private func mark(_ name: String) {
        print("MOTION MARK \(name) \(Date().timeIntervalSince1970)")
    }

}
