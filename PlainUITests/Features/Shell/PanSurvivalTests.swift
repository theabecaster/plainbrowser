#if DEBUG
import XCTest

/// Drags keep working after everyday moves. On b97 (the Duo's outer screen) the page's scroll, the
/// bar's swipe up and later the Messages list all stood still while buttons still took taps, until
/// the app was restarted (owner, 2026-12-17). Each step here is a move the person makes; after it
/// the page must still scroll, the bar's swipe up must still open the switcher, and Messages'
/// list must still scroll. A failure names the step after which drags died.
@MainActor
final class PanSurvivalTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        continueAfterFailure = false
        server = try startTestServer()
    }

    /// The switcher both ways in and out, a sideways tab swipe, and a relaunch into the launch
    /// search over the last tab.
    func testDragsSurviveTheSwitcherAndTabMoves() throws {
        let app = launchOnTwoTabs()
        assertDragsWork(app, after: "the start")
        app.tabsButton.tap()
        backFromSwitcher(app, "Tabs")
        assertDragsWork(app, after: "Tabs and back")
        swipeUpToSwitcher(app, "the swipe up")
        backFromSwitcher(app, "the swipe up")
        assertDragsWork(app, after: "the swipe up and back")
        app.buttons["addressPill"].firstMatch.swipeLeft(velocity: .fast)
        pause(1)
        app.buttons["addressPill"].firstMatch.swipeRight(velocity: .fast)
        pause(1)
        assertDragsWork(app, after: "sideways tab swipes")
        app.webViews.firstMatch.swipeDown(velocity: .slow)
        pause(2)
        assertDragsWork(app, after: "pull to refresh")
    }

    /// Messages from the bar: its list, a chat and back, Done; then the page.
    func testDragsSurviveMessages() throws {
        let app = launchOnTwoTabs()
        assertDragsWork(app, after: "the start")
        for round in 1...2 {
            openMessages(app)
            assertListScrolls(app, "Messages opened (\(round))")
            let row = app.descendants(matching: .any).matching(identifier: "messages.row").firstMatch
            row.tap()
            let back = app.buttons["chat.back"].firstMatch
            XCTAssertTrue(back.waitFor(timeout: 15), "the chat opens (\(round))")
            back.tap()
            XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 15), "back on the list (\(round))")
            pause(0.8)
            assertListScrolls(app, "a chat and back (\(round))")
            app.buttons["messages.done"].firstMatch.tap()
            pause(1.2)
            assertDragsWork(app, after: "Messages closed (\(round))")
        }
    }

    /// A relaunch: the launch search over the last tab, closed by a tap on the page's ground; then
    /// Messages straight from the open search.
    func testDragsSurviveTheLaunchSearch() throws {
        let app = launchOnTwoTabs(["-PlainTestStore", "-PlainResetStore"])
        app.launchArguments.removeAll { $0 == "-PlainResetStore" }
        app.terminate()
        app.launch()
        pause(2.5)
        let field = app.textFields["searchField"]
        if field.exists, field.hasKeyboardFocus {
            app.buttons["search.cancel"].firstMatch.tapIfHittable()
            pause(1)
        }
        assertDragsWork(app, after: "a relaunch")
        app.terminate()
        app.launch()
        pause(2.5)
        openMessages(app)
        assertListScrolls(app, "Messages from the launch search")
        app.buttons["messages.done"].firstMatch.tap()
        pause(1.2)
        assertDragsWork(app, after: "Messages from the launch search, closed")
    }

    /// A link's menu (a hold, which starts the page's drag lift): Open in Background, with the
    /// taught swipe up on as on a person's phone, then a hold let go with no choice.
    func testDragsSurviveALinksMenu() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "crowd", "-PlainGestureProbe", "-PlainSwitcherHint"]
        app.launch()
        app.go(to: server.address("/a"), heading: "Page A")
        let link = app.webViews.links["Go to B"]
        XCTAssertTrue(link.waitFor(timeout: 5), "the link")
        let item = app.buttons["linkMenu.openInBackground"]
        for _ in 0..<2 {
            link.press(forDuration: 1.2)
            if item.waitFor(timeout: 6) { break }
        }
        XCTAssertTrue(item.exists, "the link menu")
        item.tap()
        // The taught motion's settle and play.
        pause(6)
        app.go(to: server.address("/long"), heading: "Long Read")
        assertDragsWork(app, after: "Open in Background")
        app.go(to: server.address("/a"), heading: "Page A")
        link.press(forDuration: 1.2)
        XCTAssertTrue(item.waitFor(timeout: 6), "the link menu again")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)).tap()
        pause(1)
        app.go(to: server.address("/long"), heading: "Long Read")
        assertDragsWork(app, after: "a link menu let go")
    }

    /// The page's own sheet and what it opens, the search field opened and cancelled, a text
    /// selection, a pinch.
    func testDragsSurviveSheetsAndTheField() throws {
        let app = launchOnTwoTabs()
        let more = app.buttons["more"].firstMatch
        if more.waitFor(timeout: 3) {
            more.tap()
            XCTAssertTrue(app.buttons["menu.settings"].waitFor(timeout: 4), "the page sheet")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)).tap()
            pause(1.2)
            assertDragsWork(app, after: "the page sheet closed by a tap above")
            more.tap()
            XCTAssertTrue(app.buttons["menu.settings"].waitFor(timeout: 4), "the page sheet again")
            app.buttons["menu.settings"].firstMatch.tap()
            pause(1.5)
            let done = app.buttons["Done"].firstMatch
            if done.waitFor(timeout: 4) { done.tap() } else { app.swipeDown(velocity: .fast) }
            pause(1.2)
            assertDragsWork(app, after: "Settings and Done")
        }
        app.buttons["addressPill"].firstMatch.tap()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 4), "the field opens")
        pause(1)
        let cancel = app.buttons["search.cancel"].firstMatch
        if cancel.waitFor(timeout: 2) { cancel.tap() } else { app.typeKey(".", modifierFlags: .command) }
        pause(1.2)
        assertDragsWork(app, after: "the field opened and cancelled")
        app.buttons["addressPill"].firstMatch.tap()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 4), "the field opens again")
        pause(1)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap()
        pause(1.2)
        assertDragsWork(app, after: "the field closed by a tap outside")
        let text = app.webViews.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Paragraph 2.'")).firstMatch
        if text.waitFor(timeout: 3) {
            text.press(forDuration: 1.0)
            pause(1)
            app.webViews.staticTexts["Long Read"].firstMatch.tap()
            pause(1)
            assertDragsWork(app, after: "a text selection")
        }
        app.webViews.firstMatch.pinch(withScale: 1.6, velocity: 2)
        pause(1)
        app.webViews.firstMatch.pinch(withScale: 0.6, velocity: -2)
        pause(1.5)
        assertDragsWork(app, after: "a pinch")
    }

    /// DIAGNOSIS ONLY (removed before merge): every bridged completion dropped.
    func testDiagnoseDroppedCompletions() throws {
        continueAfterFailure = true
        let app = launchOnTwoTabs(["-PlainDropBridgedCompletions"])
        attachProbe(app, "dropped: start")
        assertDragsWork(app, after: "dropped: the start")
        attachProbe(app, "dropped: after first check")
        app.tabsButton.tap()
        pause(1.5)
        attachProbe(app, "dropped: Tabs tapped")
        backFromSwitcher(app, "dropped: Tabs")
        attachProbe(app, "dropped: back from Tabs")
        assertDragsWork(app, after: "dropped: Tabs and back")
        openMessages(app)
        attachProbe(app, "dropped: Messages open")
        assertListScrolls(app, "dropped: Messages opened")
        app.buttons["messages.done"].firstMatch.tap()
        pause(1.5)
        attachProbe(app, "dropped: Messages closed")
        assertDragsWork(app, after: "dropped: Messages closed")
    }

    // MARK: Steps

    private func launchOnTwoTabs(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "crowd", "-PlainGestureProbe"] + extra
        app.launch()
        app.go(to: server.address("/long"), heading: "Long Read")
        app.typeKey("t", modifierFlags: .command)
        pause(0.8)
        app.go(to: server.address("/long?2"), heading: "Long Read")
        pause(1)
        return app
    }

    private func openMessages(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let button = app.buttons["bar.messages"].firstMatch
        XCTAssertTrue(button.waitFor(timeout: 5), "Messages is on the bar", file: file, line: line)
        button.tap()
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 15), "Messages opens", file: file, line: line)
        pause(1)
    }

    private func swipeUpToSwitcher(_ app: XCUIApplication, _ step: String, file: StaticString = #filePath, line: UInt = #line) {
        app.buttons["addressPill"].firstMatch.swipeUp(velocity: .fast)
        if !app.scrollViews["tabGallery"].waitFor(timeout: 4) { attachProbe(app, "swipe up stuck (\(step))") }
        XCTAssertTrue(app.scrollViews["tabGallery"].exists, "the bar's swipe up opens the switcher (\(step))", file: file, line: line)
    }

    private func backFromSwitcher(_ app: XCUIApplication, _ step: String, file: StaticString = #filePath, line: UInt = #line) {
        let gallery = app.scrollViews["tabGallery"]
        XCTAssertTrue(gallery.waitFor(timeout: 4), "the switcher (\(step))", file: file, line: line)
        pause(0.8)
        gallery.descendants(matching: .any).matching(identifier: "tabCard").firstMatch.tap()
        XCTAssertTrue(waitUntil(timeout: 5) { !gallery.exists }, "back on the page (\(step))", file: file, line: line)
        pause(0.8)
    }

    /// The page scrolls under a finger, and the bar's swipe up opens the switcher.
    private func assertDragsWork(_ app: XCUIApplication, after step: String, file: StaticString = #filePath, line: UInt = #line) {
        let page = app.webViews.firstMatch
        XCTAssertTrue(page.waitFor(timeout: 5), "a page (\(step))", file: file, line: line)
        page.swipeDown(velocity: .fast)
        pause(0.8)
        let heading = page.staticTexts["Long Read"].firstMatch
        if !heading.waitFor(timeout: 3) { attachProbe(app, "no page after \(step)") }
        XCTAssertTrue(heading.exists, "the long page shows after \(step)", file: file, line: line)
        let before = heading.frame.minY
        page.swipeUp(velocity: .fast)
        pause(1.2)
        let after = heading.exists ? heading.frame.minY : -.greatestFiniteMagnitude
        if after >= before - 40 { attachProbe(app, "page stuck after \(step)") }
        XCTAssertLessThan(after, before - 40, "the page scrolls after \(step) (heading \(before) -> \(after))", file: file, line: line)
        page.swipeDown(velocity: .fast)
        page.swipeDown(velocity: .fast)
        pause(1)
        swipeUpToSwitcher(app, step, file: file, line: line)
        backFromSwitcher(app, step, file: file, line: line)
    }

    /// Messages' list moves under a finger.
    private func assertListScrolls(_ app: XCUIApplication, _ step: String, file: StaticString = #filePath, line: UInt = #line) {
        let list = app.descendants(matching: .any)["messages.rows"].firstMatch
        XCTAssertTrue(list.waitFor(timeout: 10), "the rows (\(step))", file: file, line: line)
        let first = topRow(app)
        list.swipeUp(velocity: .fast)
        pause(1)
        if topRow(app) == first { attachProbe(app, "list stuck after \(step)") }
        XCTAssertNotEqual(topRow(app), first, "Messages' list scrolls after \(step)", file: file, line: line)
        list.swipeDown(velocity: .fast)
        list.swipeDown(velocity: .fast)
        pause(0.8)
    }

    /// The app's own account of what could keep a drag from working (`GestureProbe`).
    private func attachProbe(_ app: XCUIApplication, _ name: String) {
        let probe = app.descendants(matching: .any)["gesture.probe"].firstMatch
        let text = probe.exists ? (probe.value as? String ?? "no value") : "no probe"
        print("gesture probe, \(name):\n\(text)")
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func topRow(_ app: XCUIApplication) -> String? {
        let rows = app.descendants(matching: .any).matching(identifier: "messages.row").allElementsBoundByIndex
        return rows.filter { $0.exists && !$0.frame.isEmpty }.min { $0.frame.minY < $1.frame.minY }?.label
    }
}

private extension XCUIElement {
    func tapIfHittable() {
        if exists, isHittable { tap() }
    }
}
#endif
