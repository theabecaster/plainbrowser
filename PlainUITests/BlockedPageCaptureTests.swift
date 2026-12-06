import XCTest

/// A page Plain's pages list blocks (a `$document` rule; WebKit error 104): the error page says
/// so with Go Back and Open Anyway, and Open Anyway opens it (docs/decisions.md, "Open Anyway on a
/// page Plain blocked"). Shots for the device matrix: `blocked-page`, `blocked-page-opened`.
@MainActor
final class BlockedPageCaptureTests: XCTestCase {
    private var server: TestServer!

    func testCaptureBlockedPage() throws {
        continueAfterFailure = false
        server = try TestServer()
        try server.start()
        addTeardownBlock { [server] in server?.stop() }
        let app = XCUIApplication.isolated()
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText(server.address("/a") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitForExistence(timeout: 20))

        // A fresh simulator compiles the lists at first launch: until the pages list is in, the
        // page still opens, so try again until it is blocked.
        let message = app.staticTexts["Plain's ad and tracker blocking stopped this page."]
        for _ in 0..<8 where !message.exists {
            type(server.address("/_meetups/r.php?click_id=1"), in: app)
            if message.waitForExistence(timeout: 6) { break }
            Thread.sleep(forTimeInterval: 3)
        }
        XCTAssertTrue(message.exists)
        XCTAssertEqual(app.buttons["pageState.button"].label, "Go Back")
        XCTAssertEqual(app.buttons["pageState.secondary"].label, "Open Anyway")
        Thread.sleep(forTimeInterval: 1)
        shot("blocked-page")

        // Go Back: Page A again, as it was.
        app.buttons["pageState.button"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitForExistence(timeout: 5))
        XCTAssertFalse(message.exists)

        type(server.address("/_meetups/r.php?click_id=1"), in: app)
        XCTAssertTrue(message.waitForExistence(timeout: 10))
        app.buttons["pageState.secondary"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Ad Landing"].waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 1)
        shot("blocked-page-opened")
    }

    /// Types `address` into the address field and goes: the pill opens the field where the
    /// field isn't already showing (wide screens show it).
    private func type(_ address: String, in app: XCUIApplication) {
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            let pill = app.buttons["addressPill"]
            if pill.waitForExistence(timeout: 3) { pill.tap() } else { field.tap() }
            XCTAssertTrue(field.waitForExistence(timeout: 3))
        }
        field.typeText(address + "\n")
    }

    /// Every screen, named `<name>-<width>x<height>` when there is more than one (the Duo). On a
    /// real Duo only the screen in use can be captured (the other is off), so a device run takes
    /// the main screen alone; simulators keep both.
    private func shot(_ name: String) {
        #if targetEnvironment(simulator)
        let screens = XCUIScreen.screens
        #else
        let screens = [XCUIScreen.main]
        #endif
        for screen in screens {
            let image = screen.screenshot()
            let size = image.image.size
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = screens.count > 1 ? "\(name)-\(Int(size.width))x\(Int(size.height))" : name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
