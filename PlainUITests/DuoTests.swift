import UIKit
import XCTest

/// The Duo's inner-screen layouts: split tabs (open from the page menu, focus by touch, close a
/// pane) and Tab Layout (Above by default under the inner screen's top bar, Left, Right; the
/// setting survives a relaunch).
///
/// They need the iPhone Duo simulator unfolded: the fold is set only in Device Hub
/// (`scripts/duo-fold.sh <sim> Open`). Elsewhere, an iPhone or the Duo's outer screen, they skip.
@MainActor
final class DuoTests: XCTestCase {
    private var server: TestServer!

    /// `-PlainTabLayout` closes the search field a first launch opens (it is for captures of a
    /// layout), so a launch with it waits for the pill instead.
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
        if arguments.contains("-PlainTabLayout") {
            XCTAssertTrue(app.buttons["addressPill"].waitForExistence(timeout: 5))
            // The layout is set a moment after launch, and closes the field then.
            let field = app.textFields["searchField"]
            let closed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !field.exists }, object: nil)
            _ = XCTWaiter().wait(for: [closed], timeout: 6)
        } else {
            XCTAssertTrue(app.textFields["searchField"].waitForExistence(timeout: 5))
        }
        return app
    }

    /// Skips unless the window is the Duo's inner screen in landscape (wide enough for a split).
    private func requireInnerLandscape(_ app: XCUIApplication) throws {
        let width = app.windows.firstMatch.frame.width
        try XCTSkipUnless(width >= 900, "needs the Duo's inner screen in landscape (window is \(Int(width)) pt wide)")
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

    /// The page menu from a long press on the pill (it acts on the focused pane), then `item`.
    private func pageMenu(_ app: XCUIApplication, pick item: String, file: StaticString = #filePath, line: UInt = #line) {
        let pill = app.buttons["addressPill"]
        XCTAssertTrue(pill.waitForExistence(timeout: 2), file: file, line: line)
        pill.press(forDuration: 1.0)
        let action = app.buttons[item]
        XCTAssertTrue(action.waitForExistence(timeout: 3), "\"\(item)\" is not in the page menu", file: file, line: line)
        action.tap()
    }

    private func tabsMenu(_ app: XCUIApplication, pick item: String) {
        let tabs = app.buttons["tabs"]
        XCTAssertTrue(tabs.waitForExistence(timeout: 2))
        tabs.press(forDuration: 1.0)
        let action = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", item)).firstMatch
        XCTAssertTrue(action.waitForExistence(timeout: 3), "\"\(item)\" is not in the tabs menu")
        action.tap()
    }

    private func waitForPill(_ app: XCUIApplication, showing path: String, file: StaticString = #filePath, line: UInt = #line) {
        let pill = app.buttons["addressPill"]
        let shows = NSPredicate { _, _ in (pill.value as? String)?.hasSuffix(path) == true }
        let expectation = XCTNSPredicateExpectation(predicate: shows, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [expectation], timeout: 5), .completed,
                       "the pill shows \(String(describing: pill.value)), not \(path)", file: file, line: line)
    }

    /// Pages A and B both on screen, side by side, A first.
    private func waitForSplit(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let a = app.webViews.staticTexts["Page A"]
        let b = app.webViews.staticTexts["Page B"]
        let split = NSPredicate { _, _ in a.exists && b.exists && a.frame.maxX <= b.frame.minX }
        let expectation = XCTNSPredicateExpectation(predicate: split, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [expectation], timeout: 10), .completed,
                       "pages A and B are not side by side", file: file, line: line)
    }

    func testSplitOpensFromThePageMenuFocusesByTouchAndCloses() throws {
        let app = try launch()
        try requireInnerLandscape(app)
        go(app, to: "/a", heading: "Page A")
        tabsMenu(app, pick: "New Tab")
        go(app, to: "/b", heading: "Page B")

        // B moves to the other pane, A (its neighbour) fills the first; the new pane is focused.
        pageMenu(app, pick: "menu.otherPane")
        waitForSplit(app)
        waitForPill(app, showing: "/b")
        let pill = app.buttons["addressPill"]
        let headingA = app.webViews.staticTexts["Page A"]
        let headingB = app.webViews.staticTexts["Page B"]
        // One top bar spans both panes (docs/decisions.md, "Duo inner screen: Safari's top bar"):
        // the address is the focused pane's, and the bar stays where it is when focus moves.
        XCTAssertLessThan(pill.frame.minX, headingB.frame.minX, "the bar spans the panes, not only the focused one")
        // The focus cue as drawn (the other pane dims a little), kept for review.
        Thread.sleep(forTimeInterval: 0.4)
        attachEveryScreen("split-focus-second")

        // A touch on the first pane focuses it: the address shows its page; the bar still spans
        // both panes (its back and forward buttons may change its width, not its place).
        headingA.tap()
        waitForPill(app, showing: "/a")
        XCTAssertLessThan(pill.frame.minX, headingB.frame.minX, "the bar still spans both panes")
        XCTAssertGreaterThan(pill.frame.maxX, headingA.frame.maxX, "the bar still spans both panes")
        // The dim moved to the other pane; a touch on the dim pane reached its page (it focused).
        Thread.sleep(forTimeInterval: 0.4)
        attachEveryScreen("split-focus-first")

        // Close Pane closes the focused one; its tab stays open, the other page fills the window.
        pageMenu(app, pick: "menu.closePane")
        XCTAssertTrue(headingA.waitForNonExistence(timeout: 5), "the closed pane's page left the screen")
        waitForPill(app, showing: "/b")
        let filled = NSPredicate { _, _ in headingB.frame.minX < 100 }
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: filled, object: nil)], timeout: 3), .completed,
                       "the remaining page fills the window")
        // The tab is still open: the tabs menu goes back to it.
        tabsMenu(app, pick: "Previous Tab")
        XCTAssertTrue(headingA.waitForExistence(timeout: 5))
    }

    /// What the app's pane probe says (`-PlainPaneProbe`): one entry per shown pane, the focused
    /// one's name ending in "*", each a list of `key=value`.
    private func paneProbe(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) -> [String: [String: String]] {
        let probe = app.descendants(matching: .any)["duo.paneProbe"]
        XCTAssertTrue(probe.waitForExistence(timeout: 3), "the pane probe is not on screen", file: file, line: line)
        var panes: [String: [String: String]] = [:]
        for entry in ((probe.value as? String) ?? "").split(separator: ";") {
            let parts = entry.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            var values: [String: String] = [:]
            for pair in parts[1].split(separator: ",") {
                let keyValue = pair.split(separator: "=", maxSplits: 1).map(String.init)
                if keyValue.count == 2 { values[keyValue[0]] = keyValue[1] }
            }
            panes[parts[0]] = values
        }
        return panes
    }

    /// A split's two pages under the one top bar: both hide the scroll edge effects (the bar's
    /// glass is the only band), and the other pane has the focused pane's insets, so a focus
    /// switch relayouts neither. The unit tests cover the inset values; this reads them off the
    /// web views on screen.
    func testSplitPanesShareInsetsAndHideEdgeEffects() throws {
        let app = try launch(["-PlainInMemoryStore", "-PlainPaneProbe"])
        try requireInnerLandscape(app)
        go(app, to: "/a", heading: "Page A")
        tabsMenu(app, pick: "New Tab")
        go(app, to: "/b", heading: "Page B")
        pageMenu(app, pick: "menu.otherPane")
        waitForSplit(app)
        waitForPill(app, showing: "/b")

        func check(focused: String, other: String, file: StaticString = #filePath, line: UInt = #line) {
            var panes: [String: [String: String]] = [:]
            wait("both panes report with \(focused) focused", file: file, line: line) {
                panes = self.paneProbe(app)
                return panes[focused]?["top"] != nil && panes[other]?["top"] != nil
            }
            guard let first = panes[focused], let second = panes[other] else { return }
            for (name, pane) in [(focused, first), (other, second)] {
                XCTAssertEqual(pane["topEdge"], "hidden", "pane \(name): no scroll edge effect under the top bar", file: file, line: line)
                XCTAssertEqual(pane["bottomEdge"], "hidden", "pane \(name): no scroll edge effect at the bottom", file: file, line: line)
                XCTAssertGreaterThan(Int(pane["top"] ?? "") ?? 0, 0, "pane \(name): the top bar obscures the page's top", file: file, line: line)
                XCTAssertGreaterThan(Int(pane["start"] ?? "") ?? 0, 0, "pane \(name): the page starts under the bar", file: file, line: line)
            }
            for key in ["top", "bottom", "left", "right", "start"] {
                XCTAssertEqual(first[key], second[key], "the other pane's \(key) inset is the focused pane's", file: file, line: line)
            }
        }
        check(focused: "1*", other: "0")
        attachEveryScreen("duo-split")
        // Focus moves to the first pane: the same insets on both, still.
        app.webViews.staticTexts["Page A"].tap()
        waitForPill(app, showing: "/a")
        check(focused: "0*", other: "1")
    }

    /// A phone on its side: the page runs to the screen's edges (no paper bars beside the camera's
    /// safe area), and WebKit keeps the page's content inside the safe area. Not on a wide screen
    /// (the top bar's layout has no side safe area) nor beside the system's vertical bar.
    func testPhoneLandscapePageRunsEdgeToEdge() throws {
        continueAfterFailure = false
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "phones only")
        XCUIDevice.shared.orientation = .landscapeLeft
        addTeardownBlock { XCUIDevice.shared.orientation = .portrait }
        let app = try launch(["-PlainInMemoryStore", "-PlainPaneProbe"])
        let window = app.windows.firstMatch.frame
        try XCTSkipUnless(window.width > window.height && window.height < 500, "needs a phone on its side (\(window.size))")
        go(app, to: "/a", heading: "Page A")
        // The single bottom row has Back beside the pill; the system's vertical bar (the Duo's
        // outer screen) holds it at the side, and the page stops at that bar's column.
        let back = app.buttons["back"].firstMatch
        try XCTSkipUnless(back.exists && abs(back.frame.midY - app.buttons["addressPill"].frame.midY) < 30,
                          "the system's vertical bar has the side here")
        var pane: [String: String] = [:]
        wait("the page reports") {
            pane = self.paneProbe(app)["0*"] ?? [:]
            return pane["width"] != nil
        }
        XCTAssertEqual(Int(pane["x"] ?? ""), 0, "the page starts at the screen's leading edge")
        XCTAssertEqual(CGFloat(Int(pane["width"] ?? "") ?? 0), window.width, accuracy: 1, "the page runs to the trailing edge")
        let heading = app.webViews.staticTexts["Page A"].frame
        XCTAssertGreaterThan(heading.minX, 40, "the page's content keeps inside the safe area")
        XCTAssertGreaterThan(Int(pane["left"] ?? "") ?? 0, 0, "the safe area's leading side is an obscured inset")
        XCTAssertEqual(pane["left"], pane["right"], "both sides (the camera's safe area is mirrored)")
        XCTAssertEqual(CGFloat(Int(pane["contentWidth"] ?? "") ?? 0), window.width - 2 * CGFloat(Int(pane["left"] ?? "") ?? 0), accuracy: 2,
                       "the page is laid out between the sides, not across them")
        attachEveryScreen("phone-landscape-page")
    }

    func testOpenInOtherPaneFromTheLinkMenu() throws {
        let app = try launch()
        try requireInnerLandscape(app)
        go(app, to: "/a", heading: "Page A")
        app.webViews.links["Go to B"].press(forDuration: 1.2)
        let open = app.buttons["Open in Other Pane"]
        XCTAssertTrue(open.waitForExistence(timeout: 3), "the link menu offers the other pane")
        open.tap()
        waitForSplit(app)
        waitForPill(app, showing: "/b")
    }

    /// Settings > Tab Layout > `choice`, then Done.
    private func chooseTabLayout(_ app: XCUIApplication, _ choice: String, file: StaticString = #filePath, line: UInt = #line) {
        // Beside the sidebar the bar has no More: the sidebar's footer has it (2026-12-01).
        let more = app.buttons["more"]
        (more.exists ? more : app.buttons["sideTabs.more"]).tap()
        let settings = app.buttons["menu.settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 3), file: file, line: line)
        settings.tap()
        let layout = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Tab Layout'")).firstMatch
        XCTAssertTrue(layout.waitForExistence(timeout: 3), "Tab Layout is in Settings", file: file, line: line)
        XCTAssertTrue(layout.isEnabled, "Tab Layout applies on the inner screen", file: file, line: line)
        layout.tap()
        let option = app.buttons[choice]
        XCTAssertTrue(option.waitForExistence(timeout: 2), "\"\(choice)\" is not a Tab Layout choice", file: file, line: line)
        option.tap()
        app.buttons["Done"].tap()
    }

    func testTabLayoutAboveByDefaultThenLeftThenRightAndItSurvivesRelaunch() throws {
        var app = try launch(["-PlainTestStore", "-PlainResetStore"])
        try requireInnerLandscape(app)
        go(app, to: "/a", heading: "Page A")
        let strip = app.otherElements["tabStrip"]
        let window = app.windows.firstMatch.frame
        // Above is the default, as Safari on the inner screen: the top bar holds the buttons, and
        // the tab row is part of the bar, one tab too (D7 A, `FixedChoices.tabRowShowsWithOneTab`).
        XCTAssertLessThan(app.buttons["back"].frame.midY, window.midY, "the buttons are in the top bar")
        XCTAssertLessThan(app.buttons["addressPill"].frame.midY, window.midY, "the address is in the top bar")
        XCTAssertTrue(strip.waitForExistence(timeout: 3), "one tab: the tab row shows")
        let rowTop = strip.frame.minY
        tabsMenu(app, pick: "New Tab")
        go(app, to: "/b", heading: "Page B")
        XCTAssertTrue(strip.waitForExistence(timeout: 3), "two tabs: the row stays")
        XCTAssertEqual(strip.frame.minY, rowTop, accuracy: 1, "nothing moves when the second tab opens")
        XCTAssertLessThan(strip.frame.maxY, app.webViews.staticTexts["Page B"].frame.minY, "the page starts under the strip")

        chooseTabLayout(app, "Left")
        let sidebar = app.otherElements["sideTabs"]
        XCTAssertTrue(sidebar.waitForExistence(timeout: 3), "Left: the sidebar shows")
        XCTAssertLessThan(sidebar.frame.minX, window.midX)
        XCTAssertFalse(strip.exists)
        // One New Tab button: beside the sidebar the bar is skinny (2026-12-01), so it is the
        // sidebar's, and the bar has no "+".
        XCTAssertTrue(app.buttons["sideTabs.newTab"].exists)
        XCTAssertFalse(app.buttons["newTab"].exists)

        // The Tabs button hides the sidebar and brings it back.
        app.buttons["tabs"].tap()
        let hidden = NSPredicate { _, _ in !sidebar.exists }
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: hidden, object: nil)], timeout: 3), .completed)
        app.buttons["tabs"].tap()
        XCTAssertTrue(sidebar.waitForExistence(timeout: 3))

        chooseTabLayout(app, "Right")
        let onRight = NSPredicate { _, _ in sidebar.exists && sidebar.frame.minX > window.midX }
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: onRight, object: nil)], timeout: 3), .completed,
                       "the sidebar moved to the right")

        // Settings are written at once.
        Thread.sleep(forTimeInterval: 1)
        app.terminate()
        app = try launch(["-PlainTestStore"])
        let back = app.otherElements["sideTabs"]
        let comesBack = NSPredicate { _, _ in back.exists && back.frame.minX > window.midX }
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: comesBack, object: nil)], timeout: 5), .completed,
                       "Right comes back after a relaunch")
    }

    private func wait(_ what: String, timeout: TimeInterval = 4, file: StaticString = #filePath, line: UInt = #line, until condition: @escaping () -> Bool) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [expectation], timeout: timeout), .completed, what, file: file, line: line)
    }

    /// The sidebar is a rail of site icons that widens to titles (Show Titles at its foot), and
    /// it stays through a rotation to portrait, where the titles open as a drawer over the page.
    func testSidebarWidensToTitlesAndStaysInPortrait() throws {
        let app = try launch(["-PlainInMemoryStore", "-PlainTabLayout", "left"])
        try requireInnerLandscape(app)
        go(app, to: "/a", heading: "Page A")
        tabsMenu(app, pick: "New Tab")
        go(app, to: "/b", heading: "Page B")
        tabsMenu(app, pick: "New Tab")
        go(app, to: "/a", heading: "Page A")
        let sidebar = app.otherElements["sideTabs"]
        XCTAssertTrue(sidebar.waitForExistence(timeout: 5), "Left: the sidebar shows")
        let rows = sidebar.descendants(matching: .any).matching(identifier: "sideTab")
        wait("three tabs in the rail") { rows.count == 3 }
        XCTAssertLessThan(sidebar.frame.width, 60, "it rests as a rail")
        let page = app.webViews.firstMatch

        let titles = app.buttons["sideTabs.titles"]
        XCTAssertEqual(titles.label, "Show Titles")
        titles.tap()
        wait("the rail widened to titles") { sidebar.frame.width > 200 }
        XCTAssertEqual(titles.label, "Hide Titles")
        wait("the page docks beside the wide sidebar in landscape") { page.frame.minX >= sidebar.frame.maxX - 1 }
        // A row's close button closes its tab.
        let close = sidebar.buttons.matching(identifier: "sideTab.close")
        XCTAssertEqual(close.count, 3)
        close.element(boundBy: 0).tap()
        wait("two tabs left") { rows.count == 2 }
        titles.tap()
        wait("back to the rail") { sidebar.frame.width < 60 }

        XCUIDevice.shared.orientation = .portrait
        addTeardownBlock { XCUIDevice.shared.orientation = .landscapeLeft }
        let window = app.windows.firstMatch
        let rotated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in window.frame.width < 700 }, object: nil)
        try XCTSkipUnless(XCTWaiter().wait(for: [rotated], timeout: 4) == .completed, "the simulator did not rotate the inner screen")
        XCTAssertTrue(sidebar.exists, "portrait keeps the sidebar")
        XCTAssertLessThan(sidebar.frame.width, 60)
        XCTAssertFalse(app.otherElements["tabStrip"].exists, "Left is not the strip in portrait")
        wait("the page sits beside the rail") { abs(page.frame.minX - sidebar.frame.maxX) < 2 }
        let pageFrame = page.frame
        titles.tap()
        wait("the titles open as a drawer") { sidebar.frame.width > 200 }
        XCTAssertEqual(page.frame, pageFrame, "the page keeps its frame under the drawer")
        // A touch on the page closes the drawer.
        page.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.6)).tap()
        wait("the drawer closed") { sidebar.frame.width < 60 }
    }

    /// The sidebar holds New Tab and the tab controls the skinny bar gave up (owner, 2026-12-01),
    /// so with Left it shows from the first tab, and the second moves nothing
    /// (`FixedChoices.sidebarShowsWithOneTab`). Its toggle on the bar hides it: the page then has
    /// the whole width.
    func testSidebarShowsFromTheFirstTab() throws {
        let app = try launch(["-PlainInMemoryStore", "-PlainTabLayout", "left"])
        try requireInnerLandscape(app)
        go(app, to: "/a", heading: "Page A")
        let sidebar = app.otherElements["sideTabs"]
        let window = app.windows.firstMatch
        XCTAssertTrue(sidebar.waitForExistence(timeout: 5), "one tab: the sidebar shows")
        XCTAssertFalse(app.otherElements["tabStrip"].exists, "one tab: no strip")
        wait("the page sits beside the rail") { abs(app.webViews.firstMatch.frame.minX - sidebar.frame.maxX) < 2 }
        let pageMinX = app.webViews.firstMatch.frame.minX
        app.buttons["sideTabs.newTab"].tap()
        go(app, to: "/b", heading: "Page B")
        let rows = sidebar.descendants(matching: .any).matching(identifier: "sideTab")
        wait("two rows") { rows.count == 2 }
        XCTAssertEqual(app.webViews.firstMatch.frame.minX, pageMinX, accuracy: 2, "the second tab moves nothing")
        app.buttons["tabs"].tap()
        wait("the toggle hid it") { !sidebar.exists }
        wait("the page has the whole width") { abs(app.webViews.firstMatch.frame.width - window.frame.width) < 2 }
    }

    func testSidebarAndStripListTheTabsAndSwitchThem() throws {
        let app = try launch()
        try requireInnerLandscape(app)
        go(app, to: "/a", heading: "Page A")
        tabsMenu(app, pick: "New Tab")
        go(app, to: "/b", heading: "Page B")

        let stripTabs = app.otherElements["tabStrip"].descendants(matching: .any).matching(identifier: "stripTab")
        let twoInStrip = NSPredicate { _, _ in stripTabs.count == 2 }
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: twoInStrip, object: nil)], timeout: 5), .completed)
        stripTabs.matching(NSPredicate(format: "label == 'Plain Test A'")).firstMatch.tap()
        waitForPill(app, showing: "/a")

        chooseTabLayout(app, "Left")
        let rows = app.otherElements["sideTabs"].descendants(matching: .any).matching(identifier: "sideTab")
        let two = NSPredicate { _, _ in rows.count == 2 }
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: two, object: nil)], timeout: 5), .completed)
        rows.matching(NSPredicate(format: "label == 'Plain Test B'")).firstMatch.tap()
        waitForPill(app, showing: "/b")

        // New Tab is the top bar's "+" over the strip (the strip has none of its own), straight to
        // the search field.
        chooseTabLayout(app, "Above")
        XCTAssertFalse(app.buttons["tabStrip.newTab"].exists, "one New Tab button on screen")
        app.buttons["newTab"].firstMatch.tap()
        XCTAssertTrue(app.textFields["searchField"].waitForExistence(timeout: 3))
    }
}

extension XCTestCase {
    /// Attaches every screen that is on, named `name` (with the screen's size where there are two:
    /// on the Duo `XCUIApplication.screenshot()` is the outer screen, dark while the phone is open).
    @MainActor
    func attachEveryScreen(_ name: String) {
        for screen in XCUIScreen.screens {
            let image = screen.screenshot()
            let size = image.image.size
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = XCUIScreen.screens.count > 1 ? "\(name)-\(Int(size.width))x\(Int(size.height))" : name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
