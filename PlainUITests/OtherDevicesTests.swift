import XCTest

/// Tabs on the user's other devices (iCloud sync, docs/decisions.md): the tabs menu lists them by
/// device, a tap opens the page here in a new tab, and private mode never offers them. The other
/// devices come from `-PlainFakeOtherDevices` (no iCloud in tests).
@MainActor
final class OtherDevicesTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ arguments: [String] = []) throws -> XCUIApplication {
        continueAfterFailure = false
        server = try TestServer()
        try server.start()
        addTeardownBlock { [server] in server?.stop() }
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainFakeOtherDevices", "-PlainUITestNoMenuDrag"] + arguments
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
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
    }

    private func openTabsMenu(_ app: XCUIApplication) {
        let tabs = app.buttons["tabs"]
        XCTAssertTrue(tabs.waitForExistence(timeout: 3))
        tabs.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["menu.newTab"].waitForExistence(timeout: 3), "the tabs menu opened")
    }

    func testTheTabsMenuListsOtherDevicesAndOpensTheirTabsHere() throws {
        let app = try launch()
        go(app, to: "/a", heading: "Page A")
        openTabsMenu(app)
        let pad = app.buttons["otherDevice.0"]
        XCTAssertTrue(pad.waitForExistence(timeout: 3), "the newest device is listed")
        XCTAssertTrue(pad.label.contains("Abe's iPad"))
        XCTAssertTrue(app.buttons["otherDevice.1"].exists, "every fresh device is listed")
        pad.tap()
        let tab = app.buttons.matching(identifier: "otherDeviceTab").firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 3), "the device's tabs show")
        XCTAssertTrue(tab.label.hasPrefix("Liquid glass"), "most recent first: \(tab.label)")
        tab.tap()
        // A new tab here, on that page; the page it came from stays a tab of its own.
        let pill = app.buttons["addressPill"]
        let opened = NSPredicate(format: "value CONTAINS[c] 'wikipedia.org/wiki/Liquid_glass'")
        XCTAssertTrue(pill.wait(for: opened, timeout: 5), "the page opened here: \(String(describing: pill.value))")
    }

    func testPrivateModeNeverOffersThem() throws {
        let app = try launch()
        go(app, to: "/a", heading: "Page A")
        openTabsMenu(app)
        XCTAssertTrue(app.buttons["otherDevice.0"].waitForExistence(timeout: 3))
        app.buttons["menu.newPrivateTab"].tap()
        go(app, to: "/b", heading: "Page B")
        openTabsMenu(app)
        XCTAssertFalse(app.buttons["otherDevice.0"].waitForExistence(timeout: 1.5), "private mode lists no other devices")
    }
}

private extension XCUIElement {
    func wait(for predicate: NSPredicate, timeout: TimeInterval) -> Bool {
        XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: self)], timeout: timeout) == .completed
    }
}
