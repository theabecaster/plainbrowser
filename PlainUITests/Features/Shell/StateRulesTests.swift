import XCTest

/// docs/state-rules.md end to end: the tabs slot's faces, the start screen with nothing open,
/// empty tabs that are tabs like any other, private closes that offer no regular Reopen, and closing the
/// last private tab back to the regular one. Pages come from the local TestServer.
@MainActor
final class StateRulesTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ arguments: [String] = []) throws -> XCUIApplication {
        continueAfterFailure = false
        server = try startTestServer()
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore"] + arguments
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
        return app
    }

    /// Edits the page's own address and goes, in the same tab: the page sheet's Edit puts the
    /// caret at the address's end, and the address is rewritten from there.
    private func edit(_ app: XCUIApplication, to path: String) {
        app.buttons["more"].tap()
        let address = app.buttons["pageSheet.address"]
        XCTAssertTrue(address.waitFor(timeout: 3))
        address.tap()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 2))
        field.waitForStableFrame()
        // Back to "http://" at the caret, then the new address: changes at the caret, an edit.
        let count = (field.value as? String ?? "").count
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: max(0, count - "http://".count)))
        field.typeText(server.address(path) + "\n")
    }

    /// Closes the search field by tapping the space above it.
    private func closeSearch(_ app: XCUIApplication) {
        // The sheet's grabber, or Cancel where the field is in the top bar (the inner screen).
        let grabber = app.buttons["search.close"]
        let cancel = app.buttons["search.cancel"]
        if grabber.exists, grabber.isHittable {
            grabber.tap()
        } else if cancel.exists, cancel.isHittable {
            cancel.tap()
        } else {
            app.tapOutsideOverlay()
        }
        XCTAssertTrue(app.buttons["addressPill"].waitFor(timeout: 2))
        app.buttons["addressPill"].waitForStableFrame()
    }

    /// Closes a New Tab's field; the empty tab stays (since 2026-11-30 it stays untouched too).
    private func keepNewTabAndCloseSearch(_ app: XCUIApplication) {
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 2))
        field.typeText("x")
        closeSearch(app)
    }

    /// The bar is at the top: the Duo's inner screen and iPad-size windows (docs/decisions.md,
    /// "Duo inner screen: Safari's top bar"). That bar has no swipe up, and the side pane can show
    /// beside the page (it is where Find on Page opens).
    private func barIsOnTop(_ app: XCUIApplication) -> Bool {
        let pill = app.buttons["addressPill"].firstMatch
        return pill.exists && pill.frame.midY < app.windows.firstMatch.frame.height / 2
    }

    /// Closes an open menu with a tap outside it, and checks that it went. The point is taken in
    /// the window: on the Duo's inner screen in landscape the app element's frame is the screen's
    /// upright one (669 x 951) while the window and everything in it is 951 x 669, so a point
    /// taken in the app lands somewhere else. With the bar at the top the menu hangs from it and
    /// the keyboard can be up (seen on the simulator), so the point is in the page, clear of both; with the bar at the
    /// bottom the menu rises from it, so the point is near the top.
    private func closeMenu(_ app: XCUIApplication, _ item: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let window = app.windows.firstMatch
        var point = barIsOnTop(app) ? CGVector(dx: 0.15, dy: 0.4) : CGVector(dx: 0.5, dy: 0.1)
        // The simulator's own keyboard can push the menu up to the top (docs/testing.md, "A keyboard
        // with no first responder"): the point near the top was then on New Tab, and the tap opened
        // one. So where the menu covers the point, the tap goes beside the menu.
        let row = item.frame, frame = window.frame
        let tap = CGPoint(x: frame.minX + frame.width * point.dx, y: frame.minY + frame.height * point.dy)
        if tap.y > row.minY - 40, tap.x > row.minX - 24, tap.x < row.maxX + 24 {
            let free = row.minX - 24 - frame.minX
            XCTAssertGreaterThan(free, 40, "there is room beside the menu to tap", file: file, line: line)
            point.dx = free / 2 / frame.width
        }
        window.coordinate(withNormalizedOffset: point).tap()
        XCTAssertTrue(item.waitForNonExistence(timeout: 3), "a tap outside closes the menu", file: file, line: line)
    }

    /// Swipes up on the bar's pill and checks that neither the switcher nor the search field
    /// came of it: the swipe with nothing to open (the start screen alone), and every swipe up on
    /// a top bar, where it hides the controls of a page (a short swipe to the screen's top edge must not pass for a tap).
    private func swipeUpOpensNothing(_ app: XCUIApplication, _ why: String, file: StaticString = #filePath, line: UInt = #line) {
        app.buttons["addressPill"].swipeUp(velocity: .fast)
        XCTAssertFalse(app.scrollViews["tabGallery"].waitFor(timeout: 1), "no switcher: \(why)", file: file, line: line)
        let field = app.textFields["searchField"]
        XCTAssertFalse(field.exists && field.hasKeyboardFocus, "the swipe up never opens search: \(why)", file: file, line: line)
    }

    /// Opens the switcher from a page the way this screen's bar does: the swipe up on the pill
    /// where the bar is at the bottom. Up from a top bar's address hides the controls instead
    /// (state rules, section 3): they come back by the bottom edge, and Tabs is the way in, with
    /// the same predicate (principle 3).
    private func openSwitcherFromTheBar(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        if barIsOnTop(app) {
            swipeUpOpensNothing(app, "a top bar", file: file, line: line)
            app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 1)).withOffset(CGVector(dx: 0, dy: -36)).tap()
            XCTAssertTrue(waitUntil(timeout: 3) { app.buttons["addressPill"].isHittable }, "the bar is back", file: file, line: line)
            app.openSwitcher()
        } else {
            app.buttons["addressPill"].swipeUp(velocity: .fast)
        }
    }

    /// Picks an item from the tabs slot's long-press menu.
    private func tabsMenu(_ app: XCUIApplication, pick item: String, file: StaticString = #filePath, line: UInt = #line) {
        app.openTabsMenu(file: file, line: line)
        let action = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", item)).firstMatch
        XCTAssertTrue(action.waitFor(timeout: 3), "\"\(item)\" is not in the tabs menu", file: file, line: line)
        action.tap()
    }

    private func waitForTabCount(_ gallery: XCUIElement, _ count: Int) -> Bool {
        let value = count == 1 ? "1 tab" : "\(count) tabs"
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: gallery)
        return fastWait(for: [expectation], timeout: 4) == .completed
    }

    // MARK: Tests

    /// A failed load names the address that was tried, and Find on Page takes the bar's place;
    /// where the side pane can show, it opens there beside the page and the bar stays.
    func testFailedPillAndFindReplacesTheBar() throws {
        let app = try launch()
        app.submit(server.address("/long"))
        app.waitForPage("Long Read")
        let pill = app.buttons["addressPill"]

        app.buttons["more"].tap()
        let find = app.buttons["Find on Page"]
        XCTAssertTrue(find.waitFor(timeout: 3))
        let onTop = barIsOnTop(app)
        find.tap()
        if onTop {
            // The top bar's screens (the Duo's inner screen, an iPad): Find on Page opens the side
            // pane's Find, a list of matches beside the page (state rules, section 4). There is no
            // find bar, so nothing replaces the page's bar: it stays, and the pane closes itself.
            let pane = app.otherElements["sidePane"]
            let field = app.descendants(matching: .any)["sidePane.findField"]
            XCTAssertTrue(field.waitFor(timeout: 3), "Find on Page opens the side pane's Find")
            field.tap()
            field.typeText("Paragraph")
            let count = app.staticTexts["sidePane.findCount"]
            let found = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "label CONTAINS 'match' AND NOT (label BEGINSWITH 'No')"), object: count
            )
            XCTAssertEqual(fastWait(for: [found], timeout: 5), .completed, "the pane lists the matches")
            XCTAssertTrue(pill.exists, "the pane's Find is beside the page: the bar stays")
            XCTAssertTrue(app.buttons["more"].firstMatch.isHittable, "the bar's buttons stay in reach")
            app.buttons["sidePane.close"].tap()
            let closed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !pane.exists }, object: nil)
            XCTAssertEqual(fastWait(for: [closed], timeout: 5), .completed, "the pane closes")
            XCTAssertTrue(pill.exists, "the bar is there when the pane closes")
        } else {
            let hidden = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: pill)
            XCTAssertEqual(fastWait(for: [hidden], timeout: 3), .completed, "the find bar replaces the page's bar")
            app.typeText("Paragraph\n")
            let close = app.buttons.matching(NSPredicate(format: "label IN {'Done', 'Close'}")).firstMatch
            XCTAssertTrue(close.waitFor(timeout: 3))
            close.tap()
            XCTAssertTrue(pill.waitFor(timeout: 3), "the bar comes back when the find bar closes")
        }

        pill.tap()
        app.textFields["searchField"].typeText("127.0.0.1:9/nothing-here\n")
        let tried = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS '127.0.0.1:9'"), object: pill)
        XCTAssertEqual(fastWait(for: [tried], timeout: 10), .completed, "the pill shows the address that was tried")
    }

    /// Nothing open: no switcher, no Back or Forward; More and the shortcuts reach the rest. The
    /// wide top bar keeps every button's place: Back and Forward dimmed, and Tabs, which opens the
    /// empty switcher. New Tab shows on the Duo's bars and the top bar, never on the phone bar
    /// (docs/state-rules.md, "Nothing open" and "New Tab"; owner, 2026-12-22).
    func testEmptyStartScreenHasNoSwitcher() throws {
        let app = try launch()
        closeSearch(app)
        XCTAssertTrue(app.otherElements["emptyTab"].exists || app.buttons["start.privateTab"].exists)
        let onTop = barIsOnTop(app)
        XCTAssertEqual(app.tabsButton.exists, onTop, "nothing to switch to: Tabs keeps its place in the wide top bar only")
        if onTop {
            for name in ["back", "forward"] {
                let button = app.buttons[name]
                XCTAssertTrue(button.exists, "the top bar always shows \(name)")
                XCTAssertFalse(button.isEnabled, "\(name) has nothing to do on the start screen")
            }
        } else {
            XCTAssertFalse(app.buttons["back"].exists)
            XCTAssertFalse(app.buttons["forward"].exists)
        }
        XCTAssertEqual(app.barHasNewTab, onTop || isDuoDevice, "New Tab stays on the bars that have it")
        XCTAssertTrue(app.buttons["more"].exists)
        if !app.toolbars.firstMatch.exists {
            // The glass bar: More is a round button beside the pill, not a full-width bar.
            let more = app.buttons["more"].frame
            let pill = app.buttons["addressPill"].frame
            XCTAssertEqual(more.midY, pill.midY, accuracy: 2, "More sits beside the pill on the start screen")
            XCTAssertGreaterThan(more.minX, pill.maxX)
        }
        XCTAssertTrue(app.buttons["start.privateTab"].exists, "a private tab is always one tap away")
        XCTAssertFalse(app.buttons["start.reopenClosedTab"].exists, "nothing was closed")

        // A swipe up on the bar bumps (a top bar's too: no controls to hide here); it never opens the
        // gallery or the search field.
        swipeUpOpensNothing(app, "nothing is open")

        if onTop {
            app.tabsButton.tap()
            XCTAssertTrue(app.staticTexts["Your open tabs show up here."].waitFor(timeout: 3), "Tabs opens the empty switcher")
            XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "tabCard").count, 0, "no card")
            XCTAssertTrue(app.buttons["emptyNewTab"].isHittable, "New Tab is there")
            XCTAssertTrue(app.buttons["galleryPrivate"].isHittable, "the Private side is there")
            attachEveryScreen("empty-switcher")
            app.buttons["galleryDone"].tap()
            XCTAssertTrue(app.scrollViews["tabGallery"].waitForNonExistence(timeout: 3), "Done goes back to the start screen")
            XCTAssertTrue(app.buttons["start.privateTab"].isHittable)
        }

        // More holds the app's places; the private tab is the start screen's shortcut above.
        app.buttons["more"].tap()
        XCTAssertTrue(app.buttons["menu.settings"].waitFor(timeout: 3))
        XCTAssertFalse(app.buttons["menu.newPrivateTab"].exists, "New Private Tab lives with the tabs")
    }

    /// Forward's place waits while a finger is on the phone bar (`ControlRules.forwardHeld`,
    /// `BarTouchTracker`): history that changes under a held swipe on the pill moves nothing until
    /// the lift, then Forward leaves or joins in one spring. A test cannot look at the bar while
    /// its finger is down, so the bar log (`-PlainBarLog`) says what happened.
    func testForwardWaitsForAFingerOnThePhoneBar() throws {
        let app = try launch(["-PlainBarLog"])
        app.submit(server.address("/history-later"))
        app.waitForPage("History Later")
        app.webViews.links["Go to B"].tap()
        app.waitForPage("Page B")
        let back = app.buttons["back"].firstMatch, forward = app.buttons["forward"].firstMatch
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == true"), object: back)
        XCTAssertEqual(fastWait(for: [enabled], timeout: 5), .completed)
        back.tap()
        app.waitForPage("History Later")
        XCTAssertTrue(forward.waitFor(timeout: 3), "Forward joins Back")
        try XCTSkipUnless(app.onPhoneBar, "the Duo's bars keep Forward in place")

        // The row on screen, left to right. VoiceOver's own order is not readable here: the test
        // tree lists the pill before Back, and VoiceOver sorts by place (to check on a device).
        // Tabs is the grabber on the pill's top edge, not in the row (2026-12-11).
        let row = ["back", "forward", "addressPill", "more"]
        let frames = row.map { app.buttons[$0].firstMatch.frame }
        for (left, right) in zip(frames, frames.dropFirst()) {
            XCTAssertLessThanOrEqual(left.maxX, right.minX + 1, "the row in order: \(row)")
            XCTAssertEqual(left.midY, right.midY, accuracy: 2, "one row")
        }
        let tree = app.buttons.matching(NSPredicate(format: "identifier IN %@", row)).allElementsBoundByIndex.map(\.identifier)
        XCTContext.runActivity(named: "test tree order: \(tree)") { _ in }

        let log = app.descendants(matching: .any).matching(identifier: "plainBarLog").firstMatch
        XCTAssertTrue(log.waitFor(timeout: 2), "the bar log is on")
        // Forward used up while the finger is down: it stays (dimmed) until the lift, then leaves.
        // A history change that beat the finger down (a slow simulator) proves nothing: set up
        // again and retry.
        var events: [String] = []
        for _ in 0..<3 {
            events = holdOnBar(app, log: log, after: "Push later")
            if events.first == "down" { break }
            XCTAssertTrue(forward.waitForNonExistence(timeout: 3))
            app.webViews.links["Go to B"].tap()
            app.waitForPage("Page B")
            back.tap()
            app.waitForPage("History Later")
            XCTAssertTrue(forward.waitFor(timeout: 3))
        }
        XCTAssertEqual(events, ["down", "held", "out"], "Forward waited for the lift, then left")
        XCTAssertTrue(forward.waitForNonExistence(timeout: 3))
        // Somewhere forward again while the finger is down: Forward joins only after the lift.
        for _ in 0..<3 {
            events = holdOnBar(app, log: log, after: "Back later")
            if events.first == "down" { break }
            XCTAssertTrue(forward.waitFor(timeout: 3))
            app.webViews.buttons["Push later"].tap()
            XCTAssertTrue(forward.waitForNonExistence(timeout: 8))
        }
        XCTAssertEqual(events, ["down", "held", "in"], "Forward waited for the lift, then joined")
        XCTAssertTrue(forward.waitFor(timeout: 3))
    }

    /// Taps the page's `button` (history changes 4 s later), then holds a short swipe on the pill
    /// (toward a previous tab there is none of: it springs back) for 8 s. The bar log's events
    /// since the tap: `down` first when the finger came before the change.
    private func holdOnBar(_ app: XCUIApplication, log: XCUIElement, after button: String) -> [String] {
        let (before, _) = barLog(log)
        app.webViews.buttons[button].tap()
        let start = app.buttons["addressPill"].coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 30, dy: 0)),
                    withVelocity: .slow, thenHoldForDuration: 8)
        // The bar's log takes in the end of the held drag.
        pause(1.5)
        let (after, recent) = barLog(log)
        return Array(recent.suffix(max(0, min(after - before, recent.count))))
    }

    /// Two tabs now: the slot is Tabs, or on the phone bar (no Tabs button) the address says so.
    private func assertTwoTabs(_ app: XCUIApplication, phoneBar: Bool, file: StaticString = #filePath, line: UInt = #line) {
        if phoneBar {
            XCTAssertEqual(app.barTabCount(), "2 tabs", "two tabs now", file: file, line: line)
        } else {
            XCTAssertEqual(app.tabsButton.label, "Tabs", "two tabs now", file: file, line: line)
        }
    }

    private func barLog(_ log: XCUIElement) -> (count: Int, recent: [String]) {
        let parts = (log.value as? String ?? "0").split(separator: " ", maxSplits: 1)
        let count = parts.first.flatMap { Int($0) } ?? 0
        let recent = parts.count > 1 ? parts[1].split(separator: ",").map(String.init) : []
        return (count, recent)
    }

    /// The phone bar (every iPhone but the Duo; owner, 2026-11-29): one row, Back, the pill, then
    /// Messages and More, with no "+" and no empty Forward slot; Tabs is the grabber inside the
    /// pill (owner, 2026-12-11; lead, variant B), with no element of its own: the address carries
    /// the tab count. Forward joins Back's capsule while there is somewhere forward, and only the
    /// pill's leading end moves for it: Back and More keep their frames. New Tab is the page
    /// sheet's first tab chip and the tabs menu's first item.
    func testPhoneBarIsOneRowAndForwardJoinsBack() throws {
        let app = try launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        let more = app.buttons["more"].firstMatch
        XCTAssertTrue(more.waitFor(timeout: 3))
        let window = app.windows.firstMatch.frame
        let back = app.buttons["back"].firstMatch
        let pill = app.buttons["addressPill"], forward = app.buttons["forward"].firstMatch
        XCTAssertTrue(back.waitFor(timeout: 3))
        // The Duo keeps its own bars: the top bar (the pill high on a wide window), or the
        // system's vertical bar (Back in a column beside the pill's row, far above it).
        let inColumn = (back.frame.maxX <= pill.frame.minX + 1 || back.frame.minX >= pill.frame.maxX - 1)
            && abs(back.frame.midY - pill.frame.midY) > 60
        try XCTSkipIf(window.width >= 640 || pill.frame.midY < window.height / 2 || inColumn,
                      "the Duo's vertical bar and top bar keep their own buttons")
        // Proves no + and no Forward appear: nothing to wait for.
        pause(0.8)
        XCTAssertFalse(app.buttons["newTab"].exists, "no + in the phone bar")
        XCTAssertFalse(forward.exists, "no Forward, and no slot for it, with nowhere forward")
        let rest = (back: back.frame, pill: pill.frame, more: more.frame)
        for frame in [rest.back, rest.more] {
            XCTAssertEqual(frame.midY, rest.pill.midY, accuracy: 2, "one row")
            XCTAssertGreaterThanOrEqual(frame.width, 44, "a 44 pt target")
            XCTAssertGreaterThanOrEqual(frame.height, 44, "a 44 pt target")
        }
        XCTAssertLessThan(rest.back.maxX, rest.pill.minX + 1, "Back, then the pill")
        XCTAssertLessThan(rest.pill.maxX, rest.more.minX + 1, "the pill, then More")
        XCTAssertFalse(app.tabsButton.exists, "no Tabs button: the grabber in the pill stands for it")
        XCTAssertTrue((pill.value as? String ?? "").hasSuffix("1 tab"), "the address carries the tab count")
        XCTAssertFalse(back.isEnabled, "Back stays, dimmed")

        // Somewhere forward: the link's page, then Back.
        app.webViews.links["Go to B"].tap()
        app.waitForPage("Page B")
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == true"), object: back)
        XCTAssertEqual(fastWait(for: [enabled], timeout: 5), .completed)
        back.tap()
        app.waitForPage("Page A")
        XCTAssertTrue(forward.waitFor(timeout: 3), "Forward joins Back")
        XCTAssertTrue(pill.waitForStableFrame(), "the bar settled")
        XCTAssertTrue(forward.waitForStableFrame(), "Forward settled")
        XCTAssertEqual(back.frame, rest.back, "Back never moves")
        XCTAssertEqual(more.frame, rest.more, "More never moves")
        XCTAssertEqual(forward.frame.minX, rest.back.maxX, accuracy: 1, "Forward sits beside Back")
        XCTAssertGreaterThanOrEqual(forward.frame.width, 44)
        XCTAssertEqual(pill.frame.minX, rest.pill.minX + forward.frame.width, accuracy: 1, "the pill gives Forward its slot")
        XCTAssertEqual(pill.frame.maxX, rest.pill.maxX, accuracy: 1, "the pill's trailing end stays")

        // Forward used up: it leaves, and the pill takes its room back.
        forward.tap()
        app.waitForPage("Page B")
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: forward)
        XCTAssertEqual(fastWait(for: [gone], timeout: 3), .completed, "Forward leaves with nowhere forward")
        XCTAssertTrue(pill.waitForStableFrame(), "the pill settled")
        XCTAssertEqual(pill.frame, rest.pill, "the pill is back where it rested")
        XCTAssertEqual(back.frame, rest.back)

        // New Tab's places without the "+": the page sheet's chip, first in the tabs' own row
        // (New Tab, then Show All Tabs, where the grabber stands for Tabs), above the places.
        more.tap()
        let chip = app.buttons["more.newTab"]
        XCTAssertTrue(chip.waitFor(timeout: 3), "the page sheet has New Tab")
        XCTAssertEqual(chip.label, "New Tab")
        let allTabs = app.buttons["more.allTabs"]
        XCTAssertTrue(allTabs.exists, "the page sheet has Show All Tabs")
        XCTAssertLessThan(chip.frame.minX, allTabs.frame.minX, "New Tab comes first")
        XCTAssertEqual(chip.frame.midY, allTabs.frame.midY, accuracy: 2, "one row")
        XCTAssertLessThan(chip.frame.maxY, app.buttons["menu.history"].frame.minY, "the tabs' row above the places")
        chip.tap()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 3), "the chip opens a new tab with its field")
        app.submit(server.address("/c"))
        app.waitForPage("Page C")
        // And the tabs menu's first item: More's hold, where the grabber in the pill stands for Tabs.
        more.press(forDuration: 1)
        XCTAssertTrue(app.buttons["menu.newTab"].waitFor(timeout: 3), "the tabs menu has New Tab")
        XCTAssertLessThan(app.buttons["menu.newTab"].frame.minY, app.buttons["menu.newPrivateTab"].frame.minY, "first in the menu")
    }

    /// VoiceOver reads the bar's row in its order, not by place (the pill sits a point higher than
    /// the buttons): Back, Forward, the address, Tabs, More, and New Tab before More where the bar
    /// has one (the top bar). The accessibility tree is what VoiceOver walks.
    func testVoiceOverReadsTheBarRowInOrder() throws {
        let app = try launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        app.webViews.links["Go to B"].tap()
        app.waitForPage("Page B")
        let back = app.buttons["back"].firstMatch
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == true"), object: back)
        XCTAssertEqual(fastWait(for: [enabled], timeout: 5), .completed)
        back.tap()
        app.waitForPage("Page A")
        XCTAssertTrue(app.buttons["forward"].firstMatch.waitFor(timeout: 3), "Forward shows")
        app.buttons["forward"].firstMatch.waitForStableFrame()
        let row = app.otherElements["chromeRow"]
        XCTAssertTrue(row.waitFor(timeout: 3), app.debugDescription)
        let pillIDs = ["addressPill", "addressPillGroup"]
        let order = row.children(matching: .any).allElementsBoundByIndex.map(\.identifier)
            .compactMap { pillIDs.contains($0) ? "address" : ["back", "forward", "tabs", "newTab", "more"].contains($0) ? $0 : nil }
        // The Duo's outer screen: the system's vertical bar holds the buttons, the row the pill.
        try XCTSkipIf(order == ["address"], "the system's vertical bar orders its own buttons")
        let newTab = order.contains("newTab") ? ["newTab"] : []
        // The phone bar has no Tabs element: the grabber in the pill draws only (the address
        // carries the tab count).
        let tabs = order.contains("tabs") ? ["tabs"] : []
        XCTAssertEqual(order, ["back", "forward", "address"] + tabs + newTab + ["more"], "VoiceOver's order: \(order)")
    }

    /// One page tab: the slot is Tabs, and a tap opens the switcher the swipe up opens, with the
    /// page's card alone (no New Tab card); the bar's + adds the second tab.
    func testOneTabTabsButtonOpensTheSwitcher() throws {
        let app = try launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        // The phone bar has no Tabs button (the grabber in the pill stands for it): its way in is
        // the page sheet's Show All Tabs (`openSwitcher`).
        let phoneBar = app.hasPhoneBar()
        if !phoneBar {
            XCTAssertTrue(app.tabsButton.waitFor(timeout: 2))
            XCTAssertEqual(app.tabsButton.label, "Tabs")
        }
        // Forward stays out of the phone bar until there is somewhere forward; the Duo's vertical
        // bar and the wide top bar show it dimmed.
        let forward = app.buttons["forward"]
        XCTAssertFalse(forward.exists && forward.isEnabled, "Forward does nothing yet")
        if barIsOnTop(app) {
            XCTAssertTrue(forward.exists, "the top bar always shows Forward")
            XCTAssertGreaterThan(forward.frame.minX, app.buttons["back"].frame.maxX - 1, "beside Back, in its own slot")
            XCTAssertGreaterThanOrEqual(forward.frame.width, 44, "a full hit target")
        }
        XCTAssertTrue(app.buttons["back"].exists, "Back stays, dimmed")

        app.openSwitcher()
        let gallery = app.scrollViews["tabGallery"]
        XCTAssertTrue(gallery.waitFor(timeout: 3), "the tap reaches the switcher with one tab")
        XCTAssertTrue(waitForTabCount(gallery, 1))
        XCTAssertFalse(app.descendants(matching: .any)["galleryNewTabCard"].exists, "no New Tab card (owner, 2026-11-27)")
        let newTab = app.buttons["galleryNewTab"]
        XCTAssertTrue(newTab.waitFor(timeout: 2), "New Tab is the + under the cards")
        newTab.tap()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 2) && field.hasKeyboardFocus, "the + opens a new tab's search field")
        app.submit(server.address("/b"))
        app.waitForPage("Page B")
        assertTwoTabs(app, phoneBar: phoneBar)
        app.openSwitcher()
        XCTAssertTrue(gallery.waitFor(timeout: 3))
        XCTAssertTrue(waitForTabCount(gallery, 2))
    }

    /// One page tab: the swipe up opens the switcher with its card alone (under a top bar, which
    /// has no swipe up, Tabs does), and the bar's + opens a second tab's search field. There is no
    /// New Tab card (owner, 2026-11-27).
    func testOneTabSwipeUpShowsItsCardAlone() throws {
        let app = try launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        openSwitcherFromTheBar(app)
        let gallery = app.scrollViews["tabGallery"]
        XCTAssertTrue(gallery.waitFor(timeout: 3), "the bar reaches the switcher with one tab")
        XCTAssertTrue(waitForTabCount(gallery, 1))
        let newTabCard = app.descendants(matching: .any)["galleryNewTabCard"]
        XCTAssertFalse(newTabCard.exists, "no New Tab card beside the lone card")
        XCTAssertTrue(app.buttons["galleryNewTab"].exists, "the bar keeps its +")
        XCTAssertTrue(app.buttons["galleryDone"].exists)

        // Done goes back to the page; Show All Tabs opens the same switcher.
        app.buttons["galleryDone"].tap()
        app.waitForPage("Page A")
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 3))
        tabsMenu(app, pick: "Show All Tabs")
        XCTAssertTrue(gallery.waitFor(timeout: 3))
        XCTAssertTrue(waitForTabCount(gallery, 1))

        app.buttons["galleryNewTab"].tap()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 2) && field.hasKeyboardFocus, "the + opens a new tab's search field")
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 3))
        app.submit(server.address("/b"))
        app.waitForPage("Page B")
        assertTwoTabs(app, phoneBar: app.hasPhoneBar())
    }

    /// One page tab: swiping its card up closes it and lands on the start screen with no tabs, at
    /// rest (owner, 2026-12-07; until then the search field), never an empty switcher. With no
    /// tab left, the swipe up bumps.
    func testOneTabCardSwipedAwayGoesToSearch() throws {
        let app = try launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        openSwitcherFromTheBar(app)
        let gallery = app.scrollViews["tabGallery"]
        XCTAssertTrue(gallery.waitFor(timeout: 3))
        let card = gallery.descendants(matching: .any).matching(identifier: "tabCard").firstMatch
        XCTAssertTrue(card.waitFor(timeout: 2))
        card.swipeUp(velocity: .fast)
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.otherElements["emptyTab"].waitFor(timeout: 3), "the start screen with no tabs")
        let field = app.textFields["searchField"]
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertFalse(field.exists && field.hasKeyboardFocus, "at rest, keyboard down")

        // No tab left: nothing to show, the swipe up bumps.
        XCTAssertFalse(app.tabsButton.exists)
        swipeUpOpensNothing(app, "no tab")
    }

    /// An empty tab is a tab (owner, 2026-11-29; it was dropped when left until then): New Tab on it
    /// adds another, each is a "New Tab" card, leaving one keeps it, and closing one offers no
    /// Reopen (it has nothing to bring back).
    func testEmptyTabsAreTabs() throws {
        let app = try launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        tabsMenu(app, pick: "New Tab")
        keepNewTabAndCloseSearch(app)
        // The tabs menu on an empty tab has New Tab: another tab, not this one again.
        app.openTabsMenu()
        XCTAssertTrue(app.buttons["menu.newTab"].waitFor(timeout: 3))
        XCTAssertTrue(app.buttons["menu.newPrivateTab"].exists)
        XCTAssertTrue(app.buttons["menu.closeTab"].exists, "an empty tab closes like any tab")
        closeMenu(app, app.buttons["menu.newTab"])
        // The menu fades out before Tabs takes the tap.
        pause(0.5)
        // The switcher: Page A and the New Tab card.
        app.openSwitcher()
        let gallery = app.scrollViews["tabGallery"]
        XCTAssertTrue(gallery.waitFor(timeout: 3))
        XCTAssertTrue(waitForTabCount(gallery, 2), "the empty tab is a card; found \(String(describing: gallery.value))")
        let cards = gallery.descendants(matching: .any).matching(identifier: "tabCard")
        XCTAssertTrue(cards.matching(NSPredicate(format: "label == 'New Tab'")).firstMatch.exists, "a New Tab card")
        // The gallery's + adds a tab beside the empty one.
        app.buttons["galleryNewTab"].tap()
        closeSearch(app)
        app.openSwitcher()
        XCTAssertTrue(gallery.waitFor(timeout: 3))
        XCTAssertTrue(waitForTabCount(gallery, 3))
        // Back to the New Tab on screen (⌘⇧\ again), then Page A with ⌘1, the list's first tab
        // (in the cascade the New Tab cards lie over its card): the empty tabs stay where they are.
        try app.typeKeyReachingPlain("\\", modifierFlags: [.command, .shift])
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 3))
        try app.typeKeyReachingPlain("1", modifierFlags: .command)
        app.waitForPage("Page A")
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 3))
        app.openSwitcher()
        XCTAssertTrue(gallery.waitFor(timeout: 3))
        XCTAssertTrue(waitForTabCount(gallery, 3), "both empty tabs stay")
        // Closing an empty card: one tab fewer, and no Reopen (nothing to bring back).
        let empty = cards.matching(NSPredicate(format: "label == 'New Tab'")).firstMatch
        empty.swipeUp(velocity: .fast)
        XCTAssertTrue(waitForTabCount(gallery, 2))
        XCTAssertFalse(app.buttons["reopenTab"].waitFor(timeout: 1), "an empty tab has nothing to reopen")
    }

    /// An empty regular tab comes back after a relaunch like any tab (owner, 2026-11-29); the
    /// switcher lists it as a New Tab card.
    func testAnEmptyTabSurvivesRelaunch() throws {
        continueAfterFailure = false
        server = try startTestServer()
        var app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainTestStore", "-PlainResetStore"]
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        tabsMenu(app, pick: "New Tab")
        keepNewTabAndCloseSearch(app)
        XCTAssertTrue(app.otherElements["emptyTab"].waitFor(timeout: 3))
        XCUIApplication.leaveForAnotherApp()
        // The session write lands off the main thread.
        pause(2)
        app.terminate()

        app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainTestStore"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        // Back on the tab the user left: the empty one, its start screen.
        XCTAssertTrue(app.otherElements["emptyTab"].waitFor(timeout: 5), "the empty tab came back on screen")
        let field = app.textFields["searchField"]
        if field.exists, field.hasKeyboardFocus { closeSearch(app) }
        app.openSwitcher()
        let gallery = app.scrollViews["tabGallery"]
        XCTAssertTrue(gallery.waitFor(timeout: 3))
        XCTAssertTrue(waitForTabCount(gallery, 2), "Page A and the empty tab; found \(String(describing: gallery.value))")
        let cards = gallery.descendants(matching: .any).matching(identifier: "tabCard")
        XCTAssertTrue(cards.matching(NSPredicate(format: "label == 'New Tab'")).firstMatch.exists)
    }

    /// Closing a private tab never offers a regular Reopen, and closing the last private tab stays
    /// private: a fresh private start screen with no tabs, at rest, never the regular tab (owner D3 = A,
    /// 2026-11-30; until then it went back to the regular tab that was open).
    func testLastPrivateCloseStaysPrivateWithNoReopen() throws {
        let app = try launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        // A regular close first, so a wrong Reopen would have something to bring back.
        tabsMenu(app, pick: "New Tab")
        app.submit(server.address("/c"))
        app.waitForPage("Page C")
        tabsMenu(app, pick: "Close Tab")
        app.waitForPage("Page A")
        XCTAssertTrue(app.buttons["toastButton"].waitFor(timeout: 3.5), "a regular close offers Reopen")

        tabsMenu(app, pick: "New Private Tab")
        app.submit(server.address("/b"))
        app.waitForPage("Page B")
        XCTAssertEqual(app.buttons["addressPill"].label, "Private Address")
        tabsMenu(app, pick: "Close Tab")
        let field = app.textFields["searchField"]
        XCTAssertTrue(app.staticTexts["start.privateTitle"].waitFor(timeout: 3), "the private start screen, no tabs")
        XCTAssertFalse(field.exists && field.hasKeyboardFocus, "at rest, keyboard down")
        XCTAssertFalse(app.buttons["toastButton"].exists, "a private close offers no Reopen")
        XCTAssertEqual(app.buttons["addressPill"].label, "Private Address", "still private")
        XCTAssertTrue(app.otherElements["emptyTab"].exists || app.staticTexts["start.privateTitle"].exists, "its start screen")
        XCTAssertFalse(app.webViews.staticTexts["Page A"].exists, "not back on the regular page")
        XCTAssertFalse(app.webViews.staticTexts["Page B"].exists)
    }

    /// In the gallery, a private card's close shows no Reopen toast.
    func testPrivateCardCloseOffersNoReopen() throws {
        let app = try launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        tabsMenu(app, pick: "New Private Tab")
        app.submit(server.address("/b"))
        app.waitForPage("Page B")
        tabsMenu(app, pick: "New Private Tab")
        app.submit(server.address("/c"))
        app.waitForPage("Page C")
        app.openSwitcher()
        let gallery = app.scrollViews["tabGallery"]
        XCTAssertTrue(gallery.waitFor(timeout: 3))
        XCTAssertTrue(waitForTabCount(gallery, 2), "the private list: \(String(describing: gallery.value))")
        let card = gallery.descendants(matching: .any).matching(identifier: "tabCard").firstMatch
        card.swipeUp(velocity: .fast)
        XCTAssertTrue(waitForTabCount(gallery, 1))
        XCTAssertFalse(app.buttons["reopenTab"].waitFor(timeout: 1), "private tabs never come back")
    }

    /// With only private tabs open and an empty regular tab, the switcher stays regular: it opens
    /// on the regular list, never the private one (opening it never changes the mode, owner
    /// 2026-11-29), where the empty tab is its New Tab card; the private tabs are one tap away on
    /// its Private side.
    func testPrivateTabsReachableFromTheStartScreen() throws {
        let app = try launch()
        closeSearch(app)
        app.buttons["start.privateTab"].tap()
        app.submit(server.address("/b"))
        app.waitForPage("Page B")
        tabsMenu(app, pick: "New Tab")
        keepNewTabAndCloseSearch(app)
        app.openSwitcher()
        let gallery = app.scrollViews["tabGallery"]
        XCTAssertTrue(gallery.waitFor(timeout: 3))
        XCTAssertTrue(waitForTabCount(gallery, 1), "opens on the regular list: the empty tab's card")
        XCTAssertTrue(app.buttons["galleryRegular"].isSelected, "the Tabs side is the one shown")
        XCTAssertFalse(app.buttons["galleryPrivate"].isSelected)
        let card = gallery.descendants(matching: .any).matching(identifier: "tabCard").firstMatch
        XCTAssertEqual(card.label, "New Tab", "the empty regular tab is a card, not an empty list")
        XCTAssertFalse(app.buttons["emptyNewTab"].exists)
        XCTAssertEqual(app.buttons["galleryPrivate"].value as? String, "1 tab", "the private page waits")
        // One tap away.
        app.buttons["galleryPrivate"].tap()
        XCTAssertTrue(waitForTabCount(gallery, 1), "the private list has the tab")
        XCTAssertTrue(app.buttons["galleryPrivate"].isSelected)
    }

    /// While a page loads, the page menu offers Stop in Reload's place; stopped before it
    /// committed, the tab stays on the page it showed.
    func testStopReplacesReloadWhileLoading() throws {
        let app = try launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        app.buttons["more"].tap()
        XCTAssertTrue(app.buttons["menu.reload"].waitFor(timeout: 3))
        XCTAssertFalse(app.buttons["menu.stop"].exists)
        app.buttons["menu.reload"].tap()
        // The reload runs before the address is edited; it changes nothing on screen.
        pause(1)

        // In the same tab: edit the page's address.
        // `/held` answers only when released, so the page is still loading when the menu opens,
        // however long the steps before it take (a slow host's idle waits outlasted `/slow`'s 8 s).
        addTeardownBlock { [server] in server?.releaseHeld() }
        edit(app, to: "/held")
        // The held load starts before More opens, so the menu shows Stop.
        pause(1)
        app.buttons["more"].tap()
        let stop = app.buttons["menu.stop"]
        XCTAssertTrue(stop.waitFor(timeout: 3), "Stop shows while the page loads")
        XCTAssertFalse(app.buttons["menu.reload"].exists, "Reload and Stop share one place")
        stop.tap()
        // Stopped before it committed: the tab stays on Page A.
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 3))
    }

    /// The open search sheet is never empty and never draws over the start screen's mark: on a
    /// first run its one sentence shows and the mark steps back; rows do the same.
    func testStartScreenYieldsToSuggestions() throws {
        let app = try launch()
        let field = app.textFields["searchField"]
        let mark = app.images["startMark"]
        XCTAssertTrue(app.buttons["focus.hint"].waitFor(timeout: 2) || app.staticTexts["focus.hint"].exists, "first run: the sheet says what will show")
        XCTAssertTrue(mark.waitForNonExistence(timeout: 2), "the mark steps back for the sheet")
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        tabsMenu(app, pick: "New Tab")
        XCTAssertTrue(field.waitFor(timeout: 2))
        // Page A is a recent page now: the field shows it, and the mark steps back for it.
        let recent = app.buttons["Plain Test A"]
        XCTAssertTrue(recent.waitFor(timeout: 3), "the recent page above the empty field")
        XCTAssertTrue(mark.waitForNonExistence(timeout: 2), "the mark recedes for the field's own rows")

        field.typeText("Plain Test")
        XCTAssertTrue(recent.waitFor(timeout: 5), "history suggestion for page A, the same row")
        XCTAssertTrue(recent.isHittable, "rows sit above everything")

        // Cleared, the field's own rows come back, still without the mark under them.
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "Plain Test".count))
        XCTAssertTrue(recent.waitFor(timeout: 2))
        XCTAssertFalse(mark.exists)
    }
}
