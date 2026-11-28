import XCTest

/// Private as a clear mode on wide screens (docs/decisions.md, "Private as a clear mode on wide
/// screens, in Night and Horizon"): the strip and the sidebar list one mode's tabs, never the two
/// mixed; their Private | Tabs switch enters and leaves in one tap and brings back the tab seen
/// last; a split shows one mode; Close All Private Tabs is on the switch's Private side.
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

    /// The strip lists the regular tabs only; Private at its end enters private in one tap (a new
    /// private tab, the field up), the strip then lists the private tabs only, and Tabs brings the
    /// regular tab seen last back in one tap. Private again brings the private tab back.
    func testTheStripShowsOneModeAndItsSwitchEntersAndLeaves() throws {
        let app = try launch()
        try requireWide(app)
        go(app, to: "/a", heading: "Page A")
        tabsMenu(app, pick: "New Tab")
        go(app, to: "/b", heading: "Page B")
        let tabs = stripTabs(app)
        wait("two regular tabs in the strip") { tabs.count == 2 }
        let privateSide = app.buttons["tabStrip.private"]
        let tabsSide = app.buttons["tabStrip.regular"]
        XCTAssertTrue(tabsSide.isSelected, "the shown mode is selected")
        XCTAssertFalse(privateSide.isSelected)

        privateSide.tap()
        XCTAssertTrue(app.textFields["searchField"].waitForExistence(timeout: 3), "a new private tab, straight to the field")
        go(app, to: "/c", heading: "Page C")
        wait("in private") { self.isPrivate(app) }
        wait("the strip lists the private tab only") { tabs.count == 1 }
        XCTAssertTrue(privateSide.isSelected)
        XCTAssertEqual(tabsSide.value as? String, "2 tabs", "the other side's count")

        tabsSide.tap()
        wait("one tap back to the regular tab seen last") { self.pillShows(app, "/b") }
        XCTAssertFalse(isPrivate(app))
        wait("the strip lists the regular tabs again") { tabs.count == 2 }
        XCTAssertEqual(privateSide.value as? String, "1 tab", "the private tab stays open")

        privateSide.tap()
        wait("the private tab seen last comes back") { self.pillShows(app, "/c") }
        XCTAssertTrue(isPrivate(app))
    }

    /// Entering private with none open shows the private start screen behind the field, and
    /// closing the field untouched stays in private (it was asked for), with the way out on it.
    func testEnteringPrivateFromTheSwitchStaysPrivate() throws {
        let app = try launch()
        try requireWide(app)
        go(app, to: "/a", heading: "Page A")
        tabsMenu(app, pick: "New Tab")
        go(app, to: "/b", heading: "Page B")
        app.buttons["tabStrip.private"].tap()
        XCTAssertTrue(app.textFields["searchField"].waitForExistence(timeout: 3))
        closeSearch(app)
        XCTAssertTrue(app.staticTexts["start.privateTitle"].waitForExistence(timeout: 3), "the private start screen")
        XCTAssertTrue(isPrivate(app))
        XCTAssertTrue(app.buttons["start.regularTab"].exists, "Leave Private is on it")
        app.buttons["tabStrip.regular"].tap()
        wait("out of private, on the regular tab seen last") { self.pillShows(app, "/b") }
        XCTAssertFalse(app.staticTexts["start.privateTitle"].exists)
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

    /// Close All Private Tabs from the switch's Private side: every private tab goes, the regular
    /// tab seen last is back, nothing private is left to come back.
    func testCloseAllPrivateTabsFromTheSwitch() throws {
        let app = try launch()
        try requireWide(app)
        go(app, to: "/a", heading: "Page A")
        app.buttons["newTab"].firstMatch.press(forDuration: 1.0)
        app.buttons["newTabMenu.private"].tap()
        go(app, to: "/b", heading: "Page B")
        app.buttons["newTab"].firstMatch.tap()
        go(app, to: "/c", heading: "Page C")
        let privateSide = app.buttons["tabStrip.private"]
        wait("two private tabs") { privateSide.value as? String == "2 tabs" }
        privateSide.press(forDuration: 1.0)
        let closeAll = app.buttons["tabStrip.closeAllPrivate"]
        XCTAssertTrue(closeAll.waitForExistence(timeout: 3))
        closeAll.tap()
        wait("back on the regular tab") { self.pillShows(app, "/a") }
        XCTAssertFalse(isPrivate(app))
        XCTAssertFalse(app.buttons["reopenTab"].exists, "private tabs never come back")
    }

    // MARK: The sidebar

    /// The sidebar lists one mode's tabs; its head's Private and Tabs rows switch, one tap each.
    func testTheSidebarShowsOneModeAndItsHeadSwitches() throws {
        let app = try launch(["-PlainInMemoryStore", "-PlainTabLayout", "left"])
        try requireWide(app)
        go(app, to: "/a", heading: "Page A")
        tabsMenu(app, pick: "New Tab")
        go(app, to: "/b", heading: "Page B")
        let rows = sideRows(app)
        wait("two regular rows") { rows.count == 2 }
        let privateRow = app.otherElements["sideTabs"].descendants(matching: .any)["sideTabs.private"]
        let tabsRow = app.otherElements["sideTabs"].descendants(matching: .any)["sideTabs.regular"]
        XCTAssertTrue(tabsRow.isSelected)
        privateRow.tap()
        go(app, to: "/c", heading: "Page C")
        wait("in private") { self.isPrivate(app) }
        wait("the private row only") { rows.count == 1 }
        XCTAssertTrue(privateRow.isSelected)
        XCTAssertEqual(tabsRow.value as? String, "2 tabs")
        tabsRow.tap()
        wait("back to the regular tab seen last") { self.pillShows(app, "/b") }
        wait("the regular rows again") { rows.count == 2 }
        XCTAssertFalse(isPrivate(app))
    }

    // MARK: Split

    /// A split shows one mode: going private in a split ends it (the other pane's tab stays open
    /// in its list), and coming back shows the one regular page.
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

        app.buttons["tabStrip.private"].tap()
        go(app, to: "/c", heading: "Page C")
        wait("in private, one pane") { self.isPrivate(app) && !a.exists && !b.exists }
        let c = app.webViews.staticTexts["Page C"]
        XCTAssertLessThan(c.frame.minX, app.windows.firstMatch.frame.width / 3, "the private page fills the window")

        app.buttons["tabStrip.regular"].tap()
        wait("back on the regular tab seen last, alone") { self.pillShows(app, "/b") && !a.exists }
        XCTAssertEqual(app.buttons["tabStrip.regular"].value as? String, "2 tabs", "A is still open")
    }

    // MARK: Closing the field never changes the mode (docs/research/private-mode-edges.md)

    /// The private start screen with the private chrome, the regular page gone.
    private func expectPrivateStart(_ app: XCUIApplication, _ why: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.staticTexts["start.privateTitle"].waitForExistence(timeout: 3), "\(why): the private start screen", file: file, line: line)
        XCTAssertTrue(isPrivate(app), "\(why): the bar says private", file: file, line: line)
        XCTAssertFalse(app.webViews.staticTexts["Page A"].exists, "\(why): not back on the regular page", file: file, line: line)
    }

    /// The owner's steps on the inner screen: a regular page, New Private Tab from the tabs menu
    /// and from the "+" long press, the field closed untouched (Cancel, Escape): still private.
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
            for escape in [false, true] {
                go(app, to: "/a", heading: "Page A")
                enter()
                XCTAssertTrue(app.textFields["searchField"].waitForExistence(timeout: 3))
                if escape {
                    // ⌘., Cancel's key and the same close as Escape (the simulator's typed
                    // Escape reaches no key command, GestureTests).
                    app.typeKey(".", modifierFlags: .command)
                    let field = app.textFields["searchField"]
                    wait("⌘. closed the field") { !(field.exists && field.hasKeyboardFocus) }
                } else {
                    closeSearch(app)
                }
                expectPrivateStart(app, "\(name), \(escape ? "⌘." : "Cancel")")
                app.buttons["start.regularTab"].tap()
                XCTAssertTrue(app.textFields["searchField"].waitForExistence(timeout: 2))
            }
        }
    }

    /// The sidebar's ways in: the Private row (none open) and its long press's New Private Tab.
    func testSidebarEntriesStayPrivate() throws {
        let app = try launch(["-PlainInMemoryStore", "-PlainTabLayout", "left"])
        try requireWide(app)
        go(app, to: "/a", heading: "Page A")
        // The sidebar shows with two tabs.
        tabsMenu(app, pick: "New Tab")
        go(app, to: "/b", heading: "Page B")
        let head = app.otherElements["sideTabs"].descendants(matching: .any)
        wait("the sidebar") { head["sideTabs.private"].exists }
        head["sideTabs.private"].tap()
        XCTAssertTrue(app.textFields["searchField"].waitForExistence(timeout: 3))
        closeSearch(app)
        expectPrivateStart(app, "the Private row")
        XCTAssertTrue(head["sideTabs.private"].isSelected, "the sidebar says private")
        head["sideTabs.regular"].tap()
        wait("back on Page B") { self.pillShows(app, "/b") }

        head["sideTabs.private"].press(forDuration: 1.0)
        let newPrivate = app.buttons["sideTabs.newPrivateTab"]
        XCTAssertTrue(newPrivate.waitForExistence(timeout: 3))
        newPrivate.tap()
        XCTAssertTrue(app.textFields["searchField"].waitForExistence(timeout: 3))
        closeSearch(app)
        expectPrivateStart(app, "the Private row's long press")
        XCTAssertTrue(head["sideTabs.private"].isSelected, "the sidebar says private")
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
        XCTAssertEqual(app.buttons["tabStrip.regular"].value as? String, "2 tabs", "A and B are still open")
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
        wait("the private '+' went back to Page B") { self.pillShows(app, "/b") && self.isPrivate(app) }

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
            let side = app.descendants(matching: .any)[layout == "above" ? "tabStrip.private" : "sideTabs.private"]
            let value = count == 1 ? "1 tab" : "\(count) tabs"
            wait("all \(count) private pages open", timeout: 40) { side.exists && side.value as? String == value && self.isPrivate(app) }
            settle(2)
            shot("\(tag)-\(name)-private")
            // Its regular twin: one tap on Tabs, the same tabs open.
            let tabsSide = app.buttons["tabStrip.regular"].exists ? app.buttons["tabStrip.regular"]
                : app.otherElements["sideTabs"].descendants(matching: .any)["sideTabs.regular"]
            if tabsSide.exists {
                tabsSide.tap()
            } else {
                // One tab each (no list): the regular page through the tabs menu's switcher.
                app.buttons["tabs"].tap()
                if app.buttons["galleryRegular"].waitForExistence(timeout: 3) {
                    app.buttons["galleryRegular"].tap()
                    app.scrollViews["tabGallery"].descendants(matching: .any).matching(identifier: "tabCard").firstMatch.tap()
                }
            }
            wait("out of private", timeout: 5) { !self.isPrivate(app) }
            settle(1.5)
            shot("\(tag)-\(name)-regular")
            app.terminate()
        }

        // The private start screen and the focused field in private, with the strip.
        var app = try launch(["-PlainInMemoryStore", "-PlainTabLayout", "above", "-PlainOpen", two])
        app.buttons["tabStrip.private"].tap()
        settle(1.5)
        shot("\(tag)-focus-private")
        closeSearch(app)
        settle(1)
        shot("\(tag)-start-private")
        // Entry and exit, frame by frame (as fast as the runner can take them).
        app.buttons["tabStrip.regular"].tap()
        for index in 0..<4 { shot("\(tag)-exit-\(index)") }
        settle(1)
        app.buttons["tabStrip.private"].tap()
        for index in 0..<4 { shot("\(tag)-entry-\(index)") }
        app.terminate()

        // A private split: two private pages side by side (five pages: they open one at a time,
        // each loaded before the next).
        app = try launch([
            "-PlainInMemoryStore", "-PlainTabLayout", "above", "-PlainOpen", two,
            "-PlainOpenPrivate", ["/article", "/long", "/light-site"].map(url).joined(separator: ","), "-PlainSplit",
        ])
        let privateSide = app.buttons["tabStrip.private"]
        wait("three private pages", timeout: 40) { privateSide.exists && privateSide.value as? String == "3 tabs" }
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
