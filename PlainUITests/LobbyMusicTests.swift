import XCTest

/// Lobby music (docs/research/lobby-music.md): Plain's places play after a dwell and show the
/// music's glyph before Done; leaving for a page holds at once; a quick trip stays quiet. The
/// whole engine runs with its output at zero (`-PlainSoundtrack silent`) and a recorder in place
/// of the Taptic Engine (`-PlainIntroHaptics fake`), so the test Macs stay quiet.
///
/// With `PLAIN_LOBBY_SHOTS` set to a folder on the Mac that runs the simulator
/// (`TEST_RUNNER_PLAIN_LOBBY_SHOTS`), the screens with the glyph are saved there.
@MainActor
final class LobbyMusicTests: XCTestCase {
    private func launch(_ extra: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainSoundtrack", "silent", "-PlainIntroHaptics", "fake"] + extra
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitForExistence(timeout: 5))
        let field = app.textFields["searchField"]
        if field.exists && field.hasKeyboardFocus { app.closeSearchSheet() }
        return app
    }

    private func open(_ item: String, in app: XCUIApplication) {
        XCTAssertTrue(app.buttons["more"].waitForExistence(timeout: 3))
        app.buttons["more"].tap()
        let row = app.buttons[item]
        XCTAssertTrue(row.waitForExistence(timeout: 3), "\(item) is in the menu")
        row.tap()
    }

    private func log(_ app: XCUIApplication) -> String {
        app.descendants(matching: .any)["soundtrackLog"].firstMatch.value as? String ?? ""
    }

    private func waitForLog(_ app: XCUIApplication, _ entry: String, timeout: TimeInterval = 8, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if log(app).contains(entry) { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTFail("the soundtrack never logged \(entry): \(log(app))", file: file, line: line)
    }

    private func shot(_ name: String) {
        guard let folder = ProcessInfo.processInfo.environment["PLAIN_LOBBY_SHOTS"] else { return }
        let url = URL(fileURLWithPath: folder).appendingPathComponent(name + ".png")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: url)
    }

    func testSettingsPlaysAfterTheDwellAndDoneHoldsAtOnce() {
        let app = launch()
        open("menu.settings", in: app)
        let glyph = app.buttons["lobbyMusicGlyph"]
        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 3))
        // Inside the dwell: quiet, no glyph.
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertFalse(glyph.exists, "the glyph showed before the dwell ended")
        XCTAssertFalse(log(app).contains("scene:lobby"), "the music began inside the dwell: \(log(app))")
        // After it: the lobby's first scene, and the glyph before Done.
        XCTAssertTrue(glyph.waitForExistence(timeout: 6), "no glyph after the dwell: \(log(app))")
        waitForLog(app, "scene:lobby-")
        XCTAssertEqual(glyph.label, "Music")
        XCTAssertLessThan(glyph.frame.maxX, app.buttons["Done"].frame.minX + 1, "the glyph sits before Done")
        XCTAssertFalse(log(app).contains("clip:step"), "a place plays no figures: \(log(app))")
        shot("settings-playing")

        // One tap mutes and shows Off; the glyph stays, and one more tap brings the sound back.
        glyph.tap()
        waitForLog(app, "music:muted")
        XCTAssertTrue(glyph.exists, "the glyph hid for a choice")
        XCTAssertEqual((glyph.value as? String)?.hasPrefix("Sound Off"), true, "the glyph does not say Off: \(String(describing: glyph.value))")
        // The symbol's change has settled.
        Thread.sleep(forTimeInterval: 0.6)
        shot("settings-off")
        glyph.tap()
        waitForLog(app, "music:unmuted")

        // A pushed page is the same place: the music plays on and the glyph is there.
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Search Engine'")).firstMatch.tap()
        XCTAssertTrue(app.buttons["BackButton"].waitForExistence(timeout: 3))
        XCTAssertTrue(glyph.waitForExistence(timeout: 2))
        XCTAssertFalse(log(app).contains("music:held"), "a push held the music: \(log(app))")
        shot("settings-pushed")
        app.buttons["BackButton"].tap()

        // Done: held at once, the clock kept.
        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 3))
        app.buttons["Done"].tap()
        waitForLog(app, "music:held", timeout: 2)
        XCTAssertFalse(log(app).contains("stopped:ended"), "the run ended instead of holding: \(log(app))")
    }

    func testAQuickTripStaysQuiet() {
        let app = launch()
        open("menu.settings", in: app)
        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 3))
        Thread.sleep(forTimeInterval: 1)
        app.buttons["Done"].tap()
        Thread.sleep(forTimeInterval: 4.5)
        XCTAssertFalse(log(app).contains("started"), "a quick trip began the music: \(log(app))")
        XCTAssertFalse(app.buttons["lobbyMusicGlyph"].exists)
    }

    func testHistoryPlaysOnAPhone() throws {
        let app = launch(["-PlainSeedHistory"])
        open("History", in: app)
        // In a regular width History is in the side pane beside the page: never a place.
        try XCTSkipUnless(app.otherElements["historySheet"].waitForExistence(timeout: 3), "History is not a sheet here")
        let glyph = app.buttons["lobbyMusicGlyph"]
        XCTAssertTrue(glyph.waitForExistence(timeout: 8), "no glyph in History: \(log(app))")
        waitForLog(app, "scene:lobby-")
        shot("history-playing")
        // The search field's keyboard holds the music; closing it brings it back.
        let sheet = app.otherElements["historySheet"]
        let search = [sheet.searchFields.firstMatch, sheet.textFields.firstMatch].first { $0.exists }
        XCTAssertNotNil(search, "History has no search field")
        search?.tap()
        waitForLog(app, "music:held", timeout: 3)
        XCTAssertTrue(glyph.exists, "the glyph left with the keyboard up")
        shot("history-keyboard")
    }
}
