import XCTest

/// Private as a clear mode on wide screens (docs/decisions.md, "Private as a clear mode on wide
/// screens, in Night and Horizon"): the strip and the sidebar list one mode's tabs, never the two
/// mixed, with no switch of their own (owner, 2026-11-28: the tab switcher's Private | Tabs is
/// the control; docs/research/private-mode-edges.md, revision 2); a split shows one mode.
///
/// They need a regular-width window: the Duo's inner screen unfolded (`scripts/duo-fold.sh <sim>
/// Open`) or an iPad-size resizable window. Elsewhere they skip.
@MainActor
final class PrivateWideTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ arguments: [String] = ["-PlainInMemoryStore"]) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil {
            server = try TestServer()
            try server.start()
            addTeardownBlock { [server] in server?.stop() }
        }
        let app = XCUIApplication.isolated()
        app.launchArguments += arguments
        app.launch()
        if arguments.contains("-PlainTabLayout") || arguments.contains("-PlainOpen") {
            XCTAssertTrue(app.buttons["addressPill"].waitForExistence(timeout: 8))
            let field = app.textFields["searchField"]
            let closed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !field.exists }, object: nil)
            _ = XCTWaiter().wait(for: [closed], timeout: 6)
        } else {
            XCTAssertTrue(app.waitForFirstScreen())
        }
        return app
    }

    /// Skips unless the window is regular width (the strip and the sidebar show only there).
    private func requireWide(_ app: XCUIApplication, landscape: Bool = false) throws {
        let width = app.windows.firstMatch.frame.width
        try XCTSkipUnless(width >= (landscape ? 900 : 640), "needs a regular-width window (window is \(Int(width)) pt wide)")
    }

    private func go(_ app: XCUIApplication, to path: String, heading: String) {
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].tap()
            XCTAssertTrue(field.waitForExistence(timeout: 2))
        }
        field.typeText(server.address(path) + "\n")
        guard app.webViews.staticTexts[heading].waitForExistence(timeout: 10) else {
            // What the screen showed instead, for the triage (the inner screen is not `main`).
            for (index, screen) in XCUIScreen.screens.enumerated() {
                let attachment = XCTAttachment(screenshot: screen.screenshot())
                attachment.name = "missing-\(heading)-\(index)"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "missing-\(heading)-tree"
            tree.lifetime = .keepAlways
            add(tree)
            return XCTFail("page \"\(heading)\" did not show")
        }
    }

    private func tabsMenu(_ app: XCUIApplication, pick item: String) {
        let tabs = app.buttons["tabs"]
        XCTAssertTrue(tabs.waitForExistence(timeout: 2))
        tabs.press(forDuration: 1.0)
        let action = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", item)).firstMatch
        XCTAssertTrue(action.waitForExistence(timeout: 3), "\"\(item)\" is not in the tabs menu")
        action.tap()
    }

    private func pageMenu(_ app: XCUIApplication, pick item: String) {
        let pill = app.buttons["addressPill"]
        XCTAssertTrue(pill.waitForExistence(timeout: 2))
        pill.press(forDuration: 1.0)
        let action = app.buttons[item]
        XCTAssertTrue(action.waitForExistence(timeout: 3), "\"\(item)\" is not in the page menu")
        action.tap()
    }

    private func wait(
        _ what: String, timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line, until condition: @escaping () -> Bool
    ) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [expectation], timeout: timeout), .completed, what, file: file, line: line)
    }

    private func pillShows(_ app: XCUIApplication, _ path: String) -> Bool {
        (app.buttons["addressPill"].value as? String)?.hasSuffix(path) == true
    }

    private func isPrivate(_ app: XCUIApplication) -> Bool {
        app.buttons["addressPill"].label == "Private Address"
    }

    /// Closes the search field with its Cancel (on wide screens the card reaches the bottom, so
    /// no page shows outside it to tap).
    private func closeSearch(_ app: XCUIApplication) {
        let cancel = app.buttons["search.cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 3))
        cancel.tap()
        let field = app.textFields["searchField"]
        wait("the field closed") { !(field.exists && field.hasKeyboardFocus) }
        XCTAssertTrue(app.buttons["addressPill"].waitForExistence(timeout: 2))
    }

    private func stripTabs(_ app: XCUIApplication) -> XCUIElementQuery {
        app.otherElements["tabStrip"].descendants(matching: .any).matching(identifier: "stripTab")
    }

    private func sideRows(_ app: XCUIApplication) -> XCUIElementQuery {
        app.otherElements["sideTabs"].descendants(matching: .any).matching(identifier: "sideTab")
    }

    // MARK: The strip

    /// The switcher is the way between the modes on the strip layout: the tabs button opens it,
    /// its Private side lists the private tabs, its Tabs side the regular ones. The strip lists
    /// the shown mode's tabs from its second page tab.
    func testTheStripShowsOneModeAndTheSwitcherMovesBetween() throws {
        let app = try launch()
        try requireWide(app)
        go(app, to: "/a", heading: "Page A")
        tabsMenu(app, pick: "New Tab")
        go(app, to: "/b", heading: "Page B")
        let tabs = stripTabs(app)
        wait("two regular tabs in the strip") { tabs.count == 2 }

        app.buttons["newTab"].firstMatch.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["newTabMenu.private"].waitForExistence(timeout: 3))
        app.buttons["newTabMenu.private"].tap()
        go(app, to: "/c", heading: "Page C")
        // The row is part of the bar (D7 A): in private it lists the one private page.
        wait("in private, one private page: the row lists it alone") { self.isPrivate(app) && tabs.count == 1 }
        app.buttons["newTab"].firstMatch.tap()
        go(app, to: "/long", heading: "Long Read")
        wait("the strip lists the two private pages") { tabs.count == 2 }

        app.buttons["tabs"].firstMatch.tap()
        XCTAssertTrue(app.buttons["galleryRegular"].waitForExistence(timeout: 3), "the switcher")
        XCTAssertTrue(app.buttons["galleryPrivate"].isSelected, "on Private")
        XCTAssertEqual(app.buttons["galleryRegular"].value as? String, "2 tabs")
        app.buttons["galleryRegular"].tap()
        let card = app.scrollViews["tabGallery"].descendants(matching: .any).matching(identifier: "tabCard").firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 3))
        card.tap()
        wait("out of private") { !self.isPrivate(app) }
        wait("the strip lists the regular tabs again") { tabs.count == 2 }
    }

    /// The top bar's "+" opens the shown mode's kind; its long press, the other one.
    func testNewTabOpensTheShownModeAndItsLongPressTheOther() throws {
        let app = try launch()
        try requireWide(app)
        go(app, to: "/a", heading: "Page A")
        let plus = app.buttons["newTab"].firstMatch
        XCTAssertTrue(plus.waitForExistence(timeout: 2))
        plus.press(forDuration: 1.0)
        let other = app.buttons["newTabMenu.private"]
        XCTAssertTrue(other.waitForExistence(timeout: 3), "New Private Tab on the long press")
        other.tap()
        go(app, to: "/b", heading: "Page B")
        wait("in private") { self.isPrivate(app) }
        plus.tap()
        go(app, to: "/c", heading: "Page C")
        wait("the \"+\" of a private page stays private") { self.isPrivate(app) }
        wait("two private tabs in the strip") { self.stripTabs(app).count == 2 }
    }

    /// Close All Private Tabs from the tabs menu asks first (owner D8), then every private tab
    /// goes and the window stays private on a fresh empty private tab (D3, D10); nothing private
    /// is left to come back.
    func testCloseAllPrivateTabsFromTheTabsMenu() throws {
        let app = try launch()
        try requireWide(app)
        go(app, to: "/a", heading: "Page A")
        app.buttons["newTab"].firstMatch.press(forDuration: 1.0)
        app.buttons["newTabMenu.private"].tap()
        go(app, to: "/b", heading: "Page B")
        app.buttons["newTab"].firstMatch.tap()
        go(app, to: "/c", heading: "Page C")
        wait("two private tabs") { self.stripTabs(app).count == 2 }
        tabsMenu(app, pick: "Close All 2 Private Tabs")
        let confirm = app.buttons["confirm.closeAllTabs"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 3), "Close All asks first, in private too")
        XCTAssertEqual(confirm.label, "Close All 2 Private Tabs")
        confirm.tap()
        let field = app.textFields["searchField"]
        wait("the fresh private tab's field") { field.exists && field.hasKeyboardFocus }
        closeSearch(app)
        wait("still private") { self.isPrivate(app) }
        XCTAssertFalse(app.webViews.staticTexts["Page B"].exists)
        XCTAssertFalse(app.webViews.staticTexts["Page C"].exists)
        XCTAssertFalse(app.buttons["toastButton"].exists, "private tabs never come back")
    }

    // MARK: Split

    /// A split shows one mode: going private in a split ends it (the other pane's tab stays open
    /// in its list), and coming back through the switcher shows the one regular page.
    func testASplitEndsWhenTheModeChanges() throws {
        let app = try launch()
        try requireWide(app, landscape: true)
        go(app, to: "/a", heading: "Page A")
        tabsMenu(app, pick: "New Tab")
        go(app, to: "/b", heading: "Page B")
        pageMenu(app, pick: "menu.otherPane")
        let a = app.webViews.staticTexts["Page A"]
        let b = app.webViews.staticTexts["Page B"]
        wait("pages A and B side by side", timeout: 10) { a.exists && b.exists && a.frame.maxX <= b.frame.minX }

        tabsMenu(app, pick: "New Private Tab")
        go(app, to: "/c", heading: "Page C")
        wait("in private, one pane") { self.isPrivate(app) && !a.exists && !b.exists }
        let c = app.webViews.staticTexts["Page C"]
        XCTAssertLessThan(c.frame.minX, app.windows.firstMatch.frame.width / 3, "the private page fills the window")

        app.buttons["tabs"].firstMatch.tap()
        XCTAssertTrue(app.buttons["galleryRegular"].waitForExistence(timeout: 3))
        // A and B are one split: one entry, counted once (owner, 2026-12-01).
        XCTAssertEqual(app.buttons["galleryRegular"].value as? String, "1 tab", "A and B are still open, one split")
    }

    /// F17 (docs/research/tab-model-2026-11-30.md): an empty pane never closes its partner. From
    /// a split of a page and an empty pane, a private tab shows alone; back in regular, the page
    /// and its empty half come back side by side.
    func testAnEmptyPaneNeverClosesItsPartner() throws {
        let app = try launch()
        try requireWide(app, landscape: true)
        go(app, to: "/a", heading: "Page A")
        pageMenu(app, pick: "menu.otherPane")
        let a = app.webViews.staticTexts["Page A"]
        let width = app.windows.firstMatch.frame.width
        wait("page A in the right pane, the left one empty", timeout: 10) { a.exists && a.frame.minX > width / 3 }

        // The empty pane: a touch on its paper focuses it (and may open its field).
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.6)).tap()
        if app.buttons["search.cancel"].waitForExistence(timeout: 3) { closeSearch(app) }
        wait("the empty pane has the focus") { !self.pillShows(app, "/a") }
        tabsMenu(app, pick: "New Private Tab")
        go(app, to: "/c", heading: "Page C")
        wait("in private, one pane") { self.isPrivate(app) && !a.exists }

        app.buttons["tabs"].firstMatch.tap()
        let regular = app.buttons["galleryRegular"]
        XCTAssertTrue(regular.waitForExistence(timeout: 3))
        regular.tap()
        let card = app.descendants(matching: .any).matching(identifier: "tabCard")
            .matching(NSPredicate(format: "label CONTAINS %@", "Plain Test A")).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 5), "A is still open")
        card.tap()
        wait("the split comes back: A in its pane beside the empty half", timeout: 10) {
            a.exists && a.frame.minX > width / 3 && !self.isPrivate(app)
        }
    }

    // MARK: Closing the field never changes the mode (docs/research/private-mode-edges.md)

    /// The private start screen with the private chrome, the regular page gone.
    private func expectPrivateStart(_ app: XCUIApplication, _ why: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.staticTexts["start.privateTitle"].waitForExistence(timeout: 3), "\(why): the private start screen", file: file, line: line)
        XCTAssertTrue(isPrivate(app), "\(why): the bar says private", file: file, line: line)
        XCTAssertFalse(app.webViews.staticTexts["Page A"].exists, "\(why): not back on the regular page", file: file, line: line)
    }

    /// The owner's steps on the inner screen: a regular page, New Private Tab from the tabs menu
    /// and from the "+" long press, the field closed untouched with Cancel: still private. (The
    /// keys' close, ⌘. and Escape, is the same `dismissSearchSheet`; it runs in PrivateModeTests on
    /// the screens where the simulator's typed keys arrive.)
    func testOwnerStepsStayPrivateWide() throws {
        let app = try launch()
        try requireWide(app)
        let enters: [(String, () -> Void)] = [
            ("tabs menu", { self.tabsMenu(app, pick: "New Private Tab") }),
            ("+ long press", {
                app.buttons["newTab"].firstMatch.press(forDuration: 1.0)
                XCTAssertTrue(app.buttons["newTabMenu.private"].waitForExistence(timeout: 3))
                app.buttons["newTabMenu.private"].tap()
            }),
        ]
        for (name, enter) in enters {
            do {
                go(app, to: "/a", heading: "Page A")
                enter()
                XCTAssertTrue(app.textFields["searchField"].waitForExistence(timeout: 3))
                closeSearch(app)
                expectPrivateStart(app, "\(name), Cancel")
                app.buttons["start.regularTab"].tap()
                XCTAssertTrue(app.textFields["searchField"].waitForExistence(timeout: 2))
            }
        }
    }

    /// The sidebar's ways in: the Private row (none open) and its long press's New Private Tab.
    /// The sidebar layout: in through the tabs menu, closed untouched, still private (the sidebar
    /// goes: no private page to list); out through the switcher (the tabs button shows or hides
    /// the sidebar there, so its long press's Show All Tabs), back on the regular tab seen last.
    func testSidebarEntriesStayPrivate() throws {
        let app = try launch(["-PlainInMemoryStore", "-PlainTabLayout", "left"])
        try requireWide(app)
        go(app, to: "/a", heading: "Page A")
        tabsMenu(app, pick: "New Tab")
        go(app, to: "/b", heading: "Page B")
        wait("two rows") { self.sideRows(app).count == 2 }
        tabsMenu(app, pick: "New Private Tab")
        closeSearch(app)
        expectPrivateStart(app, "the sidebar layout")
        go(app, to: "/c", heading: "Page C")
        tabsMenu(app, pick: "New Private Tab")
        go(app, to: "/long", heading: "Long Read")
        wait("the sidebar lists the two private pages") { self.sideRows(app).count == 2 && self.isPrivate(app) }

        tabsMenu(app, pick: "Show All Tabs")
        XCTAssertTrue(app.buttons["galleryPrivate"].waitForExistence(timeout: 3), "the switcher, on Private")
        XCTAssertTrue(app.buttons["galleryPrivate"].isSelected)
        app.buttons["galleryRegular"].tap()
        let card = app.scrollViews["tabGallery"].descendants(matching: .any).matching(identifier: "tabCard").firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 3))
        card.tap()
        wait("out of private") { !self.isPrivate(app) }
        wait("the regular rows again") { self.sideRows(app).count == 2 }
    }

    /// No Private | Tabs on the strip or in the sidebar (owner, 2026-11-28): the switcher's is
    /// the mode control. The strip lists the shown mode from its second page tab: one private page
    /// beside regular ones shows no strip.
    func testNoModeSwitchOnTheStripOrInTheSidebar() throws {
        for layout in ["above", "left"] {
            let app = try launch(["-PlainInMemoryStore", "-PlainTabLayout", layout])
            try requireWide(app)
            go(app, to: "/a", heading: "Page A")
            tabsMenu(app, pick: "New Tab")
            go(app, to: "/b", heading: "Page B")
            let list = layout == "above" ? stripTabs(app) : sideRows(app)
            wait("\(layout): two regular tabs listed") { list.count == 2 }
            // The sidebar's footer has its Private switch since 2026-12-01 (owner: "private mode
            // can be toggled from the side menu"); the strip still has none.
            for id in ["tabStrip.private", "tabStrip.regular", "sideTabs.regular"] {
                XCTAssertFalse(app.descendants(matching: .any)[id].exists, "\(layout): no \(id)")
            }
            tabsMenu(app, pick: "New Private Tab")
            go(app, to: "/c", heading: "Page C")
            // The row is part of the bar (D7 A) and the sidebar its tab half (2026-12-01): both
            // list the one private page.
            wait("\(layout): one private page, listed") { self.isPrivate(app) && list.count == 1 }
            app.buttons[layout == "above" ? "newTab" : "sideTabs.newTab"].firstMatch.tap()
            go(app, to: "/long", heading: "Long Read")
            wait("\(layout): the second private page is listed") { list.count == 2 }
            app.terminate()
        }
    }

    /// A regular split, New Private Tab, closed untouched: one private pane on its start screen;
    /// A and B stay open in the regular list.
    func testSplitEntryStaysPrivate() throws {
        let app = try launch()
        try requireWide(app, landscape: true)
        go(app, to: "/a", heading: "Page A")
        tabsMenu(app, pick: "New Tab")
        go(app, to: "/b", heading: "Page B")
        pageMenu(app, pick: "menu.otherPane")
        let a = app.webViews.staticTexts["Page A"]
        let b = app.webViews.staticTexts["Page B"]
        wait("pages A and B side by side", timeout: 10) { a.exists && b.exists }
        tabsMenu(app, pick: "New Private Tab")
        closeSearch(app)
        expectPrivateStart(app, "from a split")
        XCTAssertFalse(b.exists, "the split ended")
        // A and B are still open: the switcher's Tabs side counts them.
        tabsMenu(app, pick: "Show All Tabs")
        XCTAssertTrue(app.buttons["galleryRegular"].waitForExistence(timeout: 3))
        // A and B are one split: one entry, counted once (owner, 2026-12-01).
        XCTAssertEqual(app.buttons["galleryRegular"].value as? String, "1 tab", "A and B are still open, one split")
    }

    /// The reverse on the inner screen, and the same mode: a private "+" goes back to its private
    /// page; New Tab from the long press, closed untouched, stays regular.
    func testNewTabFromPrivateStaysRegularWide() throws {
        let app = try launch()
        try requireWide(app)
        go(app, to: "/a", heading: "Page A")
        tabsMenu(app, pick: "New Private Tab")
        go(app, to: "/b", heading: "Page B")
        app.buttons["newTab"].firstMatch.tap()
        closeSearch(app)
        // An untouched New Tab stays (owner D1, 2026-11-30): the private "+" rests on its private
        // start screen; it no longer goes back to Page B.
        wait("the private '+' stays, private") { app.staticTexts["start.privateTitle"].exists && self.isPrivate(app) }

        app.buttons["newTab"].firstMatch.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["newTabMenu.regular"].waitForExistence(timeout: 3))
        app.buttons["newTabMenu.regular"].tap()
        closeSearch(app)
        wait("still regular") { !self.isPrivate(app) }
        XCTAssertFalse(app.webViews.staticTexts["Page B"].exists, "not back on the private page")
        XCTAssertFalse(app.staticTexts["start.privateTitle"].exists)
    }

    // MARK: Captures

    /// The owner's steps on a wide screen for review, with `PLAIN_CAPTURE=1` only (the strip, the
    /// sidebar, then a split): New Private Tab over a regular page, the sheet, Cancel.
    func testCaptureOwnerStepsWide() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let tag = ProcessInfo.processInfo.environment["PLAIN_CAPTURE_TAG"].map { "\($0)-" } ?? ""
        let layouts = [("strip", ["-PlainInMemoryStore"]), ("sidebar", ["-PlainInMemoryStore", "-PlainTabLayout", "left"])]
        for (name, arguments) in layouts {
            let app = try launch(arguments)
            try requireWide(app)
            go(app, to: "/a", heading: "Page A")
            tabsMenu(app, pick: "New Tab")
            go(app, to: "/b", heading: "Page B")
            settle(1)
            shot("\(tag)ow-\(name)-1-regular")
            tabsMenu(app, pick: "New Private Tab")
            settle(1)
            shot("\(tag)ow-\(name)-2-sheet")
            closeSearch(app)
            settle(0.8)
            shot("\(tag)ow-\(name)-3-closed")
            app.terminate()
        }
        let app = try launch()
        guard app.windows.firstMatch.frame.width >= 900 else { return }
        go(app, to: "/a", heading: "Page A")
        tabsMenu(app, pick: "New Tab")
        go(app, to: "/b", heading: "Page B")
        pageMenu(app, pick: "menu.otherPane")
        settle(2)
        shot("\(tag)ow-split-1-regular")
        tabsMenu(app, pick: "New Private Tab")
        settle(1)
        shot("\(tag)ow-split-2-sheet")
        closeSearch(app)
        settle(0.8)
        shot("\(tag)ow-split-3-closed")
    }

    /// Screenshots of wide private states for design review, with `PLAIN_CAPTURE=1` only:
    /// `PLAIN_CAPTURE_TAG` prefixes each (the row: inner landscape or portrait, light or dark).
    /// Each state is its own launch (`-PlainOpen`, `-PlainOpenPrivate`, `-PlainTabLayout`,
    /// `-PlainSidebar`), and each private one has its regular twin with the same tabs.
    func testCaptureWidePrivateStates() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let tag = environment["PLAIN_CAPTURE_TAG"] ?? "wide"
        if server == nil {
            server = try TestServer()
            try server.start()
            addTeardownBlock { [server] in server?.stop() }
        }
        let url = { (path: String) in "http://" + self.server.address(path) }
        let five = ["/long", "/light-site", "/article", "/a", "/dark-site"].map(url).joined(separator: ",")
        let two = ["/light-site", "/long"].map(url).joined(separator: ",")
        let one = url("/long")
        // name, regular pages, private pages, layout, sidebar
        let states: [(String, String, String?, String, String?, Int)] = [
            ("strip-1", one, one, "above", nil, 1),
            ("strip-2", two, two, "above", nil, 2),
            ("strip-5", five, five, "above", nil, 5),
            ("rail-2", two, two, "left", "rail", 2),
            ("rail-5", five, five, "left", "rail", 5),
            ("expanded-5", five, five, "left", "expanded", 5),
        ]
        for (name, regular, privatePages, layout, sidebar, count) in states {
            // Private: the regular tabs, then the private ones (the last on screen).
            var arguments = ["-PlainInMemoryStore", "-PlainTabLayout", layout, "-PlainOpen", regular]
            if let sidebar { arguments += ["-PlainSidebar", sidebar] }
            if let privatePages { arguments += ["-PlainOpenPrivate", privatePages] }
            let app = try launch(arguments)
            // Every page opened (they open one at a time past four), the last private one on screen.
            // The list shows from the mode's second page tab: one private page has none.
            let list = layout == "above" ? stripTabs(app) : sideRows(app)
            let listed = count > 1 ? count : 0
            wait("all \(count) private pages open", timeout: 40) { list.count == listed && self.isPrivate(app) }
            settle(2)
            shot("\(tag)-\(name)-private")
            // Its regular twin, through the switcher (the one mode control): the same tabs open.
            // The tabs button opens it, except beside a sidebar (it shows and hides the sidebar
            // there): then the tabs menu's Show All Tabs.
            if layout == "above" || listed < 2 {
                app.buttons["tabs"].firstMatch.tap()
            } else {
                tabsMenu(app, pick: "Show All Tabs")
            }
            if app.buttons["galleryRegular"].waitForExistence(timeout: 3) {
                app.buttons["galleryRegular"].tap()
                app.scrollViews["tabGallery"].descendants(matching: .any).matching(identifier: "tabCard").firstMatch.tap()
            }
            wait("out of private", timeout: 5) { !self.isPrivate(app) }
            settle(1.5)
            shot("\(tag)-\(name)-regular")
            app.terminate()
        }

        // The private start screen and the focused field in private, with the strip; then the
        // entry from a regular page frame by frame (as fast as the runner can take them).
        var app = try launch(["-PlainInMemoryStore", "-PlainTabLayout", "above", "-PlainOpen", two])
        tabsMenu(app, pick: "New Private Tab")
        settle(1.5)
        shot("\(tag)-focus-private")
        closeSearch(app)
        settle(1)
        shot("\(tag)-start-private")
        app.buttons["start.regularTab"].tap()
        closeSearch(app)
        tabsMenu(app, pick: "Show All Tabs")
        if app.buttons["galleryRegular"].waitForExistence(timeout: 3) {
            app.scrollViews["tabGallery"].descendants(matching: .any).matching(identifier: "tabCard").firstMatch.tap()
        }
        settle(1)
        app.buttons["newTab"].firstMatch.press(forDuration: 1.0)
        if app.buttons["newTabMenu.private"].waitForExistence(timeout: 3) { app.buttons["newTabMenu.private"].tap() }
        for index in 0..<4 { shot("\(tag)-entry-\(index)") }
        app.terminate()

        // A private split: two private pages side by side (five pages: they open one at a time,
        // each loaded before the next).
        app = try launch([
            "-PlainInMemoryStore", "-PlainTabLayout", "above", "-PlainOpen", two,
            "-PlainOpenPrivate", ["/article", "/long", "/light-site"].map(url).joined(separator: ","), "-PlainSplit",
        ])
        let strip = stripTabs(app)
        wait("three private pages", timeout: 40) { strip.count == 3 && self.isPrivate(app) }
        settle(4)
        shot("\(tag)-split-private")
        app.terminate()
    }

    private func settle(_ seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }

    private func shot(_ name: String) {
        // Every screen, named with its size: the one that is off (the Duo's other screen, or a
        // resizable display the app is not on) is black, and the sheets keep the one that shows.
        for screen in XCUIScreen.screens {
            let image = screen.screenshot()
            let size = image.image.size
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = XCUIScreen.screens.count > 1 ? "\(name)@\(Int(size.width))x\(Int(size.height))" : name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
