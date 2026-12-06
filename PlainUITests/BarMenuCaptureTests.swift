import XCTest

/// Captures for the bar buttons' long-press menus over body text: "+" and Tabs lift only their own
/// round slot on Paper, with no blurred rectangle and none of the glow under the bar. Not a test of
/// behavior: it skips unless `PLAIN_CAPTURE=1` reaches the runner.
@MainActor
final class BarMenuCaptureTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = false
        server = try startTestServer()
    }

    func testCaptureBarMenuLift() {
        let app = XCUIApplication.isolated()
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].firstMatch.tap()
            XCTAssertTrue(field.waitFor(timeout: 2))
        }
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 15))
        pause(1)
        for kind in ["newTab", "tabs"] {
            let button = app.buttons[kind].firstMatch
            guard button.waitFor(timeout: 3), button.isHittable else { continue }
            button.press(forDuration: 1.0)
            pause(1.2)
            attachMainScreen("barmenu-lift-\(kind)")
            app.tapOutsideOverlay()
            pause(1)
        }
    }
}
