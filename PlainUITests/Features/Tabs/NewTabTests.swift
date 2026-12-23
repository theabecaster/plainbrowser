import XCTest

/// The quick ways to a new tab without the switcher (docs/research/new-tab.md): the bar's "+",
/// its long press for the other kind, and the swipe past the last tab. Each lands on a new tab
/// with its search field focused. Pages come from the local TestServer.
@MainActor
final class NewTabTests: XCTestCase {
    private var server: TestServer!

    private func launch() throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil {
            server = try TestServer()
            try server.start()
            addTeardownBlock { [server] in server?.stop() }
        }
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        return app
    }

    private func go(_ app: XCUIApplication, to path: String, heading: String) {
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].tap()
            XCTAssertTrue(field.waitFor(timeout: 2))
        }
        field.typeText(server.address(path) + "\n")
        XCTAssertTrue(app.webViews.staticTexts[heading].firstMatch.waitFor(timeout: 10), "page \"\(heading)\" did not show")
    }

    /// Closes the search sheet by hand, as a person would on any screen: its grabber, or Cancel
    /// where the field sits in the top bar (the Duo's inner screen). Waits for one of them to be
    /// tappable, then for the field to let go of the keyboard.
    private func closeSheet(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let grabber = app.buttons["search.close"]
        let cancel = app.buttons["search.cancel"]
        // Cancel (a top bar's card, the Duo's inner screen) reports no hit point to XCUITest there
        // although it takes a tap: its existence is the signal.
        let ready = NSPredicate { _, _ in (grabber.exists && grabber.isHittable) || cancel.exists }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: ready, object: nil)], timeout: 3), .completed,
                       "the sheet's grabber or Cancel", file: file, line: line)
        (grabber.exists && grabber.isHittable ? grabber : cancel).tap()
        let field = app.textFields["searchField"]
        let closed = NSPredicate { _, _ in !(field.exists && field.hasKeyboardFocus) }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: closed, object: nil)], timeout: 3), .completed,
                       "the sheet closed", file: file, line: line)
    }

    /// The new tab's field has the keyboard, and it is empty: a new tab, not this page's address.
    private func expectNewTabField(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let field = app.textFields["searchField"]
        let focused = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: field)
        XCTAssertEqual(fastWait(for: [focused], timeout: 3), .completed, "the new tab's field is not focused", file: file, line: line)
        let text = (field.value as? String) ?? ""
        XCTAssertTrue(text.isEmpty || text == field.placeholderValue, "the field starts empty, got \(text)", file: file, line: line)
    }

    /// Opens the gallery and checks how many tabs the shown list holds (its accessibility value).
    private func expectTabCount(_ app: XCUIApplication, _ count: Int, file: StaticString = #filePath, line: UInt = #line) {
        app.openSwitcher()
        let gallery = app.scrollViews["tabGallery"]
        XCTAssertTrue(gallery.waitFor(timeout: 3), file: file, line: line)
        let value = count == 1 ? "1 tab" : "\(count) tabs"
        let counted = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: gallery)
        XCTAssertEqual(fastWait(for: [counted], timeout: 4), .completed, "expected \(value)", file: file, line: line)
    }

    /// New Tab from a page: the bar's "+" on the Duo, the page sheet's chip on a phone, whose bar
    /// has none (owner, 2026-11-29).
    func testBarPlusOpensANewTabWithTheField() throws {
        let app = try launch()
        go(app, to: "/a", heading: "Page A")
        XCTAssertTrue(app.buttons["more"].firstMatch.waitFor(timeout: 2))
        if app.barHasNewTab {
            XCTAssertEqual(app.buttons["newTab"].firstMatch.label, "New Tab")
        } else {
            XCTAssertFalse(app.buttons["newTab"].exists, "the phone bar has no +")
        }
        app.tapNewTab()
        expectNewTabField(app)
        go(app, to: "/b", heading: "Page B")
        expectTabCount(app, 2)
    }

    /// With no tabs New Tab is there and adds them, regular and private (owner, 2026-12-22: "when
    /// I close all tabs in regular mode, there's no way to add more empty tabs"): the first makes
    /// the empty tab on screen the user's, each next one adds a tab. The start screen keeps its buttons.
    func testNewTabWithNoTabsAddsTabs() throws {
        try addTabsFromNoTabs(launch(), leavingBy: "start.privateTab", name: "regular")
    }

    func testNewTabWithNoPrivateTabsAddsTabs() throws {
        let app = try launch()
        closeSheet(app)
        app.buttons["start.privateTab"].tap()
        expectNewTabField(app)
        closeSheet(app)
        app.openTabsMenu()
        app.buttons["menu.closeTab"].firstMatch.tap()
        try addTabsFromNoTabs(app, leavingBy: "start.regularTab", name: "private")
    }

    private func addTabsFromNoTabs(_ app: XCUIApplication, leavingBy shortcutID: String, name: String) throws {
        let field = app.textFields["searchField"]
        if field.exists && field.hasKeyboardFocus { closeSheet(app) }
        let shortcut = app.buttons[shortcutID]
        XCTAssertTrue(shortcut.waitFor(timeout: 3) && shortcut.isHittable, "no tabs, at rest")
        attachShowingScreen("\(name)-no-tabs")
        for count in 1...4 {
            app.tapNewTab()
            expectNewTabField(app)
            attachShowingScreen("\(name)-new-tab-\(count)-field")
            closeSheet(app)
            XCTAssertTrue(shortcut.waitFor(timeout: 3) && shortcut.isHittable, "the start screen has its buttons")
            attachShowingScreen("\(name)-new-tab-\(count)")
            // Where the row is (the top bar's screens), it shows each of them.
            let strip = app.descendants(matching: .any).matching(identifier: "tabStrip").firstMatch
            guard strip.exists else { continue }
            let tabs = strip.descendants(matching: .any).matching(identifier: "stripTab")
            XCTAssertTrue(waitUntil(timeout: 3) { tabs.count == count }, "\(count) in the row; found \(tabs.count), \(app.descendants(matching: .any).matching(identifier: "tabStrip").count) rows, \(strip.value ?? "")")
            let widest = tabs.allElementsBoundByIndex.map(\.frame.width).max() ?? 0
            XCTAssertLessThan(widest, strip.frame.width / CGFloat(count) + 1, "the tabs share the row")
        }
        expectTabCount(app, 4)
    }

    /// New Tab from Start adds a tab (owner, 2026-11-29: "we should be able to open many new tabs
    /// as we want"): the "+" on the Duo, the page sheet's chip on a phone, as on a page.
    func testNewTabFromStartAddsATab() throws {
        let app = try launch()
        go(app, to: "/a", heading: "Page A")
        app.tapNewTab()
        expectNewTabField(app)
        // Something typed keeps the new tab when the field closes: it rests on its start screen.
        app.textFields["searchField"].typeText("x")
        closeSheet(app)
        XCTAssertTrue(app.otherElements["emptyTab"].waitFor(timeout: 3), "the new tab's start screen")
        // From Start, the same New Tab: a third tab, not the one on screen again.
        app.tapNewTab()
        expectNewTabField(app)
        go(app, to: "/b", heading: "Page B")
        expectTabCount(app, 3)
    }

    func testBarPlusLongPressOpensTheOtherKind() throws {
        let app = try launch()
        go(app, to: "/a", heading: "Page A")
        // The long press on "+" (the Duo), or the tabs menu (a phone), offers New Private Tab.
        app.tapNewTabOfOtherKind(toPrivate: true)
        expectNewTabField(app)
        go(app, to: "/b", heading: "Page B")
        // On a private page the tap stays private and the same place offers a regular tab.
        app.tapNewTabOfOtherKind(toPrivate: false)
        expectNewTabField(app)
    }

    func testSwipePastTheLastTabOpensANewTab() throws {
        let app = try launch()
        go(app, to: "/a", heading: "Page A")
        let pill = app.buttons["addressPill"]
        // A long, slow drag on the pill toward the leading edge: past the card's line, then let go.
        let start = pill.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5))
        let end = app.windowPoint(CGVector(dx: 0.02, dy: 0.5))
            .withOffset(CGVector(dx: 0, dy: pill.frame.midY - app.windowFrame.midY))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
        expectNewTabField(app)
        go(app, to: "/b", heading: "Page B")
        expectTabCount(app, 2)
    }

    /// New Tab over an empty tab adds another: an empty tab is a tab, and the user may open as
    /// many as they want (owner, 2026-11-29; it reused the empty tab until then).
    func testNewTabOverAnEmptyTabAddsAnother() throws {
        let app = try launch()
        go(app, to: "/a", heading: "Page A")
        app.tapNewTab()
        expectNewTabField(app)
        // ⌘T again, on the empty tab with its field up: a new tab beside it.
        try app.typeKeyReachingPlain("t", modifierFlags: .command)
        expectNewTabField(app)
        go(app, to: "/b", heading: "Page B")
        expectTabCount(app, 3)
    }

    /// New Tab from a page, its field closed untouched: it stays on its start screen and the page
    /// does not come back (until 2026-11-30 the close cancelled the New Tab). Then New Tab again
    /// from that New Tab and closed the same way: every New Tab stays (owner, 2026-11-30: "if i tap new tab button in a new tab out
    /// of the switcher it acts funny"; "It stays"). Three tabs, the last on screen. With the bar's
    /// own New Tab, not ⌘T: on the Duo's inner screen a key typed right after a sheet closes is
    /// lost by the simulator.
    func testNewTabFromANewTabStaysWhenItsFieldCloses() throws {
        let app = try launch()
        go(app, to: "/a", heading: "Page A")
        app.tapNewTab()
        expectNewTabField(app)
        closeSheet(app)
        XCTAssertTrue(app.otherElements["emptyTab"].waitFor(timeout: 3), "the first New Tab stays")
        XCTAssertFalse(app.webViews.staticTexts["Page A"].exists, "Page A does not come back")
        app.tapNewTab()
        expectNewTabField(app)
        closeSheet(app)
        XCTAssertTrue(app.otherElements["emptyTab"].waitFor(timeout: 3), "the second New Tab stays on screen")
        expectTabCount(app, 3)
    }

    /// The owner's path: an empty tab opened from its card in the switcher, then New Tab on it and
    /// its field closed untouched: the new tab stays on screen, and the empty one stays too.
    func testNewTabOnAnEmptyTabFromTheSwitcherStays() throws {
        let app = try launch()
        go(app, to: "/a", heading: "Page A")
        app.openSwitcher()
        let gallery = app.scrollViews["tabGallery"]
        XCTAssertTrue(gallery.waitFor(timeout: 3))
        app.buttons["galleryNewTab"].tap()
        expectNewTabField(app)
        closeSheet(app)
        XCTAssertTrue(app.otherElements["emptyTab"].waitFor(timeout: 3))
        app.openSwitcher()
        XCTAssertTrue(gallery.waitFor(timeout: 3))
        let card = gallery.descendants(matching: .any).matching(identifier: "tabCard")
            .matching(NSPredicate(format: "label == 'New Tab'")).firstMatch
        XCTAssertTrue(card.waitFor(timeout: 2))
        card.tap()
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 3))
        app.tapNewTab()
        expectNewTabField(app)
        closeSheet(app)
        XCTAssertTrue(app.otherElements["emptyTab"].waitFor(timeout: 3), "on the new tab's start screen")
        expectTabCount(app, 3)
    }

    /// The switcher opened from a fresh New Tab (the switcher's "+", its field closed with nothing
    /// typed: no way back from there, so it rests on its start screen): the new tab is a "New Tab"
    /// card, the one selected, and a tap on it goes back into it (owner, 2026-11-29).
    func testSwitcherFromAFreshNewTabShowsItsCard() throws {
        let app = try launch()
        go(app, to: "/a", heading: "Page A")
        app.openSwitcher()
        let gallery = app.scrollViews["tabGallery"]
        XCTAssertTrue(gallery.waitFor(timeout: 3))
        app.buttons["galleryNewTab"].tap()
        expectNewTabField(app)
        closeSheet(app)
        XCTAssertTrue(app.otherElements["emptyTab"].waitFor(timeout: 3), "the new tab stays, on its start screen")
        app.openSwitcher()
        XCTAssertTrue(gallery.waitFor(timeout: 3))
        let counted = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '2 tabs'"), object: gallery)
        XCTAssertEqual(fastWait(for: [counted], timeout: 4), .completed, "Page A and the new tab")
        let cards = gallery.descendants(matching: .any).matching(identifier: "tabCard")
        let newTab = cards.matching(NSPredicate(format: "label == 'New Tab'")).firstMatch
        XCTAssertTrue(newTab.waitFor(timeout: 2), "the new tab is a New Tab card")
        XCTAssertTrue(newTab.isSelected, "the tab on screen is the selected card")
        XCTAssertTrue(newTab.isHittable, "in view, not off to a side")
        newTab.tap()
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.otherElements["emptyTab"].waitFor(timeout: 3), "back in the new tab: its start screen")
        expectTabCount(app, 2)
    }

    /// The switcher from the only tab, an empty one: its card alone, selected and centred, as one
    /// page tab's card rests (state rules §6, "Lone card").
    func testLoneNewTabCardRestsCentred() throws {
        let app = try launch()
        // First run: no tab. ⌘T makes the first one (no way back: nothing was on screen), its field
        // closes onto its start screen, and Tabs is there for it.
        closeSheet(app)
        // Outside a field the Duo simulator can drop a typed key before it reaches the app: that
        // skips, a key that arrives and opens nothing still fails (`typeKeyReachingPlain`).
        try app.typeKeyReachingPlain("t", modifierFlags: .command)
        expectNewTabField(app)
        closeSheet(app)
        XCTAssertTrue(app.otherElements["emptyTab"].waitFor(timeout: 3))
        app.openSwitcher()
        let gallery = app.scrollViews["tabGallery"]
        XCTAssertTrue(gallery.waitFor(timeout: 3))
        let counted = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '1 tab'"), object: gallery)
        XCTAssertEqual(fastWait(for: [counted], timeout: 4), .completed)
        let card = gallery.descendants(matching: .any).matching(identifier: "tabCard").firstMatch
        XCTAssertTrue(card.waitFor(timeout: 2))
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertEqual(card.label, "New Tab")
        XCTAssertTrue(card.isSelected)
        // Centred over the switcher's bar, which sits in the screen's safe area: on the Duo's
        // outer screen the window runs under the status column beside it, so the gallery's own
        // frame is wider than the space the card centres in.
        let menu = app.buttons["galleryMenu"], done = app.buttons["galleryDone"]
        XCTAssertTrue(menu.exists && done.exists, "the switcher's bar")
        XCTAssertEqual(card.frame.midX, (menu.frame.minX + done.frame.maxX) / 2, accuracy: 2, "the lone card rests centred")
        card.tap()
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.otherElements["emptyTab"].waitFor(timeout: 3))
    }

    /// Three New Tabs are three tabs and three cards, each a "New Tab" card.
    func testThreeNewTabsMakeThreeCards() throws {
        let app = try launch()
        closeSheet(app)
        for _ in 0..<3 {
            // As above: a key the simulator never delivers skips, one Plain ignores fails.
            try app.typeKeyReachingPlain("t", modifierFlags: .command)
            expectNewTabField(app)
            // Typed text, as a person would (an untouched close keeps it too).
            app.textFields["searchField"].typeText("x")
            closeSheet(app)
        }
        expectTabCount(app, 3)
        let gallery = app.scrollViews["tabGallery"]
        let cards = gallery.descendants(matching: .any).matching(identifier: "tabCard")
            .matching(NSPredicate(format: "label == 'New Tab'"))
        let three = XCTNSPredicateExpectation(predicate: NSPredicate(format: "count == 3"), object: cards)
        XCTAssertEqual(fastWait(for: [three], timeout: 3), .completed, "three New Tab cards, found \(cards.count)")
    }
}
