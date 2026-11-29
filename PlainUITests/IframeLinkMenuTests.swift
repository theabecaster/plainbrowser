import XCTest

/// The link menu's image items (Save Image, Copy Image) with real presses: on a picture inside an
/// iframe, and on a page that dispatches presses of its own to hide them. The simulator's
/// synthesized long press doesn't always open WebKit's link menu; then a test skips (the logic
/// is covered by WebEngineTests' `CompletenessTests`).
@MainActor
final class IframeLinkMenuTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ extra: [String] = []) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil {
            server = try TestServer()
            try server.start()
            addTeardownBlock { [server] in server?.stop() }
        }
        let app = XCUIApplication.isolated()
        app.launchArguments += extra
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitForExistence(timeout: 5))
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
        // The picture and the iframe load after the heading.
        Thread.sleep(forTimeInterval: 1)
    }

    /// Long-presses the picture named `label` and waits for the link menu (its Copy Link item).
    /// Skips when the simulator's long press didn't open it.
    private func openMenu(on label: String, in app: XCUIApplication) throws {
        let image = app.webViews.images[label]
        let target = image.waitForExistence(timeout: 3) ? image : app.webViews.links.firstMatch
        // The synthesized long press misses now and then: one more try before skipping.
        for _ in 0..<2 {
            target.press(forDuration: 1.2)
            if app.buttons["linkMenu.copyLink"].waitForExistence(timeout: 6) { return }
        }
        throw XCTSkip("the link menu didn't open on this simulator")
    }

    /// A linked picture inside an iframe gets Copy Image, as one in the page itself does.
    func testImageInAnIframeHasImageItems() throws {
        let app = try launch()
        go(app, to: "/framed-photo", heading: "Framed Photo")
        try openMenu(on: "Framed sunset", in: app)
        XCTAssertTrue(app.buttons["linkMenu.copyImage"].exists, "the iframe's picture has the image items")
        shot("f1-iframe-image-menu")
    }

    /// A page that dispatches a press of its own after the real one can't hide the image items.
    func testDispatchedPressesCannotHideImageItems() throws {
        let app = try launch()
        go(app, to: "/photo-decoy", heading: "Photo Decoy")
        try openMenu(on: "Decoy sunset", in: app)
        XCTAssertTrue(app.buttons["linkMenu.copyImage"].exists, "the page's own press didn't count")
        shot("f2-decoy-image-menu")
    }

    /// The control: with dispatched presses counted (`-PlainSyntheticPresses`, tests only), the
    /// same page does hide them, so the test above checks the real-press rule and nothing else.
    func testDispatchedPressesCountOnlyWithTheTestFlag() throws {
        let app = try launch(["-PlainSyntheticPresses"])
        go(app, to: "/photo-decoy", heading: "Photo Decoy")
        try openMenu(on: "Decoy sunset", in: app)
        XCTAssertFalse(app.buttons["linkMenu.copyImage"].exists, "with the flag, the page's press moved it off the image")
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
