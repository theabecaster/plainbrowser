import UIKit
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

    /// Command-F over the switcher is Search Tabs (the ⌘ overlay names it so there): the sheet
    /// opens with its field; on a page Command-F stays Find on Page.
    func testCommandFSearchesTabsOverTheSwitcher() throws {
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
        app.typeKey("t", modifierFlags: .command)
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        field.typeText(server.address("/b") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitForExistence(timeout: 15))

        app.typeKey("\\", modifierFlags: [.command, .shift])
        XCTAssertTrue(app.scrollViews["tabGallery"].waitForExistence(timeout: 4), "Shift-Command-\\ did not open the switcher")
        Thread.sleep(forTimeInterval: 1)
        app.typeKey("f", modifierFlags: .command)
        XCTAssertTrue(app.otherElements["tabSearchSheet"].waitForExistence(timeout: 4), "Command-F did not open Search Tabs")
        let search = app.searchFields["tabSearchField"]
        XCTAssertTrue(search.waitForExistence(timeout: 3))
        search.typeText("test a")
        XCTAssertTrue(app.buttons.matching(identifier: "tabSearch.open").firstMatch.waitForExistence(timeout: 3))
    }

    /// Option-Command-W is Close Other Tabs, as in Safari: it asks with the count, and Command-Z
    /// brings the whole batch back.
    func testOptionCommandWClosesOtherTabsAndCommandZBringsThemBack() throws {
        continueAfterFailure = false
        // On the iPhone simulator XCUITest's typed ⌥⌘W reached no key command (2026-12-01; no
        // ⌥ key had a test before); a hardware keyboard on an iPhone is a device-pass check
        // (docs/polish-backlog.md). The iPad, which has the menu bar, passes.
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "⌥ keys are checked on an iPad")
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.isolated()
        app.launchArguments += [
            "-PlainInMemoryStore", "-PlainOpen", ["/a", "/b", "/c"].map { "http://" + server.address($0) }.joined(separator: ","),
        ]
        app.launch()
        XCTAssertTrue(app.webViews.staticTexts["Page C"].waitForExistence(timeout: 20))
        try app.typeKeyReachingPlain("w", modifierFlags: [.command, .option])
        let confirm = app.buttons["confirm.closeOtherTabs"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 3), "Option-Command-W did not ask")
        XCTAssertEqual(confirm.label, "Close 2 Other Tabs")
        confirm.tap()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.webViews.staticTexts["Page C"].waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 0.6)
        try app.typeKeyReachingPlain("z", modifierFlags: .command)
        app.buttons["tabs"].tap()
        let gallery = app.scrollViews["tabGallery"]
        XCTAssertTrue(gallery.waitForExistence(timeout: 3))
        let three = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "3 tabs"), object: gallery)
        XCTAssertEqual(XCTWaiter.wait(for: [three], timeout: 4), .completed, "Command-Z brought back \(String(describing: gallery.value))")
    }
}
