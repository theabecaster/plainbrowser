import XCTest

/// Screenshots of the side pane's header against the status items (owner, 2026-12-09, Duo inner
/// screen, landscape: "the side pane top bar wastes too much space; it should be on the same line
/// as the address bar"): every section at Narrow and Half, the keyboard up, the whole width and
/// back, a private tab, the rail instead of the strip, right-to-left, the largest text the header
/// takes, and frame strips of the pane opening, a rest change, and closing. The frame strips of
/// opening and closing with a 300 ms stall are their own test, so each test stays inside XCTest's
/// 5-minute limit. For design review, not a test of behavior: both skip themselves unless
/// `PLAIN_CAPTURE=1` reaches the runner (`TEST_RUNNER_PLAIN_CAPTURE=1`), and on screens without
/// the pane. The matrix command runs both:
/// `scripts/matrix.sh --rows duo-inner,duo-inner-portrait,ipad-pro-land -only-testing:PlainUITests/SidePaneTopCaptureTests`.
@MainActor
final class SidePaneTopCaptureTests: XCTestCase {
    private var tag = "pane"
    private var server: TestServer!

    override func setUp() async throws {
        continueAfterFailure = true
    }

    override func tearDown() async throws {
        server?.stop()
    }

    func testCaptureSidePaneTop() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        try skipUnlessAWideWindowIsPossible()
        tag = environment["PLAIN_CAPTURE_TAG"] ?? "pane"
        server = try TestServer()
        try server.start()

        // Every section at Narrow and Half, the keyboard, the whole width, a private tab.
        var app = launch()
        guard openPane(app) else { throw XCTSkip("no side pane on this screen") }
        for section in ["reader", "find", "history", "messages"] { pick(section, app, shot: "1-narrow-\(section)") }
        let half = setWidth("half", app)
        if half {
            for section in ["messages", "history", "reader", "find"] { pick(section, app, shot: "2-half-\(section)") }
            let field = app.descendants(matching: .any)["sidePane.findField"]
            if field.waitFor(timeout: 2) {
                field.tap()
                field.typeText("paragraph")
                pause(1.5)
                shot("2-half-find-keyboard")
                app.buttons["sidePane.close"].firstMatch.tap()
                pause(1)
                openPane(app)
            }
        }
        let expand = app.buttons["sidePane.expand"]
        if expand.waitFor(timeout: 2) {
            expand.tap()
            pause(1.5)
            shot("3-full-width")
            expand.tap()
            pause(1.5)
            shot("3-back-beside")
        }
        // A private tab: the band and the strip Night, the pane Paper.
        app.buttons["tabs"].firstMatch.press(forDuration: 1.0)
        let newPrivate = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "New Private Tab")).firstMatch
        if newPrivate.waitFor(timeout: 3) {
            newPrivate.tap()
            pause(1.5)
            shot("4-private-start")
            app.go(to: server.address("/long"), heading: "Long Read")
            pause(1)
            shot("4-private-page")
        }
        app.terminate()

        // The rail instead of the strip.
        app = launch(["-PlainTabLayout", "left"])
        if openPane(app) {
            shot("5-rail-narrow")
            if setWidth("half", app) { shot("5-rail-half") }
        }
        app.terminate()

        // Right-to-left: the pane at the left edge, mirrored inside.
        app = launch(["-AppleTextDirection", "YES", "-NSForceRightToLeftWritingDirection", "YES"])
        if openPane(app) {
            shot("6-rtl-narrow")
            if setWidth("half", app) { shot("6-rtl-half") }
        }
        app.terminate()

        // The largest text the header takes (its glyphs stop growing at XXXL).
        app = launch(["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"])
        if openPane(app) {
            pick("messages", app, shot: "7-ax3-narrow-messages")
            if setWidth("half", app) { pick("messages", app, shot: "7-ax3-half-messages") }
        }
        app.terminate()

        // Frame strips at a twentieth of the speed: the pane opening at Narrow, Half (the double
        // tap on the handle) back to Narrow, and closing.
        // Opened by its key (⌃⌘S), so no sheet's dismissal runs slowed before the slide.
        app = launch(["-PlainAnimationSpeed", "0.05"])
        app.go(to: server.address("/long"), heading: "Long Read")
        pause(2)
        if app.buttons["more"].firstMatch.exists {
            app.typeKey("s", modifierFlags: [.control, .command])
            for frame in 0..<10 { shot(String(format: "8-open-%02d", frame), every: 0.2) }
            pause(8)
            if setWidth("half", app, settle: 0) {
                for frame in 0..<10 { shot(String(format: "9-to-half-%02d", frame), every: 0.25) }
                pause(8)
            }
            let divider = app.descendants(matching: .any)["sidePane.divider"]
            if divider.exists {
                divider.doubleTap()
                for frame in 0..<10 { shot(String(format: "10-to-narrow-%02d", frame), every: 0.25) }
                pause(8)
            }
            app.typeKey("s", modifierFlags: [.control, .command])
            for frame in 0..<10 { shot(String(format: "11-close-%02d", frame), every: 0.2) }
            pause(8)
        }
        app.terminate()
    }

    func testCaptureSidePaneSlideStrips() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        try skipUnlessAWideWindowIsPossible()
        tag = environment["PLAIN_CAPTURE_TAG"] ?? "pane"
        server = try TestServer()
        try server.start()

        // Open and close at a twentieth of the speed with a 300 ms stall mid-slide. The page comes
        // from `-PlainOpen`, and the app opens the pane about 4 s after launch (`-PlainSidePane`)
        // and closes it 14 s after the open (`-PlainSidePaneCloseAfter`), so the shots run through
        // both slides with no XCUITest step waiting for the app to go idle.
        let app = launch([
            "-PlainAnimationSpeed", "0.05",
            "-PlainStallSlide", "300",
            "-PlainOpen", "http://" + server.address("/long"),
            "-PlainSidePane", "history",
            "-PlainSidePaneCloseAfter", "14",
        ])
        for frame in 0..<40 { shot(String(format: "12-open-stall-%02d", frame), every: 0.3) }
        for frame in 0..<50 { shot(String(format: "13-close-stall-%02d", frame), every: 0.3) }
        app.terminate()
    }

    private func launch(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainSeedHistory", "-PlainMessagesDesign", "standard"] + arguments
        app.launch()
        if ProcessInfo.processInfo.environment["PLAIN_MATRIX_ORIENTATION"] == "landscape" {
            XCUIDevice.shared.orientation = .landscapeLeft
        }
        // A relaunch may come back with the page and the pane (the scene keeps them).
        XCTAssertTrue(app.waitForFirstScreen())
        return app
    }

    /// A long page with the pane open beside it (More, Show Side Pane), at rest. False where the
    /// pane can't show (a phone, the outer screen).
    @discardableResult
    private func openPane(_ app: XCUIApplication) -> Bool {
        if !app.webViews.staticTexts["Long Read"].exists { app.go(to: server.address("/long"), heading: "Long Read") }
        // With the rail More is in the sidebar: Show Side Pane's key there.
        let more = app.buttons["more"].firstMatch
        if more.exists {
            more.tap()
            let show = app.buttons["menu.sidePane"]
            guard show.waitFor(timeout: 3), show.label != "Hide Side Pane" else {
                more.tap()
                return false
            }
            show.tap()
        } else {
            app.typeKey("s", modifierFlags: [.control, .command])
        }
        let pane = app.otherElements["sidePane"]
        guard pane.waitFor(timeout: 5) else { return false }
        pane.waitForStableFrame()
        pause(1)
        return true
    }

    private func pick(_ section: String, _ app: XCUIApplication, shot name: String) {
        let segment = app.buttons["sidePane.section.\(section)"].firstMatch
        guard segment.waitFor(timeout: 3) else { return }
        segment.tap()
        pause(1.5)
        shot(name)
    }

    /// The handle's menu: `rest` (narrow, half, full). False where the rest is not offered.
    @discardableResult
    private func setWidth(_ rest: String, _ app: XCUIApplication, settle: TimeInterval = 1.5) -> Bool {
        let divider = app.descendants(matching: .any)["sidePane.divider"]
        guard divider.waitFor(timeout: 3) else { return false }
        divider.press(forDuration: 1.0)
        let item = app.buttons["menu.sidePaneWidth.\(rest)"]
        guard item.waitFor(timeout: 3) else {
            app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).tap()
            return false
        }
        item.tap()
        if settle > 0 { pause(settle) }
        return true
    }

    private func shot(_ name: String, every interval: TimeInterval = 0) {
        attachEveryScreen("\(tag)-\(name)")
        if interval > 0 { pause(interval) }
    }
}
