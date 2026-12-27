import XCTest

/// The default-browser reminder on screen (docs/decisions.md, "The default-browser reminder really
/// shows"). When it starts and ends by date is DefaultBrowserAsksTests'. The prompts are forced on, or
/// `-PlainDefaultBrowserKept` puts an older build's leftovers in place and the real rules decide;
/// `-PlainDefaultBrowserAnswer` answers for the system; Settings never really opens.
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
        // The keyboard rises as the splash goes: the row is there already, not on its way.
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 10))
        XCTAssertTrue(ask(app).exists, "the ask in the launch's field")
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
        XCTAssertEqual(done(app).label, L("Plain is your default"))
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
        field.typeText(" ")
        XCTAssertTrue(ask(app).waitForNonExistence(timeout: 2), "even a space")
        field.typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertFalse(ask(app).waitFor(timeout: 1), "not back in the same opening")
        reopenField(app)
        XCTAssertTrue(ask(app).waitFor(timeout: 3), "back at the next one")
        app.buttons["field.mic"].tap()
        XCTAssertTrue(ask(app).waitForNonExistence(timeout: 2))
        XCTAssertEqual(app.buttons["field.mic"].label, L("Stop Dictation"), "it goes on listening")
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

    /// What the owner's phone may hold (`DefaultBrowserKept`), with a second profile, by the real rules:
    /// the row is in the first field, and in the other profile's, whose start screen keeps its name.
    func testAStuckPhoneSeesTheRowInBothProfiles() throws {
        for kept in ["believed", "closed"] {
            let app = try launchKept(kept)
            XCTAssertTrue(ask(app).waitFor(timeout: 5), "\(kept): the first empty field after the update")
            app.makeWorkProfile(from: server.address("/a"))
            XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
            XCTAssertTrue(ask(app).waitFor(timeout: 3), "\(kept): in Work")
            app.closeSearchSheet()
            XCTAssertTrue(app.buttons["emptyTabAction"].waitFor(timeout: 3), "the sentence names the profile, with Search")
            XCTAssertFalse(card(app).exists)
            app.buttons["addressPill"].tap()
            XCTAssertTrue(ask(app).waitFor(timeout: 3))
            close(app).tap()
            XCTAssertTrue(ask(app).waitForNonExistence(timeout: 2))
            reopenField(app)
            XCTAssertFalse(ask(app).waitFor(timeout: 1), "\(kept): closed, it waits its days")
            app.terminate()
        }
    }

    /// The empty field Plain opens by itself after hours away, over the last page.
    func testTheFreshSearchAfterHoursAwayHasTheRow() throws {
        let app = try launchFreshSearch(kept: "believed")
        XCTAssertTrue(ask(app).waitFor(timeout: 5), "over the last page, the field empty")
        app.closeSearchSheet()
        app.waitForPage("Page A")
        app.buttons["addressPill"].tap()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 3))
        app.textFields["searchField"].typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertFalse(ask(app).waitFor(timeout: 1), "the field a person opens from the page")
    }

    private func launchKept(_ kept: String) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil { server = try startTestServer() }
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainDefaultBrowserKept", kept]
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 10))
        return app
    }

    private func launchFreshSearch(kept: String) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil { server = try startTestServer() }
        return XCUIApplication.freshSearch(over: server.address("/a"), heading: "Page A", kept: kept)
    }
}

@MainActor
private extension XCUIApplication {
    /// New Profile from the switcher, named Work, and its New Tab. From a page: a lone empty tab has
    /// no switcher.
    func makeWorkProfile(from address: String) {
        go(to: address, heading: "Page A", timeout: 15)
        openSwitcher()
        XCTAssertTrue(buttons["galleryMenu"].waitFor(timeout: 5))
        buttons["galleryMenu"].tap()
        let item = buttons.matching(NSPredicate(format: "label BEGINSWITH %@", L("New Profile"))).firstMatch
        XCTAssertTrue(item.waitFor(timeout: 3))
        item.tap()
        let field = alerts.firstMatch.textFields.firstMatch
        XCTAssertTrue(field.waitFor(timeout: 3))
        if let current = field.value as? String, !current.isEmpty, current != field.placeholderValue {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
        }
        field.typeText("Work\n")
        XCTAssertTrue(buttons["emptyNewTab"].waitFor(timeout: 5))
        buttons["emptyNewTab"].tap()
    }

    /// Leaves on a page, then launches five hours later with an older build's leftovers.
    static func freshSearch(over address: String, heading: String, kept: String) -> XCUIApplication {
        let first = introSeen()
        first.launchArguments += ["-PlainTestStore", "-PlainResetStore"]
        first.launch()
        XCTAssertTrue(first.textFields["searchField"].waitFor(timeout: 10))
        first.go(to: address, heading: heading, timeout: 15)
        XCUIApplication.leaveForAnotherApp()
        // The page and its picture are written.
        pause(3)
        first.terminate()
        let app = introSeen()
        app.launchArguments += ["-PlainTestStore", "-PlainAwayOffset", "18000", "-PlainDefaultBrowserKept", kept]
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 10))
        return app
    }
}

/// Pictures of the asks (`scripts/matrix.sh`).
@MainActor
final class DefaultAskCaptureTests: XCTestCase {
    func testCaptureLaterAsks() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let ask = "focus.defaultBrowser"
        do {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainForceDefaultBrowserPrompts", "-PlainDefaultBrowserAnswer", "default",
                                    "-PlainFixtureForeignLink", "-PlainSeedHistory", "-PlainSeedFavorites"]
            app.launch()
            XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 10))
            app.closeSearchSheet()
            pause(1)
            app.buttons["addressPill"].tap()
            XCTAssertTrue(app.descendants(matching: .any)[ask].waitFor(timeout: 5))
            pause(1.2)
            attachEveryScreen("ask-1-row")
            app.descendants(matching: .any)[ask].tap()
            app.leaveForSettingsAndReturn()
            XCTAssertTrue(app.descendants(matching: .any)[ask + ".done"].waitFor(timeout: 5))
            pause(1.2)
            attachEveryScreen("ask-1-row-done")
            app.terminate()
        }
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainForceDefaultBrowserPrompts", "-PlainSeedHistory"]
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 10))
        app.closeSearchSheet()
        pause(1)
        attachEveryScreen("ask-0-card")
        app.buttons["addressPill"].tap()
        XCTAssertTrue(app.buttons[ask + ".close"].waitFor(timeout: 5))
        pause(1)
        print("MARK close \(Date().timeIntervalSince1970)")
        app.buttons[ask + ".close"].tap()
        pause(1.2)
        attachEveryScreen("ask-3-closed")
    }

    /// A phone an older build left stuck, with two profiles, and the fresh search after hours away.
    func testCaptureStuckPhone() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = false
        let row = "focus.defaultBrowser"
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainDefaultBrowserKept", "believed", "-PlainSeedHistory"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)[row].waitFor(timeout: 10))
        let server = try startTestServer()
        app.makeWorkProfile(from: server.address("/a"))
        XCTAssertTrue(app.descendants(matching: .any)[row].waitFor(timeout: 5))
        pause(1.2)
        attachEveryScreen("stuck-1-field-in-work")
        app.closeSearchSheet()
        pause(1.2)
        attachEveryScreen("stuck-2-start-in-work")
        app.terminate()
        let fresh = XCUIApplication.freshSearch(over: server.address("/a"), heading: "Page A", kept: "closed")
        XCTAssertTrue(fresh.descendants(matching: .any)[row].waitFor(timeout: 5))
        pause(1.2)
        attachEveryScreen("stuck-3-fresh-search")
    }
}
