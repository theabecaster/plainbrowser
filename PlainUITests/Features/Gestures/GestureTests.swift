import XCTest

/// Safari's gestures and keys in Plain (docs/research/gestures.md): the hardware keyboard's
/// shortcuts, the history list on a long press of Back and Forward, Close All Tabs from the tabs
/// button, the system's undo for a close, pull to refresh, the pinch in that summarizes a page
/// (every screen), and on the Duo's inner screen the trailing edge going forward before it opens
/// the side pane.
@MainActor
final class GestureTests: XCTestCase {
    private var server: TestServer!

    /// - Parameter width: the test needs a window at least this wide, else it is skipped. Asked
    ///   before the first screen is waited for: a launch into Messages covers it on a phone.
    private func launch(_ arguments: [String] = [], atLeast width: CGFloat = 0) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil {
            server = try startTestServer()
        }
        let app = XCUIApplication.isolated()
        app.launchArguments += arguments
        app.launch()
        if width > 0 {
            let window = app.windows.firstMatch
            XCTAssertTrue(window.waitFor(timeout: 5))
            guard window.frame.width >= width else { throw XCTSkip("needs a window at least \(Int(width)) pt wide") }
        }
        XCTAssertTrue(app.waitForFirstScreen())
        return app
    }

    private func wait(_ condition: @escaping () -> Bool, timeout: TimeInterval = 5, _ message: String,
                      file: StaticString = #filePath, line: UInt = #line) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(fastWait(for: [expectation], timeout: timeout), .completed, message, file: file, line: line)
    }

    /// Page A, then its link to B: one page back.
    private func openAThenB(_ app: XCUIApplication) {
        app.go(to: server.address("/a"), heading: "Page A")
        app.webViews.links["Go to B"].tap()
        app.waitForPage("Page B")
    }

    // MARK: Keys

    /// A hardware key typed right after a bar swipe lands on the page now on screen, never on the
    /// page that left (perf pass 2026-12-18; docs/decisions.md, "Safari's gestures and keys"), as
    /// the app sees the key's holder when UIKit dispatches it (`ev:keyToPageOnScreen`).
    /// The keyboard is a stand-in (`-PlainTestHardwareKeyboard`), here and in the next test: they
    /// prove where the keys go with a keyboard attached, not that the app sees a real one in time.
    func testAKeyRightAfterABarSwipeReachesThePageOnScreen() throws {
        let app = try launch(["-PlainTestHardwareKeyboard"])
        try keyRightAfterABarSwipe(app)
    }

    /// The same key while the switch's key hand-off still waits (held 8 s by
    /// `-PlainTestSlowKeyHandoff`): the key itself runs the hand-off before UIKit dispatches it
    /// (`ev:keyHandoffBeforeKey`), so it goes to the page on screen, not the one that left.
    func testAKeyWhileTheKeyHandOffWaitsReachesThePageOnScreen() throws {
        let app = try launch(["-PlainTestHardwareKeyboard", "-PlainTestSlowKeyHandoff"])
        try keyRightAfterABarSwipe(app, handOffWaits: true)
    }

    /// The keyboard connects only after the swipe: the browser held the keys through it, for want of
    /// one, and the page now on screen takes them as it connects.
    func testAKeyboardConnectedAfterABarSwipeGivesThePageOnScreenTheKeys() throws {
        let app = try launch(["-PlainTestKeyboardConnects"])
        try keyRightAfterABarSwipe(app, connectsAfter: true)
    }

    /// The keyboard is connected before the swipe, or with `connectsAfter` between it and the key.
    private func keyRightAfterABarSwipe(_ app: XCUIApplication, handOffWaits: Bool = false, connectsAfter: Bool = false) throws {
        // Not a path /key-count starts: the field would complete that address to the one visited.
        app.go(to: server.address("/tally"), heading: "Key Count Two")
        // Without one the browser keeps the keys, by design, and the rest would say nothing.
        if !connectsAfter {
            XCTAssertTrue(app.waitForNote("hardwareKeyboard", after: 0, timeout: 5), "no hardware keyboard stands in: the test's setup, not the hand-off")
        }
        app.openTabsMenu()
        let newTab = app.buttons["menu.newTab"]
        XCTAssertTrue(newTab.waitFor(timeout: 3))
        newTab.tap()
        // The page that will leave: it holds the keys, as the claim gives a page them with a
        // hardware keyboard.
        app.go(to: server.address("/key-count"), heading: "Key Count")
        // The search sheet may still be on its way down: a swipe on a moving pill can miss it.
        let pill = app.buttons["addressPill"].firstMatch
        pill.waitForStableFrame()
        pill.swipeRight(velocity: .fast)
        XCTAssertTrue(app.webViews.staticTexts["Key Count Two"].firstMatch.waitFor(timeout: 3),
                      "the swipe did not bring the first page back")
        if connectsAfter {
            XCTAssertEqual(app.noted("keysClaimedByPage"), 0, "no keyboard yet: the browser holds the keys")
            connectKeyboard(app)
            XCTAssertEqual(app.noted("keysClaimedByPage"), 1, "the page on screen did not take the keys")
        }
        let settledBefore = app.noted("keyHandoffBeforeKey") ?? 0
        let onScreenBefore = app.noted("keyToPageOnScreen") ?? 0
        // No tap on the page first, nothing that would hand it the keys itself.
        try app.typeKeyReachingPlain("x", modifierFlags: [])
        if handOffWaits {
            XCTAssertTrue(app.waitForNote("keyHandoffBeforeKey", after: settledBefore, timeout: 3),
                          "the key did not run the waiting hand-off itself")
        }
        // Where UIKit sent the key, as the app saw its holder at dispatch. That the page's own script
        // then receives it is not proven here: the simulator does not always give it a typed key.
        XCTAssertTrue(app.waitForNote("keyToPageOnScreen", after: onScreenBefore, timeout: 3),
                      "the key did not go to the page on screen")
        XCTAssertEqual(app.noted("keyToPageLeft") ?? 0, 0, "a key went to the page that left")
    }

    /// A hardware keyboard connected with a page already open: the page takes the keys at once, so
    /// Space and the arrows scroll it without a tab switch first. The keyboard is a stand-in the
    /// test connects (`-PlainTestKeyboardConnects`), not a real one.
    func testAKeyboardConnectedOnAnOpenPageGivesThePageTheKeys() throws {
        let app = try launch(["-PlainTestKeyboardConnects"])
        app.go(to: server.address("/tally"), heading: "Key Count Two")
        XCTAssertEqual(app.noted("keysClaimedByPage"), 0, "no keyboard yet: the browser holds the keys")
        connectKeyboard(app)
        XCTAssertEqual(app.noted("keysClaimedByPage"), 1, "the page did not take the keys")
    }

    /// A keyboard connected before Plain starts: the last tab's page has the keys as soon as it is
    /// there, with nothing touched. The app looks for a keyboard only after its first frame.
    func testAKeyboardConnectedBeforeTheLaunchGivesTheLastPageTheKeys() throws {
        let first = try launch(["-PlainTestStore", "-PlainResetStore"])
        first.go(to: server.address("/tally"), heading: "Key Count Two")
        first.terminateKeepingLastTab()

        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainTestStore", "-PlainTestHardwareKeyboard"]
        app.launch()
        XCTAssertTrue(app.webViews.staticTexts["Key Count Two"].waitFor(timeout: 10), "the last tab did not come back")
        XCTAssertTrue(app.waitForNote("keysClaimedByPage", after: 0, timeout: 5), "the page did not take the keys")
    }

    /// The same keyboard while an address is typed: the field keeps the keys and what was typed.
    func testAKeyboardConnectedWhileTypingLeavesTheFieldTheKeys() throws {
        let app = try launch(["-PlainTestKeyboardConnects"])
        app.go(to: server.address("/tally"), heading: "Key Count Two")
        app.buttons["addressPill"].firstMatch.tap()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 3))
        field.typeText("pla")
        connectKeyboard(app)
        XCTAssertEqual(app.noted("keysClaimedByPage"), 0, "the page took the keys from the field")
        field.typeText("in")
        XCTAssertTrue((field.value as? String)?.hasPrefix("plain") == true, "the typing went on: \(String(describing: field.value))")
    }

    /// Command-F: the find bar has the keys from the moment it is asked for, though a keyboard connects
    /// as it opens (XCTest's own comes with each typed key, as one that slept wakes with it): what is
    /// typed goes into it.
    /// Plain's bar stays away until Find closes; the page has the keys then.
    func testCommandFKeepsTheBarAwayUntilFindCloses() throws {
        let app = try launch(["-PlainTestHardwareKeyboard"])
        try openFindWithCommandF(app)
        // Nothing may happen: longer than Plain waits for the find bar to show (2 s).
        checkTheBarStaysAway(app)
        app.typeText("Key")
        XCTAssertEqual(app.searchFields.firstMatch.value as? String, "Key", "what is typed goes into Find")
        closeFind(app)
        // Where the simulator delivers no further key (the Duo's), the rest above still counts.
        let before = app.noted("keyToPageOnScreen") ?? 0
        guard (try? app.typeKeyReachingPlain(" ", modifierFlags: [])) != nil else { return }
        XCTAssertGreaterThan(app.noted("keyToPageOnScreen") ?? 0, before, "the page has the keys again")
    }

    /// The same where Plain knows of no keyboard yet, and the stand-in connects over the open Find.
    func testAKeyboardConnectedOverFindLeavesItTheKeys() throws {
        let app = try launch(["-PlainTestKeyboardConnects"])
        try openFindWithCommandF(app)
        checkTheBarStaysAway(app)
        connectKeyboard(app)
        checkTheBarStaysAway(app)
        XCTAssertEqual(app.noted("keysClaimedByPage"), 0, "the page took the keys from the find bar")
        closeFind(app)
    }

    /// A tab switch ends Find: it opens over neither tab again, and the bar is back.
    func testATabSwitchEndsFind() throws {
        let app = try launch(["-PlainTestHardwareKeyboard"])
        openAThenB(app)
        try app.typeKeyReachingPlain("t", modifierFlags: .command)
        try openFindWithCommandF(app)
        try app.typeKeyReachingPlain("1", modifierFlags: .command)
        app.waitForPage("Page B")
        checkFindStaysClosed(app)
        try app.typeKeyReachingPlain("2", modifierFlags: .command)
        app.waitForPage("Key Count Two")
        checkFindStaysClosed(app)
    }

    /// Find closed by hand stays closed, also right after a keyboard connected.
    func testFindClosedWithAKeyboardConnectedStaysClosed() throws {
        let app = try launch(["-PlainTestKeyboardConnects"])
        try openFindWithCommandF(app)
        connectKeyboard(app)
        closeFind(app)
        checkFindStaysClosed(app)
    }

    private func checkFindStaysClosed(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.buttons["addressPill"].firstMatch.waitFor(timeout: 3), "the bar is back", file: file, line: line)
        XCTAssertFalse(findBarClose(app).waitForExistence(timeout: 2), "Find came back", file: file, line: line)
        XCTAssertTrue(app.buttons["addressPill"].firstMatch.exists, "the bar stays", file: file, line: line)
    }

    private func findBarClose(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label IN {'Done', 'Close'}")).firstMatch
    }

    private func openFindWithCommandF(_ app: XCUIApplication) throws {
        app.go(to: server.address("/tally"), heading: "Key Count Two")
        try XCTSkipIf(app.chromeOnTop, "under a top bar Find is a pane beside the page")
        try app.typeKeyReachingPlain("f", modifierFlags: .command)
        XCTAssertTrue(findBarClose(app).waitFor(timeout: 5), "the find bar")
        XCTAssertTrue(app.buttons["addressPill"].firstMatch.waitForNonExistence(timeout: 3), "it replaces the bar")
    }

    private func checkTheBarStaysAway(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(app.buttons["addressPill"].firstMatch.waitFor(timeout: 3), "the bar came back over Find", file: file, line: line)
        XCTAssertTrue(findBarClose(app).exists, "Find closed by itself", file: file, line: line)
    }

    private func closeFind(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        findBarClose(app).tap()
        XCTAssertTrue(app.buttons["addressPill"].firstMatch.waitFor(timeout: 3), "the bar comes back when Find closes", file: file, line: line)
        XCTAssertFalse(findBarClose(app).exists, "Find is gone", file: file, line: line)
    }

    /// The same keyboard with something in front of the page: no key may act on a page out of sight.
    func testAKeyboardConnectedOverMessagesOrASheetLeavesThePageWithout() throws {
        for sheet in [false, true] {
            let app = try launch(["-PlainTestKeyboardConnects", "-PlainMessagesDesign", "standard"])
            app.go(to: server.address("/tally"), heading: "Key Count Two")
            app.buttons[sheet ? "more" : "bar.messages"].firstMatch.tap()
            let front = sheet ? app.buttons["pageSheet.address"].firstMatch
                : app.descendants(matching: .any)["messages.list"].firstMatch
            XCTAssertTrue(front.waitFor(timeout: 5))
            connectKeyboard(app)
            XCTAssertEqual(app.noted("keysClaimedByPage"), 0, "the page took the keys under \(sheet ? "a sheet" : "Messages")")
            app.terminate()
        }
    }

    /// Connects the stand-in and waits until the app has made its claim for it.
    private func connectKeyboard(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName("com.theabecaster.plain.test.keyboardConnects" as CFString), nil, nil, true
        )
        XCTAssertTrue(app.waitForNote("keyboardConnected", after: 0, timeout: 5), "the stand-in did not connect", file: file, line: line)
    }

    func testKeyboardShortcutsMoveThroughHistoryAndTabs() throws {
        let app = try launch()
        openAThenB(app)
        // Back is enabled once the link's page committed: the key follows the button.
        let back = app.buttons["back"].firstMatch
        wait({ back.exists && back.isEnabled }, timeout: 6, "Back is enabled")
        settleForKeys(app)

        // ⌘[ and ⌘]: Back and Forward.
        try app.typeKeyReachingPlain("[", modifierFlags: .command)
        app.waitForPage("Page A")
        try app.typeKeyReachingPlain("]", modifierFlags: .command)
        app.waitForPage("Page B")

        // ⌘T: a new tab with the field open; Escape closes the field, back to the empty tab.
        try app.typeKeyReachingPlain("t", modifierFlags: .command)
        let field = app.textFields["searchField"]
        wait({ field.exists && field.hasKeyboardFocus }, "⌘T opens the field")
        field.typeText(server.address("/c") + "\n")
        app.waitForPage("Page C")

        // ⌘1 the first tab, ⌘9 the last, ⌃Tab the next, ⌃⇧Tab the previous.
        try app.typeKeyReachingPlain("1", modifierFlags: .command)
        app.waitForPage("Page B")
        try app.typeKeyReachingPlain("9", modifierFlags: .command)
        app.waitForPage("Page C")
        try app.typeKeyReachingPlain(XCUIKeyboardKey.tab.rawValue, modifierFlags: [.control, .shift])
        app.waitForPage("Page B")
        // Page B counts as shown when the slide starts (its live view is attached then): wait for
        // the slide to end, so the next key starts a switch of its own.
        XCTAssertTrue(app.waitForTabSwitchEnd(), "⌃⇧Tab's slide ends")
        try app.typeKeyReachingPlain(XCUIKeyboardKey.tab.rawValue, modifierFlags: .control)
        app.waitForPage("Page C")
        XCTAssertTrue(app.waitForTabSwitchEnd(), "⌃Tab's slide ends")

        // ⌘W closes the tab; ⌘⇧T brings it back.
        try app.typeKeyReachingPlain("w", modifierFlags: .command)
        app.waitForPage("Page B")
        try app.typeKeyReachingPlain("t", modifierFlags: [.command, .shift])
        app.waitForPage("Page C")

        // ⌘L: the field; ⌘. (iOS's Cancel): back to the page. Escape in the field is the search
        // sheet's own (AddressField); the simulator's typed Escape doesn't reach a focused field.
        try app.typeKeyReachingPlain("l", modifierFlags: .command)
        wait({ field.exists && field.hasKeyboardFocus }, "⌘L opens the field")
        try app.typeKeyReachingPlain(".", modifierFlags: .command)
        wait({ !(field.exists && field.hasKeyboardFocus) }, "⌘. closes the field")
        app.waitForPage("Page C")

        // ⌘⇧\: the overview; again: back to the page.
        try app.typeKeyReachingPlain("\\", modifierFlags: [.command, .shift])
        let gallery = app.scrollViews["tabGallery"]
        XCTAssertTrue(gallery.waitFor(timeout: 3), "⌘⇧\\ shows all tabs")
        try app.typeKeyReachingPlain("\\", modifierFlags: [.command, .shift])
        wait({ !gallery.exists }, "⌘⇧\\ again goes back to the page")
        // Escape (the overview's and the field's) isn't checked here: the simulator's typed Escape
        // never reaches a key command or a field; check it with a keyboard on the device.
    }

    /// Two quick ⌃Tab presses move two tabs, as in Safari: the second waits for the first's
    /// slide instead of being dropped. `-PlainHoldTabSwitch` holds the first slide at its end
    /// until another press queues (up to `TestIsolation.tabSwitchHoldLimit`), so the overlap is
    /// deterministic even on a loaded simulator or under Reduce Motion.
    func testTwoQuickNextTabPressesMoveTwoTabs() throws {
        let app = try launch(["-PlainHoldTabSwitch"])
        try openNotedPage(app, to: "/a", heading: "Page A")
        try newTabWithKeys(app, to: "/b", heading: "Page B", waitForLoadNote: true)
        try newTabWithKeys(app, to: "/c", heading: "Page C", waitForLoadNote: true)
        settleForKeys(app)
        // ⌘1: A, B, C in that order (each new tab opened next to the one before it).
        try app.typeKeyReachingPlain("1", modifierFlags: .command)
        app.waitForPage("Page A")
        XCTAssertTrue(app.waitForTabSwitchEnd(), "no switch runs")
        let queued = try XCTUnwrap(app.tabSwitchPressesQueued, "the marker counts queued presses")
        try app.typeKeyReachingPlain(XCUIKeyboardKey.tab.rawValue, modifierFlags: .control)
        XCTAssertTrue(app.waitForTabSwitchStart(), "the first slide runs")
        try app.typeKeyReachingPlain(XCUIKeyboardKey.tab.rawValue, modifierFlags: .control)
        XCTAssertEqual(app.tabSwitchPressesQueued, queued + 1, "the second press waited behind the first slide")
        XCTAssertTrue(app.waitForTabSwitchEnd(timeout: 20), "both slides end")
        app.waitForPage("Page C")
    }

    /// Starting on the first tab, ⌃Tab then ⌃⇧Tab while the slide runs still queues Previous
    /// instead of rejecting it against the outgoing tab's neighbours, so the browser returns to
    /// the first tab.
    func testNextThenPreviousDuringSlideReturnsToFirstTab() throws {
        let app = try launch(["-PlainHoldTabSwitch"])
        try openNotedPage(app, to: "/a", heading: "Page A")
        try newTabWithKeys(app, to: "/b", heading: "Page B", waitForLoadNote: true)
        try newTabWithKeys(app, to: "/c", heading: "Page C", waitForLoadNote: true)
        settleForKeys(app)
        try app.typeKeyReachingPlain("1", modifierFlags: .command)
        app.waitForPage("Page A")
        XCTAssertTrue(app.waitForTabSwitchEnd(), "no switch runs")
        let queued = try XCTUnwrap(app.tabSwitchPressesQueued, "the marker counts queued presses")
        try app.typeKeyReachingPlain(XCUIKeyboardKey.tab.rawValue, modifierFlags: .control)
        XCTAssertTrue(app.waitForTabSwitchStart(), "the first slide runs")
        try app.typeKeyReachingPlain(XCUIKeyboardKey.tab.rawValue, modifierFlags: [.control, .shift])
        XCTAssertEqual(app.tabSwitchPressesQueued, queued + 1, "Previous waited behind Next's slide")
        XCTAssertTrue(app.waitForTabSwitchEnd(timeout: 20), "both slides end")
        app.waitForPage("Page A")
        XCTAssertFalse(app.webViews.staticTexts["Page B"].exists, "ended on the first tab, not the second")
    }

    func testCommandRReloads() throws {
        let app = try launch()
        app.go(to: server.address("/count"), heading: "Load 1")
        try app.typeKeyReachingPlain("r", modifierFlags: .command)
        app.waitForPage("Load 2")
    }

    /// The search sheet has finished closing (it keeps the keys while it shrinks into the pill),
    /// so the next key reaches the browser. The Duo's inner screen takes longest.
    private func settleForKeys(_ app: XCUIApplication) {
        let field = app.textFields["searchField"]
        wait({ !(field.exists && field.hasKeyboardFocus) }, timeout: 6, "the search field closed")
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
    }

    /// Submits `path` and waits for the app's `pageLoaded` note before checking `heading`, so
    /// setup does not rely on a 10 s screen wait alone under simulator load.
    private func openNotedPage(_ app: XCUIApplication, to path: String, heading: String,
                               file: StaticString = #filePath, line: UInt = #line) throws {
        let loads = try XCTUnwrap(app.noted("pageLoaded"), "the test marker notes page loads", file: file, line: line)
        app.submit(server.address(path), file: file, line: line)
        XCTAssertTrue(app.waitForNote("pageLoaded", after: loads), "page \"\(heading)\" loaded", file: file, line: line)
        app.waitForPage(heading, file: file, line: line)
    }

    /// ⌘T, then `path` in the new tab's field once it has the keys.
    private func newTabWithKeys(_ app: XCUIApplication, to path: String, heading: String,
                                waitForLoadNote: Bool = false) throws {
        settleForKeys(app)
        try app.typeKeyReachingPlain("t", modifierFlags: .command)
        let field = app.textFields["searchField"]
        wait({ field.exists && field.hasKeyboardFocus }, timeout: 6, "⌘T opens the field")
        if waitForLoadNote {
            let loads = try XCTUnwrap(app.noted("pageLoaded"), "the test marker notes page loads")
            field.typeText(server.address(path) + "\n")
            XCTAssertTrue(app.waitForNote("pageLoaded", after: loads), "page \"\(heading)\" loaded")
        } else {
            field.typeText(server.address(path) + "\n")
        }
        app.waitForPage(heading)
    }

    func testUndoReopensTheClosedTab() throws {
        let app = try launch()
        app.go(to: server.address("/a"), heading: "Page A")
        try newTabWithKeys(app, to: "/b", heading: "Page B")
        try app.typeKeyReachingPlain("w", modifierFlags: .command)
        app.waitForPage("Page A")
        // The system's undo (shake, three fingers, ⌘Z): "Undo Close Tab".
        try app.typeKeyReachingPlain("z", modifierFlags: .command)
        app.waitForPage("Page B")
    }

    // MARK: Long presses

    func testLongPressOnBackAndForwardListsTheHistory() throws {
        let app = try launch()
        openAThenB(app)
        let back = app.buttons["back"].firstMatch
        back.press(forDuration: 1.0)
        let pageA = app.buttons["history.-1"]
        XCTAssertTrue(pageA.waitFor(timeout: 3), "Back's long press lists Page A")
        XCTAssertTrue(pageA.label.hasPrefix("Plain Test A"), "named by its title (\(pageA.label))")
        pageA.tap()
        app.waitForPage("Page A")

        let forward = app.buttons["forward"].firstMatch
        XCTAssertTrue(forward.waitFor(timeout: 2))
        forward.press(forDuration: 1.0)
        let pageB = app.buttons["history.1"]
        XCTAssertTrue(pageB.waitFor(timeout: 3), "Forward's long press lists Page B")
        pageB.tap()
        app.waitForPage("Page B")
    }

    func testTabsButtonClosesAllTabsAfterAsking() throws {
        let app = try launch()
        app.go(to: server.address("/a"), heading: "Page A")
        try newTabWithKeys(app, to: "/b", heading: "Page B")

        app.openTabsMenu()
        let closeAll = app.buttons["menu.closeAllTabs"]
        XCTAssertTrue(closeAll.waitFor(timeout: 3), "Close All is in the tabs menu")
        XCTAssertEqual(closeAll.label, "Close All 2 Tabs")
        closeAll.tap()
        let confirm = app.buttons["confirm.closeAllTabs"].firstMatch
        XCTAssertTrue(confirm.waitFor(timeout: 3), "it asks first")
        confirm.tap()
        // Nothing left: the start screen with no tabs, at rest (owner, 2026-12-07), and Reopen
        // brings both back.
        XCTAssertTrue(app.otherElements["emptyTab"].waitFor(timeout: 3), "the start screen with no tabs")
        let field = app.textFields["searchField"]
        XCTAssertFalse(field.exists && field.hasKeyboardFocus, "no field opens by itself")
        let reopen = app.buttons["toastButton"]
        XCTAssertTrue(reopen.waitFor(timeout: 3), "a Reopen toast")
    }

    // MARK: Pull to refresh

    /// One fast drag from part way down the page past its top: the pull reloads, and the page comes
    /// back at its top, not where WebKit last saw it mid-drag (docs/decisions.md, "A pull to
    /// refresh lands at the top").
    func testAPullFromPartWayDownLandsAtTheTop() throws {
        let app = try launch()
        app.go(to: server.address("/long-count"), heading: "Long Count")
        let heading = app.webViews.staticTexts["Long Count"]
        heading.waitForStableFrame()
        let top = heading.frame.minY
        let page = app.webViews.firstMatch
        // Down the page by a few paragraphs, resting there.
        let low = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
        low.press(forDuration: 0.05, thenDragTo: low.withOffset(CGVector(dx: 0, dy: -260)), withVelocity: .slow, thenHoldForDuration: 0.3)
        heading.waitForStableFrame()
        XCTAssertGreaterThan(top - heading.frame.minY, 150, "the page left its top")
        let back = app.buttons["back"].firstMatch
        let couldGoBack = back.exists && back.isEnabled
        // Back past the top in one quick drag, released while pulled.
        let high = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        high.press(forDuration: 0.05, thenDragTo: high.withOffset(CGVector(dx: 0, dy: 520)), withVelocity: .fast, thenHoldForDuration: 0)
        app.waitForPage("Load 2")
        heading.waitForStableFrame()
        XCTAssertTrue(heading.exists, "the reloaded page shows its heading")
        XCTAssertEqual(heading.frame.minY, top, accuracy: 4, "the reloaded page rests at its top")
        XCTAssertEqual(back.exists && back.isEnabled, couldGoBack, "the reload adds no step back")
    }

    // MARK: The Duo's inner screen

    // MARK: Pinch in: summarize (every screen)

    /// A pinch in on an article at its smallest zoom summarizes it, on a phone and on a wide
    /// screen alike (it no longer opens the tab overview there).
    func testPinchInOnAnArticleSummarizesIt() throws {
        let app = try launch(["-PlainTestSummaries"])
        app.go(to: server.address("/pinch-article"), heading: "Pinch Article")
        // Summarize Page needs Reader to have checked the page.
        pause(1.5)
        // On a block in the page, not on the web view: the web view runs under the bars, and a
        // pinch spread over all of it put a finger on a bar, so the page saw one.
        let area = app.webViews.images["Pinch area"]
        XCTAssertTrue(area.waitFor(timeout: 3))
        area.pinch(withScale: 0.4, velocity: -1)
        XCTAssertTrue(app.staticTexts["Summary"].waitFor(timeout: 4), "the pinch in summarizes the article")
        XCTAssertTrue(app.staticTexts["The short answer"].waitFor(timeout: 15))
        XCTAssertFalse(app.scrollViews["tabGallery"].exists, "no tab overview from a pinch")
    }

    /// A page with no article: the pinch is WebKit's bounce and nothing else.
    func testPinchInOnAPageWithoutAnArticleDoesNothing() throws {
        let app = try launch(["-PlainTestSummaries"])
        app.go(to: server.address("/pinch"), heading: "Pinch")
        let area = app.webViews.images["Pinch area"]
        XCTAssertTrue(area.waitFor(timeout: 3))
        area.pinch(withScale: 0.4, velocity: -1)
        XCTAssertFalse(app.staticTexts["Summary"].waitFor(timeout: 2))
        XCTAssertFalse(app.scrollViews["tabGallery"].exists)
    }

    /// In Reader the pinch in summarizes the article too: Summarize Page is in the menu there, and
    /// the reader's page is the one at its smallest zoom.
    func testPinchInOnTheReaderSummarizesIt() throws {
        let app = try launch(["-PlainTestSummaries"])
        app.go(to: server.address("/pinch-article"), heading: "Pinch Article")
        // Show Reader waits for Reader's check of the page.
        pause(1.5)
        let more = app.buttons["more"].firstMatch
        XCTAssertTrue(more.waitFor(timeout: 2))
        more.tap()
        let showReader = app.buttons["menu.reader"]
        XCTAssertTrue(showReader.waitFor(timeout: 3), "Show Reader is in the page menu")
        showReader.tap()
        let reader = app.webViews["readerView"]
        XCTAssertTrue(reader.waitFor(timeout: 10), "the reader opened")
        // On a paragraph in the middle of the reader's page, clear of the bars.
        let paragraph = reader.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Paragraph 2 '")).firstMatch
        XCTAssertTrue(paragraph.waitFor(timeout: 5))
        paragraph.waitForStableFrame()
        paragraph.pinch(withScale: 0.4, velocity: -1)
        XCTAssertTrue(app.staticTexts["Summary"].waitFor(timeout: 4), "the pinch in summarizes the reader's article")
        XCTAssertTrue(app.staticTexts["The short answer"].waitFor(timeout: 15))
    }

    /// The pinch article in the first pane and The Quiet Page in the second, focused, both checked
    /// by Reader. Upright only: on a turned simulator XCUITest's pinch lands a finger off its
    /// element (on the bar). So a screen whose portrait fits two panes (a 13-inch iPad); skips
    /// where a split can't show.
    private func launchSplitOfTwoArticles() throws -> XCUIApplication {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "a split needs a wide screen (iPad)")
        let app = try launch(["-PlainTestSummaries", "-PlainInMemoryStore"])
        try XCTSkipUnless(app.windows.firstMatch.frame.width >= 750, "two panes don't fit this screen upright")
        app.go(to: server.address("/pinch-article"), heading: "Pinch Article")
        app.openTabsMenu()
        let newTab = app.buttons["menu.newTab"]
        XCTAssertTrue(newTab.waitFor(timeout: 3), "New Tab is in the tabs menu")
        newTab.tap()
        app.go(to: server.address("/article"), heading: "The Quiet Page")
        // Open in Other Pane from the page menu (a long press on the pill).
        let pill = app.buttons["addressPill"].firstMatch
        XCTAssertTrue(pill.waitFor(timeout: 2))
        pill.press(forDuration: 1.0)
        let otherPane = app.buttons["menu.otherPane"]
        XCTAssertTrue(otherPane.waitFor(timeout: 3), "Open in Other Pane is in the page menu")
        otherPane.tap()
        let first = app.webViews.staticTexts["Pinch Article"]
        let second = app.webViews.staticTexts["The Quiet Page"]
        wait({ first.exists && second.exists && first.frame.maxX <= second.frame.minX }, timeout: 10, "the two pages side by side")
        wait({ pill.addressShown?.hasSuffix("/article") == true }, "the second pane has the focus")
        // Reader's check of both pages.
        pause(1.5)
        return app
    }

    /// In a split, a pinch with both fingers on the focused pane's page summarizes it: the first
    /// pane's, once a tap gave it the focus (XCUITest finds no hit point inside the second pane's
    /// page for a pinch).
    func testPinchInASplitSummarizesTheFocusedPane() throws {
        let app = try launchSplitOfTwoArticles()
        app.webViews.staticTexts["Pinch Article"].tap()
        let pill = app.buttons["addressPill"].firstMatch
        wait({ pill.addressShown?.hasSuffix("/pinch-article") == true }, "the tapped pane has the focus")
        let area = app.webViews.images["Pinch area"]
        XCTAssertTrue(area.waitFor(timeout: 3))
        XCTAssertLessThan(area.frame.maxX, app.windows.firstMatch.frame.midX + 40, "the pinch area is in the first pane")
        area.pinch(withScale: 0.4, velocity: -1)
        XCTAssertTrue(app.staticTexts["Summary"].waitFor(timeout: 4), "both fingers on the focused page summarize it")
        XCTAssertTrue(app.staticTexts["The short answer"].waitFor(timeout: 15))
    }

    /// In a split, a pinch with a finger in each pane summarizes nothing: only the focused pane's
    /// page counts, with every finger on it.
    func testPinchAcrossASplitsPanesDoesNothing() throws {
        let app = try launchSplitOfTwoArticles()
        // XCUITest's pinch on the window puts its two fingers on a diagonal through the middle:
        // one in each pane.
        app.windows.firstMatch.pinch(withScale: 0.4, velocity: -1)
        XCTAssertFalse(app.staticTexts["Summary"].waitFor(timeout: 3), "a finger in each pane summarizes nothing")
    }

    /// A pinch that starts zoomed in stays WebKit's zoom, even when it closes past the smallest
    /// zoom on the way.
    func testPinchStartingZoomedInStaysZoom() throws {
        let app = try launch(["-PlainTestSummaries"])
        app.go(to: server.address("/pinch-article"), heading: "Pinch Article")
        // Reader's check of the page, as in the other pinch tests.
        pause(1.5)
        let area = app.webViews.images["Pinch area"]
        XCTAssertTrue(area.waitFor(timeout: 3))
        area.pinch(withScale: 2.5, velocity: 2)
        area.waitForStableFrame()
        area.pinch(withScale: 0.2, velocity: -1)
        XCTAssertFalse(app.staticTexts["Summary"].waitFor(timeout: 2), "a zoom out is not a summary")
    }

    /// The leading edge swipe on a link-opened tab's first page closes it and shows its opener,
    /// as Back does there; a short swipe let go goes back to the page and closes nothing.
    func testLeadingEdgeSwipeReturnsToTheOpener() throws {
        let app = try launch()
        app.go(to: server.address("/opener"), heading: "Opener Page")
        app.webViews.links["Open B in a new tab"].tap()
        app.waitForPage("Page B")
        let window = app.windows.firstMatch
        let edge = window.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).withOffset(CGVector(dx: 1, dy: 0))
        // A short swipe, held still before it lifts: the page goes back, the tab stays.
        edge.press(
            forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5)),
            withVelocity: .slow, thenHoldForDuration: 0.4
        )
        // Proves a short swipe keeps the tab: nothing to wait for.
        pause(0.8)
        XCTAssertTrue(app.webViews.staticTexts["Page B"].exists, "a short swipe keeps the tab")
        // Past a third of the width: back on the opener, live.
        edge.press(
            forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5)),
            withVelocity: .default, thenHoldForDuration: 0.05
        )
        app.waitForPage("Opener Page")
        XCTAssertTrue(app.webViews.links["Open B in a new tab"].isHittable, "the opener takes touches at once")
        app.openSwitcher()
        let gallery = app.scrollViews["tabGallery"]
        XCTAssertTrue(gallery.waitFor(timeout: 3))
        let one = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "1 tab"), object: gallery)
        XCTAssertEqual(fastWait(for: [one], timeout: 4), .completed, "the link's tab closed")
    }

    /// An edge swipe whose end the system never delivers holds the page, its scrolls and taps and
    /// Plain's own bar. Leaving Plain and returning ends it, before any touch (`StaleTouches`).
    func testASwipeThatLostItsEndFreezesNothingAfterAReturn() throws {
        try checkALostSwipeBackToTheOpener(leaving: true)
    }

    /// The same with Plain left open: the next touch it holds ends it. That is one on the bar where the
    /// swipe holds the bar too (iPhone 17), and one on the page where the bar is beside the page and
    /// still works (the closed Duo).
    func testASwipeThatLostItsEndIsEndedByTheNextTouch() throws {
        try checkALostSwipeBackToTheOpener(leaving: false)
    }

    private func checkALostSwipeBackToTheOpener(leaving: Bool) throws {
        let app = try launch(["-PlainTestLoseSwipeEnd"])
        app.go(to: server.address("/opener-long"), heading: "Long Opener")
        app.webViews.links["Open the long page"].tap()
        app.waitForPage("Long Read")
        let heading = app.webViews.staticTexts["Long Read"].firstMatch
        let window = app.windows.firstMatch
        // The web view's own frame: the heading's comes from the web process and can still say "at
        // rest" while the page is held off its place (seen on the Duo).
        let page = app.webViews.containing(.staticText, identifier: "Long Read").firstMatch
        let rest = page.frame.minX
        let edge = window.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).withOffset(CGVector(dx: 1, dy: 0))
        edge.press(
            forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)),
            withVelocity: .slow, thenHoldForDuration: 0.4
        )
        XCTAssertTrue(app.waitForNote("swipeEndLost", after: 0, timeout: 5), "the swipe's end reached the app")
        // Still held: the page is off its place. No touch before this, and none before the page's
        // place is checked after a return: the next touch ends the swipe too.
        XCTAssertGreaterThan(page.frame.minX, rest + 10, "the swipe still holds the page")
        if leaving {
            leaveAndSettle(app)
            XCTAssertEqual(page.frame.minX, rest, accuracy: 2, "the page is back in its place after the return")
        }
        // The bar first: a scroll tucks it away, and a tap then only brings it back.
        checkBarWorks(app, "the bar")
        // The page's own gestures had the lost touch too, and UIKit keeps it for them until the next
        // touch on the page ends: that one can do nothing. Without the reset none does.
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5)).tap()
        wait({ abs(page.frame.minX - rest) < 2 }, "the page is back in its place")
        checkScroll(of: heading, at: CGVector(dx: 0.4, dy: 0.65), in: window, "the page")
        // The top bar's strip, where the screen has one: the opener's tab comes at a tap.
        let strip = app.otherElements["tabStrip"].descendants(matching: .any).matching(identifier: "stripTab")
        if strip.count > 1 {
            window.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.4)).press(
                forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.8))
            )
            let tab = strip.element(boundBy: 0)
            tab.waitForStableFrame()
            tab.tap()
            app.waitForPage("Long Opener")
        }
    }

    /// The side pane's divider is a pan on the browser's view: a drag of it that loses its end holds
    /// the page and Messages' lists, not Plain's bar. The next touch ends it.
    func testADividerDragThatLostItsEndIsEndedByTheNextTouch() throws {
        let app = try launch([
            "-PlainTestLoseSwipeEnd", "-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "list",
        ], atLeast: 900)
        let window = app.windows.firstMatch
        app.go(to: server.address("/long"), heading: "Long Read")
        // A chat of 1,000 messages in which nothing new comes in.
        let row = app.descendants(matching: .any).matching(identifier: "messages.row")
            .matching(NSPredicate(format: "label BEGINSWITH 'Sam Okafor'")).firstMatch
        XCTAssertTrue(row.waitFor(timeout: 10), "the long chat is in the list beside the page")
        row.tap()
        let chat = app.descendants(matching: .any)["chat.conversation"].firstMatch
        XCTAssertTrue(chat.waitFor(timeout: 10), "the chat is beside the page")
        let divider = app.descendants(matching: .any)["sidePane.divider"].firstMatch
        XCTAssertTrue(divider.waitFor(timeout: 5), "the divider's handle shows")
        divider.waitForStableFrame()
        let start = divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: -60, dy: 0)), withVelocity: .slow, thenHoldForDuration: 0.4)
        XCTAssertTrue(app.waitForNote("swipeEndLost", after: 0, timeout: 5), "the drag's end reached the app")
        let page = app.webViews.staticTexts["Long Read"].firstMatch
        checkBarWorks(app, "the bar")
        checkScroll(of: page, at: CGVector(dx: 0.25, dy: 0.65), in: window, "the page")
        checkChatScroll(chat, "Messages")
    }

    /// Reader's edge swipe is the other such pan: it takes only touches from the edge's zone.
    func testAReaderSwipeThatLostItsEndFreezesNothingAfterAReturn() throws {
        try checkALostReaderSwipe(leaving: true)
    }

    /// The same with Plain left open: the next touch ends it, here one on Reader.
    func testAReaderSwipeThatLostItsEndIsEndedByTheNextTouch() throws {
        try checkALostReaderSwipe(leaving: false)
    }

    private func checkALostReaderSwipe(leaving: Bool) throws {
        let app = try launch(["-PlainTestLoseSwipeEnd"])
        app.go(to: server.address("/pinch-article"), heading: "Pinch Article")
        // Show Reader waits for Reader's check of the page.
        pause(1.5)
        app.buttons["more"].firstMatch.tap()
        let showReader = app.buttons["menu.reader"]
        XCTAssertTrue(showReader.waitFor(timeout: 3), "Show Reader is in the page menu")
        showReader.tap()
        let reader = app.webViews["readerView"]
        XCTAssertTrue(reader.waitFor(timeout: 10), "the reader opened")
        let line = reader.staticTexts.firstMatch
        XCTAssertTrue(line.waitFor(timeout: 5))
        line.waitForStableFrame()
        let rest = reader.frame.minX
        let window = app.windows.firstMatch
        window.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).withOffset(CGVector(dx: 1, dy: 0)).press(
            forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5)),
            withVelocity: .slow, thenHoldForDuration: 0.4
        )
        XCTAssertTrue(app.waitForNote("swipeEndLost", after: 0, timeout: 5), "the swipe's end reached the app")
        XCTAssertGreaterThan(reader.frame.minX, rest + 10, "the swipe still holds Reader")
        if leaving {
            leaveAndSettle(app)
            // Before any touch: the next one ends the swipe too.
            XCTAssertEqual(reader.frame.minX, rest, accuracy: 2, "Reader is back in its place after the return")
            // UIKit keeps the lost touch for Reader's own gestures until the next touch there ends:
            // that one can do nothing, as in the opener's case above.
            window.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5)).tap()
        } else {
            let lines = app.noted("heldTouch") ?? 0
            window.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5)).tap()
            XCTAssertTrue(app.waitForNote("heldTouch", after: lines, timeout: 3), "a touch over the held one writes the log line")
            wait({ abs(reader.frame.minX - rest) < 2 }, "Reader is back in its place")
        }
        checkScroll(of: line, at: CGVector(dx: 0.6, dy: 0.65), in: window, "Reader")
    }

    /// Drags up from `from` and checks whether `element` went with it.
    private func checkScroll(of element: XCUIElement, at from: CGVector, in window: XCUIElement, _ what: String,
                             file: StaticString = #filePath, line: UInt = #line) {
        let top = element.frame.minY
        window.coordinate(withNormalizedOffset: from).press(
            forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: from.dx, dy: from.dy - 0.3))
        )
        wait({ element.frame.minY < top - 50 }, "\(what): it scrolls", file: file, line: line)
    }

    /// The chat opens at its end: drags down in it and checks whether a message in its middle moved.
    private func checkChatScroll(_ chat: XCUIElement, _ what: String,
                                 file: StaticString = #filePath, line: UInt = #line) {
        let middle = chat.frame.insetBy(dx: 0, dy: chat.frame.height * 0.25)
        guard let text = chat.staticTexts.allElementsBoundByIndex.first(where: { middle.contains($0.frame) && !$0.label.isEmpty }) else {
            return XCTFail("\(what): no message in the middle of the chat", file: file, line: line)
        }
        let message = chat.staticTexts[text.label].firstMatch
        let top = message.frame.minY
        chat.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).press(
            forDuration: 0.05, thenDragTo: chat.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65))
        )
        wait({ !message.exists || abs(message.frame.minY - top) > 50 }, "\(what): it scrolls", file: file, line: line)
    }

    /// Leaves Plain and returns. A tap while the app still grows back into place is lost.
    private func leaveAndSettle(_ app: XCUIApplication) {
        leaveAppAndReturn(app)
        pause(1.5)
    }

    /// More opens the page's sheet, which goes again.
    private func checkBarWorks(_ app: XCUIApplication, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        let sheet = app.buttons["pageSheet.address"].firstMatch
        app.buttons["more"].firstMatch.tap()
        XCTAssertTrue(sheet.waitFor(timeout: 3), "\(what): More opens", file: file, line: line)
        sheet.waitForStableFrame()
        app.tapOutsideOverlay()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 3), "\(what): the sheet closes", file: file, line: line)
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
        app.go(to: server.address("/opener"), heading: "Opener Page")
        app.webViews.links["Open B in a new tab"].tap()
        app.waitForPage("Page B")
        swipeFromRight()
        app.waitForPage("Opener Page")
        // A page with history: WebKit's swipe back, from the right too. WebKit's own swipe did not
        // answer synthesized edge drags on the iPhone simulator (from either edge), as on the Duo
        // (`testTrailingEdgeGoesForwardBeforeItOpensTheSidePane`): checked on the device.
        app.go(to: server.address("/a"), heading: "Page A")
        app.webViews.links["Go to B"].tap()
        app.waitForPage("Page B")
        swipeFromRight()
        if !app.webViews.staticTexts["Page A"].waitFor(timeout: 5) {
            XCTExpectFailure("WebKit's swipe back ignores synthesized edge drags in the simulator", strict: false) {
                XCTFail("WebKit's swipe back from the right edge did not go back")
            }
            app.buttons["back"].firstMatch.tap()
            app.waitForPage("Page A")
        }
        // Two tabs, the second on screen: the previous tab is a swipe to the left on the bar.
        app.openTabsMenu()
        let newTab = app.buttons["menu.newTab"]
        XCTAssertTrue(newTab.waitFor(timeout: 3))
        newTab.tap()
        app.go(to: server.address("/c"), heading: "Page C")
        let pill = app.buttons["addressPill"].firstMatch
        pill.swipeLeft(velocity: .fast)
        app.waitForPage("Page A")
        pill.swipeRight(velocity: .fast)
        app.waitForPage("Page C")
    }
}
