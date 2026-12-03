import XCTest

/// Safari's gestures and keys in Plain (docs/research/gestures.md): the hardware keyboard's
/// shortcuts, the history list on a long press of Back and Forward, Close All Tabs from the tabs
/// button, the system's undo for a close, pull to refresh, the pinch in that summarizes a page
/// (every screen), and on the Duo's inner screen the trailing edge going forward before it opens
/// the side pane.
@MainActor
final class GestureTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ arguments: [String] = []) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil {
            server = try TestServer()
            try server.start()
            addTeardownBlock { [server] in server?.stop() }
        }
        let app = XCUIApplication.isolated()
        app.launchArguments += arguments
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        return app
    }

    private func go(_ app: XCUIApplication, to path: String, heading: String) {
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].firstMatch.tap()
            XCTAssertTrue(field.waitForExistence(timeout: 2))
        }
        field.typeText(server.address(path) + "\n")
        waitForPage(app, heading)
    }

    private func waitForPage(_ app: XCUIApplication, _ heading: String, timeout: TimeInterval = 10,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.webViews.staticTexts[heading].waitForExistence(timeout: timeout),
                      "page \"\(heading)\" did not show", file: file, line: line)
    }

    private func wait(_ condition: @escaping () -> Bool, timeout: TimeInterval = 5, _ message: String,
                      file: StaticString = #filePath, line: UInt = #line) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [expectation], timeout: timeout), .completed, message, file: file, line: line)
    }

    /// Page A, then its link to B: one page back.
    private func openAThenB(_ app: XCUIApplication) {
        go(app, to: "/a", heading: "Page A")
        app.webViews.links["Go to B"].tap()
        waitForPage(app, "Page B")
    }

    // MARK: Keys

    func testKeyboardShortcutsMoveThroughHistoryAndTabs() throws {
        let app = try launch()
        openAThenB(app)
        // Back is enabled once the link's page committed: the key follows the button.
        let back = app.buttons["back"].firstMatch
        wait({ back.exists && back.isEnabled }, timeout: 6, "Back is enabled")
        settleForKeys(app)

        // ⌘[ and ⌘]: Back and Forward.
        try app.typeKeyReachingPlain("[", modifierFlags: .command)
        waitForPage(app, "Page A")
        try app.typeKeyReachingPlain("]", modifierFlags: .command)
        waitForPage(app, "Page B")

        // ⌘T: a new tab with the field open; Escape closes the field, back to the empty tab.
        try app.typeKeyReachingPlain("t", modifierFlags: .command)
        let field = app.textFields["searchField"]
        wait({ field.exists && field.hasKeyboardFocus }, "⌘T opens the field")
        field.typeText(server.address("/c") + "\n")
        waitForPage(app, "Page C")

        // ⌘1 the first tab, ⌘9 the last, ⌃Tab the next, ⌃⇧Tab the previous.
        try app.typeKeyReachingPlain("1", modifierFlags: .command)
        waitForPage(app, "Page B")
        try app.typeKeyReachingPlain("9", modifierFlags: .command)
        waitForPage(app, "Page C")
        try app.typeKeyReachingPlain(XCUIKeyboardKey.tab.rawValue, modifierFlags: [.control, .shift])
        waitForPage(app, "Page B")
        try app.typeKeyReachingPlain(XCUIKeyboardKey.tab.rawValue, modifierFlags: .control)
        waitForPage(app, "Page C")

        // ⌘W closes the tab; ⌘⇧T brings it back.
        try app.typeKeyReachingPlain("w", modifierFlags: .command)
        waitForPage(app, "Page B")
        try app.typeKeyReachingPlain("t", modifierFlags: [.command, .shift])
        waitForPage(app, "Page C")

        // ⌘L: the field; ⌘. (iOS's Cancel): back to the page. Escape in the field is the search
        // sheet's own (AddressField); the simulator's typed Escape doesn't reach a focused field.
        try app.typeKeyReachingPlain("l", modifierFlags: .command)
        wait({ field.exists && field.hasKeyboardFocus }, "⌘L opens the field")
        try app.typeKeyReachingPlain(".", modifierFlags: .command)
        wait({ !(field.exists && field.hasKeyboardFocus) }, "⌘. closes the field")
        waitForPage(app, "Page C")

        // ⌘⇧\: the overview; again: back to the page.
        try app.typeKeyReachingPlain("\\", modifierFlags: [.command, .shift])
        let gallery = app.scrollViews["tabGallery"]
        XCTAssertTrue(gallery.waitForExistence(timeout: 3), "⌘⇧\\ shows all tabs")
        try app.typeKeyReachingPlain("\\", modifierFlags: [.command, .shift])
        wait({ !gallery.exists || !gallery.isHittable }, "⌘⇧\\ again goes back to the page")
        // Escape (the overview's and the field's) isn't checked here: the simulator's typed Escape
        // never reaches a key command or a field; check it with a keyboard on the device.
    }

    func testCommandRReloads() throws {
        let app = try launch()
        go(app, to: "/count", heading: "Load 1")
        try app.typeKeyReachingPlain("r", modifierFlags: .command)
        waitForPage(app, "Load 2")
    }

    /// The search sheet has finished closing (it keeps the keys while it shrinks into the pill),
    /// so the next key reaches the browser. The Duo's inner screen takes longest.
    private func settleForKeys(_ app: XCUIApplication) {
        let field = app.textFields["searchField"]
        wait({ !(field.exists && field.hasKeyboardFocus) }, timeout: 6, "the search field closed")
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
    }

    /// ⌘T, then `path` in the new tab's field once it has the keys.
    private func newTabWithKeys(_ app: XCUIApplication, to path: String, heading: String) throws {
        settleForKeys(app)
        try app.typeKeyReachingPlain("t", modifierFlags: .command)
        let field = app.textFields["searchField"]
        wait({ field.exists && field.hasKeyboardFocus }, timeout: 6, "⌘T opens the field")
        field.typeText(server.address(path) + "\n")
        waitForPage(app, heading)
    }

    func testUndoReopensTheClosedTab() throws {
        let app = try launch()
        go(app, to: "/a", heading: "Page A")
        try newTabWithKeys(app, to: "/b", heading: "Page B")
        try app.typeKeyReachingPlain("w", modifierFlags: .command)
        waitForPage(app, "Page A")
        // The system's undo (shake, three fingers, ⌘Z): "Undo Close Tab".
        try app.typeKeyReachingPlain("z", modifierFlags: .command)
        waitForPage(app, "Page B")
    }

    // MARK: Long presses

    func testLongPressOnBackAndForwardListsTheHistory() throws {
        let app = try launch()
        openAThenB(app)
        let back = app.buttons["back"].firstMatch
        back.press(forDuration: 1.0)
        let pageA = app.buttons["history.-1"]
        XCTAssertTrue(pageA.waitForExistence(timeout: 3), "Back's long press lists Page A")
        XCTAssertTrue(pageA.label.hasPrefix("Plain Test A"), "named by its title (\(pageA.label))")
        pageA.tap()
        waitForPage(app, "Page A")

        let forward = app.buttons["forward"].firstMatch
        XCTAssertTrue(forward.waitForExistence(timeout: 2))
        forward.press(forDuration: 1.0)
        let pageB = app.buttons["history.1"]
        XCTAssertTrue(pageB.waitForExistence(timeout: 3), "Forward's long press lists Page B")
        pageB.tap()
        waitForPage(app, "Page B")
    }

    func testTabsButtonClosesAllTabsAfterAsking() throws {
        let app = try launch()
        go(app, to: "/a", heading: "Page A")
        try newTabWithKeys(app, to: "/b", heading: "Page B")

        let tabs = app.buttons["tabs"].firstMatch
        tabs.press(forDuration: 1.0)
        let closeAll = app.buttons["menu.closeAllTabs"]
        XCTAssertTrue(closeAll.waitForExistence(timeout: 3), "Close All is in the tabs menu")
        XCTAssertEqual(closeAll.label, "Close All 2 Tabs")
        closeAll.tap()
        let confirm = app.buttons["confirm.closeAllTabs"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 3), "it asks first")
        confirm.tap()
        // Nothing left: the search field, and Reopen brings both back.
        let field = app.textFields["searchField"]
        wait({ field.exists && field.hasKeyboardFocus }, "the search field opens")
        let reopen = app.buttons["toastButton"]
        XCTAssertTrue(reopen.waitForExistence(timeout: 3), "a Reopen toast")
    }

    // MARK: Pull to refresh

    func testPullingThePageDownReloadsIt() throws {
        let app = try launch()
        go(app, to: "/count", heading: "Load 1")
        let page = app.webViews.firstMatch
        let start = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
        let end = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)
        waitForPage(app, "Load 2")
    }

    /// One fast drag from part way down the page past its top: the pull reloads, and the page comes
    /// back at its top, not where WebKit last saw it mid-drag (docs/decisions.md, "A pull to
    /// refresh lands at the top").
    func testAPullFromPartWayDownLandsAtTheTop() throws {
        let app = try launch()
        go(app, to: "/long-count", heading: "Long Count")
        let heading = app.webViews.staticTexts["Long Count"]
        Thread.sleep(forTimeInterval: 1)
        let top = heading.frame.minY
        let page = app.webViews.firstMatch
        // Down the page by a few paragraphs, resting there.
        let low = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
        low.press(forDuration: 0.05, thenDragTo: low.withOffset(CGVector(dx: 0, dy: -260)), withVelocity: .slow, thenHoldForDuration: 0.3)
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertGreaterThan(top - heading.frame.minY, 150, "the page left its top")
        let back = app.buttons["back"].firstMatch
        let couldGoBack = back.exists && back.isEnabled
        // Back past the top in one quick drag, released while pulled.
        let high = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        high.press(forDuration: 0.05, thenDragTo: high.withOffset(CGVector(dx: 0, dy: 520)), withVelocity: .fast, thenHoldForDuration: 0)
        waitForPage(app, "Load 2")
        Thread.sleep(forTimeInterval: 2)
        XCTAssertTrue(heading.exists, "the reloaded page shows its heading")
        XCTAssertEqual(heading.frame.minY, top, accuracy: 4, "the reloaded page rests at its top")
        XCTAssertEqual(back.exists && back.isEnabled, couldGoBack, "the reload adds no step back")
    }

    // MARK: The Duo's inner screen

    private func skipUnlessWide(_ app: XCUIApplication) throws {
        let width = app.windows.firstMatch.frame.width
        try XCTSkipUnless(width >= 600, "needs the Duo's inner screen (window is \(Int(width)) pt wide)")
    }

    // MARK: Pinch in: summarize (every screen)

    /// A pinch in on an article at its smallest zoom summarizes it, on a phone and on a wide
    /// screen alike (it no longer opens the tab overview there).
    func testPinchInOnAnArticleSummarizesIt() throws {
        let app = try launch(["-PlainTestSummaries"])
        go(app, to: "/pinch-article", heading: "Pinch Article")
        // Summarize Page needs Reader to have checked the page.
        Thread.sleep(forTimeInterval: 1.5)
        // On a block in the page, not on the web view: the web view runs under the bars, and a
        // pinch spread over all of it put a finger on a bar, so the page saw one.
        let area = app.webViews.images["Pinch area"]
        XCTAssertTrue(area.waitForExistence(timeout: 3))
        area.pinch(withScale: 0.4, velocity: -1)
        XCTAssertTrue(app.staticTexts["Summary"].waitForExistence(timeout: 4), "the pinch in summarizes the article")
        XCTAssertTrue(app.staticTexts["The short answer"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.scrollViews["tabGallery"].exists, "no tab overview from a pinch")
    }

    /// A page with no article: the pinch is WebKit's bounce and nothing else.
    func testPinchInOnAPageWithoutAnArticleDoesNothing() throws {
        let app = try launch(["-PlainTestSummaries"])
        go(app, to: "/pinch", heading: "Pinch")
        let area = app.webViews.images["Pinch area"]
        XCTAssertTrue(area.waitForExistence(timeout: 3))
        area.pinch(withScale: 0.4, velocity: -1)
        XCTAssertFalse(app.staticTexts["Summary"].waitForExistence(timeout: 2))
        XCTAssertFalse(app.scrollViews["tabGallery"].exists)
    }

    /// In Reader the pinch in summarizes the article too: Summarize Page is in the menu there, and
    /// the reader's page is the one at its smallest zoom.
    func testPinchInOnTheReaderSummarizesIt() throws {
        let app = try launch(["-PlainTestSummaries"])
        go(app, to: "/pinch-article", heading: "Pinch Article")
        // Show Reader waits for Reader's check of the page.
        Thread.sleep(forTimeInterval: 1.5)
        let more = app.buttons["more"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 2))
        more.tap()
        let showReader = app.buttons["menu.reader"]
        XCTAssertTrue(showReader.waitForExistence(timeout: 3), "Show Reader is in the page menu")
        showReader.tap()
        let reader = app.webViews["readerView"]
        XCTAssertTrue(reader.waitForExistence(timeout: 10), "the reader opened")
        // On a paragraph in the middle of the reader's page, clear of the bars.
        let paragraph = reader.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Paragraph 2 '")).firstMatch
        XCTAssertTrue(paragraph.waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 0.8)
        paragraph.pinch(withScale: 0.4, velocity: -1)
        XCTAssertTrue(app.staticTexts["Summary"].waitForExistence(timeout: 4), "the pinch in summarizes the reader's article")
        XCTAssertTrue(app.staticTexts["The short answer"].waitForExistence(timeout: 15))
    }

    /// The pinch article in the first pane and The Quiet Page in the second, focused, both checked
    /// by Reader. Upright only: on a turned simulator XCUITest's pinch lands a finger off its
    /// element (on the bar). So a screen whose portrait fits two panes (a 13-inch iPad); skips
    /// where a split can't show.
    private func launchSplitOfTwoArticles() throws -> XCUIApplication {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "a split needs a wide screen (iPad)")
        let app = try launch(["-PlainTestSummaries", "-PlainInMemoryStore"])
        try XCTSkipUnless(app.windows.firstMatch.frame.width >= 750, "two panes don't fit this screen upright")
        go(app, to: "/pinch-article", heading: "Pinch Article")
        let tabs = app.buttons["tabs"].firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 2))
        tabs.press(forDuration: 1.0)
        let newTab = app.buttons["menu.newTab"]
        XCTAssertTrue(newTab.waitForExistence(timeout: 3), "New Tab is in the tabs menu")
        newTab.tap()
        go(app, to: "/article", heading: "The Quiet Page")
        // Open in Other Pane from the page menu (a long press on the pill).
        let pill = app.buttons["addressPill"].firstMatch
        XCTAssertTrue(pill.waitForExistence(timeout: 2))
        pill.press(forDuration: 1.0)
        let otherPane = app.buttons["menu.otherPane"]
        XCTAssertTrue(otherPane.waitForExistence(timeout: 3), "Open in Other Pane is in the page menu")
        otherPane.tap()
        let first = app.webViews.staticTexts["Pinch Article"]
        let second = app.webViews.staticTexts["The Quiet Page"]
        wait({ first.exists && second.exists && first.frame.maxX <= second.frame.minX }, timeout: 10, "the two pages side by side")
        wait({ (pill.value as? String)?.hasSuffix("/article") == true }, "the second pane has the focus")
        // Reader's check of both pages.
        Thread.sleep(forTimeInterval: 1.5)
        return app
    }

    /// In a split, a pinch with both fingers on the focused pane's page summarizes it: the first
    /// pane's, once a tap gave it the focus (XCUITest finds no hit point inside the second pane's
    /// page for a pinch).
    func testPinchInASplitSummarizesTheFocusedPane() throws {
        let app = try launchSplitOfTwoArticles()
        app.webViews.staticTexts["Pinch Article"].tap()
        let pill = app.buttons["addressPill"].firstMatch
        wait({ (pill.value as? String)?.hasSuffix("/pinch-article") == true }, "the tapped pane has the focus")
        let area = app.webViews.images["Pinch area"]
        XCTAssertTrue(area.waitForExistence(timeout: 3))
        XCTAssertLessThan(area.frame.maxX, app.windows.firstMatch.frame.midX + 40, "the pinch area is in the first pane")
        area.pinch(withScale: 0.4, velocity: -1)
        XCTAssertTrue(app.staticTexts["Summary"].waitForExistence(timeout: 4), "both fingers on the focused page summarize it")
        XCTAssertTrue(app.staticTexts["The short answer"].waitForExistence(timeout: 15))
    }

    /// In a split, a pinch with a finger in each pane summarizes nothing: only the focused pane's
    /// page counts, with every finger on it.
    func testPinchAcrossASplitsPanesDoesNothing() throws {
        let app = try launchSplitOfTwoArticles()
        // XCUITest's pinch on the window puts its two fingers on a diagonal through the middle:
        // one in each pane.
        app.windows.firstMatch.pinch(withScale: 0.4, velocity: -1)
        XCTAssertFalse(app.staticTexts["Summary"].waitForExistence(timeout: 3), "a finger in each pane summarizes nothing")
    }

    /// A pinch that starts zoomed in stays WebKit's zoom, even when it closes past the smallest
    /// zoom on the way.
    func testPinchStartingZoomedInStaysZoom() throws {
        let app = try launch(["-PlainTestSummaries"])
        go(app, to: "/pinch-article", heading: "Pinch Article")
        Thread.sleep(forTimeInterval: 1.5)
        let area = app.webViews.images["Pinch area"]
        XCTAssertTrue(area.waitForExistence(timeout: 3))
        area.pinch(withScale: 2.5, velocity: 2)
        Thread.sleep(forTimeInterval: 0.8)
        area.pinch(withScale: 0.2, velocity: -1)
        XCTAssertFalse(app.staticTexts["Summary"].waitForExistence(timeout: 2), "a zoom out is not a summary")
    }

    func testTrailingEdgeGoesForwardBeforeItOpensTheSidePane() throws {
        let app = try launch()
        try skipUnlessWide(app)
        openAThenB(app)
        app.buttons["back"].firstMatch.tap()
        waitForPage(app, "Page A")
        let window = app.windows.firstMatch
        // Synthesized drags from the screen's edge don't always reach UIScreenEdgePanGestureRecognizer
        // on the Duo simulator: the drag-driven checks may fail there; check on the device.
        XCTExpectFailure("synthesized screen-edge drags are unreliable on the Duo simulator", strict: false)
        // From the screen's very edge, as a thumb comes in, slowly enough for the edge recognizers.
        let edge = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5)).withOffset(CGVector(dx: -1, dy: 0))
        edge.press(
            forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5)),
            withVelocity: .default, thenHoldForDuration: 0.05
        )
        waitForPage(app, "Page B")
        XCTAssertFalse(app.otherElements["sidePane"].exists, "with a page forward the edge goes forward")
        // Nothing forward now: the same swipe opens the side pane.
        edge.press(
            forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5)),
            withVelocity: .default, thenHoldForDuration: 0.05
        )
        XCTAssertTrue(app.otherElements["sidePane"].waitForExistence(timeout: 3), "then it opens the side pane")
    }

    /// The leading edge swipe on a link-opened tab's first page closes it and shows its opener,
    /// as Back does there; a short swipe let go goes back to the page and closes nothing.
    func testLeadingEdgeSwipeReturnsToTheOpener() throws {
        let app = try launch()
        go(app, to: "/opener", heading: "Opener Page")
        app.webViews.links["Open B in a new tab"].tap()
        waitForPage(app, "Page B")
        let window = app.windows.firstMatch
        let edge = window.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).withOffset(CGVector(dx: 1, dy: 0))
        // A short swipe, held still before it lifts: the page goes back, the tab stays.
        edge.press(
            forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5)),
            withVelocity: .slow, thenHoldForDuration: 0.4
        )
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertTrue(app.webViews.staticTexts["Page B"].exists, "a short swipe keeps the tab")
        // Past a third of the width: back on the opener, live.
        edge.press(
            forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5)),
            withVelocity: .default, thenHoldForDuration: 0.05
        )
        waitForPage(app, "Opener Page")
        XCTAssertTrue(app.webViews.links["Open B in a new tab"].isHittable, "the opener takes touches at once")
        app.buttons["tabs"].firstMatch.tap()
        let gallery = app.scrollViews["tabGallery"]
        XCTAssertTrue(gallery.waitForExistence(timeout: 3))
        let one = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "1 tab"), object: gallery)
        XCTAssertEqual(XCTWaiter().wait(for: [one], timeout: 4), .completed, "the link's tab closed")
    }

    /// In a right-to-left layout the edges mirror with the reading direction: the swipe back to
    /// the opener and WebKit's swipe back come from the right edge (the leading one, where the
    /// system's swipe back is), and the bar swipe's previous tab is a swipe to the left. The side
    /// pane takes the left edge (SidePaneDividerTests' right-to-left case), so none share one.
    func testEdgesAndTheBarSwipeMirrorRightToLeft() throws {
        let app = try launch(SidePaneDividerTests.rightToLeft)
        let window = app.windows.firstMatch
        let right = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5)).withOffset(CGVector(dx: -1, dy: 0))
        let swipeFromRight = {
            right.press(
                forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)),
                withVelocity: .default, thenHoldForDuration: 0.05
            )
        }
        // A link-opened tab's first page: the swipe from the right returns to its opener.
        go(app, to: "/opener", heading: "Opener Page")
        app.webViews.links["Open B in a new tab"].tap()
        waitForPage(app, "Page B")
        swipeFromRight()
        waitForPage(app, "Opener Page")
        // A page with history: WebKit's swipe back, from the right too. WebKit's own swipe did not
        // answer synthesized edge drags on the iPhone simulator (from either edge), as on the Duo
        // (`testTrailingEdgeGoesForwardBeforeItOpensTheSidePane`): checked on the device.
        go(app, to: "/a", heading: "Page A")
        app.webViews.links["Go to B"].tap()
        waitForPage(app, "Page B")
        swipeFromRight()
        if !app.webViews.staticTexts["Page A"].waitForExistence(timeout: 5) {
            XCTExpectFailure("WebKit's swipe back ignores synthesized edge drags in the simulator", strict: false) {
                XCTFail("WebKit's swipe back from the right edge did not go back")
            }
            app.buttons["back"].firstMatch.tap()
            waitForPage(app, "Page A")
        }
        // Two tabs, the second on screen: the previous tab is a swipe to the left on the bar.
        let tabs = app.buttons["tabs"].firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 2))
        tabs.press(forDuration: 1.0)
        let newTab = app.buttons["menu.newTab"]
        XCTAssertTrue(newTab.waitForExistence(timeout: 3))
        newTab.tap()
        go(app, to: "/c", heading: "Page C")
        let pill = app.buttons["addressPill"].firstMatch
        pill.swipeLeft(velocity: .fast)
        waitForPage(app, "Page A")
        pill.swipeRight(velocity: .fast)
        waitForPage(app, "Page C")
    }
}
