import UIKit
import XCTest

/// The main actions from a hardware keyboard (ShellUI's `BrowserCommands`: the iPad's menu bar and
/// the Command-key overlay), with Safari's shortcuts.
@MainActor
final class KeyCommandTests: XCTestCase {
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
        XCTAssertTrue(field.waitFor(timeout: 10))
        field.typeText(server.address("/a") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 15))
        try app.typeKeyReachingPlain("t", modifierFlags: .command)
        XCTAssertTrue(field.waitFor(timeout: 3))
        field.typeText(server.address("/b") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 15))

        try app.typeKeyReachingPlain("\\", modifierFlags: [.command, .shift])
        XCTAssertTrue(app.scrollViews["tabGallery"].waitFor(timeout: 4), "Shift-Command-\\ did not open the switcher")
        // The switcher's zoom lands before it takes keys; nothing shows when.
        pause(1)
        try app.typeKeyReachingPlain("f", modifierFlags: .command)
        XCTAssertTrue(app.otherElements["tabSearchSheet"].waitFor(timeout: 4), "Command-F did not open Search Tabs")
        let search = app.searchFields["tabSearchField"]
        XCTAssertTrue(search.waitFor(timeout: 3))
        search.typeText("test a")
        XCTAssertTrue(app.buttons.matching(identifier: "tabSearch.open").firstMatch.waitFor(timeout: 3))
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
        XCTAssertTrue(app.webViews.staticTexts["Page C"].waitFor(timeout: 20))
        try app.typeKeyReachingPlain("w", modifierFlags: [.command, .option])
        let confirm = app.buttons["confirm.closeOtherTabs"].firstMatch
        XCTAssertTrue(confirm.waitFor(timeout: 3), "Option-Command-W did not ask")
        XCTAssertEqual(confirm.label, "Close 2 Other Tabs")
        confirm.tap()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.webViews.staticTexts["Page C"].waitFor(timeout: 5))
        // The close reaches the undo stack before Command-Z; nothing shows when.
        pause(0.6)
        try app.typeKeyReachingPlain("z", modifierFlags: .command)
        app.openSwitcher()
        let gallery = app.scrollViews["tabGallery"]
        XCTAssertTrue(gallery.waitFor(timeout: 3))
        let three = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "3 tabs"), object: gallery)
        XCTAssertEqual(fastWait(for: [three], timeout: 4), .completed, "Command-Z brought back \(String(describing: gallery.value))")
    }
}
