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
            server = try startTestServer()
        }
        let app = XCUIApplication.isolated()
        // No link drag under the menu: its paused lift keeps UIKit's animation open while the
        // menu shows, and XCUITest then waits 60 s before each step (docs/decisions.md, "UI test
        // idle stalls"). The menu's items don't depend on the drag.
        app.launchArguments += ["-PlainUITestNoMenuDrag"] + extra
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
        return app
    }

    private func go(_ app: XCUIApplication, to path: String, heading: String) {
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].tap()
            XCTAssertTrue(field.waitFor(timeout: 2))
        }
        field.typeText(server.address(path) + "\n")
        XCTAssertTrue(app.webViews.staticTexts[heading].waitFor(timeout: 10), "page \"\(heading)\" did not show")
        // The picture and the iframe load after the heading.
        Thread.sleep(forTimeInterval: 1)
    }

    /// Long-presses the picture named `label` and waits for the link menu (its Copy Link item).
    /// Fails when two long presses didn't open it: a menu that never opens is a regression, not a
    /// reason to skip (a skip here once hid every check below).
    private func openMenu(on label: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) throws {
        let image = app.webViews.images[label]
        let target = image.waitFor(timeout: 3) ? image : app.webViews.links.firstMatch
        // The synthesized long press misses now and then: one more try before failing.
        for _ in 0..<2 {
            target.press(forDuration: 1.2)
            if app.buttons["linkMenu.copyLink"].waitFor(timeout: 6) { return }
        }
        XCTFail("the link menu didn't open after two long presses on \(label)", file: file, line: line)
    }

    /// A linked picture inside an iframe gets Copy Image, as one in the page itself does.
    func testImageInAnIframeHasImageItems() throws {
        let app = try launch()
        go(app, to: "/framed-photo", heading: "Framed Photo")
        try openMenu(on: "Framed sunset", in: app)
        XCTAssertTrue(app.buttons["linkMenu.copyImage"].exists, "the iframe's picture has the image items")
        attachMainScreen("f1-iframe-image-menu")
    }

    /// A page that dispatches a press of its own after the real one can't hide the image items.
    func testDispatchedPressesCannotHideImageItems() throws {
        let app = try launch()
        go(app, to: "/photo-decoy", heading: "Photo Decoy")
        try openMenu(on: "Decoy sunset", in: app)
        XCTAssertTrue(app.buttons["linkMenu.copyImage"].exists, "the page's own press didn't count")
        attachMainScreen("f2-decoy-image-menu")
    }

    /// The control: with dispatched presses counted (`-PlainSyntheticPresses`, tests only), the
    /// same page does hide them, so the test above checks the real-press rule and nothing else.
    func testDispatchedPressesCountOnlyWithTheTestFlag() throws {
        let app = try launch(["-PlainSyntheticPresses"])
        go(app, to: "/photo-decoy", heading: "Photo Decoy")
        try openMenu(on: "Decoy sunset", in: app)
        XCTAssertFalse(app.buttons["linkMenu.copyImage"].exists, "with the flag, the page's press moved it off the image")
    }

}
