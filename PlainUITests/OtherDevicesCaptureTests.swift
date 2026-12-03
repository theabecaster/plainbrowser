import XCTest

/// Captures of "On Other Devices" (iCloud sync): the tabs menu with its section, a device's
/// submenu, and the switcher's More menu. The devices come from `-PlainFakeOtherDevices`. Not a
/// test of behavior: it skips unless `PLAIN_CAPTURE=1` reaches the runner.
@MainActor
final class OtherDevicesCaptureTests: XCTestCase {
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

    func testCaptureOtherDevices() {
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainFakeOtherDevices", "-PlainUITestNoMenuDrag"]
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
        let tabs = app.buttons["tabs"].firstMatch
        if tabs.waitForExistence(timeout: 3), tabs.isHittable {
            tabs.press(forDuration: 1.0)
            pause(1.2)
            shot("otherdevices-tabsmenu")
            let pad = app.buttons["otherDevice.0"]
            if pad.waitForExistence(timeout: 3) {
                pad.tap()
                pause(1.2)
                shot("otherdevices-device")
            }
            app.tapOutsideOverlay()
            pause(1)
        }
        // The switcher's More menu.
        for _ in 0..<2 where !app.scrollViews["tabGallery"].exists {
            if tabs.exists, tabs.isHittable { tabs.tap() }
            _ = app.scrollViews["tabGallery"].waitForExistence(timeout: 3)
        }
        let more = app.buttons["galleryMenu"].firstMatch
        if more.waitForExistence(timeout: 3) {
            more.tap()
            pause(1.2)
            shot("otherdevices-switchermore")
            app.tapOutsideOverlay()
        }
    }
}
