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

    /// Closes the search sheet by hand: its grabber, or Cancel where the field sits in a top bar.
    private func closeSearch(_ app: XCUIApplication) {
        let grabber = app.buttons["search.close"]
        let cancel = app.buttons["search.cancel"]
        let ready = NSPredicate { _, _ in (grabber.exists && grabber.isHittable) || cancel.exists }
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: ready, object: nil)], timeout: 3), .completed)
        (grabber.exists && grabber.isHittable ? grabber : cancel).tap()
        let field = app.textFields["searchField"]
        let closed = NSPredicate { _, _ in !(field.exists && field.hasKeyboardFocus) }
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: closed, object: nil)], timeout: 3), .completed)
        Thread.sleep(forTimeInterval: 0.5)
    }

    /// The app under test's link scheme (`plainbrowser`, or `plainbrowser.dev`): `open?url=` is
    /// the way a link from another app or a widget arrives (`perform(.open)`).
    private static let scheme: String = {
        guard let scheme = Bundle(for: TabCloseTests.self).object(forInfoDictionaryKey: "PlainLinkScheme") as? String,
              scheme.hasPrefix("plainbrowser") else { preconditionFailure("PlainUITests/Info.plist has no PlainLinkScheme") }
        return scheme
    }()

    /// Opens `path` in Plain as a link from another app does, and waits for its page.
    private func arrive(_ app: XCUIApplication, _ path: String, heading: String) {
        var components = URLComponents(string: "\(Self.scheme)://open")!
        components.queryItems = [URLQueryItem(name: "url", value: "http://" + server.address(path))]
        XCUIDevice.shared.system.open(components.url!)
        let confirm = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"]
        if confirm.waitForExistence(timeout: 3) { confirm.tap() }
        waitForPage(app, heading)
    }

    /// The switcher's count for the list on screen, then back to the page.
    private func expectTabCount(_ app: XCUIApplication, _ count: Int, file: StaticString = #filePath, line: UInt = #line) {
        let gallery = openSwitcher(app)
        XCTAssertTrue(waitForTabCount(gallery, count), "expected \(count); found \(String(describing: gallery.value))", file: file, line: line)
        app.buttons["galleryDone"].tap()
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 3), file: file, line: line)
    }

    // MARK: Lane 3: always a tab

    /// Closing the last tab leaves an empty tab, never "no tab": its start screen with the
    /// search field, as before, and Reopen fills it instead of adding a tab beside it.
    func testTheLastCloseLeavesAnEmptyTabThatReopenFills() throws {
        let app = try launch()
        go(app, to: "/a")
        waitForPage(app, "Page A")
        tabsMenu(app, pick: "Close Tab")
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitForExistence(timeout: 3) && field.hasKeyboardFocus, "the start screen's field")
        closeSearch(app)
        XCTAssertTrue(app.otherElements["emptyTab"].waitForExistence(timeout: 3), "an empty tab, not nothing")
        // Alone, it is the start screen with nothing open: no Tabs, no +.
        XCTAssertFalse(app.buttons["tabs"].exists)
        let reopen = app.buttons["start.reopenClosedTab"]
        XCTAssertTrue(reopen.waitForExistence(timeout: 3))
        reopen.tap()
        waitForPage(app, "Page A")
        expectTabCount(app, 1)
    }

    /// Content arriving from another app fills the window's fallback, but never an empty tab the
    /// user opened.
    func testALinkFromAnotherAppFillsOnlyTheFallback() throws {
        let app = try launch()
        go(app, to: "/a")
        waitForPage(app, "Page A")
        tabsMenu(app, pick: "Close Tab")
        closeSearch(app)
        XCTAssertTrue(app.otherElements["emptyTab"].waitForExistence(timeout: 3))
        arrive(app, "/b", heading: "Page B")
        expectTabCount(app, 1)

        // A New Tab the user opened stays theirs: the link opens beside it.
        app.tapNewTab()
        closeSearch(app)
        XCTAssertTrue(app.otherElements["emptyTab"].waitForExistence(timeout: 3))
        arrive(app, "/c", heading: "Page C")
        expectTabCount(app, 3)
    }

    /// A relaunch after private shows the regular tab seen last, never a start screen over
    /// restored tabs (F2).
    func testRelaunchAfterPrivateShowsTheRegularTabSeenLast() throws {
        continueAfterFailure = false
        server = try TestServer()
        try server.start()
        addTeardownBlock { [server] in server?.stop() }
        var app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainTestStore", "-PlainResetStore"]
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitForExistence(timeout: 5))
        go(app, to: "/a")
        waitForPage(app, "Page A")
        tabsMenu(app, pick: "New Private Tab")
        go(app, to: "/b")
        waitForPage(app, "Page B")
        XCUIApplication.leaveForAnotherApp()
        Thread.sleep(forTimeInterval: 2)
        app.terminate()

        app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainTestStore"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        let field = app.textFields["searchField"]
        if field.waitForExistence(timeout: 2), field.hasKeyboardFocus { closeSearch(app) }
        waitForPage(app, "Page A")
        XCTAssertFalse(app.otherElements["emptyTab"].exists, "not a start screen over the restored tab")
        XCTAssertEqual(app.buttons["addressPill"].label, "Address", "a relaunch is never private")
    }

    // MARK: Lane 6: private rules (owner answers D2, D3, D8, D10, D11)

    /// Leave Private is in More on a private page too (D2 = B), and leaving touches nothing in
    /// private: the private page waits in its list.
    func testLeavePrivateIsInMoreOnEveryPrivateTab() throws {
        let app = try launch()
        go(app, to: "/a")
        waitForPage(app, "Page A")
        tabsMenu(app, pick: "New Private Tab")
        go(app, to: "/b")
        waitForPage(app, "Page B")
        XCTAssertEqual(app.buttons["addressPill"].label, "Private Address")
        app.buttons["more"].tap()
        let leave = app.buttons["more.leavePrivate"]
        XCTAssertTrue(leave.waitForExistence(timeout: 3), "Leave Private on a private page")
        XCTAssertFalse(app.buttons["more.newPrivateTab"].exists)
        leave.tap()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitForExistence(timeout: 3) && field.hasKeyboardFocus, "a regular tab's field")
        closeSearch(app)
        XCTAssertEqual(app.buttons["addressPill"].label, "Address", "out of private")
        let gallery = openSwitcher(app)
        XCTAssertEqual(app.buttons["galleryPrivate"].value as? String, "1 tab", "the private page waits")
        app.buttons["galleryDone"].tap()
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 3))
    }

    /// Closing the last private tab stays private (D3 = A): a fresh empty private tab.
    func testClosingTheLastPrivateTabStaysPrivate() throws {
        let app = try launch()
        go(app, to: "/a")
        waitForPage(app, "Page A")
        tabsMenu(app, pick: "New Private Tab")
        go(app, to: "/b")
        waitForPage(app, "Page B")
        tabsMenu(app, pick: "Close Tab")
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitForExistence(timeout: 3) && field.hasKeyboardFocus)
        closeSearch(app)
        XCTAssertEqual(app.buttons["addressPill"].label, "Private Address", "still private")
        XCTAssertTrue(app.staticTexts["start.privateTitle"].waitForExistence(timeout: 2), "the private start screen")
        XCTAssertFalse(app.webViews.staticTexts["Page A"].exists)
    }

    /// Close All asks once in both modes with the same words (D8 = A), and acts only on the mode on
    /// screen: in private it closes every private tab, stays private, and the regular tab waits.
    func testCloseAllAsksTheSameInBothModesAndKeepsTheOtherMode() throws {
        let app = try launch()
        go(app, to: "/a")
        waitForPage(app, "Page A")
        tabsMenu(app, pick: "New Tab")
        go(app, to: "/c")
        waitForPage(app, "Page C")
        tabsMenu(app, pick: "Close All 2 Tabs")
        let confirm = app.buttons["confirm.closeAllTabs"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 3), "regular asks")
        XCTAssertEqual(confirm.label, "Close All 2 Tabs")
        // The sheet's Cancel where it draws one; else a tap outside, its other way out.
        let cancel = app.buttons["Cancel"].firstMatch
        if cancel.exists, cancel.isHittable { cancel.tap() } else { app.tapOutsideOverlay() }
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 3))
        waitForPage(app, "Page C")

        tabsMenu(app, pick: "New Private Tab")
        go(app, to: "/b")
        waitForPage(app, "Page B")
        tabsMenu(app, pick: "New Private Tab")
        go(app, to: "/opener")
        waitForPage(app, "Opener Page")
        tabsMenu(app, pick: "Close All 2 Private Tabs")
        XCTAssertTrue(confirm.waitForExistence(timeout: 3), "private asks the same way")
        XCTAssertEqual(confirm.label, "Close All 2 Private Tabs")
        confirm.tap()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitForExistence(timeout: 3) && field.hasKeyboardFocus)
        closeSearch(app)
        XCTAssertEqual(app.buttons["addressPill"].label, "Private Address", "Close All never leaves the mode")
        let gallery = openSwitcher(app)
        XCTAssertEqual(app.buttons["galleryRegular"].value as? String, "2 tabs", "the regular tabs are untouched")
        app.buttons["galleryDone"].tap()
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 3))
    }

    /// A link from another app while the window is private opens in a new private tab, and the
    /// window stays private (D11 = B).
    func testALinkFromAnotherAppInPrivateStaysPrivate() throws {
        let app = try launch()
        go(app, to: "/a")
        waitForPage(app, "Page A")
        tabsMenu(app, pick: "New Private Tab")
        go(app, to: "/b")
        waitForPage(app, "Page B")
        arrive(app, "/c", heading: "Page C")
        XCTAssertEqual(app.buttons["addressPill"].label, "Private Address", "still private")
        let gallery = openSwitcher(app)
        XCTAssertTrue(waitForTabCount(gallery, 2), "a new private tab beside Page B")
        XCTAssertEqual(app.buttons["galleryRegular"].value as? String, "1 tab")
        app.buttons["galleryDone"].tap()
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 3))
    }

    // MARK: Captures (the matrix's sheets; the design review reads them)

    /// Every screen, named `<name>-<width>x<height>` when there is more than one (the Duo).
    private func shot(_ name: String) {
        let screens = XCUIScreen.screens
        for screen in screens {
            let image = screen.screenshot()
            let size = image.image.size
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = screens.count > 1 ? "\(name)-\(Int(size.width))x\(Int(size.height))" : name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    /// The visible changes: More's Leave Private on a private page, Close All's question in
    /// private, the private start screen after the last private tab closed, and the start screen
    /// with nothing open after the last regular tab closed.
    func testCaptureTabModel() throws {
        let app = try launch()
        go(app, to: "/a")
        waitForPage(app, "Page A")
        tabsMenu(app, pick: "Close Tab")
        closeSearch(app)
        shot("tabmodel-1-last-close-start")
        go(app, to: "/a")
        waitForPage(app, "Page A")
        tabsMenu(app, pick: "New Private Tab")
        go(app, to: "/b")
        waitForPage(app, "Page B")
        app.buttons["more"].tap()
        XCTAssertTrue(app.buttons["more.leavePrivate"].waitForExistence(timeout: 3))
        Thread.sleep(forTimeInterval: 0.8)
        shot("tabmodel-2-private-page-more")
        app.tapOutsideOverlay()
        XCTAssertTrue(app.buttons["more.leavePrivate"].waitForNonExistence(timeout: 3))
        tabsMenu(app, pick: "New Private Tab")
        go(app, to: "/c")
        waitForPage(app, "Page C")
        app.buttons["tabs"].press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["menu.closeAllPrivateTabs"].waitForExistence(timeout: 3))
        Thread.sleep(forTimeInterval: 0.6)
        shot("tabmodel-3-private-tabs-menu")
        app.buttons["menu.closeAllPrivateTabs"].tap()
        let confirm = app.buttons["confirm.closeAllTabs"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 3))
        Thread.sleep(forTimeInterval: 0.8)
        shot("tabmodel-4-private-close-all-question")
        confirm.tap()
        closeSearch(app)
        shot("tabmodel-5-private-after-close-all")
    }

    // MARK: Lane 2: one close

    /// The closer page's button calls `window.close()`. Tapped by its point: XCUITest can report a
    /// page's button not hittable while the page settles, though it takes the tap.
    private func tapCloseThisTab(_ app: XCUIApplication) {
        let button = app.webViews.buttons["Close this tab"]
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 0.8)
        button.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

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
        tapCloseThisTab(app)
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
        tapCloseThisTab(app)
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
        // Page B's card: after Page A's in the list, so in front of it in the cascade.
        let cardB = gallery.descendants(matching: .any).matching(identifier: "tabCard")
            .matching(NSPredicate(format: "label CONTAINS 'Plain Test B'")).firstMatch
        XCTAssertTrue(cardB.waitForExistence(timeout: 2), "Page B's card")
        Thread.sleep(forTimeInterval: 0.8)
        cardB.swipeUp(velocity: .fast)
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
        // The toast lives `FixedChoices.toastDuration` (4 s) from the close: looked for first, as
        // Page A's restore on a loaded host can take longer than that.
        XCTAssertTrue(app.buttons["toastButton"].waitForExistence(timeout: 3.5), "a regular close offers Reopen")
        waitForPage(app, "Page A")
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
