import XCTest

/// The page still scrolls after the app leaves and comes back (owner, 2026-12-17, b98/b99 on the
/// Duo: back from the Home Screen the page stood still while buttons still worked, until a
/// restart). A short time away keeps everything as it was; a long time away opens a fresh search
/// over the page, and once it is put away the page scrolls again.
@MainActor
final class ReturnScrollTests: XCTestCase {
    private var server: TestServer!
    /// Five hours: past `FixedChoices.freshSearchAfter` (4 hours).
    private static let longAway = ["-PlainAwayOffset", "18000"]

    override func setUp() async throws {
        continueAfterFailure = false
        server = try startTestServer()
    }

    func testThePageScrollsAfterAShortTimeAway() throws {
        let app = launch([])
        assertPageScrolls(app, "before leaving")
        leaveAppAndReturn(app, away: 2)
        pause(1.5)
        assertPageScrolls(app, "after a short time away")
        leaveAppAndReturn(app, away: 2)
        pause(1.5)
        assertPageScrolls(app, "after a second return")
    }

    func testThePageScrollsAfterTheFreshSearchIsCancelled() throws {
        let app = launch(Self.longAway)
        assertPageScrolls(app, "before leaving")
        leaveAppAndReturn(app, away: 2)
        let field = app.textFields["searchField"]
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 5), "back after a long time: a fresh search")
        XCTAssertTrue(field.hasKeyboardFocus)
        let cancel = app.buttons["search.cancel"].firstMatch
        XCTAssertTrue(cancel.waitFor(timeout: 3), "the fresh search's Cancel")
        cancel.tap()
        pause(1.5)
        assertPageScrolls(app, "after the fresh search's Cancel")
    }

    func testThePageScrollsAfterTheFreshSearchIsClosedByATapOnThePage() throws {
        let app = launch(Self.longAway)
        leaveAppAndReturn(app, away: 2)
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 5), "back after a long time: a fresh search")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap()
        pause(1.5)
        assertPageScrolls(app, "after the fresh search closed by a tap on the page")
    }

    // MARK: Helpers

    private func launch(_ extra: [String]) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainTestStore", "-PlainResetStore"] + extra
        app.launch()
        app.go(to: server.address("/long"), heading: "Long Read")
        pause(1)
        return app
    }

    /// A swipe up moves the page: its heading goes up by more than a little.
    private func assertPageScrolls(_ app: XCUIApplication, _ when: String, file: StaticString = #filePath, line: UInt = #line) {
        let page = app.webViews.firstMatch
        XCTAssertTrue(page.waitFor(timeout: 5), "a page \(when)", file: file, line: line)
        page.swipeDown(velocity: .fast)
        pause(0.8)
        let heading = page.staticTexts["Long Read"].firstMatch
        XCTAssertTrue(heading.waitFor(timeout: 3), "the long page's heading \(when)", file: file, line: line)
        let before = heading.frame.minY
        page.swipeUp(velocity: .fast)
        pause(1.2)
        let after = heading.exists ? heading.frame.minY : -.greatestFiniteMagnitude
        if after >= before - 40 {
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "stuck \(when)"
            shot.lifetime = .keepAlways
            add(shot)
        }
        XCTAssertLessThan(after, before - 40, "the page scrolls \(when) (heading \(before) -> \(after))", file: file, line: line)
        page.swipeDown(velocity: .fast)
        page.swipeDown(velocity: .fast)
        pause(0.8)
    }
}
