import UIKit
import XCTest

/// docs/state-rules.md, "Closing a tab". Pages come from the local TestServer.
@MainActor
final class TabCloseTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ extra: [String] = []) throws -> XCUIApplication {
        continueAfterFailure = false
        server = try startTestServer()
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore"] + extra
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
        return app
    }

    /// From its long press.
    private func tabsMenu(_ app: XCUIApplication, pick item: String, file: StaticString = #filePath, line: UInt = #line) {
        app.openTabsMenu(file: file, line: line)
        let action = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", item)).firstMatch
        XCTAssertTrue(action.waitFor(timeout: 3), "\"\(item)\" is not in the tabs menu", file: file, line: line)
        action.tap()
    }

    /// Opens the menu, then closes it.
    private func tabsMenuHas(_ app: XCUIApplication, _ identifier: String) -> Bool {
        app.openTabsMenu()
        XCTAssertTrue(app.buttons["menu.closeTab"].waitFor(timeout: 3), "the tabs menu opened")
        let has = app.buttons[identifier].exists
        app.tapOutsideOverlay()
        XCTAssertTrue(app.buttons["menu.closeTab"].waitForNonExistence(timeout: 3))
        return has
    }

    private func openSwitcher(_ app: XCUIApplication) -> XCUIElement {
        app.openSwitcher()
        let gallery = app.scrollViews["tabGallery"]
        XCTAssertTrue(gallery.waitFor(timeout: 3))
        return gallery
    }

    private func waitForTabCount(_ gallery: XCUIElement, _ count: Int) -> Bool {
        let value = count == 1 ? "1 tab" : "\(count) tabs"
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: gallery)
        return fastWait(for: [expectation], timeout: 4) == .completed
    }

    /// By hand: its grabber, or Cancel where the field sits in a top bar.
    private func closeSearch(_ app: XCUIApplication) {
        let grabber = app.buttons["search.close"]
        let cancel = app.buttons["search.cancel"]
        let ready = NSPredicate { _, _ in (grabber.exists && grabber.isHittable) || cancel.exists }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: ready, object: nil)], timeout: 3), .completed)
        (grabber.exists && grabber.isHittable ? grabber : cancel).tap()
        let field = app.textFields["searchField"]
        let closed = NSPredicate { _, _ in !(field.exists && field.hasKeyboardFocus) }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: closed, object: nil)], timeout: 3), .completed)
        // The sheet slides away before the next tap lands.
        pause(0.5)
    }

    /// `plainbrowser`, or `plainbrowser.dev`: `open?url=` is the way a link from another app or a
    /// widget arrives (`perform(.open)`).
    private static let scheme: String = {
        guard let scheme = Bundle(for: TabCloseTests.self).object(forInfoDictionaryKey: "PlainLinkScheme") as? String,
              scheme.hasPrefix("plainbrowser") else { preconditionFailure("PlainUITests/Info.plist has no PlainLinkScheme") }
        return scheme
    }()

    /// As a link from another app.
    private func arrive(_ app: XCUIApplication, _ path: String, heading: String) {
        var components = URLComponents(string: "\(Self.scheme)://open")!
        components.queryItems = [URLQueryItem(name: "url", value: "http://" + server.address(path))]
        XCUIDevice.shared.system.open(components.url!)
        let confirm = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"]
        if confirm.waitFor(timeout: 3) { confirm.tap() }
        app.waitForPage(heading)
    }

    /// For the list on screen, then back to the page.
    private func expectTabCount(_ app: XCUIApplication, _ count: Int, file: StaticString = #filePath, line: UInt = #line) {
        let gallery = openSwitcher(app)
        XCTAssertTrue(waitForTabCount(gallery, count), "expected \(count); found \(String(describing: gallery.value))", file: file, line: line)
        app.buttons["galleryDone"].tap()
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 3), file: file, line: line)
    }

    // MARK: Lane 3: always a tab

    /// Never "no tab": its start screen with the search field, and Reopen fills it instead of
    /// adding a tab beside it.
    func testTheLastCloseLeavesAnEmptyTabThatReopenFills() throws {
        let app = try launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        tabsMenu(app, pick: "Close Tab")
        // The start screen with no tabs, at rest: no field opens by itself.
        XCTAssertTrue(app.otherElements["emptyTab"].waitFor(timeout: 3), "an empty tab, not nothing")
        let field = app.textFields["searchField"]
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertFalse(field.exists && field.hasKeyboardFocus, "the last close rests, keyboard down")
        // Alone, it is the start screen with nothing open: no Tabs, but in the wide top bar.
        XCTAssertEqual(app.tabsButton.exists, app.chromeOnTop)
        let reopen = app.buttons["start.reopenClosedTab"]
        XCTAssertTrue(reopen.waitFor(timeout: 3))
        reopen.tap()
        app.waitForPage("Page A")
        expectTabCount(app, 1)
    }

    /// Never an empty tab the user opened.
    func testALinkFromAnotherAppFillsOnlyTheFallback() throws {
        let app = try launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        tabsMenu(app, pick: "Close Tab")
        XCTAssertTrue(app.otherElements["emptyTab"].waitFor(timeout: 3))
        arrive(app, "/b", heading: "Page B")
        expectTabCount(app, 1)

        // It stays theirs: the link opens beside it.
        app.tapNewTab()
        closeSearch(app)
        XCTAssertTrue(app.otherElements["emptyTab"].waitFor(timeout: 3))
        arrive(app, "/c", heading: "Page C")
        expectTabCount(app, 3)
    }

    /// Never a start screen over restored tabs.
    func testRelaunchAfterPrivateShowsTheRegularTabSeenLast() throws {
        continueAfterFailure = false
        server = try startTestServer()
        var app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainTestStore", "-PlainResetStore"]
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        tabsMenu(app, pick: "New Private Tab")
        app.submit(server.address("/b"))
        app.waitForPage("Page B")
        XCUIApplication.leaveForAnotherApp()
        // The app saves its tabs on leaving; nothing on screen shows when that is done.
        pause(2)
        app.terminate()

        app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainTestStore"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        let field = app.textFields["searchField"]
        if field.waitFor(timeout: 2), field.hasKeyboardFocus { closeSearch(app) }
        app.waitForPage("Page A")
        XCTAssertFalse(app.otherElements["emptyTab"].exists, "not a start screen over the restored tab")
        XCTAssertEqual(app.buttons["addressPill"].label, "Address", "a relaunch is never private")
    }

    // MARK: Lane 6: private rules

    /// Leaving touches nothing in private: the private page waits in its list.
    func testLeavePrivateIsInMoreOnEveryPrivateTab() throws {
        let app = try launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        tabsMenu(app, pick: "New Private Tab")
        app.submit(server.address("/b"))
        app.waitForPage("Page B")
        XCTAssertEqual(app.buttons["addressPill"].label, "Private Address")
        app.buttons["more"].tap()
        let leave = app.buttons["more.leavePrivate"]
        XCTAssertTrue(leave.waitFor(timeout: 3), "Leave Private on a private page")
        leave.tap()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 3) && field.hasKeyboardFocus, "a regular tab's field")
        closeSearch(app)
        XCTAssertEqual(app.buttons["addressPill"].label, "Address", "out of private")
        let gallery = openSwitcher(app)
        XCTAssertEqual(app.buttons["galleryPrivate"].value as? String, "1 tab", "the private page waits")
        app.buttons["galleryDone"].tap()
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 3))
    }

    /// It acts only on the mode on screen: in private it closes every private tab, stays private,
    /// and the regular tab waits.
    func testCloseAllAsksTheSameInBothModesAndKeepsTheOtherMode() throws {
        let app = try launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        tabsMenu(app, pick: "New Tab")
        app.submit(server.address("/c"))
        app.waitForPage("Page C")
        tabsMenu(app, pick: "Close All 2 Tabs")
        let confirm = app.buttons["confirm.closeAllTabs"].firstMatch
        XCTAssertTrue(confirm.waitFor(timeout: 3), "regular asks")
        XCTAssertEqual(confirm.label, "Close All 2 Tabs")
        // The sheet's Cancel where it draws one; else a tap outside, its other way out.
        let cancel = app.buttons["Cancel"].firstMatch
        if cancel.exists, cancel.isHittable { cancel.tap() } else { app.tapOutsideOverlay() }
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 3))
        app.waitForPage("Page C")

        tabsMenu(app, pick: "New Private Tab")
        app.submit(server.address("/b"))
        app.waitForPage("Page B")
        tabsMenu(app, pick: "New Private Tab")
        app.submit(server.address("/opener"))
        app.waitForPage("Opener Page")
        tabsMenu(app, pick: "Close All 2 Private Tabs")
        XCTAssertTrue(confirm.waitFor(timeout: 3), "private asks the same way")
        XCTAssertEqual(confirm.label, "Close All 2 Private Tabs")
        confirm.tap()
        let field = app.textFields["searchField"]
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertFalse(field.exists && field.hasKeyboardFocus, "Close All rests on the no-tabs screen")
        XCTAssertEqual(app.buttons["addressPill"].label, "Private Address", "Close All never leaves the mode")
        XCTAssertTrue(app.staticTexts["start.privateTitle"].waitFor(timeout: 3), "a fresh private start screen")
        XCTAssertTrue(app.buttons["start.regularTab"].exists, "Leave Private is on it")
        XCTAssertFalse(app.webViews.staticTexts["Opener Page"].exists, "the closed private page is gone")
        let gallery = openSwitcher(app)
        XCTAssertEqual(app.buttons["galleryRegular"].value as? String, "2 tabs", "the regular tabs are untouched")
        app.buttons["galleryDone"].tap()
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 3))
    }

    /// In a new private tab.
    func testALinkFromAnotherAppInPrivateStaysPrivate() throws {
        let app = try launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        tabsMenu(app, pick: "New Private Tab")
        app.submit(server.address("/b"))
        app.waitForPage("Page B")
        arrive(app, "/c", heading: "Page C")
        XCTAssertEqual(app.buttons["addressPill"].label, "Private Address", "still private")
        let gallery = openSwitcher(app)
        XCTAssertTrue(waitForTabCount(gallery, 2), "a new private tab beside Page B")
        XCTAssertEqual(app.buttons["galleryRegular"].value as? String, "1 tab")
        app.buttons["galleryDone"].tap()
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 3))
    }

    // MARK: Captures (the matrix's sheets; the design review reads them)


    /// More's Leave Private on a private page, Close All's question in private, the private start
    /// screen after the last private tab closed, and the start screen with nothing open after the
    /// last regular tab closed.
    func testCaptureTabModel() throws {
        let app = try launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        tabsMenu(app, pick: "Close Tab")
        XCTAssertTrue(app.otherElements["emptyTab"].waitFor(timeout: 3))
        attachEveryScreen("tabmodel-1-last-close-start")
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        tabsMenu(app, pick: "New Private Tab")
        app.submit(server.address("/b"))
        app.waitForPage("Page B")
        app.buttons["more"].tap()
        XCTAssertTrue(app.buttons["more.leavePrivate"].waitFor(timeout: 3))
        // Settle before the shot.
        pause(0.8)
        attachEveryScreen("tabmodel-2-private-page-more")
        app.tapOutsideOverlay()
        XCTAssertTrue(app.buttons["more.leavePrivate"].waitForNonExistence(timeout: 3))
        tabsMenu(app, pick: "New Private Tab")
        app.submit(server.address("/c"))
        app.waitForPage("Page C")
        app.openTabsMenu()
        XCTAssertTrue(app.buttons["menu.closeAllPrivateTabs"].waitFor(timeout: 3))
        // Settle before the shot.
        pause(0.6)
        attachEveryScreen("tabmodel-3-private-tabs-menu")
        app.buttons["menu.closeAllPrivateTabs"].tap()
        let confirm = app.buttons["confirm.closeAllTabs"].firstMatch
        XCTAssertTrue(confirm.waitFor(timeout: 3))
        // Settle before the shot.
        pause(0.8)
        attachEveryScreen("tabmodel-4-private-close-all-question")
        confirm.tap()
        XCTAssertTrue(app.staticTexts["start.privateTitle"].waitFor(timeout: 3))
        attachEveryScreen("tabmodel-5-private-after-close-all")
    }

    // MARK: Lane 2: one close

    /// It calls `window.close()`. Tapped by its point: XCUITest can report a page's button not
    /// hittable while the page settles, though it takes the tap.
    private func tapCloseThisTab(_ app: XCUIApplication) {
        let button = app.webViews.buttons["Close this tab"]
        XCTAssertTrue(button.waitFor(timeout: 5))
        button.waitForStableFrame()
        button.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    /// No toast: it is navigation.
    func testBackOnAChildClosesItWithoutAToastAndReopenBringsItBack() throws {
        let app = try launch()
        app.submit(server.address("/opener"))
        app.waitForPage("Opener Page")
        app.webViews.links["Open B in a new tab"].tap()
        app.waitForPage("Page B")
        app.buttons["back"].tap()
        app.waitForPage("Opener Page")
        XCTAssertFalse(app.buttons["toastButton"].waitFor(timeout: 1.5), "Back offers no toast")
        tabsMenu(app, pick: "Reopen Closed Tab")
        app.waitForPage("Page B")
    }

    /// As Close Tab does: the opener shows, no toast.
    func testWindowCloseIsACloseWithUndo() throws {
        let app = try launch()
        app.submit(server.address("/closer-opener"))
        app.waitForPage("Closer Opener")
        app.webViews.links["Open the closer"].tap()
        app.waitForPage("Closer Page")
        tapCloseThisTab(app)
        app.waitForPage("Closer Opener")
        XCTAssertFalse(app.webViews.staticTexts["Closer Page"].exists)
        XCTAssertFalse(app.buttons["toastButton"].waitFor(timeout: 1.5), "window.close() offers no toast")
        tabsMenu(app, pick: "Reopen Closed Tab")
        app.waitForPage("Closer Page")
    }

    /// As every other close. Skips when the simulator delivers no key to this launch
    /// (docs/decisions.md, "⌘-key UI tests on the Duo simulator").
    func testCommandZUndoesBackAndWindowClose() throws {
        let app = try launch()
        app.submit(server.address("/opener"))
        app.waitForPage("Opener Page")
        app.webViews.links["Open B in a new tab"].tap()
        app.waitForPage("Page B")
        app.buttons["back"].tap()
        app.waitForPage("Opener Page")
        // The undo for the closed tab registers after the page shows; nothing shows when.
        pause(0.6)
        try app.typeKeyReachingPlain("z", modifierFlags: .command)
        app.waitForPage("Page B")

        app.submit(server.address("/closer-opener"))
        app.waitForPage("Closer Opener")
        app.webViews.links["Open the closer"].tap()
        app.waitForPage("Closer Page")
        tapCloseThisTab(app)
        app.waitForPage("Closer Opener")
        // The undo for the closed tab registers after the page shows; nothing shows when.
        pause(0.6)
        try app.typeKeyReachingPlain("z", modifierFlags: .command)
        app.waitForPage("Closer Page")
    }

    /// The switcher's own Reopen brings exactly that card back.
    func testClosingATabOffScreenChangesNothingOnScreen() throws {
        let app = try launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        tabsMenu(app, pick: "New Tab")
        app.submit(server.address("/b"))
        app.waitForPage("Page B")
        // Back to Page A with Previous Tab: Page B's card is then the one off screen, in front.
        tabsMenu(app, pick: "Previous Tab")
        app.waitForPage("Page A")
        let gallery = openSwitcher(app)
        XCTAssertTrue(waitForTabCount(gallery, 2))
        // Page B's card: after Page A's in the list, so in front of it in the cascade.
        let cardB = gallery.descendants(matching: .any).matching(identifier: "tabCard")
            .matching(NSPredicate(format: "label CONTAINS 'Plain Test B'")).firstMatch
        XCTAssertTrue(cardB.waitFor(timeout: 2), "Page B's card")
        cardB.waitForStableFrame()
        cardB.swipeUp(velocity: .fast)
        XCTAssertTrue(waitForTabCount(gallery, 1))
        XCTAssertTrue(app.buttons["reopenTab"].waitFor(timeout: 2), "the switcher offers its Reopen")
        app.buttons["galleryDone"].tap()
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 3))
        app.waitForPage("Page A")
        XCTAssertFalse(app.webViews.staticTexts["Page B"].exists)
    }

    /// Before its time, and does not press its button.
    func testASwipeDownTakesTheToastAway() throws {
        let app = try launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        tabsMenu(app, pick: "New Tab")
        app.submit(server.address("/b"))
        app.waitForPage("Page B")
        tabsMenu(app, pick: "Close Tab")
        let reopen = app.buttons["toastButton"]
        XCTAssertTrue(reopen.waitFor(timeout: 3.5))
        // `swipeDown()` keeps inside the small label: too short for a swipe.
        let start = app.staticTexts["Tab closed"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 90)), withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(reopen.waitForNonExistence(timeout: 1), "gone before its 4 s")
        app.waitForPage("Page A")
    }

    /// After a regular close a private tab's menus offer no Reopen Closed Tab: it would leave
    /// private for a regular tab.
    func testTabUndoIsOffInPrivate() throws {
        let app = try launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        tabsMenu(app, pick: "New Tab")
        app.submit(server.address("/b"))
        app.waitForPage("Page B")
        tabsMenu(app, pick: "Close Tab")
        // The toast lives `FixedChoices.toastDuration` (4 s) from the close: looked for first, as
        // Page A's restore on a loaded host can take longer than that.
        XCTAssertTrue(app.buttons["toastButton"].waitFor(timeout: 3.5), "a regular close offers Reopen")
        app.waitForPage("Page A")
        XCTAssertTrue(tabsMenuHas(app, "menu.reopenClosedTab"), "a regular tab offers Reopen Closed Tab")

        tabsMenu(app, pick: "New Private Tab")
        app.submit(server.address("/c"))
        app.waitForPage("Page C")
        XCTAssertFalse(tabsMenuHas(app, "menu.reopenClosedTab"), "no tab undo in private")
        app.buttons["more"].tap()
        XCTAssertTrue(app.buttons["more.leavePrivate"].waitFor(timeout: 3), "More has Leave Private in private")
        XCTAssertFalse(app.buttons["menu.reopenClosedTab"].exists, "More has no Reopen Closed Tab")
    }

    /// The menu is held open: the tap closes no tab, and More's next tap opens the page sheet, not
    /// the menu's Close Tab, which covers More on a phone's side. A dismissing tap at the
    /// simulator's Dynamic Island goes to the island, and the menu stays.
    func testATapOnThePageClosesTheTabsMenuSidewaysAndKeepsTheTab() throws {
        try skipIfDuoRotation()
        addTeardownBlock { XCUIDevice.shared.orientation = .portrait }
        let app = try launch(["-PlainUITestNoMenuDrag"])
        // Turned after the launch, which sets the matrix's orientation; a window that does not
        // turn (an iPad's window held at a size) skips.
        XCUIDevice.shared.orientation = .landscapeLeft
        let window = app.windows.firstMatch
        try XCTSkipUnless(PlainUITests.waitUntil(timeout: 5) { window.frame.width > window.frame.height }, "the window did not turn")
        app.go(to: server.address("/a"), heading: "Page A")
        app.openTabsMenu()
        let closeTab = app.buttons["menu.closeTab"].firstMatch
        XCTAssertTrue(closeTab.waitFor(timeout: 3), "the tabs menu opened")
        app.tapOutsideOverlay()
        XCTAssertTrue(closeTab.waitForNonExistence(timeout: 3), "the tap on the page closed the menu")
        XCTAssertFalse(app.buttons["toastButton"].waitFor(timeout: 1), "no tab closed")
        app.waitForPage("Page A")
        guard app.hasPhoneBar() else { return }
        app.buttons["more"].firstMatch.tap()
        XCTAssertTrue(app.buttons["more.newTab"].waitFor(timeout: 3), "More opened its page sheet")
        XCTAssertFalse(app.buttons["toastButton"].exists, "More closed no tab")
    }

    // MARK: Lane 10: Close Other Tabs

    /// `pages` open (the last on screen), then `privatePages`, in Tab Layout `layout` when given;
    /// `split` puts the last two side by side (wide windows, landscape on an iPad).
    private func launchOpen(
        _ pages: [String], privatePages: [String] = [], layout: String? = nil, split: Bool = false, extra: [String] = []
    ) throws -> XCUIApplication {
        continueAfterFailure = false
        server = try startTestServer()
        if split, UIDevice.current.userInterfaceIdiom == .pad {
            XCUIDevice.shared.orientation = .landscapeLeft
            addTeardownBlock { XCUIDevice.shared.orientation = .portrait }
        }
        let app = XCUIApplication.isolated()
        // A list's menu opens without the drag lift under it (`TestIsolation.disablesMenuDrag`).
        var arguments = ["-PlainInMemoryStore", "-PlainUITestNoMenuDrag"] + extra
        if let layout { arguments += ["-PlainTabLayout", layout] }
        let url = { (path: String) in "http://" + self.server.address(path) }
        if !pages.isEmpty { arguments += ["-PlainOpen", pages.map(url).joined(separator: ",")] }
        if !privatePages.isEmpty { arguments += ["-PlainOpenPrivate", privatePages.map(url).joined(separator: ",")] }
        if split { arguments.append("-PlainSplit") }
        app.launchArguments += arguments
        app.launch()
        XCTAssertTrue(app.buttons["addressPill"].waitFor(timeout: 8))
        return app
    }

    private func waitUntil(
        _ what: String, timeout: TimeInterval = 6, file: StaticString = #filePath, line: UInt = #line, _ condition: @escaping () -> Bool
    ) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        if fastWait(for: [expectation], timeout: timeout) != .completed {
            attachEveryScreen("failed-\(line)")
            XCTFail(what, file: file, line: line)
        }
    }

    /// In the menu open now; answers its question (`count` > 1).
    private func closeOthers(_ app: XCUIApplication, count: Int, private isPrivate: Bool = false, file: StaticString = #filePath, line: UInt = #line) {
        let item = app.buttons["menu.closeOtherTabs"]
        XCTAssertTrue(item.waitFor(timeout: 3), "Close Other Tabs is not in the menu", file: file, line: line)
        let words = count == 1 ? "Close 1 Other \(isPrivate ? "Private Tab" : "Tab")" : "Close \(count) Other \(isPrivate ? "Private Tabs" : "Tabs")"
        XCTAssertEqual(item.label, words, file: file, line: line)
        item.tap()
        let confirm = app.buttons["confirm.closeOtherTabs"].firstMatch
        if count > 1 {
            XCTAssertTrue(confirm.waitFor(timeout: 3), "more than one: it asks", file: file, line: line)
            XCTAssertEqual(confirm.label, words, file: file, line: line)
            // Settle before the shot.
            pause(0.6)
            attachEveryScreen("closeothers-question")
            confirm.tap()
        } else {
            // One goes at once: callers look for its result first (the toast lives 4 s), then check
            // that no question came (`noQuestion`).
        }
    }

    private func noQuestion(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(app.buttons["confirm.closeOtherTabs"].exists, "one: it never asks", file: file, line: line)
    }

    /// Between Close Tab and Close All; the batch is one Reopen ("Reopen 2 Tabs") that brings all
    /// of it back.
    func testCloseOtherTabsFromTheTabsMenuAsksAndIsOneUndo() throws {
        let app = try launchOpen(["/a", "/b", "/c"])
        app.waitForPage("Page C")
        app.openTabsMenu()
        let item = app.buttons["menu.closeOtherTabs"]
        XCTAssertTrue(item.waitFor(timeout: 3))
        let close = app.buttons["menu.closeTab"], closeAll = app.buttons["menu.closeAllTabs"]
        XCTAssertTrue(close.exists && closeAll.exists)
        // One order wherever the menu opens: Close Tab, Close Other Tabs, Close All, top to bottom
        // or bottom to top as UIKit puts it next to the finger.
        let ys = [close, item, closeAll].map(\.frame.midY)
        XCTAssertTrue(ys == ys.sorted() || ys == ys.sorted().reversed(), "Close Other Tabs sits between Close Tab and Close All: \(ys)")
        // Settle before the shot.
        pause(0.6)
        attachEveryScreen("closeothers-tabs-menu")
        closeOthers(app, count: 2)
        let reopen = app.buttons["toastButton"]
        XCTAssertTrue(reopen.waitFor(timeout: 3), "one Reopen for the batch")
        XCTAssertEqual(reopen.label, "Reopen 2 Tabs")
        attachEveryScreen("closeothers-toast")
        app.waitForPage("Page C")
        reopen.tap()
        expectTabCount(app, 3)
    }

    /// At once, offering that one back; with no other tab it is not offered.
    func testCloseOtherTabsWithOneOtherDoesNotAsk() throws {
        let app = try launchOpen(["/a", "/b"])
        app.waitForPage("Page B")
        app.openTabsMenu()
        closeOthers(app, count: 1)
        let reopen = app.buttons["toastButton"]
        waitUntil("the Reopen toast", timeout: 3) { reopen.exists }
        XCTAssertEqual(reopen.label, "Reopen Tab")
        noQuestion(app)
        app.waitForPage("Page B")
        XCTAssertFalse(tabsMenuHas(app, "menu.closeOtherTabs"), "nothing else to close: no item")
    }

    /// The card kept takes the screen when the tab on screen closed, and the switcher's own Reopen
    /// names the count.
    func testCloseOtherTabsFromASwitcherCard() throws {
        // Only the card's menu, no drag: without the lift under it, which stays paused while the
        // menu shows and keeps XCUITest from ever seeing the app idle (`TestIsolation.disablesMenuDrag`).
        let app = try launch(["-PlainUITestNoMenuDrag"])
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        tabsMenu(app, pick: "New Tab")
        app.submit(server.address("/b"))
        app.waitForPage("Page B")
        tabsMenu(app, pick: "New Tab")
        app.submit(server.address("/c"))
        app.waitForPage("Page C")
        tabsMenu(app, pick: "Previous Tab")
        app.waitForPage("Page B")
        tabsMenu(app, pick: "Previous Tab")
        app.waitForPage("Page A")
        let gallery = openSwitcher(app)
        XCTAssertTrue(waitForTabCount(gallery, 3))
        // Page B's card: beside Page A's (on screen) and in front of it in the cascade, which
        // opens on Page A's card (Page C's may be past the edge).
        let cardB = gallery.descendants(matching: .any).matching(identifier: "tabCard")
            .matching(NSPredicate(format: "label CONTAINS 'Plain Test B'")).firstMatch
        XCTAssertTrue(cardB.waitFor(timeout: 3), "Page B's card")
        cardB.waitForStableFrame()
        cardB.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["menu.closeOtherTabs"].waitFor(timeout: 3))
        // Settle before the shot.
        pause(0.6)
        attachEveryScreen("closeothers-card-menu")
        closeOthers(app, count: 2)
        XCTAssertTrue(waitForTabCount(gallery, 1))
        let reopen = app.buttons["reopenTab"]
        XCTAssertTrue(reopen.waitFor(timeout: 3), "the switcher offers its Reopen")
        XCTAssertEqual(reopen.label, "Reopen 2 Tabs")
        app.buttons["galleryDone"].tap()
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 3))
        // Page A, on screen, closed: the card kept takes the screen.
        app.waitForPage("Page B")
    }

    /// Beside its card, or over it where neither above nor below the card has room.
    func testCloseOthersQuestionIsShownWhole() throws {
        try checkTheQuestionIsWhole("default")
    }

    func testCloseOthersQuestionIsShownWholeInTheLargestText() throws {
        try checkTheQuestionIsWhole("largest", ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
    }

    private func checkTheQuestionIsWhole(_ size: String, _ arguments: [String] = []) throws {
        addTeardownBlock { XCUIDevice.shared.orientation = .portrait }
        let app = try launchOpen(["/a", "/b", "/c"], extra: arguments)
        app.waitForPage("Page C")
        let button = app.buttons["confirm.closeOtherTabs"].firstMatch
        var cut: [String] = []
        func look(_ name: String) {
            attachMainScreen("closeothers-whole-\(size)-\(name)")
            let question = app.sheets.firstMatch.frame, whole = button.frame
            // As much of the question under its button as over it.
            if !question.contains(whole) || abs((question.maxY - whole.maxY) - (whole.minY - question.minY)) > 1 {
                cut.append("\(name): question \(question), button \(whole)")
            }
        }
        for (name, orientation) in [("side", UIDeviceOrientation.landscapeLeft), ("upright", .portrait)] {
            XCUIDevice.shared.orientation = orientation
            app.buttons["addressPill"].waitForStableFrame()
            let gallery = openSwitcher(app)
            XCTAssertTrue(waitForTabCount(gallery, 3))
            let middle = app.windows.firstMatch.frame.midX
            let cards = gallery.descendants(matching: .any).matching(identifier: "tabCard").allElementsBoundByIndex
            let card = try XCTUnwrap(cards.min { abs($0.frame.midX - middle) < abs($1.frame.midX - middle) })
            card.waitForStableFrame()
            card.press(forDuration: 1.0)
            let item = app.buttons["menu.closeOtherTabs"]
            // In the largest text the menu is longer than a phone on its side.
            if !item.waitFor(timeout: 3) || !item.isHittable { app.collectionViews.firstMatch.swipeUp() }
            XCTAssertTrue(item.waitFor(timeout: 3), "Close Other Tabs is not in the menu")
            item.tap()
            XCTAssertTrue(button.waitFor(timeout: 3), "it asks")
            button.waitForStableFrame()
            look(name)
            // The phone turns while it asks.
            let before = app.windows.firstMatch.frame
            XCUIDevice.shared.orientation = name == "side" ? .portrait : .landscapeLeft
            // Not required: the open Duo keeps its shape.
            let turned = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.windows.firstMatch.frame != before }, object: nil)
            _ = fastWait(for: [turned], timeout: 2)
            button.waitForStableFrame()
            look("\(name)-turned")
            if name == "upright" { break }
            app.tapInWindow(CGVector(dx: 0.5, dy: 0.96))
            XCTAssertTrue(button.waitForNonExistence(timeout: 3))
            app.buttons["galleryDone"].tap()
            XCTAssertTrue(gallery.waitForNonExistence(timeout: 3))
        }
        XCTAssertEqual(cut, [])
    }

    /// Only the private list; it asks the same way, and nothing comes back (tab undo is off in
    /// private). The window stays private.
    func testCloseOtherPrivateTabsKeepsTheRegularOnesAndOffersNoUndo() throws {
        let app = try launchOpen(["/a"], privatePages: ["/b", "/c", "/opener"])
        app.waitForPage("Opener Page")
        XCTAssertEqual(app.buttons["addressPill"].label, "Private Address")
        app.openTabsMenu()
        closeOthers(app, count: 2, private: true)
        app.waitForPage("Opener Page")
        XCTAssertFalse(app.buttons["toastButton"].waitFor(timeout: 1.5), "no Reopen in private")
        XCTAssertEqual(app.buttons["addressPill"].label, "Private Address", "still private")
        let gallery = openSwitcher(app)
        XCTAssertTrue(waitForTabCount(gallery, 1), "one private tab left")
        XCTAssertEqual(app.buttons["galleryRegular"].value as? String, "1 tab", "the regular tab is untouched")
        app.buttons["galleryDone"].tap()
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 3))
    }

    private func stripTabs(_ app: XCUIApplication) -> XCUIElementQuery {
        app.otherElements["tabStrip"].descendants(matching: .any).matching(identifier: "stripTab")
    }

    /// Tab Layout Above, wide screens: the tab kept off screen takes the window.
    func testCloseOtherTabsFromAStripTab() throws {
        try skipUnlessAWideWindowIsPossible()
        let app = try launchOpen(["/a", "/b", "/c"], layout: "above")
        app.waitForPage("Page C")
        try XCTSkipUnless(app.otherElements["tabStrip"].waitFor(timeout: 3), "no strip on this screen")
        let tabs = stripTabs(app)
        waitUntil("three tabs in the strip") { tabs.count == 3 }
        tabs.element(boundBy: 0).press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["menu.closeOtherTabs"].waitFor(timeout: 3))
        // Settle before the shot.
        pause(0.6)
        attachEveryScreen("closeothers-strip-menu")
        closeOthers(app, count: 2)
        waitUntil("one tab left in the strip") { tabs.count == 1 }
        app.waitForPage("Page A")
        XCTAssertEqual(app.buttons["toastButton"].label, "Reopen 2 Tabs")
    }

    /// Tab Layout Left.
    func testCloseOtherTabsFromASidebarRow() throws {
        try skipUnlessAWideWindowIsPossible()
        let app = try launchOpen(["/a", "/b", "/c"], layout: "left")
        app.waitForPage("Page C")
        let sidebar = app.otherElements["sideTabs"]
        try XCTSkipUnless(sidebar.waitFor(timeout: 3), "no sidebar on this screen")
        let rows = sidebar.descendants(matching: .any).matching(identifier: "sideTab")
        waitUntil("three rows") { rows.count == 3 }
        rows.element(boundBy: 1).press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["menu.closeOtherTabs"].waitFor(timeout: 3))
        // Settle before the shot.
        pause(0.6)
        attachEveryScreen("closeothers-sidebar-menu")
        closeOthers(app, count: 2)
        waitUntil("one row left") { rows.count == 1 }
        app.waitForPage("Page B")
    }

    /// On the split's entry it closes only the tab outside it, at once (one to close), and both
    /// pages stay side by side.
    func testCloseOtherTabsKeepsTheSplitPartner() throws {
        try skipUnlessAWideWindowIsPossible()
        let app = try launchOpen(["/a", "/b", "/c"], layout: "above", split: true)
        let width = app.windows.firstMatch.frame.width
        try XCTSkipUnless(width >= 900, "needs a window a split fits in (window is \(Int(width)) pt wide)")
        let strip = app.otherElements["tabStrip"]
        let splits = strip.descendants(matching: .any).matching(identifier: "stripSplit")
        waitUntil("the split's entry beside one tab", timeout: 20) { splits.count == 1 && self.stripTabs(app).count == 1 }
        splits.firstMatch.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["menu.closeOtherTabs"].waitFor(timeout: 3))
        // Settle before the shot.
        pause(0.6)
        attachEveryScreen("closeothers-split-menu")
        closeOthers(app, count: 1)
        waitUntil("only the split is left") { splits.count == 1 && self.stripTabs(app).count == 0 }
        noQuestion(app)
        let b = app.webViews.staticTexts["Page B"], c = app.webViews.staticTexts["Page C"]
        waitUntil("both halves still on screen") { b.exists && c.exists }
    }
}
