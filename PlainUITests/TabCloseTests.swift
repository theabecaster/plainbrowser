import XCTest

/// docs/state-rules.md, "Closing a tab": one close for every surface (×, swipe, ⌘W, menus, Back on
/// a link-opened tab's first page, a page's `window.close()`), Next only for the tab on screen,
/// undo from every close, and no tab undo in private (docs/research/tab-model-2026-11-30.md,
/// lane 2). Pages come from the local TestServer.
@MainActor
final class TabCloseTests: XCTestCase {
    private var server: TestServer!

    private func launch() throws -> XCUIApplication {
        continueAfterFailure = false
        server = try TestServer()
        try server.start()
        addTeardownBlock { [server] in server?.stop() }
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore"]
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitForExistence(timeout: 5))
        return app
    }

    private func go(_ app: XCUIApplication, to path: String) {
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].tap()
            XCTAssertTrue(field.waitForExistence(timeout: 2))
        }
        field.typeText(server.address(path) + "\n")
    }

    private func waitForPage(_ app: XCUIApplication, _ heading: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(
            app.webViews.staticTexts[heading].waitForExistence(timeout: 10), "page \"\(heading)\" did not show",
            file: file, line: line
        )
    }

    /// Picks an item from the tabs slot's long-press menu.
    private func tabsMenu(_ app: XCUIApplication, pick item: String, file: StaticString = #filePath, line: UInt = #line) {
        let tabs = app.buttons["tabs"]
        XCTAssertTrue(tabs.waitForExistence(timeout: 3), file: file, line: line)
        tabs.press(forDuration: 1.0)
        let action = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", item)).firstMatch
        XCTAssertTrue(action.waitForExistence(timeout: 3), "\"\(item)\" is not in the tabs menu", file: file, line: line)
        action.tap()
    }

    /// Opens the tabs menu and checks whether `identifier` is in it, then closes it.
    private func tabsMenuHas(_ app: XCUIApplication, _ identifier: String) -> Bool {
        app.buttons["tabs"].press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["menu.closeTab"].waitForExistence(timeout: 3), "the tabs menu opened")
        let has = app.buttons[identifier].exists
        app.tapOutsideOverlay()
        XCTAssertTrue(app.buttons["menu.closeTab"].waitForNonExistence(timeout: 3))
        return has
    }

    private func openSwitcher(_ app: XCUIApplication) -> XCUIElement {
        app.buttons["tabs"].tap()
        let gallery = app.scrollViews["tabGallery"]
        XCTAssertTrue(gallery.waitForExistence(timeout: 3))
        return gallery
    }

    private func waitForTabCount(_ gallery: XCUIElement, _ count: Int) -> Bool {
        let value = count == 1 ? "1 tab" : "\(count) tabs"
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: gallery)
        return XCTWaiter.wait(for: [expectation], timeout: 4) == .completed
    }

    // MARK: Lane 2: one close

    /// Back on a link-opened tab's first page closes it like any close: no toast (it is
    /// navigation), and Reopen Closed Tab brings it back.
    func testBackOnAChildClosesItWithoutAToastAndReopenBringsItBack() throws {
        let app = try launch()
        go(app, to: "/opener")
        waitForPage(app, "Opener Page")
        app.webViews.links["Open B in a new tab"].tap()
        waitForPage(app, "Page B")
        app.buttons["back"].tap()
        waitForPage(app, "Opener Page")
        XCTAssertFalse(app.buttons["toastButton"].waitForExistence(timeout: 1.5), "Back offers no toast")
        tabsMenu(app, pick: "Reopen Closed Tab")
        waitForPage(app, "Page B")
    }

    /// A page's `window.close()` closes its tab as Close Tab does: the opener shows, no toast, and
    /// Reopen Closed Tab brings it back.
    func testWindowCloseIsACloseWithUndo() throws {
        let app = try launch()
        go(app, to: "/closer-opener")
        waitForPage(app, "Closer Opener")
        app.webViews.links["Open the closer"].tap()
        waitForPage(app, "Closer Page")
        app.webViews.buttons["Close this tab"].tap()
        waitForPage(app, "Closer Opener")
        XCTAssertFalse(app.webViews.staticTexts["Closer Page"].exists)
        XCTAssertFalse(app.buttons["toastButton"].waitForExistence(timeout: 1.5), "window.close() offers no toast")
        tabsMenu(app, pick: "Reopen Closed Tab")
        waitForPage(app, "Closer Page")
    }

    /// ⌘Z undoes Back's close and `window.close()`'s, as every other close (needs a hardware
    /// keyboard that reaches the simulator: a test Mac whose simulator takes key events).
    func testCommandZUndoesBackAndWindowClose() throws {
        let app = try launch()
        go(app, to: "/opener")
        waitForPage(app, "Opener Page")
        app.webViews.links["Open B in a new tab"].tap()
        waitForPage(app, "Page B")
        app.buttons["back"].tap()
        waitForPage(app, "Opener Page")
        Thread.sleep(forTimeInterval: 0.6)
        app.typeKey("z", modifierFlags: .command)
        waitForPage(app, "Page B")

        go(app, to: "/closer-opener")
        waitForPage(app, "Closer Opener")
        app.webViews.links["Open the closer"].tap()
        waitForPage(app, "Closer Page")
        app.webViews.buttons["Close this tab"].tap()
        waitForPage(app, "Closer Opener")
        Thread.sleep(forTimeInterval: 0.6)
        app.typeKey("z", modifierFlags: .command)
        waitForPage(app, "Closer Page")
    }

    /// Next applies only to the tab on screen: closing another tab's card in the switcher leaves
    /// the page on screen as it was, and the switcher's own Reopen brings exactly that card back.
    func testClosingATabOffScreenChangesNothingOnScreen() throws {
        let app = try launch()
        go(app, to: "/a")
        waitForPage(app, "Page A")
        tabsMenu(app, pick: "New Tab")
        go(app, to: "/b")
        waitForPage(app, "Page B")
        // Back to Page A with Previous Tab: Page B's card is then the one off screen, in front.
        tabsMenu(app, pick: "Previous Tab")
        waitForPage(app, "Page A")
        let gallery = openSwitcher(app)
        XCTAssertTrue(waitForTabCount(gallery, 2))
        let close = gallery.buttons.matching(identifier: "closeTab")
            .matching(NSPredicate(format: "label CONTAINS 'Plain Test B'")).firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 2), "Page B's card has its ×")
        close.tap()
        XCTAssertTrue(waitForTabCount(gallery, 1))
        XCTAssertTrue(app.buttons["reopenTab"].waitForExistence(timeout: 2), "the switcher offers its Reopen")
        app.buttons["galleryDone"].tap()
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 3))
        waitForPage(app, "Page A")
        XCTAssertFalse(app.webViews.staticTexts["Page B"].exists)
    }

    /// Tab undo is off in private: after a regular close, a private tab's menus offer no Reopen
    /// Closed Tab (it would leave private for a regular tab).
    func testTabUndoIsOffInPrivate() throws {
        let app = try launch()
        go(app, to: "/a")
        waitForPage(app, "Page A")
        tabsMenu(app, pick: "New Tab")
        go(app, to: "/b")
        waitForPage(app, "Page B")
        tabsMenu(app, pick: "Close Tab")
        waitForPage(app, "Page A")
        XCTAssertTrue(app.buttons["toastButton"].waitForExistence(timeout: 3.5), "a regular close offers Reopen")
        XCTAssertTrue(tabsMenuHas(app, "menu.reopenClosedTab"), "a regular tab offers Reopen Closed Tab")

        tabsMenu(app, pick: "New Private Tab")
        go(app, to: "/c")
        waitForPage(app, "Page C")
        XCTAssertFalse(tabsMenuHas(app, "menu.reopenClosedTab"), "no tab undo in private")
        app.buttons["more"].tap()
        XCTAssertTrue(app.buttons["more.newPrivateTab"].waitForExistence(timeout: 3) || app.buttons["more.leavePrivate"].exists)
        XCTAssertFalse(app.buttons["more.reopenClosedTab"].exists, "More has no Reopen Closed Tab in private")
    }
}
