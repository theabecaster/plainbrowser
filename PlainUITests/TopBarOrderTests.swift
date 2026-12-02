import XCTest

/// Back and Forward on the top bar, frame by frame (owner, 2026-12-02: "the top bar mode the back
/// and forward buttons were swapped for a second and misaligned"). The bar log (`-PlainBarLog`)
/// watches the two as drawn every frame (`BarLog.watchOrder`): Back must lead Forward and share
/// its center line through every transition. A frame that breaks either logs `swap` or
/// `misaligned`, which these tests read after each transition.
///
/// They need a top bar: the Duo's inner screen unfolded or an iPad. Elsewhere they skip.
@MainActor
final class TopBarOrderTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ layout: String) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil {
            server = try TestServer()
            try server.start()
            addTeardownBlock { [server] in server?.stop() }
        }
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainBarLog", "-PlainTabLayout", layout]
        app.launch()
        XCTAssertTrue(app.buttons["addressPill"].waitForExistence(timeout: 8))
        try XCTSkipUnless(app.chromeOnTop, "needs a top bar (the Duo's inner screen, an iPad)")
        return app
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

    /// The bar log's events since the last read: every `swap` or `misaligned` fails, named for
    /// the transition just run. The log keeps the last 8, so each transition is read on its own.
    private func check(_ app: XCUIApplication, after transition: String, file: StaticString = #filePath, line: UInt = #line) {
        // The transition's springs settle.
        Thread.sleep(forTimeInterval: 1.2)
        let log = app.descendants(matching: .any).matching(identifier: "plainBarLog").firstMatch
        XCTAssertTrue(log.waitForExistence(timeout: 2), "the bar log is on", file: file, line: line)
        let parts = (log.value as? String ?? "0").split(separator: " ", maxSplits: 1)
        let count = parts.first.flatMap { Int($0) } ?? 0
        let recent = parts.count > 1 ? parts[1].split(separator: ",").map(String.init) : []
        let new = Array(recent.suffix(max(0, min(count - seen, recent.count))))
        seen = count
        let faults = new.filter { $0 == "swap" || $0 == "misaligned" }
        XCTAssertTrue(faults.isEmpty, "\(transition): Back and Forward drawn \(faults)", file: file, line: line)
        // And at rest: Back leads Forward on one line.
        let back = app.buttons["back"].firstMatch.frame, forward = app.buttons["forward"].firstMatch.frame
        XCTAssertLessThanOrEqual(back.maxX, forward.minX + 1, "\(transition): Back leads Forward", file: file, line: line)
        XCTAssertEqual(back.midY, forward.midY, accuracy: 1, "\(transition): one center line", file: file, line: line)
    }

    private var seen = 0

    /// Every transition the top bar goes through on a page, in Above and in Left: launch, history
    /// arriving, Back and Forward, the collapse and the regrow, the switcher, a new tab and a tab
    /// switch, a layout switch, a rotation.
    func testBackLeadsForwardThroughEveryTransition() throws {
        let app = try launch("above")
        check(app, after: "launch")
        go(app, to: "/opener", heading: "Opener Page")
        check(app, after: "the first page")
        app.webViews.links["Read the long page"].tap()
        XCTAssertTrue(app.buttons["back"].firstMatch.waitForExistence(timeout: 3))
        check(app, after: "history arrives")

        let page = app.webViews.firstMatch
        page.swipeUp(velocity: .slow)
        check(app, after: "collapse")
        page.swipeDown(velocity: .slow)
        check(app, after: "regrow")

        app.buttons["back"].firstMatch.tap()
        XCTAssertTrue(app.webViews.staticTexts["Opener Page"].waitForExistence(timeout: 5))
        check(app, after: "back")
        app.buttons["forward"].firstMatch.tap()
        check(app, after: "forward")

        app.buttons["tabs"].tap()
        XCTAssertTrue(app.buttons["galleryDone"].waitForExistence(timeout: 4), "the switcher")
        app.buttons["galleryDone"].tap()
        XCTAssertTrue(app.buttons["galleryDone"].waitForNonExistence(timeout: 4))
        check(app, after: "the switcher")

        app.buttons["newTab"].tap()
        go(app, to: "/a", heading: "Page A")
        check(app, after: "a new tab")
        let stripTabs = app.otherElements["tabStrip"].descendants(matching: .any).matching(identifier: "stripTab")
        if stripTabs.count > 1 {
            stripTabs.element(boundBy: 0).tap()
            check(app, after: "a tab switch")
        }

        let start = XCUIDevice.shared.orientation
        addTeardownBlock { XCUIDevice.shared.orientation = start }
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft, start] {
            XCUIDevice.shared.orientation = orientation
            Thread.sleep(forTimeInterval: 1)
            guard app.chromeOnTop else { continue }
            check(app, after: "rotation to \(orientation.rawValue)")
        }
    }

    /// Above to Left and back, through Settings: the tabs slot moves to the sidebar's toggle
    /// before Back and back again, and Back and Forward keep their order the whole way.
    func testBackLeadsForwardThroughALayoutSwitch() throws {
        let app = try launch("above")
        go(app, to: "/a", heading: "Page A")
        app.webViews.links["Go to B"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitForExistence(timeout: 5))
        check(app, after: "history")
        for choice in ["Left", "Right", "Above"] {
            chooseTabLayout(app, choice)
            check(app, after: "Tab Layout \(choice)")
        }
    }

    /// Settings > Tab Layout > `choice`, then Done (as DuoTests).
    private func chooseTabLayout(_ app: XCUIApplication, _ choice: String) {
        let more = app.buttons["more"]
        (more.exists ? more : app.buttons["sideTabs.more"]).tap()
        let settings = app.buttons["menu.settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 3))
        settings.tap()
        let layout = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Tab Layout'")).firstMatch
        XCTAssertTrue(layout.waitForExistence(timeout: 3), "Tab Layout is in Settings")
        layout.tap()
        let option = app.buttons[choice]
        XCTAssertTrue(option.waitForExistence(timeout: 2), "\"\(choice)\" is not a Tab Layout choice")
        option.tap()
        app.buttons["Done"].tap()
    }
}
