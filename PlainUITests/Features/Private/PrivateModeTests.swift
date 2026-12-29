import XCTest

/// Private mode you can't miss (docs/decisions.md): being in it shows on the pill, the start
/// screen and the switcher; leaving takes one tap; Close All Private Tabs is where people look
/// for it; a relaunch never comes back private. Pages come from the local TestServer.
@MainActor
final class PrivateModeTests: XCTestCase {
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
        XCTAssertTrue(app.waitForFirstScreen())
        return app
    }

    private func go(_ app: XCUIApplication, to path: String) {
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].tap()
            XCTAssertTrue(field.waitFor(timeout: 2))
        }
        field.typeText(server.address(path) + "\n")
    }

    /// The page shows and has finished loading (the pill's Reload is back), as
    /// `LaunchTests.leaveWithLaunchPage` waits: a hold on Tabs next never overlaps a load's end.
    private func waitForPage(_ app: XCUIApplication, _ heading: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(
            app.webViews.staticTexts[heading].waitFor(timeout: 10), "page \"\(heading)\" did not show",
            file: file, line: line
        )
        XCTAssertTrue(
            app.buttons["pill.reload"].waitFor(timeout: 10), "page \"\(heading)\" did not finish loading",
            file: file, line: line
        )
    }

    private func tabsMenu(_ app: XCUIApplication, pick item: String, file: StaticString = #filePath, line: UInt = #line) {
        app.openTabsMenu(file: file, line: line)
        let action = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", item)).firstMatch
        XCTAssertTrue(action.waitFor(timeout: 3), "\"\(item)\" is not in the tabs menu", file: file, line: line)
        action.tap()
    }

    /// Closes the search field (its sheet's Close or Cancel, or a tap outside it).
    private func closeSearch(_ app: XCUIApplication) {
        app.closeSearchSheet()
        XCTAssertTrue(app.buttons["addressPill"].waitFor(timeout: 2))
        Thread.sleep(forTimeInterval: 0.6)
    }

    private func openGallery(_ app: XCUIApplication) -> XCUIElement {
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

    private func waitForSelected(_ element: XCUIElement, _ selected: Bool = true) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isSelected == %@", NSNumber(value: selected)), object: element)
        return fastWait(for: [expectation], timeout: 3) == .completed
    }

    // MARK: Tests

    /// Entering private shows everywhere the user looks: the pill's label and the switcher's
    /// selected Private side with both counts (the start screen: `testStartScreenLeavesPrivate`
    /// and `testEveryCloseStaysPrivate`).
    func testPrivateIsVisibleEverywhere() throws {
        let app = try launch()
        go(app, to: "/a")
        waitForPage(app, "Page A")
        XCTAssertEqual(app.buttons["addressPill"].label, "Address")

        tabsMenu(app, pick: L("New Private Tab"))
        go(app, to: "/b")
        waitForPage(app, "Page B")
        XCTAssertEqual(app.buttons["addressPill"].label, "Private Address")

        let gallery = openGallery(app)
        XCTAssertTrue(waitForTabCount(gallery, 1))
        let privateSide = app.buttons["galleryPrivate"]
        let tabsSide = app.buttons["galleryRegular"]
        XCTAssertTrue(waitForSelected(privateSide), "the switcher opens on Private, selected")
        XCTAssertFalse(tabsSide.isSelected)
        XCTAssertEqual(privateSide.value as? String, "1 tab")
        XCTAssertEqual(tabsSide.value as? String, "1 tab", "the other side's count shows too")
    }

    /// Leaving private takes one tap in the switcher, and the regular tab opens as it was.
    func testLeavePrivateInOneTap() throws {
        let app = try launch()
        go(app, to: "/a")
        waitForPage(app, "Page A")
        tabsMenu(app, pick: L("New Private Tab"))
        go(app, to: "/b")
        waitForPage(app, "Page B")

        let gallery = openGallery(app)
        app.buttons["galleryRegular"].tap()
        XCTAssertTrue(waitForSelected(app.buttons["galleryRegular"]), "one tap: the regular list")
        XCTAssertFalse(app.buttons["galleryPrivate"].isSelected)
        let card = gallery.descendants(matching: .any).matching(identifier: "tabCard").firstMatch
        XCTAssertTrue(card.waitFor(timeout: 2))
        card.tap()
        waitForPage(app, "Page A")
        XCTAssertEqual(app.buttons["addressPill"].label, "Address", "out of private")
    }

    /// The empty Private side stays when the space around its words is tapped or swiped; the Tabs
    /// side's empty space still goes back to its page (owner, 2026-12-23).
    func testEmptyPrivateSwitcherStaysPrivate() throws {
        let app = try launch()
        go(app, to: "/a")
        waitForPage(app, "Page A")
        let gallery = openGallery(app)
        app.buttons["galleryPrivate"].tap()
        XCTAssertTrue(waitForSelected(app.buttons["galleryPrivate"]))
        XCTAssertTrue(waitForTabCount(gallery, 0))
        for (x, y) in [(0.1, 0.2), (0.9, 0.25), (0.5, 0.12), (0.1, 0.75), (0.9, 0.7)] {
            gallery.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)).tap()
            // Proves nothing happens: there is no state to wait for
            pause(0.7)
            XCTAssertTrue(gallery.exists && app.buttons["emptyNewTab"].isHittable, "still the switcher after a tap at \(x), \(y)")
            XCTAssertTrue(app.buttons["galleryPrivate"].isSelected, "still private after a tap at \(x), \(y)")
        }
        gallery.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.75))
            .press(forDuration: 0.05, thenDragTo: gallery.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.25)))
        // Proves nothing happens: there is no state to wait for
        pause(0.7)
        XCTAssertTrue(gallery.exists && app.buttons["galleryPrivate"].isSelected, "still private after a swipe up")
        XCTAssertFalse(app.buttons["galleryDone"].exists, "no Done: the tab on screen is not in this list")

        app.buttons["galleryRegular"].tap()
        XCTAssertTrue(waitForTabCount(gallery, 1))
        gallery.coordinate(withNormalizedOffset: CGVector(dx: 0.03, dy: 0.15)).tap()
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 5), "the Tabs side goes back to its page")
        waitForPage(app, "Page A")
    }

    /// A page seen only in a private tab never becomes a suggestion; a regular tab's page does.
    func testPrivatePagesNeverBecomeSuggestions() throws {
        let app = try launch()
        go(app, to: "/a")
        waitForPage(app, "Page A")
        tabsMenu(app, pick: L("New Private Tab"))
        go(app, to: "/b")
        waitForPage(app, "Page B")
        // History is written in batches (FixedChoices.historyFlushInterval, 2 s).
        Thread.sleep(forTimeInterval: 2.5)

        let field = app.textFields["searchField"]
        app.buttons["addressPill"].tap()
        XCTAssertTrue(field.waitFor(timeout: 2))
        field.typeText("Plain Tes")
        XCTAssertTrue(app.buttons["Plain Test A"].waitFor(timeout: 5), "the regular tab's page is a suggestion")
        XCTAssertFalse(app.buttons["Plain Test B"].exists, "the private tab's page is not")
    }

    /// The start screen of an empty private tab says Private, and leaves private in one tap.
    func testStartScreenLeavesPrivate() throws {
        let app = try launch()
        close(app, .grabber)
        app.buttons["start.privateTab"].tap()
        close(app, .grabber)
        XCTAssertTrue(app.staticTexts["start.privateTitle"].waitFor(timeout: 2), "the start screen says Private")
        XCTAssertTrue(app.buttons["start.regularTab"].exists, "and how to leave")
        XCTAssertEqual(app.buttons["addressPill"].label, "Private Address")
        app.buttons["start.regularTab"].tap()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 2))
        close(app, .grabber)
        XCTAssertEqual(app.buttons["addressPill"].label, "Address")
        XCTAssertFalse(app.staticTexts["start.privateTitle"].exists)
        XCTAssertTrue(app.buttons["start.privateTab"].exists)
    }

    /// Close All Private Tabs in the switcher's More menu, even with one private card; afterwards
    /// the regular tab is back and nothing private is left.
    func testCloseAllPrivateTabsFromTheSwitcher() throws {
        let app = try launch()
        go(app, to: "/a")
        waitForPage(app, "Page A")
        tabsMenu(app, pick: L("New Private Tab"))
        go(app, to: "/b")
        waitForPage(app, "Page B")
        tabsMenu(app, pick: L("New Private Tab"))
        go(app, to: "/c")
        waitForPage(app, "Page C")

        let gallery = openGallery(app)
        XCTAssertTrue(waitForTabCount(gallery, 2))
        app.buttons["galleryMenu"].tap()
        let closeAll = app.buttons["gallery.closeAll"]
        XCTAssertTrue(closeAll.waitFor(timeout: 3))
        XCTAssertEqual(closeAll.label, "Close All Private Tabs")
        closeAll.tap()
        let confirm = app.buttons["Close All 2 Private Tabs"]
        XCTAssertTrue(confirm.waitFor(timeout: 3))
        confirm.tap()
        // Never an empty switcher, and never out of private (owner D3, D10): the switcher leaves
        // for a fresh empty private tab, its field up, in a new private session.
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 3), "the switcher leaves")
        expectNoField(app, "Close All rests on the private start screen")
        XCTAssertFalse(app.buttons["toastButton"].exists, "private tabs never come back")
        expectPrivateStart(app, "after Close All Private Tabs")
        XCTAssertFalse(app.webViews.staticTexts["Page B"].exists)
        XCTAssertFalse(app.webViews.staticTexts["Page C"].exists)
    }

    // MARK: No tabs (owner, 2026-12-07)

    /// The search field stays closed: the screen rests with the keyboard down.
    private func expectNoField(_ app: XCUIApplication, _ why: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.buttons["addressPill"].waitFor(timeout: 3), "\(why): the bar", file: file, line: line)
        Thread.sleep(forTimeInterval: 0.8)
        let field = app.textFields["searchField"]
        XCTAssertFalse(field.exists && field.hasKeyboardFocus, "\(why): no field opens by itself", file: file, line: line)
    }

    /// The tabs menu offers no Close Tab: nothing is open in this list.
    private func expectNoCloseTab(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        app.openTabsMenu(file: file, line: line)
        // By its identifier: the bar's own "+" is named New Tab too, and shows with no tabs.
        let menuShown = app.buttons["menu.newTab"].firstMatch
        XCTAssertTrue(menuShown.waitFor(timeout: 3), "the tabs menu", file: file, line: line)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label == %@", L("Close Tab"))).firstMatch.exists,
                       "no Close Tab with no tab", file: file, line: line)
        app.tapInWindow(CGVector(dx: 0.5, dy: 0.2))
        XCTAssertTrue(menuShown.waitForNonExistence(timeout: 3), file: file, line: line)
    }

    /// Closing the last private tab leaves Private with no tabs, as closing the last regular tab
    /// leaves no tabs (owner, 2026-12-07: "I should be able to go to the no tabs state by closing
    /// the last tab in both regular and private mode"): the private start screen with its field,
    /// no Close Tab, and a switcher whose Private side holds nothing. New Private Tab from there
    /// adds no second tab, and Leave Private leaves nothing private behind.
    func testClosingTheLastPrivateTabLeavesNoPrivateTabs() throws {
        let app = try launch()
        go(app, to: "/a")
        waitForPage(app, "Page A")
        tabsMenu(app, pick: L("New Private Tab"))
        go(app, to: "/b")
        waitForPage(app, "Page B")
        tabsMenu(app, pick: "Close Tab")
        // The "no tabs" screen, at rest: no field opens by itself (owner, 2026-12-07).
        expectNoField(app, "the last private close rests")
        expectPrivateStart(app, "the last private tab closed")
        let field = app.textFields["searchField"]
        expectNoCloseTab(app)

        let gallery = openGallery(app)
        XCTAssertTrue(waitForSelected(app.buttons["galleryPrivate"]), "the switcher keeps the mode on screen")
        XCTAssertTrue(waitForTabCount(gallery, 0), "no private tabs; found \(String(describing: gallery.value))")
        XCTAssertEqual(app.buttons["galleryPrivate"].value as? String, "0 tabs")
        XCTAssertEqual(app.buttons["galleryRegular"].value as? String, "1 tab")
        XCTAssertFalse(gallery.descendants(matching: .any).matching(identifier: "tabCard").firstMatch.exists, "no New Tab card")
        let newPrivate = app.buttons["emptyNewTab"]
        XCTAssertTrue(newPrivate.waitFor(timeout: 2))
        newPrivate.tap()
        XCTAssertTrue(field.waitFor(timeout: 3) && field.hasKeyboardFocus, "New Private Tab, from no tabs")
        close(app, .grabber)
        expectPrivateStart(app, "a new private tab")

        // Leave Private from there: regular again, and nothing private is left.
        app.buttons["start.regularTab"].tap()
        XCTAssertTrue(field.waitFor(timeout: 3))
        close(app, .grabber)
        XCTAssertEqual(app.buttons["addressPill"].label, "Address", "out of private")
        let regular = openGallery(app)
        XCTAssertTrue(waitForSelected(app.buttons["galleryRegular"]))
        XCTAssertTrue(waitForTabCount(regular, 2), "Page A and the new tab; found \(String(describing: regular.value))")
        XCTAssertEqual(app.buttons["galleryPrivate"].value as? String, "0 tabs", "nothing private left")
    }

    /// Closing the last regular tab with private tabs open leaves no regular tabs: the start
    /// screen, no Close Tab, and the switcher's Tabs side empty with the private tab one tap away
    /// (owner, 2026-12-07). Before, the private tab made the new empty tab a tab like any other.
    func testClosingTheLastRegularTabLeavesNoTabsBesidePrivateOnes() throws {
        let app = try launch()
        go(app, to: "/a")
        waitForPage(app, "Page A")
        tabsMenu(app, pick: L("New Private Tab"))
        go(app, to: "/b")
        waitForPage(app, "Page B")
        let gallery = openGallery(app)
        app.buttons["galleryRegular"].tap()
        XCTAssertTrue(waitForSelected(app.buttons["galleryRegular"]))
        let card = gallery.descendants(matching: .any).matching(identifier: "tabCard").firstMatch
        XCTAssertTrue(card.waitFor(timeout: 2))
        card.tap()
        waitForPage(app, "Page A")

        tabsMenu(app, pick: "Close Tab")
        expectNoField(app, "the last regular close rests")
        XCTAssertEqual(app.buttons["addressPill"].label, "Address", "still regular")
        XCTAssertTrue(app.otherElements["emptyTab"].waitFor(timeout: 3), "the start screen")
        expectNoCloseTab(app)

        let switcher = openGallery(app)
        XCTAssertTrue(waitForSelected(app.buttons["galleryRegular"]))
        XCTAssertTrue(waitForTabCount(switcher, 0), "no regular tabs; found \(String(describing: switcher.value))")
        XCTAssertEqual(app.buttons["galleryPrivate"].value as? String, "1 tab")
        XCTAssertTrue(app.buttons["emptyNewTab"].exists)
        // Done goes back to the screen with no tabs, as it was.
        app.buttons["galleryDone"].tap()
        XCTAssertTrue(switcher.waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.otherElements["emptyTab"].waitFor(timeout: 3))
        XCTAssertEqual(app.buttons["addressPill"].label, "Address")
    }

    // MARK: Closing the field never changes the mode (docs/research/private-mode-edges.md)

    /// A regular-width window (the Duo's inner screen): typed keys there are unreliable in the
    /// simulator, so the key-driven steps run on the other screens only.
    private func isWide(_ app: XCUIApplication) -> Bool {
        app.windows.firstMatch.frame.width >= 640
    }

    /// The ways a person closes the search sheet by hand. `key` is ⌘. (Cancel's shortcut, the
    /// same close as Escape: the simulator's typed Escape reaches no key command, GestureTests).
    private enum Close: String, CaseIterable { case grabber, outside, swipe, key }

    /// Closes the sheet `how`, then waits for the field to let go of the keyboard. The grabber
    /// stands for Cancel where the field sits in a top bar.
    private func close(_ app: XCUIApplication, _ how: Close, file: StaticString = #filePath, line: UInt = #line) {
        let grabber = app.buttons["search.close"]
        let cancel = app.buttons["search.cancel"]
        // Cancel (a top bar's card, the Duo's inner screen) reports no hit point to XCUITest
        // there although it takes a tap: its existence is the signal. A top bar's card too narrow
        // for Cancel beside Messages has neither (`SearchSheetGeometry.dropdownTrailing`: the
        // Duo's inner screen in portrait): there the card, its field focused, is the sheet.
        let card = app.otherElements["searchCard"]
        let field = app.textFields["searchField"]
        let ready = NSPredicate { _, _ in
            (grabber.exists && grabber.isHittable) || cancel.exists || (card.exists && field.exists && field.hasKeyboardFocus)
        }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: ready, object: nil)], timeout: 3), .completed,
                       "the sheet is up", file: file, line: line)
        let usesGrabber = grabber.exists && grabber.isHittable
        switch how {
        case .grabber:
            // No grabber and no Cancel: a tap beside the card is that screen's close.
            guard usesGrabber || cancel.exists else { return close(app, .outside, file: file, line: line) }
            (usesGrabber ? grabber : cancel).tap()
        case .outside:
            // Outside the card, as SearchSheetTests: above a sheet, beside a top bar's card.
            let frame = card.frame
            let window = app.windows.firstMatch
            let point = frame.minY > 60
                ? CGVector(dx: window.frame.width / 2, dy: frame.minY / 2)
                : CGVector(dx: max(8, frame.minX / 2), dy: window.frame.height * 0.5)
            window.coordinate(withNormalizedOffset: .zero).withOffset(point).tap()
        case .swipe:
            // Only a sheet swipes (a top bar's card has none); elsewhere this case is the grabber's.
            guard usesGrabber else { return close(app, .grabber, file: file, line: line) }
            let start = field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 1.6))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 320)), withVelocity: 900, thenHoldForDuration: 0)
        case .key:
            guard !isWide(app) else { return close(app, .grabber, file: file, line: line) }
            app.typeKey(".", modifierFlags: .command)
        }
        let closed = NSPredicate { _, _ in !(field.exists && field.hasKeyboardFocus) }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: closed, object: nil)], timeout: 4), .completed,
                       "the sheet closed (\(how))", file: file, line: line)
        Thread.sleep(forTimeInterval: 0.6)
    }

    /// The private start screen is on screen with the private chrome, and the regular page is not.
    private func expectPrivateStart(_ app: XCUIApplication, _ why: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.staticTexts["start.privateTitle"].waitFor(timeout: 3), "\(why): the private start screen", file: file, line: line)
        XCTAssertTrue(app.buttons["start.regularTab"].exists, "\(why): Leave Private is on it", file: file, line: line)
        XCTAssertEqual(app.buttons["addressPill"].label, "Private Address", "\(why): the bar says private", file: file, line: line)
        XCTAssertFalse(app.webViews.staticTexts["Page A"].exists, "\(why): not back on the regular page", file: file, line: line)
    }

    /// Every way to close the sheet by hand keeps the mode. Its grabber round is the owner's
    /// steps (TestFlight, 2026-11-28): on a page, go private, close the new tab's sheet without
    /// going anywhere; still private, on the private start screen.
    func testEveryCloseStaysPrivate() throws {
        let app = try launch()
        for how in Close.allCases {
            go(app, to: "/a")
            waitForPage(app, "Page A")
            tabsMenu(app, pick: L("New Private Tab"))
            close(app, how)
            expectPrivateStart(app, "closed by \(how)")
            app.buttons["start.regularTab"].tap()
            XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 2))
            guard how == .grabber else { continue }
            // The owner's steps end on the regular start screen, not back on Page A.
            close(app, .grabber)
            XCTAssertEqual(app.buttons["addressPill"].label, "Address", "Leave Private left")
            XCTAssertTrue(app.buttons["start.privateTab"].waitFor(timeout: 2), "the regular start screen")
            XCTAssertFalse(app.webViews.staticTexts["Page A"].exists, "not back on Page A")
        }
    }

    /// Every way in to private from a regular page keeps the mode when its field closes
    /// untouched, with no private tabs yet and with some.
    func testEveryEntryStaysPrivate() throws {
        // Eight entries, each a page, a sheet and its close: about 120 s on a loaded test Mac,
        // all of it steady steps (no stall), so the run's 2-minute default cuts it at the end.
        executionTimeAllowance = 240
        let app = try launch()
        try expectEveryEntryStaysPrivate(app, [
            ("tabs menu", { self.tabsMenu(app, pick: L("New Private Tab")) }),
            ("+ long press", {
                app.tapNewTabOfOtherKind(toPrivate: true)
            }),
            // The switcher's Private side and its "+" (New Private Tab left the page sheet).
            ("switcher", {
                app.openSwitcher()
                XCTAssertTrue(app.buttons["galleryPrivate"].waitFor(timeout: 3))
                app.buttons["galleryPrivate"].tap()
                // An empty private list offers its own New Private Tab; with private tabs, the "+".
                let plus = app.buttons["galleryNewTab"], empty = app.buttons["emptyNewTab"]
                XCTAssertTrue(waitUntil(timeout: 3) { plus.exists || empty.exists })
                (empty.exists ? empty : plus).tap()
            }),
        ])
    }

    /// The same with ⇧⌘N. A test of its own, as are the other keys here: where the simulator loses the
    /// key it is skipped (`typeKeyReachingPlain`), and nothing else with it.
    func testShiftCommandNStaysPrivate() throws {
        executionTimeAllowance = 240
        let app = try launch()
        // Not on the Duo's inner screen, where a key typed right after a sheet closes is lost
        // (GestureTests notes the same).
        try XCTSkipIf(isWide(app), "the simulator loses keys on the Duo's inner screen")
        try expectEveryEntryStaysPrivate(app, [
            ("shift-command-N", { try app.typeKeyReachingPlain("n", modifierFlags: [.command, .shift]) }),
        ])
    }

    private func expectEveryEntryStaysPrivate(_ app: XCUIApplication, _ entries: [(String, () throws -> Void)]) throws {
        for round in ["no private tabs", "a private page open"] {
            for (name, enter) in entries {
                go(app, to: "/a")
                waitForPage(app, "Page A")
                try enter()
                XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 3), "\(name): the field")
                close(app, .grabber)
                expectPrivateStart(app, "\(name), \(round)")
                app.buttons["start.regularTab"].tap()
                XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 2))
            }
            guard round == "no private tabs" else { break }
            // A private page, then back to regular for the second round.
            close(app, .grabber)
            app.buttons["start.privateTab"].tap()
            go(app, to: "/b")
            waitForPage(app, "Page B")
            app.tapNewTabOfOtherKind(toPrivate: false)
        }
    }

    /// The reverse: New Tab from a private page, closed untouched, stays regular.
    func testNewTabFromPrivateStaysRegular() throws {
        let app = try launch()
        go(app, to: "/a")
        waitForPage(app, "Page A")
        tabsMenu(app, pick: L("New Private Tab"))
        go(app, to: "/b")
        waitForPage(app, "Page B")
        app.tapNewTabOfOtherKind(toPrivate: false)
        close(app, .grabber)
        XCTAssertEqual(app.buttons["addressPill"].label, "Address", "still regular")
        XCTAssertFalse(app.webViews.staticTexts["Page B"].exists, "not back on the private page")
        XCTAssertFalse(app.staticTexts["start.privateTitle"].exists)
        XCTAssertTrue(app.buttons["start.privateTab"].waitFor(timeout: 2), "the regular start screen")
    }

    /// Same mode: a private "+" closed untouched stays, on the private start screen (owner,
    /// 2026-11-30: "It stays"; until then it went back to the private page).
    func testPrivatePlusClosedUntouchedStaysPrivate() throws {
        let app = try launch()
        // First run: no cards yet, so the start screen's Private Tab (the tabs button is hidden).
        close(app, .grabber)
        app.buttons["start.privateTab"].tap()
        go(app, to: "/b")
        waitForPage(app, "Page B")
        app.tapNewTab()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 3))
        close(app, .grabber)
        expectPrivateStart(app, "private + closed untouched")
        XCTAssertFalse(app.webViews.staticTexts["Page B"].exists, "the new tab stays, not the page")
    }

    /// A link's Open in Private Tab (a quiet way in, no chrome): the page opens in a private tab,
    /// on screen, the bar private. A private page's link menu has no such item.
    func testOpenLinkInPrivateTab() throws {
        // The link's menu without WebKit's drag lift under it, which XCUITest would wait 60 s on
        // at each step (`TestIsolation.disablesMenuDrag`); this test drags nothing.
        let noDrag = ["-PlainInMemoryStore", "-PlainUITestNoMenuDrag"]
        let app = try launch(noDrag)
        go(app, to: "/a")
        waitForPage(app, "Page A")
        let link = app.webViews.links["Go to B"].firstMatch
        XCTAssertTrue(link.waitFor(timeout: 3))
        link.press(forDuration: 1.2)
        let item = app.buttons[L("Open in Private Tab")]
        XCTAssertTrue(item.waitFor(timeout: 4), "the link menu offers Open in Private Tab")
        item.tap()
        waitForPage(app, "Page B")
        let pill = app.buttons["addressPill"]
        let privateNow = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", L("Private Address")), object: pill)
        XCTAssertEqual(fastWait(for: [privateNow], timeout: 3), .completed, "the page is private")
        app.terminate()

        // In a private tab, Open in New Tab is private already.
        let again = try launch(noDrag)
        close(again, .grabber)
        again.buttons["start.privateTab"].tap()
        go(again, to: "/a")
        waitForPage(again, "Page A")
        let privateLink = again.webViews.links["Go to B"].firstMatch
        privateLink.press(forDuration: 1.2)
        XCTAssertTrue(again.buttons[L("Open in New Tab")].waitFor(timeout: 4))
        XCTAssertFalse(again.buttons[L("Open in Private Tab")].exists)
    }

    /// Forward in a private tab follows the same rule as in a regular one (state rules §3): no
    /// Forward while there is nowhere forward, then it joins Back once there is, and goes again
    /// when it is used up (design review 2026-12-01 saw none on a private page with no history).
    func testPrivateForwardJoinsBackWhenThereIsSomewhereForward() throws {
        let app = try launch()
        close(app, .grabber)
        app.buttons["start.privateTab"].tap()
        go(app, to: "/a")
        waitForPage(app, "Page A")
        let pill = app.buttons["addressPill"]
        let privateNow = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", L("Private Address")), object: pill)
        XCTAssertEqual(fastWait(for: [privateNow], timeout: 3), .completed, "the page is private")
        let back = app.buttons["back"].firstMatch, forward = app.buttons["forward"].firstMatch
        if app.onPhoneBar { XCTAssertFalse(forward.exists, "nowhere forward: no Forward") }
        app.webViews.links["Go to B"].tap()
        waitForPage(app, "Page B")
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == true"), object: back)
        XCTAssertEqual(fastWait(for: [enabled], timeout: 5), .completed)
        back.tap()
        waitForPage(app, "Page A")
        XCTAssertTrue(forward.waitFor(timeout: 3), "Forward joins Back in a private tab")
        let hittable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isHittable == true"), object: forward)
        XCTAssertEqual(fastWait(for: [hittable], timeout: 3), .completed, "Forward is in the bar")
        forward.tap()
        waitForPage(app, "Page B")
        XCTAssertEqual(pill.label, "Private Address", "still private")
    }

    /// The app backgrounded with the new private tab's sheet up comes back private.
    func testBackgroundingStaysPrivate() throws {
        let app = try launch()
        go(app, to: "/a")
        waitForPage(app, "Page A")
        tabsMenu(app, pick: L("New Private Tab"))
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 3))
        leaveAppAndReturn(app, away: 2)
        XCTAssertTrue(app.waitForFirstScreen())
        let field = app.textFields["searchField"]
        if field.exists, field.hasKeyboardFocus { close(app, .grabber) }
        expectPrivateStart(app, "after the background")
    }

    /// The switcher opened from the private start screen (no private pages, a regular one open)
    /// stays private: it opens on the private list, where the empty private tab is its card, on
    /// Coal (owner, 2026-11-29: "it should stay in private if I'm in private regardless of the
    /// amount of actual tabs open on private"; and an empty tab is a tab, the same day). Leaving it
    /// without a choice (the empty space, Escape, also after a look at the Tabs side) comes back to
    /// the private start. A regular card leaves, and so does the Tabs side's empty space: it goes to
    /// that list's own tab (owner, 2026-12-23).
    func testSwitcherFromPrivateStartComesBackPrivate() throws {
        let app = try launch()
        go(app, to: "/a")
        waitForPage(app, "Page A")
        tabsMenu(app, pick: L("New Private Tab"))
        close(app, .grabber)
        expectPrivateStart(app, "before the switcher")
        // The empty space: inside the scroll view, clear of the cards. Leaving by Show All Tabs again
        // is `testShowAllTabsKeyStaysPrivate`.
        let emptySpace: (XCUIElement) -> Void = { gallery in
            let card = gallery.descendants(matching: .any).matching(identifier: "tabCard").firstMatch
            XCTAssertTrue(card.waitFor(timeout: 2), "a card shows")
            // Between the card's foot and the gallery's bar (its controls below the card), which
            // floats over the scroll view's bottom.
            let controls = ["galleryNewTab", "galleryMenu", "galleryPrivate", "galleryRegular"].map { app.buttons[$0] }
            let barTop = controls.filter(\.exists).map(\.frame.minY).filter { $0 > card.frame.maxY }.min() ?? gallery.frame.maxY
            XCTAssertGreaterThan(barTop - card.frame.maxY, 24, "empty space under the card")
            app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: card.frame.midX, dy: (card.frame.maxY + barTop) / 2)).tap()
        }
        let lookAtRegular = {
            app.buttons["galleryRegular"].tap()
            XCTAssertTrue(self.waitForSelected(app.buttons["galleryRegular"]))
        }
        let gallery = openGallery(app)
        expectPrivateNewTabCard(app, gallery, "the empty space")
        emptySpace(gallery)
        expectBackInPrivate(app, gallery, "the empty space")
        // The Tabs side's own tab, by the space around its card or by the card: both leave private.
        let regularCard: (XCUIElement) -> Void = { gallery in
            let card = gallery.descendants(matching: .any).matching(identifier: "tabCard").firstMatch
            XCTAssertTrue(card.waitFor(timeout: 2))
            card.tap()
        }
        for (name, leave) in [("the Tabs side's empty space", emptySpace), ("the regular card", regularCard)] {
            if !app.staticTexts["start.privateTitle"].exists {
                // Back in private, by its card.
                let gallery = openGallery(app)
                app.buttons["galleryPrivate"].tap()
                XCTAssertTrue(waitForSelected(app.buttons["galleryPrivate"]))
                gallery.descendants(matching: .any).matching(identifier: "tabCard").firstMatch.tap()
                expectPrivateStart(app, "before \(name)")
            }
            let gallery = openGallery(app)
            expectPrivateNewTabCard(app, gallery, "before \(name)")
            lookAtRegular()
            leave(gallery)
            waitForPage(app, "Page A")
            XCTAssertEqual(app.buttons["addressPill"].label, "Address", "after \(name)")
        }
    }

    /// Every way into the switcher from an empty private tab, with a regular page open, opens the
    /// private list (the mode on screen) with that tab's card, never the regular one: the tabs
    /// button, the tabs menu's Show All Tabs, the swipe up on a bottom bar and ⌘⇧\. Its "+" adds a
    /// second private tab.
    func testEveryWayIntoTheSwitcherStaysPrivate() throws {
        let app = try launch()
        go(app, to: "/a")
        waitForPage(app, "Page A")
        tabsMenu(app, pick: L("New Private Tab"))
        close(app, .grabber)
        expectPrivateStart(app, "before the switcher")
        var ways: [(String, () -> Void)] = [
            ("the tabs button", { app.openSwitcher() }),
            ("Show All Tabs", { self.tabsMenu(app, pick: "Show All Tabs") }),
        ]
        // The swipe up from the bar, where the bar sits at the bottom (not a top bar).
        let pill = app.buttons["addressPill"]
        if pill.frame.midY > app.windows.firstMatch.frame.height / 2 {
            ways.append(("the swipe up", {
                let start = pill.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -360)),
                            withVelocity: 1200, thenHoldForDuration: 0)
            }))
        }
        for (name, open) in ways {
            open()
            let gallery = app.scrollViews["tabGallery"]
            XCTAssertTrue(gallery.waitFor(timeout: 3), "\(name): the switcher")
            expectPrivateNewTabCard(app, gallery, name)
            tapUnderTheCard(app, gallery)
            expectBackInPrivate(app, gallery, name)
        }
        let gallery = openGallery(app)
        expectPrivateNewTabCard(app, gallery, "before New Private Tab")
        app.buttons["galleryNewTab"].tap()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 3))
        close(app, .grabber)
        expectPrivateStart(app, "after New Private Tab")
        let again = openGallery(app)
        XCTAssertTrue(waitForTabCount(again, 2), "a second private tab beside the first")
    }

    /// ⌘⇧\ from the empty private tab: it opens the switcher on the private list, and leaves it for the
    /// private start again, also after a look at the Tabs side. It stands for Escape too (the same
    /// `tabsButtonTapped`; the simulator's typed Escape reaches no key command).
    func testShowAllTabsKeyStaysPrivate() throws {
        executionTimeAllowance = 240
        let app = try launch()
        // Not on the Duo's inner screen (`testShiftCommandNStaysPrivate`).
        try XCTSkipIf(isWide(app), "the simulator loses keys on the Duo's inner screen")
        go(app, to: "/a")
        waitForPage(app, "Page A")
        tabsMenu(app, pick: L("New Private Tab"))
        close(app, .grabber)
        expectPrivateStart(app, "before the switcher")
        let key = { try app.typeKeyReachingPlain("\\", modifierFlags: [.command, .shift]) }
        let opened = openGallery(app)
        expectPrivateNewTabCard(app, opened, "the button, then the key")
        try key()
        expectBackInPrivate(app, opened, "the button, then the key")

        let gallery = app.scrollViews["tabGallery"]
        let ways: [(String, () throws -> Void)] = [
            ("the key twice", key),
            ("the key, the Tabs side, the key", {
                app.buttons["galleryRegular"].tap()
                XCTAssertTrue(self.waitForSelected(app.buttons["galleryRegular"]))
                try key()
            }),
            ("the key, then the empty space", { self.tapUnderTheCard(app, gallery) }),
        ]
        for (name, leave) in ways {
            try key()
            XCTAssertTrue(gallery.waitFor(timeout: 3), "\(name): the switcher")
            expectPrivateNewTabCard(app, gallery, name)
            try leave()
            expectBackInPrivate(app, gallery, name)
        }
    }

    private func expectBackInPrivate(
        _ app: XCUIApplication, _ gallery: XCUIElement, _ why: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: gallery)
        XCTAssertEqual(fastWait(for: [gone], timeout: 3), .completed, "\(why): the switcher left", file: file, line: line)
        expectPrivateStart(app, "after \(why)", file: file, line: line)
    }

    /// The switcher shows the empty private tab as a card of the private list: Private selected,
    /// one card ("New Tab, Private"), the one on screen, no empty state, the regular count on the
    /// Tabs side, on Coal.
    private func expectPrivateNewTabCard(
        _ app: XCUIApplication, _ gallery: XCUIElement, _ why: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertTrue(waitForSelected(app.buttons["galleryPrivate"]), "\(why): the private list, the mode on screen",
                      file: file, line: line)
        XCTAssertFalse(app.buttons["galleryRegular"].isSelected, "\(why): not the regular list", file: file, line: line)
        XCTAssertTrue(waitForTabCount(gallery, 1), "\(why): the empty private tab's card", file: file, line: line)
        let card = gallery.descendants(matching: .any).matching(identifier: "tabCard").firstMatch
        XCTAssertTrue(card.waitFor(timeout: 2), "\(why): a card", file: file, line: line)
        XCTAssertEqual(card.label, "New Tab, Private", "\(why): a private New Tab card", file: file, line: line)
        XCTAssertTrue(card.isSelected, "\(why): the tab on screen", file: file, line: line)
        XCTAssertFalse(app.buttons["emptyNewTab"].exists, "\(why): a card, not an empty list", file: file, line: line)
        XCTAssertEqual(app.buttons["galleryRegular"].value as? String, "1 tab", "\(why): the regular page waits",
                       file: file, line: line)
        // Coal is black with no hue; the regular list's ground is a grey blue, paper is bright.
        let top = topColor(app)
        XCTAssertTrue(max(top.r, top.g, top.b) - min(top.r, top.g, top.b) < 0.02 && top.g < 0.15, "\(why): Coal, not the regular look (\(top))",
                      file: file, line: line)
    }

    /// Taps the switcher's empty space under its card, above its bar: leaving without a choice.
    private func tapUnderTheCard(_ app: XCUIApplication, _ gallery: XCUIElement) {
        let card = gallery.descendants(matching: .any).matching(identifier: "tabCard").firstMatch
        XCTAssertTrue(card.waitFor(timeout: 2))
        let controls = ["galleryNewTab", "galleryMenu", "galleryPrivate", "galleryRegular"].map { app.buttons[$0] }
        let barTop = controls.filter(\.exists).map(\.frame.minY).filter { $0 > card.frame.maxY }.min() ?? gallery.frame.maxY
        app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: card.frame.midX, dy: (card.frame.maxY + barTop) / 2)).tap()
    }

    /// Mean color (0 to 1) of a patch near the window's top leading corner, under
    /// the status bar: Coal there is the private look, paper the regular one (light appearance).
    private func topColor(_ app: XCUIApplication) -> (r: Double, g: Double, b: Double) {
        guard let image = app.windows.firstMatch.screenshot().image.cgImage else { return (1, 1, 1) }
        let patch = CGRect(x: image.width / 20, y: image.height * 9 / 100, width: image.width / 6, height: max(4, image.height / 40))
        guard let crop = image.cropping(to: patch),
              let context = CGContext(
                  data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ),
              let data = context.data
        else { return (1, 1, 1) }
        context.interpolationQuality = .medium
        context.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let pixel = data.assumingMemoryBound(to: UInt8.self)
        return (Double(pixel[0]) / 255, Double(pixel[1]) / 255, Double(pixel[2]) / 255)
    }

    // MARK: Captures

    /// Screenshots of each private state for design review, with `PLAIN_CAPTURE=1` only.
    func testCapturePrivateStates() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = try launch()
        go(app, to: "/long")
        waitForPage(app, "Long Read")
        pause(1.5)
        shot("p1-regular-page")

        tabsMenu(app, pick: L("New Private Tab"))
        pause(1)
        shot("p2-private-focus")
        go(app, to: "/long")
        waitForPage(app, "Long Read")
        pause(1.5)
        shot("p4-private-page")

        _ = openGallery(app)
        pause(1.2)
        shot("p5-private-switcher")
        app.buttons["galleryMenu"].tap()
        pause(0.8)
        shot("p6-private-switcher-menu")
        app.tapInWindow(CGVector(dx: 0.5, dy: 0.2))
        pause(0.6)
        app.buttons["galleryRegular"].tap()
        pause(1.2)
        shot("p7-regular-switcher")
        app.terminate()

        // The empty private tab's start screen (`-PlainPrivate`: an empty private tab at launch).
        let start = try launch(["-PlainInMemoryStore", "-PlainPrivate"])
        if start.textFields["searchField"].waitFor(timeout: 3), start.textFields["searchField"].hasKeyboardFocus {
            closeSearch(start)
        }
        XCTAssertTrue(start.staticTexts["start.privateTitle"].waitFor(timeout: 5))
        pause(1)
        shot("p3-private-start")
    }

    /// The switcher opened from an empty private tab with a regular page open: the private list
    /// with that tab's card, for design review, with `PLAIN_CAPTURE=1` only. Run once per appearance.
    func testCaptureEmptyPrivateList() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = try launch()
        go(app, to: "/a")
        waitForPage(app, "Page A")
        tabsMenu(app, pick: L("New Private Tab"))
        close(app, .grabber)
        expectPrivateStart(app, "before the switcher")
        pause(1)
        shotScreens("ep-1-private-start")
        app.openSwitcher()
        XCTAssertTrue(app.scrollViews["tabGallery"].waitFor(timeout: 3))
        pause(1.2)
        shotScreens("ep-2-private-new-tab-card")
        app.buttons["galleryRegular"].tap()
        pause(1)
        shotScreens("ep-3-tabs-side")
    }

    /// The private "no tabs" screen after the last private tab closed, and its switcher, for
    /// design review, with `PLAIN_CAPTURE=1` only. Every screen.
    func testCapturePrivateNoTabs() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = try launch()
        go(app, to: "/a")
        waitForPage(app, "Page A")
        tabsMenu(app, pick: L("New Private Tab"))
        go(app, to: "/b")
        waitForPage(app, "Page B")
        tabsMenu(app, pick: "Close Tab")
        expectPrivateStart(app, "no private tabs")
        pause(1)
        shotScreens("nt-2-private-no-tabs")
        if app.tabsButton.exists || app.hasPhoneBar(timeout: 0) {
            app.openSwitcher()
            XCTAssertTrue(app.scrollViews["tabGallery"].waitFor(timeout: 3))
            pause(1.2)
            shotScreens("nt-3-private-no-tabs-switcher")
        }
    }

    /// The owner's steps, frame by frame for review, with `PLAIN_CAPTURE=1` only: a regular page,
    /// New Private Tab, the sheet up, closed untouched, the screen it lands on; then the reverse.
    func testCaptureOwnerSteps() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = try launch()
        go(app, to: "/a")
        waitForPage(app, "Page A")
        pause(1)
        shotScreens("os-1-regular-page")
        tabsMenu(app, pick: L("New Private Tab"))
        pause(1)
        shotScreens("os-2-private-sheet")
        close(app, .grabber)
        pause(0.6)
        shotScreens("os-3-closed-untouched")
        go(app, to: "/b")
        waitForPage(app, "Page B")
        // The tabs menu's New Tab: at large text the outer screen's bar folds "+" into its "…".
        tabsMenu(app, pick: "New Tab")
        pause(1)
        shotScreens("os-4-regular-sheet-from-private")
        close(app, .grabber)
        pause(0.6)
        shotScreens("os-5-reverse-closed-untouched")
    }

    /// The start screen and the private one, for the sentence's ink on paper (design review), with
    /// `PLAIN_CAPTURE=1` only. Every screen: the Duo's inner one is not `XCUIScreen.main`.
    func testCaptureStartScreens() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = try launch()
        // The inner screen's search sheet closes with Cancel beside its field.
        let close = {
            if app.buttons[L("Cancel")].waitFor(timeout: 1) { app.buttons[L("Cancel")].tap() } else { self.closeSearch(app) }
        }
        close()
        pause(1)
        shotScreens("st-1-start")
        app.buttons["start.privateTab"].tap()
        close()
        XCTAssertTrue(app.staticTexts["start.privateTitle"].waitFor(timeout: 2))
        pause(1)
        shotScreens("st-2-private-start")
    }

    private func shotScreens(_ name: String) {
        for screen in XCUIScreen.screens {
            let image = screen.screenshot()
            let size = image.image.size
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = XCUIScreen.screens.count > 1 ? "\(name)-\(Int(size.width))x\(Int(size.height))" : name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    private func pause(_ seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }

    private func shot(_ name: String) {
        // A hold before each shot lets a screen the runner can't see (the Duo's inner screen) be
        // captured from outside (`simctl io screenshot`).
        if let hold = Double(ProcessInfo.processInfo.environment["PLAIN_CAPTURE_HOLD"] ?? "") { pause(hold) }
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
