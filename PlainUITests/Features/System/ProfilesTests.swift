import XCTest

/// Profiles end to end (docs/decisions.md, "Profiles, no tab groups"): New Profile from the
/// gallery, a profile's own logins (a cookie set in Personal is not in Work), switching lists
/// from the switcher, rename, delete after one confirmation, and a profile back after a relaunch.
/// Every launch is isolated: the profiles' website data stores are throwaway ones the test run
/// records and removes.
@MainActor
final class ProfilesTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ arguments: [String] = ["-PlainInMemoryStore"]) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil {
            server = try startTestServer()
        }
        let app = XCUIApplication.isolated()
        app.launchArguments += arguments
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        XCTAssertTrue(app.waitForStoreReady())
        return app
    }


    private func openGallery(_ app: XCUIApplication) -> XCUIElement {
        app.openSwitcher()
        let gallery = app.scrollViews["tabGallery"]
        XCTAssertTrue(gallery.waitFor(timeout: 3))
        return gallery
    }

    private func pick(_ app: XCUIApplication, _ item: String, file: StaticString = #filePath, line: UInt = #line) {
        let action = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", item)).firstMatch
        XCTAssertTrue(action.waitFor(timeout: 3), "\"\(item)\" is not in the menu", file: file, line: line)
        action.tap()
    }

    /// Types `name` into the profile name alert and confirms with `button`.
    private func name(_ app: XCUIApplication, _ name: String, confirm button: String) {
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitFor(timeout: 3))
        let field = alert.textFields.firstMatch
        XCTAssertTrue(field.waitFor(timeout: 2))
        XCTAssertFalse(alert.buttons[button].isEnabled && (field.value as? String ?? "").isEmpty, "\(button) waits for a name")
        if let current = field.value as? String, !current.isEmpty, current != field.placeholderValue {
            let clear = field.buttons["Clear text"]
            if clear.exists {
                clear.tap()
            } else {
                field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
            }
        }
        XCTAssertTrue(alert.buttons[button].exists, "the alert offers \(button)")
        // Return is the alert's preferred action. XCUITest can't always tap a button beside the
        // keyboard on the Duo's outer screen, and a failed tap lets its interruption monitor cancel.
        field.typeText(name + "\n")
    }

    private func profileButton(_ app: XCUIApplication) -> XCUIElement {
        app.buttons["galleryProfile"]
    }

    func testAProfileKeepsItsOwnLoginsAndGoesAfterOneConfirmation() throws {
        let app = try launch()
        app.submit(server.address("/cookie?set"))
        app.waitForPage("Signed In", timeout: 25)

        // One profile: New Profile is in the gallery's More menu; no switcher yet.
        let gallery = openGallery(app)
        XCTAssertFalse(profileButton(app).exists, "no switcher with Personal alone")
        app.buttons["galleryMenu"].tap()
        pick(app, L("New Profile"))
        name(app, "Work", confirm: L("Create"))

        // The new profile's empty list, under the switcher; its New Tab opens a Work tab.
        XCTAssertTrue(profileButton(app).waitFor(timeout: 3))
        XCTAssertEqual(profileButton(app).label, "Profile: Work")
        XCTAssertTrue(app.staticTexts["Tabs in Work show up here, with Work's own logins and history."].waitFor(timeout: 2))
        app.buttons["emptyNewTab"].tap()
        app.submit(server.address("/cookie"))
        app.waitForPage("Signed Out", timeout: 25)

        // The switcher shows Personal's list; its card opens Personal's page, still signed in.
        _ = openGallery(app)
        XCTAssertEqual(profileButton(app).label, "Profile: Work")
        profileButton(app).tap()
        pick(app, L("Personal"))
        XCTAssertTrue(profileButton(app).waitFor(timeout: 2))
        XCTAssertEqual(profileButton(app).label, "Profile: Personal")
        let personalCard = gallery.descendants(matching: .any).matching(identifier: "tabCard").firstMatch
        XCTAssertTrue(personalCard.waitFor(timeout: 2))
        personalCard.tap()
        app.waitForPage("Signed In", timeout: 25)

        // Rename Work, then delete it: one confirmation that says what goes.
        _ = openGallery(app)
        profileButton(app).tap()
        pick(app, "Work")
        profileButton(app).tap()
        pick(app, L("Rename Profile"))
        name(app, "Office", confirm: L("Rename"))
        XCTAssertTrue(app.buttons["Profile: Office"].waitFor(timeout: 2))
        profileButton(app).tap()
        pick(app, L("Delete Profile"))
        let confirm = app.alerts.firstMatch
        XCTAssertTrue(confirm.waitFor(timeout: 3))
        XCTAssertTrue(confirm.label.contains("Office"))
        let message = confirm.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "can't be undone")).firstMatch
        XCTAssertTrue(message.exists, "the confirmation says it can't be undone")
        XCTAssertTrue(message.label.contains("open tab"), "and that the open tab goes")
        confirm.buttons[L("Delete Profile")].tap()

        // Back to Personal alone: no switcher, Personal's card, the cookie still there.
        XCTAssertTrue(profileButton(app).waitForNonExistence(timeout: 3))
        personalCard.tap()
        app.waitForPage("Signed In", timeout: 25)
    }

    /// Screenshots of every profile state for design review; runs only with `PLAIN_CAPTURE=1`
    /// (see CaptureTests).
    func testCaptureProfiles() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        // Capture: the pauses pace the shots.
        let app = try launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A", timeout: 25)
        app.submit(server.address("/c"))
        app.waitForPage("Page C", timeout: 25)
        _ = openGallery(app)
        pause(1.5)
        app.buttons["galleryMenu"].tap()
        pause(1)
        shot("p1-more-menu")
        pick(app, L("New Profile"))
        pause(1)
        shot("p2-new-profile")
        name(app, "Work", confirm: L("Create"))
        pause(1.5)
        shot("p3-empty-work")
        app.buttons["emptyNewTab"].tap()
        pause(1.5)
        shot("p4-work-start")
        app.submit(server.address("/cookie"))
        app.waitForPage("Signed Out", timeout: 25)
        _ = openGallery(app)
        pause(1.5)
        shot("p5-work-gallery")
        profileButton(app).tap()
        pause(1)
        shot("p6-switcher-menu")
        pick(app, L("Personal"))
        pause(1.5)
        shot("p7-personal-list")
        profileButton(app).tap()
        pick(app, "Work")
        pause(1)
        profileButton(app).tap()
        pick(app, L("Delete Profile"))
        pause(1)
        shot("p8-delete-confirm")
        app.alerts.firstMatch.buttons[L("Delete Profile")].tap()
        pause(1.5)
        shot("p9-after-delete")
    }

    private func shot(_ name: String) {
        // The Duo's inner screen when it is open (the outer one is dark then): the largest screen.
        let shots = XCUIScreen.screens.map { $0.screenshot() }
        let screenshot = shots.max { $0.image.size.width * $0.image.size.height < $1.image.size.width * $1.image.size.height }
        let attachment = XCTAttachment(screenshot: screenshot ?? XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// The app under test's link scheme: `open?url=` is the way a link from another app arrives.
    private static let scheme: String = {
        guard let scheme = Bundle(for: ProfilesTests.self).object(forInfoDictionaryKey: "PlainLinkScheme") as? String,
              scheme.hasPrefix("plainbrowser") else { preconditionFailure("PlainUITests/Info.plist has no PlainLinkScheme") }
        return scheme
    }()

    private func tabsValue(_ app: XCUIApplication) -> String {
        app.barTabCount()
    }

    private func card(_ gallery: XCUIElement, _ title: String) -> XCUIElement {
        gallery.descendants(matching: .any).matching(identifier: "tabCard")
            .matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
    }

    /// F14 of the tab model: the window's profile changes only by an explicit pick in the switcher
    /// (a card or New Tab in a profile's list). Closing the last card of another profile's list
    /// keeps the switcher on that list, with its empty state and its own Reopen, which brings the
    /// card back there without moving the window (owner, 2026-12-01). Outside the switcher ⌘Z
    /// never brings that close here; a link from another app opens in the window's profile; the
    /// card reopened from Work's list and opened is the pick. (D9's card menu is
    /// not checked here: a card's long press holds XCUITest's idle wait for a minute on the iPad;
    /// `ProfileStoreTests` and `TabSplitTests` cover the store's refusal.)
    func testTheWindowsProfileChangesOnlyByAnExplicitPick() throws {
        let app = try launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A", timeout: 25)
        // Work, with one page: New Tab in Work's list is the pick.
        _ = openGallery(app)
        app.buttons["galleryMenu"].tap()
        pick(app, L("New Profile"))
        name(app, "Work", confirm: L("Create"))
        XCTAssertTrue(app.buttons["emptyNewTab"].waitFor(timeout: 3))
        app.buttons["emptyNewTab"].tap()
        app.submit(server.address("/b"))
        app.waitForPage("Page B", timeout: 25)
        XCTAssertEqual(tabsValue(app), "2 tabs, Work")

        // Personal's card, after the capsule pick: the window is Personal again.
        var gallery = openGallery(app)
        profileButton(app).tap()
        pick(app, L("Personal"))
        XCTAssertTrue(card(gallery, "Plain Test A").waitFor(timeout: 2))
        card(gallery, "Plain Test A").tap()
        app.waitForPage("Page A", timeout: 25)
        XCTAssertEqual(tabsValue(app), "2 tabs, Personal")

        // Work's list, looked at: its last card closed, the switcher stays on the empty list with
        // Work's own Reopen, which brings the card back there.
        gallery = openGallery(app)
        profileButton(app).tap()
        pick(app, "Work")
        let empty = app.staticTexts["Tabs in Work show up here, with Work's own logins and history."]
        func closeWorkCard() {
            let workCard = card(gallery, "Plain Test B")
            XCTAssertTrue(workCard.waitFor(timeout: 3))
            workCard.waitForStableFrame()
            workCard.swipeUp(velocity: .fast)
            XCTAssertTrue(empty.waitFor(timeout: 3), "the switcher stays on Work's empty list")
            XCTAssertTrue(gallery.exists)
            XCTAssertEqual(profileButton(app).label, "Profile: Work")
        }
        closeWorkCard()
        XCTAssertTrue(app.buttons["reopenTab"].waitFor(timeout: 2), "Work's own Reopen")
        app.buttons["reopenTab"].tap()
        XCTAssertTrue(card(gallery, "Plain Test B").waitFor(timeout: 3), "the card is back in Work's list")
        // Left without a pick (the capsule back to Personal, then Done, which a list without the
        // tab on screen does not offer): the page and the window's profile are as they were.
        profileButton(app).tap()
        pick(app, L("Personal"))
        XCTAssertTrue(app.buttons["galleryDone"].waitFor(timeout: 3))
        app.buttons["galleryDone"].tap()
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 3))
        app.waitForPage("Page A", timeout: 25)
        XCTAssertEqual(tabsValue(app), "2 tabs, Personal")

        // Closed again and left by the capsule: the window was Personal all along.
        _ = openGallery(app)
        profileButton(app).tap()
        pick(app, "Work")
        closeWorkCard()
        profileButton(app).tap()
        pick(app, L("Personal"))
        XCTAssertTrue(card(gallery, "Plain Test A").waitFor(timeout: 3))
        card(gallery, "Plain Test A").tap()
        app.waitForPage("Page A", timeout: 25)
        XCTAssertEqual(tabsValue(app), "1 tab, Personal")
        // A key the simulator never delivered would pass this vacuously: it skips instead.
        try app.typeKeyReachingPlain("z", modifierFlags: .command)
        // Proves nothing comes back.
        pause(1.0)
        XCTAssertFalse(app.webViews.staticTexts["Page B"].exists, "⌘Z does not bring Work's close here")
        XCTAssertEqual(tabsValue(app), "1 tab, Personal")

        // A link from another app: a new tab of the window's profile.
        var components = URLComponents(string: "\(Self.scheme)://open")!
        components.queryItems = [URLQueryItem(name: "url", value: "http://" + server.address("/c"))]
        XCUIDevice.shared.system.open(components.url!)
        let confirm = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"]
        if confirm.waitFor(timeout: 3) { confirm.tap() }
        app.waitForPage("Page C", timeout: 25)
        XCTAssertEqual(tabsValue(app), "2 tabs, Personal")

        // Work's Reopen Closed Tab kept the close: from Work's list it comes back there, and
        // opening its card is the pick that moves the window to Work.
        gallery = openGallery(app)
        profileButton(app).tap()
        pick(app, "Work")
        app.buttons["galleryMenu"].tap()
        pick(app, L("Reopen Closed Tab"))
        XCTAssertTrue(card(gallery, "Plain Test B").waitFor(timeout: 3), "back in Work's list")
        card(gallery, "Plain Test B").tap()
        app.waitForPage("Page B", timeout: 25)
        XCTAssertEqual(tabsValue(app), "3 tabs, Work")
    }

    func testTheWindowsProfileComesBackAfterARelaunch() throws {
        var app = try launch(["-PlainTestStore", "-PlainResetStore"])
        app.submit(server.address("/a"))
        app.waitForPage("Page A", timeout: 25)
        _ = openGallery(app)
        app.buttons["galleryMenu"].tap()
        pick(app, L("New Profile"))
        name(app, "Work", confirm: L("Create"))
        XCTAssertTrue(app.buttons["emptyNewTab"].waitFor(timeout: 3))
        app.buttons["emptyNewTab"].tap()
        app.submit(server.address("/cookie?set"))
        app.waitForPage("Signed In", timeout: 25)
        XCUIApplication.leaveForAnotherApp()
        app.waitForBackground()
        // The app saves its tabs and the profile's cookie on leaving; nothing shows that from outside.
        pause(1)
        app.terminate()

        app = try launch(["-PlainTestStore"])
        // The Work tab is back, signed in: its own store kept its cookie.
        app.waitForPage("Signed In", timeout: 25)
        _ = openGallery(app)
        XCTAssertEqual(profileButton(app).label, "Profile: Work")
        profileButton(app).tap()
        pick(app, L("Personal"))
        XCTAssertTrue(app.scrollViews["tabGallery"].descendants(matching: .any).matching(identifier: "tabCard").firstMatch
            .waitFor(timeout: 2))
    }
}
