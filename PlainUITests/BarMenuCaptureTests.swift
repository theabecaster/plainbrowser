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
        server = try TestServer()
        try server.start()
        addTeardownBlock { [server] in server?.stop() }
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func pause(_ seconds: Double) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    func testCaptureBarMenuLift() {
        let app = XCUIApplication.isolated()
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].firstMatch.tap()
            XCTAssertTrue(field.waitForExistence(timeout: 2))
        }
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitForExistence(timeout: 15))
        pause(1)
        for kind in ["newTab", "tabs"] {
            let button = app.buttons[kind].firstMatch
            guard button.waitForExistence(timeout: 3), button.isHittable else { continue }
            button.press(forDuration: 1.0)
            pause(1.2)
            shot("barmenu-lift-\(kind)")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)).tap()
            pause(1)
        }
    }
}
