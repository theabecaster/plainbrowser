import XCTest

/// Settings and the screens under it whose words are checked by eye (docs/ui-reference.md,
/// "Settings"): the list's top and end, App Icon and Import's first step. For the device matrix.
@MainActor
final class SettingsCaptureTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testCaptureSettingsScreens() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainAutoFillSeed", "address,cards"]
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 10))
        if app.textFields["searchField"].hasKeyboardFocus { app.closeSearchSheet() }
        XCTAssertTrue(app.buttons["more"].waitFor(timeout: 3))
        app.buttons["more"].tap()
        XCTAssertTrue(app.buttons["menu.settings"].waitFor(timeout: 3))
        app.buttons["menu.settings"].tap()
        let sheet = app.otherElements["settingsSheet"]
        XCTAssertTrue(sheet.waitFor(timeout: 3))
        pause(1)
        attachEveryScreen("settings-top")

        let icon = app.buttons["settingsAppIcon"]
        for _ in 0..<3 where !(icon.exists && icon.isHittable) { sheet.swipeUp() }
        if icon.exists, icon.isHittable {
            icon.tap()
            pause(0.8)
            attachEveryScreen("settings-app-icon")
            app.buttons["BackButton"].firstMatch.tap()
            pause(0.6)
        }

        let importRow = app.buttons["settings.import"]
        for _ in 0..<6 where !(importRow.exists && importRow.isHittable) { sheet.swipeUp() }
        XCTAssertTrue(importRow.waitFor(timeout: 3))
        importRow.tap()
        pause(0.8)
        attachEveryScreen("settings-import")
        app.buttons["BackButton"].firstMatch.tap()
        pause(0.6)

        for _ in 0..<4 { sheet.swipeUp() }
        pause(0.8)
        attachEveryScreen("settings-end")
    }
}
