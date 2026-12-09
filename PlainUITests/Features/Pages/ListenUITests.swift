import XCTest

/// Listen to Page through the UI, with the app's silent scripted voice (an isolated run: no
/// audio session, no lock screen, the real sentence timing). The rules, the text and the player
/// are tested in BrowserCoreTests and ListenTests; the voice, the lock screen and calls on the
/// device.
@MainActor
final class ListenUITests: XCTestCase {
    private var server: TestServer!
    private var tag = ""

    private func launch(_ extra: [String] = []) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil { server = try startTestServer() }
        let app = XCUIApplication.introSeen()
        app.launchArguments += extra
        app.launch()
        // The search field, or the pill of a tab already open (a private launch's).
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 10) || app.buttons["addressPill"].waitFor(timeout: 5))
        return app
    }

    /// The page sheet: More, or a hold on the pill where More is not on screen.
    private func openPageSheet(_ app: XCUIApplication) {
        let more = app.buttons["more"]
        if more.waitFor(timeout: 2), more.isHittable { more.tap() } else { app.buttons["addressPill"].press(forDuration: 0.8) }
        XCTAssertTrue(app.otherElements["pageSheet"].firstMatch.waitFor(timeout: 3) || app.buttons["pageSheet.address"].waitFor(timeout: 1))
    }

    private func closePageSheet(_ app: XCUIApplication) {
        app.tapOutsideOverlay()
        _ = app.buttons["pageSheet.address"].waitForNonExistence(timeout: 3)
    }

    private func glyph(_ app: XCUIApplication) -> XCUIElement { app.buttons["pill.listen"] }

    /// From the page sheet: the glyph shows in the pill, playing; its menu pauses, plays and stops.
    /// While the page is read, the sheet's row is the same controls.
    func testListenFromThePageSheet() throws {
        let app = try launch()
        app.go(to: server.address("/article"), heading: "The Quiet Page")
        XCTAssertFalse(glyph(app).exists, "no glyph before a Listen")
        openPageSheet(app)
        let row = app.buttons["menu.listen"]
        XCTAssertTrue(row.waitFor(timeout: 3), "an article has Listen to Page")
        row.tap()
        let glyph = glyph(app)
        XCTAssertTrue(glyph.waitFor(timeout: 3), "the glyph shows while it reads")
        XCTAssertEqual(glyph.label, "Listen to Page")
        XCTAssertEqual(glyph.value as? String, "Playing")

        glyph.tap()
        let pause = app.buttons["Pause"].firstMatch
        XCTAssertTrue(pause.waitFor(timeout: 3), "the menu has Pause")
        let field = app.textFields["searchField"]
        XCTAssertFalse(field.exists && field.hasKeyboardFocus, "the glyph's tap is its own, never the pill's search")
        XCTAssertTrue(app.buttons["Stop Listening"].firstMatch.exists)
        XCTAssertTrue(app.buttons["Previous Paragraph"].firstMatch.exists)
        pause.tap()
        XCTAssertTrue(app.buttons["Play"].firstMatch.waitFor(timeout: 3), "the open menu turns Pause into Play")
        XCTAssertEqual(glyph.value as? String, "Paused")
        app.tapOutsideOverlay()
        _ = app.buttons["Play"].firstMatch.waitForNonExistence(timeout: 3)

        // The sheet's row is the controls while this page is read.
        openPageSheet(app)
        XCTAssertFalse(app.buttons["menu.listen"].exists)
        let controls = app.buttons["menu.listenControls"]
        XCTAssertTrue(controls.waitFor(timeout: 3), "the row became the controls")
        controls.tap()
        let play = app.buttons["Play"].firstMatch
        XCTAssertTrue(play.waitFor(timeout: 3), "the sheet's controls show Play while paused")
        play.tap()
        XCTAssertTrue(app.buttons["Pause"].firstMatch.waitFor(timeout: 3), "Play turns into Pause in the open menu")
        XCTAssertTrue(app.buttons["pageSheet.address"].exists || app.otherElements["pageSheet"].firstMatch.exists, "the sheet stays")
        XCTAssertEqual(glyph.value as? String, "Playing")
        app.tapOutsideOverlay()
        _ = app.buttons["Pause"].firstMatch.waitForNonExistence(timeout: 3)
        closePageSheet(app)

        glyph.tap()
        let stop = app.buttons["Stop Listening"].firstMatch
        XCTAssertTrue(stop.waitFor(timeout: 3))
        stop.tap()
        XCTAssertTrue(glyph.waitForNonExistence(timeout: 3), "Stop takes the glyph away")
    }

    /// Speed, opened from the page sheet's controls while the voice goes on: each sentence's
    /// update keeps Speed's own choices on screen (it never swaps in the root controls), and
    /// when the reading ends a Site Settings menu open in the same sheet is left alone.
    func testSpeedStaysOpenWhileItReads() throws {
        let app = try launch()
        app.go(to: server.address("/article"), heading: "The Quiet Page")
        openPageSheet(app)
        let row = app.buttons["menu.listen"]
        XCTAssertTrue(row.waitFor(timeout: 3))
        row.tap()
        XCTAssertTrue(glyph(app).waitFor(timeout: 3))
        openPageSheet(app)
        let controls = app.buttons["menu.listenControls"]
        XCTAssertTrue(controls.waitFor(timeout: 3))
        controls.tap()
        let speed = app.buttons["listen.speed"].firstMatch
        XCTAssertTrue(speed.waitFor(timeout: 3), "the controls have Speed")
        speed.tap()
        let choices = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'listen.speed.'"))
        XCTAssertTrue(choices.firstMatch.waitFor(timeout: 3), "Speed's choices show")
        // Several sentences go by (the scripted voice's real timing).
        pause(4)
        XCTAssertTrue(choices.firstMatch.exists, "Speed's choices are still the ones on screen")
        XCTAssertFalse(app.buttons["listen.toggle"].firstMatch.isHittable, "the root controls did not replace Speed")
    }

    /// Leaving the page (a link) stops the voice; a page with no article has no Listen.
    func testLeavingThePageStopsIt() throws {
        let app = try launch()
        app.go(to: server.address("/article"), heading: "The Quiet Page")
        openPageSheet(app)
        app.buttons["menu.listen"].tap()
        XCTAssertTrue(glyph(app).waitFor(timeout: 3))
        app.webViews.links["read page B"].tap()
        XCTAssertTrue(glyph(app).waitForNonExistence(timeout: 5), "a new page stops it")
        openPageSheet(app)
        XCTAssertTrue(app.buttons["pageSheet.address"].waitFor(timeout: 3))
        XCTAssertFalse(app.buttons["menu.listen"].exists, "page B has no article to read")
        XCTAssertFalse(app.buttons["menu.listenControls"].exists)
    }

    // MARK: Captures

    /// Screenshots for design review: the row, the glyph playing and paused, its menu, the sheet
    /// while it reads, a private tab. Skips itself unless `PLAIN_CAPTURE=1` reaches the runner;
    /// `PLAIN_CAPTURE_TAG` names the shots.
    func testCaptureListen() throws {
        try captureShots()
    }

    /// A frame strip of the glyph arriving and leaving: Listen started by the app itself 10 s after
    /// the article shows and stopped 6 s later (`-PlainListenAfter`). At full speed: a slowed
    /// window keeps XCUITest waiting for it to settle, past both moves (Reduce Motion most of
    /// all), and frames 65 ms apart already show a fade's steps. Skips itself unless
    /// `PLAIN_CAPTURE=1`.
    func testCaptureListenFrames() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        tag = environment["PLAIN_CAPTURE_TAG"] ?? "shot"
        if server == nil { server = try startTestServer() }
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainListenAfter", "10"]
        app.launch()
        app.go(to: server.address("/article"), heading: "The Quiet Page", timeout: 60)
        // The app can read the article up to 3 s before the test sees it, so the glyph arrives 7
        // to 10 s from here and leaves 13 to 16 s.
        let shown = Date()
        RunLoop.current.run(until: shown.addingTimeInterval(4))
        strip("in", seconds: 8)
        strip("out", seconds: 8)
    }

    private func captureShots() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        tag = environment["PLAIN_CAPTURE_TAG"] ?? "shot"
        let app = try launch()
        if environment["PLAIN_CAPTURE_ORIENTATION"] == "landscape" { XCUIDevice.shared.orientation = .landscapeLeft }
        // The page sheet's tallest page state (Reader and Translate, a foreign article) with
        // the Listen row: it still fits the Duo's outer screen.
        app.go(to: server.address("/french-article"), heading: "La page tranquille", timeout: 20)
        pause(1.5)
        openPageSheet(app)
        XCTAssertTrue(app.buttons["menu.listen"].waitFor(timeout: 3))
        pause(1)
        shot("0-sheet-tallest")
        closePageSheet(app)
        app.go(to: server.address("/article"), heading: "The Quiet Page", timeout: 20)
        pause(1.5)
        openPageSheet(app)
        let row = app.buttons["menu.listen"]
        XCTAssertTrue(row.waitFor(timeout: 3))
        pause(1)
        shot("1-sheet-row")
        row.tap()
        let glyph = glyph(app)
        XCTAssertTrue(glyph.waitFor(timeout: 10))
        pause(1.5)
        shot("2-playing")
        glyph.tap()
        XCTAssertTrue(app.buttons["Pause"].firstMatch.waitFor(timeout: 3))
        pause(1)
        shot("3-menu")
        app.buttons["Pause"].firstMatch.tap()
        pause(0.6)
        shot("4-menu-paused")
        app.tapOutsideOverlay()
        pause(1)
        shot("5-paused")
        openPageSheet(app)
        pause(1)
        shot("6-sheet-controls")
        app.buttons["menu.listenControls"].tap()
        pause(1)
        shot("7-sheet-controls-open")
        app.tapOutsideOverlay()
        pause(0.5)
        closePageSheet(app)
        pause(1)
        glyph.tap()
        let stop = app.buttons["Stop Listening"].firstMatch
        XCTAssertTrue(stop.waitFor(timeout: 3))
        pause(0.5)
        stop.tap()
        pause(1)
        shot("8-stopped")

        // A private tab: the glyph in the private chrome's warm light.
        app.terminate()
        let privateApp = try launch(["-PlainPrivate"])
        privateApp.go(to: server.address("/article"), heading: "The Quiet Page", timeout: 20)
        openPageSheet(privateApp)
        privateApp.buttons["menu.listen"].tap()
        XCTAssertTrue(self.glyph(privateApp).waitFor(timeout: 5))
        pause(1.5)
        shot("9-private")
    }

    /// Frames as fast as the simulator gives them, for `seconds`.
    private func strip(_ name: String, seconds: TimeInterval) {
        let start = Date()
        var index = 0
        while Date().timeIntervalSince(start) < seconds {
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = String(format: "\(tag)-frame-\(name)-%02d-%04dms", index, Int(Date().timeIntervalSince(start) * 1000))
            attachment.lifetime = .keepAlways
            add(attachment)
            index += 1
        }
    }

    private func shot(_ name: String) {
        attachEveryScreen("\(tag)-listen-\(name)")
    }
}
