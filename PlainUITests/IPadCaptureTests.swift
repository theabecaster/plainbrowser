import XCTest

/// Screenshots of every major screen in the window the run gives Plain (the device matrix's iPad
/// rows: full screen in portrait and landscape, Split View halves and thirds and a small Stage
/// Manager window through `-PlainWindowSize`), for design review. Not a test of behavior: it
/// skips itself unless `PLAIN_CAPTURE=1` reaches the runner (`TEST_RUNNER_PLAIN_CAPTURE=1`).
/// `PLAIN_CAPTURE_TAG` names the shots. A regular window shows the Duo's inner screen layout
/// (top bar, strip or rail, side pane, split panes); a compact one the phone's.
@MainActor
final class IPadCaptureTests: XCTestCase {
    private var server: TestServer!
    private var tag = ""

    /// Skips unless a capture was asked for; starts the test pages.
    private func start() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        tag = environment["PLAIN_CAPTURE_TAG"] ?? "ipad"
        server = try TestServer()
        try server.start()
        addTeardownBlock { [server] in server?.stop() }
    }

    private func launch(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainSeedFavorites", "-PlainSeedHistory"] + arguments
        app.launch()
        // The search field, or a page's address once `-PlainOpen` pages load.
        let ready = app.textFields["searchField"].waitForExistence(timeout: 10)
            || app.buttons["addressPill"].firstMatch.waitForExistence(timeout: 10)
        XCTAssertTrue(ready, "Plain did not come up")
        return app
    }

    private func go(_ app: XCUIApplication, to path: String, heading: String) {
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].firstMatch.tap()
            _ = field.waitForExistence(timeout: 3)
        }
        field.typeText(server.address(path) + "\n")
        XCTAssertTrue(app.webViews.staticTexts[heading].waitForExistence(timeout: 15), "page \"\(heading)\" did not show")
    }

    /// The pages the layout tests open at launch (`-PlainOpen`).
    private var pages: String { ["/a", "/b", "/long"].map { "http://" + server.address($0) }.joined(separator: ",") }

    /// Runs first (by name): a new install's first scene comes up full screen, and the window row's
    /// size (`-PlainWindowSize`, the grabber drags) shows from the next launch on, so this launch
    /// is spent on that.
    func testCapture0WindowWarmUp() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["PLAIN_MATRIX_WINDOW"] == nil, "only for the window rows")
        IsolatedApplication.isMatrixWindowWarmUp = true
        defer { IsolatedApplication.isMatrixWindowWarmUp = false }
        let app = XCUIApplication.introSeen()
        app.launch()
        pause(4)
        app.terminate()
        pause(2)
    }

    /// Start, page, address focus and typing, page sheet, tab switcher, settings, history.
    func testCaptureBrowsing() throws {
        try start()
        let app = launch()
        pause(2)
        shot("01-start")
        go(app, to: "/a", heading: "Page A")
        go(app, to: "/long", heading: "Long Read")
        pause(2)
        shot("02-page")
        app.buttons["addressPill"].firstMatch.tap()
        pause(1.2)
        shot("03-address-focus")
        app.textFields["searchField"].typeText("pla")
        pause(1.5)
        shot("04-typing")
        closeSearch(app)

        let more = app.buttons["more"].firstMatch
        if more.exists, more.isHittable { more.tap() } else { app.buttons["addressPill"].firstMatch.press(forDuration: 0.8) }
        pause(1.2)
        shot("05-page-sheet")
        let settings = app.buttons["menu.settings"]
        if settings.waitForExistence(timeout: 2) {
            settings.tap()
            pause(1.5)
            shot("06-settings")
            app.buttons["Done"].firstMatch.tap()
            pause(1)
        } else {
            dismiss(app)
        }

        let tabs = app.buttons["tabs"].firstMatch
        if tabs.exists, tabs.isHittable {
            tabs.tap()
            pause(1.5)
            shot("07-tab-switcher")
            let done = app.buttons["galleryDone"]
            if done.exists { done.tap() } else { dismiss(app) }
            pause(1)
        }

        app.typeKey("y", modifierFlags: .command)
        pause(1.5)
        shot("08-history")
    }

    /// The strip with several tabs, then the rail, a split and the side pane (regular windows), or
    /// the phone layout with the same tabs (compact windows).
    func testCaptureLayouts() throws {
        try start()
        var app = launch(["-PlainOpen", pages])
        _ = app.webViews.staticTexts["Long Read"].waitForExistence(timeout: 15)
        pause(2.5)
        shot("10-strip")
        app.terminate()

        app = launch(["-PlainOpen", pages, "-PlainTabLayout", "left"])
        _ = app.webViews.staticTexts["Long Read"].waitForExistence(timeout: 15)
        pause(2.5)
        shot("11-rail")
        app.terminate()

        app = launch(["-PlainOpen", pages, "-PlainSplit"])
        _ = app.webViews.firstMatch.waitForExistence(timeout: 15)
        pause(3)
        shot("12-split")
        app.terminate()

        app = launch(["-PlainOpen", "http://" + server.address("/article"), "-PlainSidePane", "reader"])
        _ = app.webViews.firstMatch.waitForExistence(timeout: 15)
        pause(6)
        shot("13-side-pane")
    }

    /// An http page (the test server's: "Not Secure") with the side pane open at two widths. The
    /// pane squeezes the page's column, so the address pill shows its short "Not Secure"; the
    /// device matrix's portrait iPad rows capture it there.
    func testCaptureSidePaneInsecurePill() throws {
        try start()
        for width in ["narrow", "wide"] {
            let app = launch(["-PlainOpen", "http://" + server.address("/article"), "-PlainSidePane", "reader",
                              "-PlainSidePaneWidth", width])
            _ = app.webViews.firstMatch.waitForExistence(timeout: 15)
            pause(4)
            shot("14-side-pane-http-\(width)")
            app.terminate()
        }
    }

    /// The first-run intro and the launch splash.
    func testCaptureIntroAndSplash() throws {
        try start()
        let intro = XCUIApplication.isolated()
        intro.launchArguments += ["-PlainShowIntro"]
        intro.launch()
        pause(3)
        shot("20-intro")
        intro.terminate()

        let splash = XCUIApplication.introSeen()
        splash.launchArguments += ["-PlainSplash", "-PlainSplashHold", "10"]
        splash.launch()
        pause(1)
        shot("21-launch-splash")
    }

    /// Closes the search sheet: its handle (bottom pill) or Cancel (top bar), else Command-period.
    private func closeSearch(_ app: XCUIApplication) {
        let close = app.buttons["search.close"]
        let cancel = app.buttons["search.cancel"]
        if close.exists, close.isHittable { close.tap() } else if cancel.exists, cancel.isHittable { cancel.tap() } else {
            app.typeKey(".", modifierFlags: .command)
        }
        pause(1.2)
    }

    private func dismiss(_ app: XCUIApplication) {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.95)).tap()
        pause(1)
    }

    private func pause(_ seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "\(tag)-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
