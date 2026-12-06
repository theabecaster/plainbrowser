import XCTest

/// Tabs end to end: the gallery over the tab store, flick to close and Reopen, the bar swipe,
/// every tab back after a relaunch, and a private tab leaving no history. Pages come from the
/// local TestServer.
@MainActor
final class TabsTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ arguments: [String] = ["-PlainInMemoryStore"]) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil {
            server = try startTestServer()
        }
        let app = XCUIApplication.isolated()
        app.launchArguments += arguments
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        return app
    }

    private func address(_ path: String) -> String {
        "http://" + server.address(path)
    }

    /// Picks `item` from the tabs button's menu (a long press).
    private func tabsMenu(_ app: XCUIApplication, pick item: String, file: StaticString = #filePath, line: UInt = #line) {
        let tabs = app.buttons["tabs"]
        XCTAssertTrue(tabs.waitFor(timeout: 2), file: file, line: line)
        tabs.press(forDuration: 1.0)
        // Items with a subtitle read as "title, subtitle": match the start. In a regular window
        // the strip's and the sidebar's + are "New Tab" too, under the menu: not them.
        let inMenu = NSPredicate(
            format: "label BEGINSWITH %@ AND NOT (identifier IN %@)", item, ["tabStrip.newTab", "sideTabs.newTab"]
        )
        let action = app.buttons.matching(inMenu).firstMatch
        XCTAssertTrue(action.waitFor(timeout: 3), "\"\(item)\" is not in the tabs menu", file: file, line: line)
        action.tap()
    }

    /// Opens `paths` each in its own tab, the first in the launch tab.
    private func openTabs(_ app: XCUIApplication, _ pages: [(path: String, heading: String)]) {
        for (index, page) in pages.enumerated() {
            if index > 0 { tabsMenu(app, pick: "New Tab") }
            app.submit(server.address(page.path))
            app.waitForPage(page.heading)
        }
    }

    private func openGallery(_ app: XCUIApplication) -> XCUIElement {
        app.buttons["tabs"].tap()
        let gallery = app.scrollViews["tabGallery"]
        XCTAssertTrue(gallery.waitFor(timeout: 3))
        return gallery
    }

    private func card(_ gallery: XCUIElement, _ title: String) -> XCUIElement {
        gallery.descendants(matching: .any).matching(identifier: "tabCard").matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
    }

    /// Waits until the gallery says it holds `count` tabs (its accessibility value), cards off
    /// screen included: XCUITest lists only the cells on screen.
    private func waitForTabCount(_ gallery: XCUIElement, _ count: Int, timeout: TimeInterval = 4) -> Bool {
        let value = count == 1 ? "1 tab" : "\(count) tabs"
        let predicate = NSPredicate(format: "value == %@", value)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: gallery)
        return fastWait(for: [expectation], timeout: timeout) == .completed
    }

    func testGalleryShowsEveryTabFlickClosesOneAndReopenBringsItBack() throws {
        let app = try launch()
        openTabs(app, [("/a", "Page A"), ("/b", "Page B"), ("/c", "Page C")])
        let gallery = openGallery(app)
        XCTAssertTrue(waitForTabCount(gallery, 3), "the gallery holds \(String(describing: gallery.value)), not 3 tabs")

        // Swipe Page A's card up (scrolled back to the first card: the gallery opens on the
        // selected, last one): it closes, and the toast offers it back.
        // Two swipes to the first card: a flick moves about one card on the `.fast` cascade.
        gallery.swipeRight(velocity: .fast)
        gallery.swipeRight(velocity: .fast)
        let first = card(gallery, "Plain Test A")
        XCTAssertTrue(first.waitFor(timeout: 2))
        first.swipeUp(velocity: .fast)
        XCTAssertTrue(waitForTabCount(gallery, 2))
        let reopen = app.buttons["reopenTab"]
        XCTAssertTrue(reopen.waitFor(timeout: 2))
        reopen.tap()
        XCTAssertTrue(waitForTabCount(gallery, 3))
        XCTAssertTrue(card(gallery, "Plain Test A").waitFor(timeout: 2), "Page A came back")

        // Opening a card shows its page with its history.
        card(gallery, "Plain Test A").tap()
        app.waitForPage("Page A")
        XCTAssertFalse(gallery.exists)
        XCTAssertEqual(app.buttons["addressPill"].value as? String, address("/a"))
    }

    /// Drags `element` up by `distance` points from its middle at `speed` pt/s, then holds for
    /// `hold` seconds before lifting (0: a flick that lifts while moving).
    private func dragUp(_ element: XCUIElement, by distance: CGFloat, speed: CGFloat, hold: TimeInterval) {
        let start = element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
        let end = start.withOffset(CGVector(dx: 0, dy: -distance))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: XCUIGestureVelocity(speed), thenHoldForDuration: hold)
    }

    /// A card follows a short drag and, let go without a flick, comes back: the tab stays. A short
    /// quick flick closes it (the release is projected, as in the app switcher).
    func testGalleryCardDragReturnsAndAShortFlickCloses() throws {
        let app = try launch()
        openTabs(app, [("/a", "Page A"), ("/b", "Page B")])
        let gallery = openGallery(app)
        XCTAssertTrue(waitForTabCount(gallery, 2))
        let cardB = card(gallery, "Plain Test B")
        XCTAssertTrue(cardB.waitFor(timeout: 2))
        let resting = cardB.frame

        dragUp(cardB, by: 90, speed: 400, hold: 0.4)
        cardB.waitForStableFrame()
        XCTAssertTrue(waitForTabCount(gallery, 2), "a held, short drag keeps the tab")
        XCTAssertEqual(cardB.frame.minY, resting.minY, accuracy: 1, "the card springs back to its place")

        dragUp(cardB, by: 70, speed: 2500, hold: 0)
        XCTAssertTrue(waitForTabCount(gallery, 1), "a short, quick flick up closes the tab")
    }

    /// Each card has a × as well as the flick: a tap closes that tab alone, and the flick still
    /// works on the cards that are left.
    func testCardCloseButtonClosesThatTabOnlyAndTheFlickStillWorks() throws {
        let app = try launch()
        openTabs(app, [("/a", "Page A"), ("/b", "Page B"), ("/c", "Page C")])
        let gallery = openGallery(app)
        XCTAssertTrue(waitForTabCount(gallery, 3))

        // Page A's card is focused with two cards over it: its × shows in the part that is uncovered.
        // Two swipes: a flick moves about one card since the cascade decelerates at `.fast` (a
        // second one at the first card only rubber-bands).
        gallery.swipeRight(velocity: .fast)
        gallery.swipeRight(velocity: .fast)
        let close = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Close Plain Test A")).firstMatch
        XCTAssertTrue(close.waitFor(timeout: 2), "the card has a Close button")
        close.tap()
        XCTAssertTrue(waitForTabCount(gallery, 2), "the × closes the tab")
        XCTAssertFalse(card(gallery, "Plain Test A").waitFor(timeout: 1), "the tapped card is the one that went")
        XCTAssertTrue(card(gallery, "Plain Test B").exists)

        let last = card(gallery, "Plain Test B")
        last.swipeUp(velocity: .fast)
        XCTAssertTrue(waitForTabCount(gallery, 1), "the flick closes a card too")
    }

    func testSwipingTheAddressBarSwitchesTabs() throws {
        let app = try launch()
        openTabs(app, [("/a", "Page A"), ("/b", "Page B")])
        let pill = app.buttons["addressPill"]
        XCTAssertEqual(pill.value as? String, address("/b"))
        // The bar settles after a load (its height springs); a swipe during that is not read as a
        // swipe on the pill, and nothing on screen marks the end (measured: fails without this).
        pause(1)

        // Finger to the right: the previous tab.
        pill.swipeRight(velocity: .fast)
        app.waitForPage("Page A")
        XCTAssertEqual(pill.value as? String, address("/a"))
        // And back.
        pill.swipeLeft(velocity: .fast)
        app.waitForPage("Page B")
        XCTAssertEqual(pill.value as? String, address("/b"))

        // The menu way to the same thing.
        tabsMenu(app, pick: "Previous Tab")
        app.waitForPage("Page A")
    }

    func testRelaunchRestoresEveryTab() throws {
        var app = try launch(["-PlainTestStore", "-PlainResetStore"])
        openTabs(app, [("/a", "Page A"), ("/b", "Page B"), ("/c", "Page C")])
        // Leaving the app writes the tab list and every tab's state.
        XCUIApplication.leaveForAnotherApp()
        // The app saves its tabs on leaving; nothing on screen shows when that is done.
        pause(2)
        app.terminate()

        app = try launch(["-PlainTestStore"])
        // The selected tab, as it was: its page, the bar resting, no keyboard.
        app.waitForPage("Page C")
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        let gallery = openGallery(app)
        XCTAssertTrue(waitForTabCount(gallery, 3), "\(String(describing: gallery.value)) came back, not 3 tabs")
        // A tab that was never on screen this launch opens with its page.
        // Two swipes to the first card: a flick moves about one card on the `.fast` cascade.
        gallery.swipeRight(velocity: .fast)
        gallery.swipeRight(velocity: .fast)
        let first = card(gallery, "Plain Test A")
        XCTAssertTrue(first.waitFor(timeout: 2))
        first.tap()
        app.waitForPage("Page A")
    }

    func testPrivateTabLeavesNoHistory() throws {
        let app = try launch()
        app.submit(server.address("/b"))
        app.waitForPage("Page B")
        tabsMenu(app, pick: "New Private Tab")
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        XCTAssertEqual(app.buttons["addressPill"].label, "Private Address")

        app.buttons["more"].tap()
        let history = app.buttons["History"]
        XCTAssertTrue(history.waitFor(timeout: 3))
        history.tap()
        // A sheet on a phone, the side pane beside the page in a regular window (Duo inner, iPad).
        let sheet = app.otherElements["historySheet"]
        XCTAssertTrue(
            sheet.waitFor(timeout: 3) || app.navigationBars["History"].waitFor(timeout: 1)
                || app.otherElements["sidePane"].waitFor(timeout: 2)
        )
        // Only the list: in a regular window the strip beside it shows the private tab's title.
        let pane = app.otherElements["sidePane"]
        let list: XCUIElement = pane.exists ? pane : app
        XCTAssertTrue(list.staticTexts["Plain Test B"].waitFor(timeout: 3), "the regular tab's visit is in history")
        XCTAssertFalse(list.staticTexts["Plain Test A"].exists, "the private tab's visit must not be in history")
    }
}
