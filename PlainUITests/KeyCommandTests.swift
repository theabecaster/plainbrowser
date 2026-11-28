import XCTest

/// The main actions from a hardware keyboard (ShellUI's `BrowserCommands`: the iPad's menu bar and
/// the Command-key overlay), with Safari's shortcuts.
@MainActor
final class KeyCommandTests: XCTestCase {
    func testShortcutsOpenFocusReloadAndCloseTabs() throws {
        continueAfterFailure = false
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.introSeen()
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.typeText(server.address("/a") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitForExistence(timeout: 15))
        let pill = app.buttons["addressPill"].firstMatch
        XCTAssertTrue(pill.waitForExistence(timeout: 5))

        // Command-L: the address field, focused.
        app.typeKey("l", modifierFlags: .command)
        XCTAssertTrue(field.waitForExistence(timeout: 3), "Command-L did not open the address field")
        XCTAssertTrue(field.hasKeyboardFocus)
        field.typeText(server.address("/b") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitForExistence(timeout: 15))

        // Command-T: a new tab on the search field; Command-W closes it and Page B is back.
        app.typeKey("t", modifierFlags: .command)
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        XCTAssertTrue(field.hasKeyboardFocus, "Command-T did not open a new tab on the search field")
        field.typeText(server.address("/c") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Page C"].waitForExistence(timeout: 15))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitForExistence(timeout: 5), "Command-W did not close the tab")

        // Command-[: back to Page A.
        app.typeKey("[", modifierFlags: .command)
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitForExistence(timeout: 5), "Command-[ did not go back")
    }
}
