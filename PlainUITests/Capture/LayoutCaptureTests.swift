import XCTest

/// The paper lists and the screens beside them, each one time, for a before and after of a shared
/// spacing, card or row change (docs/ui-reference.md, "Paper lists"). Captures only: it skips
/// itself unless `PLAIN_CAPTURE=1` reaches the runner. Run it through
/// `scripts/matrix.sh --rows se,se-ax3,17-dark,duo-outer,ipad-mini -only-testing:PlainUITests/LayoutCaptureTests`.
@MainActor
final class LayoutCaptureTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        executionTimeAllowance = 600
        server = try startTestServer()
    }

    /// The Passport and Settings, top and end, and two screens under Settings.
    func testCapturePassportAndSettings() throws {
        let app = launch(["-PlainAutoFillSeed", "address,cards", "-PlainPassport", "home"])
        let passport = app.otherElements["passportSheet"]
        XCTAssertTrue(passport.waitFor(timeout: 15))
        pause(1.5)
        attachEveryScreen("passport-top")
        passport.swipeUp()
        pause(1)
        attachEveryScreen("passport-middle")
        for _ in 0..<3 { passport.swipeUp() }
        // Its value is iOS's answer: blank until that comes, and it can take seconds on a busy Mac.
        let notifications = app.buttons["passportEntry.messages.notifications"].firstMatch
        XCTAssertTrue(waitUntil(timeout: 20) { notifications.exists && notifications.label.contains(",") }, "Notifications says how it stands")
        pause(1)
        attachEveryScreen("passport-end")
        passport.buttons[L("Done")].firstMatch.tap()
        XCTAssertTrue(passport.waitForNonExistence(timeout: 5))
        pause(0.6)

        let field = app.textFields["searchField"]
        if field.waitFor(timeout: 3), field.hasKeyboardFocus { app.closeSearchSheet() }
        app.buttons["more"].tap()
        XCTAssertTrue(app.buttons["menu.settings"].waitFor(timeout: 5))
        app.buttons["menu.settings"].tap()
        let sheet = app.otherElements["settingsSheet"]
        XCTAssertTrue(sheet.waitFor(timeout: 5))
        pause(1)
        attachEveryScreen("settings-top")
        // A value of one long word, wrapped at large text.
        let report = app.buttons["settings.privacyReport"]
        for _ in 0..<6 where !(report.exists && report.isHittable) { sheet.swipeUp(velocity: .slow) }
        pause(1)
        attachEveryScreen("settings-privacy-report")
        for (row, name) in [("settings.autoFill", "settings-autofill"), ("settings.about", "settings-about")] {
            let element = app.buttons[row]
            for _ in 0..<6 where !(element.exists && element.isHittable) { sheet.swipeUp() }
            element.tap()
            pause(1)
            attachEveryScreen(name)
            app.buttons["BackButton"].firstMatch.tap()
            pause(0.8)
        }
        for _ in 0..<3 { sheet.swipeUp() }
        pause(1)
        attachEveryScreen("settings-end")
        // The whole menu row opens the menu, its symbol too: a tap near the row's leading edge.
        let menuRow = app.buttons["settings.appearance"].firstMatch
        for _ in 0..<6 where !(menuRow.exists && menuRow.isHittable) { sheet.swipeDown(velocity: .slow) }
        menuRow.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).withOffset(CGVector(dx: 14, dy: 0)).tap()
        XCTAssertTrue(app.buttons[L("Dark")].firstMatch.waitFor(timeout: 3), "a tap on the symbol opens the menu")
        pause(1)
        attachEveryScreen("settings-symbol-tap")
    }

    /// The page sheet over a long host, the switcher's bar, then the lists the page sheet opens.
    func testCapturePageSheetAndLists() throws {
        let app = launch(["-PlainInMemoryStore", "-PlainSeedFavorites", "-PlainSeedArchive"])
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 10))
        field.typeText(server.address("/files") + "\n")
        XCTAssertTrue(app.webViews.links["Download notes"].waitFor(timeout: 15))
        XCTAssertTrue(waitUntil(timeout: 5) { app.webViews.links["Download notes"].isHittable })
        app.webViews.links["Download notes"].tap()
        // Downloads is in the page sheet only once the file is.
        _ = app.descendants(matching: .any)["toast"].firstMatch.waitFor(timeout: 15)
        pause(1.5)
        if !(field.exists && field.hasKeyboardFocus) { app.buttons["addressPill"].tap() }
        XCTAssertTrue(field.waitFor(timeout: 5))
        // A real site: its host is long enough to meet the header's edges.
        field.typeText("en.wikipedia.org/wiki/Web_browser\n")
        _ = app.webViews.firstMatch.waitFor(timeout: 15)
        pause(6)
        app.buttons["more"].tap()
        XCTAssertTrue(app.otherElements["pageSheet"].waitFor(timeout: 5))
        pause(1)
        attachEveryScreen("page-sheet")
        for (item, name) in [
            ("menu.history", "history"), ("menu.downloads", "downloads"), ("menu.readingList", "reading-list"),
        ] {
            if !app.otherElements["pageSheet"].exists { app.buttons["more"].tap() }
            let button = app.buttons[item].firstMatch
            guard button.waitFor(timeout: 5) else { continue }
            button.tap()
            pause(1.5)
            attachEveryScreen(name)
            // History is a sheet on a phone, the side pane on a wide screen (its X closes it).
            let paneClose = app.buttons["sidePane.close"].firstMatch
            (paneClose.exists ? paneClose : app.buttons[L("Done")].firstMatch).tap()
            pause(1)
        }
        if app.otherElements["pageSheet"].exists { app.closePageSheet() }
        app.openSwitcher()
        pause(1.5)
        attachEveryScreen("switcher")
        app.buttons["galleryMenu"].tap()
        pause(0.8)
        app.buttons[L("Archived Tabs")].firstMatch.tap()
        pause(1.5)
        attachEveryScreen("archived-tabs")
    }

    func testCaptureMessages() throws {
        let app = launch(["-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "list", "-PlainNoLaunchSearch"])
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30))
        pause(2)
        attachEveryScreen("messages-list")
        app.buttons["messages.new"].firstMatch.tap()
        let people = app.descendants(matching: .any).matching(identifier: "messages.people.row")
        XCTAssertTrue(people.firstMatch.waitFor(timeout: 8))
        pause(1)
        attachEveryScreen("new-message")
        app.buttons["messages.people.newGroup"].firstMatch.tap()
        pause(1)
        attachEveryScreen("new-group")
    }

    func testCapturePeopleAndComments() throws {
        for (scene, name) in [("requests", "add-friends"), ("banned", "closed-account")] {
            let app = launch(["-PlainPassport", scene])
            XCTAssertTrue(app.otherElements["passportSheet"].waitFor(timeout: 15))
            pause(3)
            attachEveryScreen(name)
            app.terminate()
        }
        let app = launch(["-PlainTestComments", "loaded", "-PlainTestCommentsHost", "nytimes.com", "-PlainTestCommentsOpen"])
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 20))
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.descendants(matching: .any)["siteCommentsSheet"].firstMatch.waitFor(timeout: 30))
        pause(3)
        attachEveryScreen("site-comments")
    }

    /// The first run's two setup pages and the email step.
    func testCaptureSetup() throws {
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainShowIntro", "-PlainForceDefaultBrowserPrompts", "-PlainIntroMessages",
                                "-PlainDefaultBrowserAnswer", "default", "-PlainSoundtrack", "silent", "-PlainIntroHaptics", "fake"]
        app.launch()
        let skip = app.buttons["introSkip"]
        XCTAssertTrue(skip.waitFor(timeout: 15))
        pause(1.8)
        skip.tap()
        XCTAssertTrue(app.buttons["introSetDefault"].waitFor(timeout: 8))
        pause(3)
        attachEveryScreen("setup-default")
        app.buttons["introNotNow"].firstMatch.tap()
        XCTAssertTrue(app.buttons["introMessagesApple"].waitFor(timeout: 8))
        pause(2)
        attachEveryScreen("setup-account")
        app.buttons["introMessagesEmail"].tap()
        _ = app.keyboards.firstMatch.waitFor(timeout: 5)
        pause(2)
        attachEveryScreen("setup-email")
    }

    /// The locked private screen, upright and on its side (the Duo is not turned here).
    func testCapturePrivateLock() throws {
        let app = launch(["-PlainOpenPrivate", "http://" + server.address("/a"), "-PlainPrivateLock", "faceID", "-PlainPrivateLockAnswer", "cancel"])
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 15))
        pause(0.5)
        leaveAppAndReturn(app)
        XCTAssertTrue(app.buttons["privateLock.unlock"].waitFor(timeout: 5))
        pause(2)
        attachEveryScreen("lock-upright")
        guard !isDuoDevice else { return }
        XCUIDevice.shared.orientation = .landscapeLeft
        // Past the turn: a picture taken in it shows the old place and the new one.
        pause(3)
        attachEveryScreen("lock-on-its-side")
        XCUIDevice.shared.orientation = .portrait
        pause(1)
    }

    private func launch(_ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += arguments
        app.launch()
        return app
    }
}
