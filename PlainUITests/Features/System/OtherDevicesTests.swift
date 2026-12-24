import XCTest

/// Tabs on the user's other devices (iCloud sync, docs/decisions.md): the tabs menu lists them by
/// device, a tap opens the page here in a new tab, and private mode never offers them. The other
/// devices come from `-PlainFakeOtherDevices` (no iCloud in tests).
@MainActor
final class OtherDevicesTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ arguments: [String] = []) throws -> XCUIApplication {
        continueAfterFailure = false
        server = try startTestServer()
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainFakeOtherDevices", "-PlainUITestNoMenuDrag"] + arguments
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        return app
    }

    private func openTabsMenu(_ app: XCUIApplication) {
        app.openTabsMenu()
        XCTAssertTrue(app.buttons["menu.newTab"].waitFor(timeout: 3), "the tabs menu opened")
    }

    func testTheTabsMenuListsOtherDevicesAndOpensTheirTabsHere() throws {
        let app = try launch()
        app.go(to: server.address("/a"), heading: "Page A")
        openTabsMenu(app)
        let pad = app.buttons["otherDevice.0"]
        XCTAssertTrue(pad.waitFor(timeout: 3), "the newest device is listed")
        XCTAssertTrue(pad.label.contains("Abe's iPad"))
        XCTAssertTrue(app.buttons["otherDevice.1"].exists, "every fresh device is listed")
        pad.tap()
        let tab = app.buttons.matching(identifier: "otherDeviceTab").firstMatch
        XCTAssertTrue(tab.waitFor(timeout: 3), "the device's tabs show")
        XCTAssertTrue(tab.label.hasPrefix("Liquid glass"), "most recent first: \(tab.label)")
        tab.tap()
        // A new tab here, on that page; the page it came from stays a tab of its own.
        let pill = app.buttons["addressPill"]
        let opened = NSPredicate(format: "value CONTAINS[c] 'wikipedia.org/wiki/Liquid_glass'")
        XCTAssertTrue(pill.wait(for: opened, timeout: 5), "the page opened here: \(String(describing: pill.value))")
    }

    func testPrivateModeNeverOffersThem() throws {
        let app = try launch()
        app.go(to: server.address("/a"), heading: "Page A")
        openTabsMenu(app)
        XCTAssertTrue(app.buttons["otherDevice.0"].waitFor(timeout: 3))
        app.buttons["menu.newPrivateTab"].tap()
        app.go(to: server.address("/b"), heading: "Page B")
        openTabsMenu(app)
        XCTAssertFalse(app.buttons["otherDevice.0"].waitFor(timeout: 1.5), "private mode lists no other devices")
    }

    /// The switcher's More shows whenever its menu has an item (docs/state-rules.md): with two
    /// profiles, one card and nothing closed or archived, On Other Devices is its only item.
    func testTheSwitchersMoreShowsForOtherDevicesAlone() throws {
        let app = try launch()
        app.go(to: server.address("/a"), heading: "Page A")
        app.openSwitcher()
        XCTAssertTrue(app.scrollViews["tabGallery"].waitFor(timeout: 3))
        // A second profile, from More while Personal is the only one.
        app.buttons["galleryMenu"].tap()
        let newProfile = app.buttons["gallery.newProfile"]
        XCTAssertTrue(newProfile.waitFor(timeout: 3), "More offers New Profile with Personal alone")
        newProfile.tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitFor(timeout: 3))
        alert.textFields.firstMatch.typeText("Work\n")
        // Back to Personal's list: one card, nothing closed, no archive.
        let profile = app.buttons["galleryProfile"]
        XCTAssertTrue(profile.waitFor(timeout: 3), "the switcher shows with two profiles")
        profile.tap()
        let personal = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Personal")).firstMatch
        XCTAssertTrue(personal.waitFor(timeout: 3))
        personal.tap()
        XCTAssertTrue(profile.waitForLabel("Profile: Personal", timeout: 3), "Personal's list: \(profile.label)")
        let more = app.buttons["galleryMenu"]
        XCTAssertTrue(more.waitFor(timeout: 3), "More shows: On Other Devices is in it")
        attachMainScreen("switcher-more-other-devices")
        more.tap()
        XCTAssertTrue(app.buttons["otherDevice.0"].waitFor(timeout: 3), "its menu lists the other devices")
        for item in ["gallery.searchTabs", "gallery.archive", "gallery.newProfile", "gallery.closeAll"] {
            XCTAssertFalse(app.buttons[item].exists, "\(item): On Other Devices is More's only item here")
        }
        XCTAssertFalse(app.buttons["Reopen Closed Tab"].exists, "nothing was closed")
        attachMainScreen("switcher-more-other-devices-menu")
    }
}

private extension XCUIElement {
    func wait(for predicate: NSPredicate, timeout: TimeInterval) -> Bool {
        fastWait(for: [XCTNSPredicateExpectation(predicate: predicate, object: self)], timeout: timeout) == .completed
    }

    func waitForLabel(_ label: String, timeout: TimeInterval) -> Bool {
        wait(for: NSPredicate(format: "label == %@", label), timeout: timeout)
    }
}
