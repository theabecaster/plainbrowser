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
        // Cancel where the bar has one (the Duo, a top bar); the phone bar's sheet closes by its
        // grabber; ⌘. everywhere else.
        let cancel = app.buttons["search.cancel"].firstMatch, close = app.buttons["search.close"].firstMatch
        if cancel.waitFor(timeout: 2), cancel.isHittable {
            cancel.tap()
        } else if close.exists, close.isHittable {
            close.tap()
        } else {
            app.typeKey(".", modifierFlags: .command)
        }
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

    /// The system ended Plain while it was away (it does, in the background): coming back is a
    /// launch, with the page's picture over the restored page until the live page has painted.
    /// The picture takes every touch while it holds, so it must go.
    func testAPageRestoredAtLaunchScrolls() throws {
        try assertRestoredPageScrolls("/long")
    }

    /// The same with an address whose query WebKit and Foundation write differently (`|`).
    func testAPageWithAnUnusualAddressRestoredAtLaunchScrolls() throws {
        try assertRestoredPageScrolls("/long?q=a|b")
    }

    /// While the picture still waits on a slow page, a finger on it ends the wait: the picture
    /// goes at that touch and the page is the person's, never a frozen screen.
    func testATouchOnTheHeldPictureLetsThePageGo() throws {
        let first = XCUIApplication.introSeen()
        first.launchArguments += ["-PlainTestStore", "-PlainResetStore"]
        first.launch()
        first.go(to: server.address("/launch-slow"), heading: "Launch Page")
        pause(1)
        XCUIApplication.leaveForAnotherApp()
        pause(3)
        first.terminate()
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainTestStore"]
        app.launch()
        let picture = app.otherElements["launchPicture"]
        // The relaunch's load answers after 5 s: the picture holds meanwhile.
        XCTAssertTrue(picture.waitFor(timeout: 3), "the remembered picture holds the slow page")
        picture.swipeUp(velocity: .fast)
        XCTAssertTrue(waitUntil(timeout: 1.5) { !picture.exists || !picture.isHittable }, "a touch on the picture lets it go")
    }

    /// Return after return, the bar comes back exactly as it was: one layout, the pill where it
    /// rested, the page scrolling. Once (b99, the Duo's outer screen, 10:57) a return brought the
    /// vertical bar and the bottom pill at once, the pill too wide and under the bar, and the page
    /// frozen; another return fixed it.
    func testTheBarComesBackAsItWasAfterEveryReturn() throws {
        let app = launch([])
        let pill = app.buttons["addressPill"].firstMatch
        XCTAssertTrue(pill.waitFor(timeout: 5), "the pill")
        let rest = pill.frame
        let window = app.windows.firstMatch.frame
        for round in 1...8 {
            leaveAppAndReturn(app, away: round % 2 == 0 ? 4 : 1.2)
            pause(1.2)
            let now = pill.frame
            let same = abs(now.minX - rest.minX) <= 1 && abs(now.width - rest.width) <= 1 && abs(now.minY - rest.minY) <= 1
            if !same || now.maxX > window.maxX {
                let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                shot.name = "bar after return \(round)"
                shot.lifetime = .keepAlways
                add(shot)
            }
            XCTAssertTrue(same, "the pill rests where it did after return \(round): \(now) (was \(rest))")
            if round % 4 == 0 { assertPageScrolls(app, "after return \(round)") }
        }
    }

    // MARK: Helpers

    private func assertRestoredPageScrolls(_ path: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let first = launch([], path: path)
        XCUIApplication.leaveForAnotherApp()
        // The picture has up to 2 s to come back, then is encoded and written.
        pause(3)
        first.terminate()
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainTestStore"]
        app.launch()
        let picture = app.otherElements["launchPicture"]
        let gone = waitUntil(timeout: 12) { !picture.exists || !picture.isHittable }
        if !gone {
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "picture still holding \(path)"
            shot.lifetime = .keepAlways
            add(shot)
        }
        XCTAssertTrue(gone, "the remembered picture lets the page go (\(path))", file: file, line: line)
        assertPageScrolls(app, "after a launch onto \(path)", file: file, line: line)
    }

    private func launch(_ extra: [String], path: String = "/long") -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainTestStore", "-PlainResetStore"] + extra
        app.launch()
        app.go(to: server.address(path), heading: "Long Read")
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
