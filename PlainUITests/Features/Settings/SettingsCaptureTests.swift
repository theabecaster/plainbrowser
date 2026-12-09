import XCTest

/// Settings and the screens under it whose words are checked by eye (docs/ui-reference.md,
/// "Settings"): the list's top and end, every page under it, and the first row in each account
/// state, with the Passport it opens. For the device matrix.
@MainActor
final class SettingsCaptureTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// Signed out: the first row is the way in to Messages; then every page under Settings.
    func testCaptureSettingsScreens() throws {
        let app = launch(passport: "offer")
        let sheet = openSettings(app)
        attachEveryScreen("settings-top")

        let passport = app.buttons["settings.passport"]
        if passport.exists {
            passport.tap()
            pause(1.2)
            attachEveryScreen("settings-passport-signed-out")
            closeTopSheet(app)
        }

        for (row, name) in [
            ("settings.searchEngine", "settings-search-engine"), ("settingsAppIcon", "settings-app-icon"),
            ("settings.autoFill", "settings-autofill"), ("settings.privacyReport", "settings-privacy-report"),
            ("settings.import", "settings-import"), ("settings.about", "settings-about"),
        ] {
            let element = app.buttons[row]
            for _ in 0..<6 where !(element.exists && element.isHittable) { sheet.swipeUp() }
            guard element.exists, element.isHittable else { continue }
            element.tap()
            pause(0.8)
            attachEveryScreen(name)
            app.buttons["BackButton"].firstMatch.tap()
            pause(0.6)
        }

        for _ in 0..<4 { sheet.swipeUp() }
        pause(0.8)
        attachEveryScreen("settings-end")
        let clear = app.buttons["settings.clear"]
        XCTAssertTrue(clear.waitFor(timeout: 3))
        clear.tap()
        pause(0.8)
        attachEveryScreen("settings-clear-confirm")
    }

    /// Signed in: the person's picture, name and username lead Settings; a tap opens their
    /// Passport over it, and Done comes back to Settings.
    func testCaptureSettingsSignedIn() throws {
        let app = launch(passport: "home", extra: ["-PlainFixturePhotos"])
        _ = openSettings(app)
        let passport = app.buttons["settings.passport"]
        XCTAssertTrue(passport.waitFor(timeout: 3), "the account leads Settings")
        XCTAssertEqual(passport.label, "Abe, @abe")
        attachEveryScreen("settings-top-signed-in")
        passport.tap()
        pause(1.2)
        attachEveryScreen("settings-passport-signed-in")
        closeTopSheet(app)
        XCTAssertTrue(passport.waitFor(timeout: 3), "Done comes back to Settings")
    }

    // MARK: Helpers

    private func launch(passport scenario: String, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainAutoFillSeed", "address,cards", "-PlainPassport", scenario] + extra
        app.launch()
        // The scripted Passport shows itself at launch: it goes first, so Settings opens from the page.
        pause(2)
        closeTopSheet(app)
        return app
    }

    private func openSettings(_ app: XCUIApplication) -> XCUIElement {
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 10))
        if app.textFields["searchField"].hasKeyboardFocus { app.closeSearchSheet() }
        XCTAssertTrue(app.buttons["more"].waitFor(timeout: 3))
        app.buttons["more"].tap()
        XCTAssertTrue(app.buttons["menu.settings"].waitFor(timeout: 3))
        app.buttons["menu.settings"].tap()
        let sheet = app.otherElements["settingsSheet"]
        XCTAssertTrue(sheet.waitFor(timeout: 3))
        pause(1)
        return sheet
    }

    /// The topmost sheet's Done (the Passport's, over Settings or the page).
    private func closeTopSheet(_ app: XCUIApplication) {
        let done = app.buttons.matching(NSPredicate(format: "label == %@ OR identifier == %@", "Done", "Done"))
        guard done.count > 0 else { return }
        done.element(boundBy: done.count - 1).tap()
        pause(1)
    }
}
