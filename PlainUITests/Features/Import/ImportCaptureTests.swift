import XCTest

/// Import from Another Browser (docs/research/import.md): Settings > Import from Another Browser
/// and the start screen's Import, each with a synthetic file standing in for the picker
/// (`-PlainImportFixture`); the summary, Import, the result, then the favorites and history show
/// what came in. Captures each step for the matrix.
@MainActor
final class ImportCaptureTests: XCTestCase {
    /// - Parameter systemSheet: false shows Plain Dev's screen (Export from Safari, Choose File)
    ///   even in a build with the browser entitlement.
    private func launch(systemSheet: Bool = true) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainImportFixture"]
        if !systemSheet { app.launchArguments.append("-PlainImportWithoutSystemSheet") }
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
        return app
    }

    private func closeField(_ app: XCUIApplication) {
        let field = app.textFields["searchField"]
        if field.exists, field.hasKeyboardFocus { app.closeSearchSheet() }
    }

    private func openMenu(_ app: XCUIApplication, _ item: String) {
        closeField(app)
        XCTAssertTrue(app.buttons["more"].waitFor(timeout: 3))
        app.buttons["more"].tap()
        let entry = app.buttons[item]
        XCTAssertTrue(entry.waitFor(timeout: 3), "\(item) is in More")
        entry.tap()
    }

    /// Choose (the fixture), the summary, Import, the result.
    private func runImport(_ app: XCUIApplication, prefix: String) {
        let browser = app.buttons["import.chooseBrowser"]
        let file = app.buttons["import.chooseFile"]
        XCTAssertTrue(browser.waitFor(timeout: 3) || file.exists, "a way to choose")
        let choose = browser.exists ? browser : file
        attachEveryScreen("\(prefix)-choose")
        choose.tap()
        let favorites = app.descendants(matching: .any).matching(identifier: "import.count.favorites").firstMatch
        XCTAssertTrue(favorites.waitFor(timeout: 5), "the summary shows what the file holds")
        XCTAssertTrue(favorites.label.contains("2 Favorites"), favorites.label)
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "import.count.history").firstMatch.label.contains("3 History Pages"))
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "import.count.readingList").firstMatch.label.contains("1 Reading List Page"))
        attachEveryScreen("\(prefix)-summary")
        app.buttons["import.start"].tap()
        let result = app.descendants(matching: .any).matching(identifier: "import.result").firstMatch
        XCTAssertTrue(result.waitFor(timeout: 10))
        XCTAssertTrue(
            testLanguage.isEmpty ? result.label.contains("Added 2 favorites, 3 history pages, and 1 reading list page.") : result.label.contains(LPrefix("Added %@.")),
            result.label
        )
        attachEveryScreen("\(prefix)-done")
    }

    func testImportFromSettingsShowsInFavoritesAndHistory() {
        let app = launch()
        openMenu(app, "menu.settings")
        let row = app.buttons["settings.import"]
        // Near the list's end: scrolled into view on smaller screens and larger text.
        for _ in 0..<6 where !(row.exists && row.isHittable) {
            app.otherElements["settingsSheet"].swipeUp()
        }
        XCTAssertTrue(row.waitFor(timeout: 3), "Settings has Import from Another Browser")
        attachEveryScreen("import-settings")
        row.tap()
        runImport(app, prefix: "import-settings")
        // The same file again adds nothing.
        app.buttons["import.another"].tap()
        XCTAssertTrue(app.buttons["import.start"].waitFor(timeout: 5))
        app.buttons["import.start"].tap()
        let again = app.descendants(matching: .any).matching(identifier: "import.result").firstMatch
        XCTAssertTrue(again.waitFor(timeout: 10))
        XCTAssertTrue(again.label.contains(L("Everything in this file is already in Plain.")), again.label)
        app.buttons["BackButton"].tap()
        app.buttons[L("Done")].firstMatch.tap()

        openMenu(app, "menu.history")
        XCTAssertTrue(app.staticTexts["Lighthouse Keepers"].waitFor(timeout: 5), "imported history shows")
        // A sheet on a phone; beside the page in the side pane on wide screens.
        if app.otherElements["historySheet"].exists { app.otherElements["historySheet"].buttons[L("Done")].tap() }
        openMenu(app, "menu.editFavorites")
        XCTAssertTrue(app.staticTexts["Tide Tables"].waitFor(timeout: 5), "imported favorites show")
        XCTAssertTrue(app.staticTexts["Harbor Notes"].exists)
    }

    func testStartScreenOffersImportUntilSomethingIsKept() {
        // Plain Dev's screen: Export from Safari and Choose File.
        let app = launch(systemSheet: false)
        closeField(app)
        let offer = app.buttons["start.import"]
        XCTAssertTrue(offer.waitFor(timeout: 5), "a new profile's start screen offers Import")
        attachEveryScreen("import-start")
        offer.tap()
        XCTAssertTrue(app.otherElements["importSheet"].waitFor(timeout: 3))
        runImport(app, prefix: "import-sheet")
        app.buttons[L("Done")].firstMatch.tap()
        closeField(app)
        XCTAssertTrue(app.buttons["start.privateTab"].waitFor(timeout: 3))
        XCTAssertFalse(app.buttons["start.import"].exists, "gone once the profile keeps something")
    }

    func testEmptyFavoritesOffersImport() {
        let app = launch()
        // The favorites sheet from the page sheet's Favorites, while there are none.
        openMenu(app, "menu.editFavorites")
        let button = app.buttons["favorites.import"]
        XCTAssertTrue(button.waitFor(timeout: 3), "the empty Favorites sheet offers Import")
        attachEveryScreen("import-favorites-empty")
        button.tap()
        XCTAssertTrue(app.otherElements["importSheet"].waitFor(timeout: 5), "the import sheet takes its place")
    }

}
