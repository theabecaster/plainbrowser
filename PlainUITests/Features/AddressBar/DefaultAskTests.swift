import XCTest

/// The later default-browser asks on screen (docs/decisions.md, "Two later asks for the default
/// browser"). When they start and end by date is DefaultBrowserAsksTests'. The prompts are forced
/// on, and `-PlainDefaultBrowserAnswer` answers for the system; Settings never really opens.
@MainActor
final class DefaultAskTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ extra: [String] = []) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil { server = try startTestServer() }
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainForceDefaultBrowserPrompts"] + extra
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 10))
        return app
    }

    private func ask(_ app: XCUIApplication) -> XCUIElement { app.descendants(matching: .any)["focus.defaultBrowser"] }
    private func done(_ app: XCUIApplication) -> XCUIElement { app.descendants(matching: .any)["focus.defaultBrowser.done"] }
    private func close(_ app: XCUIApplication) -> XCUIElement { app.buttons["focus.defaultBrowser.close"] }
    private func card(_ app: XCUIApplication) -> XCUIElement { app.buttons["defaultBrowserCardButton"] }

    /// Closes the field and opens it again over the same empty tab.
    private func reopenField(_ app: XCUIApplication) {
        app.closeSearchSheet()
        app.buttons["addressPill"].tap()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 3))
    }

    private func assertFieldIsOpen(_ app: XCUIApplication, _ message: String) {
        XCTAssertTrue(app.textFields["searchField"].hasKeyboardFocus, message)
    }

    /// The launch's own field has the row when the splash goes: decided while it still covers it.
    func testTheLaunchFieldHasTheRowUnderTheSplash() throws {
        let app = try launch(["-PlainSplash"])
        XCTAssertTrue(ask(app).waitFor(timeout: 10), "the ask in the launch's field")
        assertFieldIsOpen(app, "the launch search has the keyboard")
    }

    func testEndingByTheCloseButtonKeepsTheFieldOpen() throws {
        let app = try launch(["-PlainSeedHistory"])
        app.closeSearchSheet()
        XCTAssertTrue(card(app).waitFor(timeout: 3), "the card while the field is closed")
        app.buttons["addressPill"].tap()
        XCTAssertTrue(ask(app).waitFor(timeout: 3))
        XCTAssertFalse(card(app).exists && card(app).isHittable, "one ask at a time in view")
        XCTAssertGreaterThanOrEqual(close(app).frame.width, 43.5)
        XCTAssertGreaterThanOrEqual(close(app).frame.height, 43.5)
        close(app).tap()
        XCTAssertTrue(ask(app).waitForNonExistence(timeout: 2))
        assertFieldIsOpen(app, "closing the ask closed the field")
        XCTAssertTrue(app.buttons["suggestion.page.0"].waitFor(timeout: 2), "the other rows stay")
        app.closeSearchSheet()
        XCTAssertTrue(app.buttons["emptyTabAction"].waitFor(timeout: 3), "the card is over too")
        XCTAssertFalse(card(app).exists)
        app.buttons["addressPill"].tap()
        XCTAssertFalse(ask(app).waitFor(timeout: 1))
    }

    func testEndingByATripThatMadePlainTheDefaultSaysSo() throws {
        let app = try launch(["-PlainDefaultBrowserAnswer", "default"])
        reopenField(app)
        XCTAssertTrue(ask(app).waitFor(timeout: 3))
        ask(app).tap()
        XCTAssertTrue(ask(app).exists, "the row waits for the answer")
        app.leaveForSettingsAndReturn()
        XCTAssertTrue(done(app).waitFor(timeout: 5))
        XCTAssertEqual(done(app).label, "Plain is your default")
        assertFieldIsOpen(app, "the sheet that sent the person is still there")
        app.textFields["searchField"].typeText("a")
        XCTAssertTrue(done(app).waitForNonExistence(timeout: 2), "typing removes it")
        reopenField(app)
        XCTAssertFalse(done(app).waitFor(timeout: 1))
        XCTAssertFalse(ask(app).exists)
    }

    func testEndingByATripThatChangedNothingLeavesWithNoWords() throws {
        let app = try launch(["-PlainDefaultBrowserAnswer", "not"])
        reopenField(app)
        XCTAssertTrue(ask(app).waitFor(timeout: 3))
        ask(app).tap()
        app.leaveForSettingsAndReturn()
        XCTAssertTrue(ask(app).waitForNonExistence(timeout: 5))
        XCTAssertFalse(done(app).exists)
        assertFieldIsOpen(app, "the field stays")
        app.closeSearchSheet()
        XCTAssertFalse(card(app).waitFor(timeout: 1), "a trip ends the card too")
    }

    func testTypingOrDictatingEndsTheRowForThatOpening() throws {
        let app = try launch(["-PlainTestDictation", "-PlainTestDictationSilent"])
        reopenField(app)
        XCTAssertTrue(ask(app).waitFor(timeout: 3))
        let field = app.textFields["searchField"]
        field.typeText("a")
        XCTAssertTrue(ask(app).waitForNonExistence(timeout: 2))
        field.typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertFalse(ask(app).waitFor(timeout: 1), "not back in the same opening")
        reopenField(app)
        XCTAssertTrue(ask(app).waitFor(timeout: 3), "back at the next one")
        app.buttons["field.dictate"].tap()
        XCTAssertTrue(ask(app).waitForNonExistence(timeout: 2))
        XCTAssertEqual(app.buttons["field.dictate"].label, "Stop Dictation", "it goes on listening")
    }

    func testNeverOverAPageNorInAPrivateTab() throws {
        let app = try launch()
        app.go(to: server.address("/a"), heading: "Page A", timeout: 15)
        app.buttons["addressPill"].tap()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 3))
        XCTAssertFalse(ask(app).waitFor(timeout: 1), "over a page")
        field.typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertFalse(ask(app).waitFor(timeout: 1), "over a page, the field emptied")
        app.closeSearchSheet()
        try app.typeKeyReachingPlain("n", modifierFlags: [.command, .shift])
        XCTAssertTrue(field.waitFor(timeout: 3))
        XCTAssertFalse(ask(app).waitFor(timeout: 1), "in a private tab")
    }

    /// The first ask has ended long ago (`-PlainDefaultBrowserAsksEnded 1`).
    func testTheLastAskShowsOnlyBesideACopiedLink() throws {
        let ended = ["-PlainDefaultBrowserAsksEnded", "1"]
        var app = try launch(ended)
        app.closeSearchSheet()
        XCTAssertFalse(card(app).waitFor(timeout: 1), "no card for the last ask")
        app.buttons["addressPill"].tap()
        XCTAssertFalse(ask(app).waitFor(timeout: 1), "no copied link, no ask")
        app.terminate()

        app = try launch(ended + ["-PlainFixtureForeignLink"])
        reopenField(app)
        XCTAssertTrue(ask(app).waitFor(timeout: 3))
        XCTAssertGreaterThan(ask(app).frame.minY, app.descendants(matching: .any)["focus.copiedLink"].frame.minY)
        close(app).tap()
        XCTAssertTrue(ask(app).waitForNonExistence(timeout: 2))
        XCTAssertTrue(app.descendants(matching: .any)["focus.copiedLink"].exists, "the link stays")
        reopenField(app)
        XCTAssertFalse(ask(app).waitFor(timeout: 1), "the last ask is over for good")
    }
}

/// Pictures of the asks (`scripts/matrix.sh`).
@MainActor
final class DefaultAskCaptureTests: XCTestCase {
    private func shot(_ name: String) {
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testCaptureLaterAsks() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let ask = "focus.defaultBrowser"
        for (name, extra) in [
            ("ask-1-first", ["-PlainSeedHistory"]),
            ("ask-2-last", ["-PlainDefaultBrowserAsksEnded", "1", "-PlainFixtureForeignLink", "-PlainSeedHistory", "-PlainSeedFavorites"]),
        ] {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainForceDefaultBrowserPrompts", "-PlainDefaultBrowserAnswer", "default"] + extra
            app.launch()
            XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 10))
            app.closeSearchSheet()
            pause(1)
            app.buttons["addressPill"].tap()
            XCTAssertTrue(app.descendants(matching: .any)[ask].waitFor(timeout: 5), name)
            pause(1.2)
            shot(name)
            app.descendants(matching: .any)[ask].tap()
            app.leaveForSettingsAndReturn()
            XCTAssertTrue(app.descendants(matching: .any)[ask + ".done"].waitFor(timeout: 5), name)
            pause(1.2)
            shot(name + "-done")
            app.terminate()
        }
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainForceDefaultBrowserPrompts", "-PlainSeedHistory"]
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 10))
        app.closeSearchSheet()
        pause(1)
        shot("ask-0-card")
        app.buttons["addressPill"].tap()
        XCTAssertTrue(app.buttons[ask + ".close"].waitFor(timeout: 5))
        pause(1)
        print("MARK close \(Date().timeIntervalSince1970)")
        app.buttons[ask + ".close"].tap()
        pause(1.2)
        shot("ask-3-closed")
    }
}
