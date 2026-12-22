import XCTest

/// The remembered page held over a slow relaunch (fix-relaunch-white), for the matrix's sheets:
/// the picture at first, eased back past 3 s while the page is still coming (5 s late), then the
/// live page. Every screen is attached (the Duo's inner one is not `main` while it is open).
@MainActor
final class RelaunchHoldCaptureTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ arguments: [String]) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil { server = try startTestServer() }
        let app = XCUIApplication.introSeen()
        app.launchArguments += arguments
        app.launch()
        return app
    }

    func testCaptureSlowRelaunch() throws {
        var app = try launch(["-PlainTestStore", "-PlainResetStore"])
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        if !field.hasKeyboardFocus { app.buttons["addressPill"].tap() }
        field.typeText(server.address("/launch-slow") + "\n")
        app.waitForPage("Launch Page")
        XCUIApplication.leaveForAnotherApp()
        // The picture has up to 2 s to come back, then is encoded and written.
        pause(3)
        app.terminate()

        app = try launch(["-PlainTestStore"])
        let start = Date()
        shot("relaunch-1-picture")
        while Date().timeIntervalSince(start) < 3.8 { pause(0.2) }
        shot("relaunch-2-eased")
        pause(0.5)
        shot("relaunch-3-eased-later")
        app.waitForPage("Launch Page", timeout: 15)
        pause(0.6)
        shot("relaunch-4-page")
    }

    private func shot(_ name: String) {
        for screen in XCUIScreen.screens {
            let image = screen.screenshot()
            let size = image.image.size
            let suffix = XCUIScreen.screens.count > 1 ? "-\(Int(size.width))x\(Int(size.height))" : ""
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = "\(name)\(suffix)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
