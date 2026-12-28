import XCTest

/// Page appearance (docs/decisions.md, "Page appearance"): Dark, Light or Off, a pick on a page
/// for that site alone, the default set on purpose, separate from Plain's own Appearance; the one suggestion by
/// the address bar (Dark on a light page in dark colors, Light on a dark page in light colors);
/// the control in the pill and its menu; Site Settings; the Settings row. The conversion itself,
/// both ways, is tested in WebEngineTests (DarkPagesTests).
///
/// `localhost` and `127.0.0.1` are two sites to Plain (the test server answers both).
@MainActor
final class DarkPagesUITests: XCTestCase {
    private var server: TestServer!

    private func launch(_ arguments: [String] = ["-PlainInMemoryStore"]) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil {
            server = try startTestServer()
        }
        let app = XCUIApplication.isolated()
        app.launchArguments += arguments
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
        return app
    }

    /// The other site: the same server by its address instead of `localhost`.
    private func otherSite(_ path: String) -> String {
        server.address(path).replacingOccurrences(of: "localhost", with: "127.0.0.1")
    }

    private func openSettings(_ app: XCUIApplication) {
        let field = app.textFields["searchField"]
        if field.exists && field.hasKeyboardFocus {
            app.closeSearchSheet()
        }
        let settings = app.buttons["menu.settings"]
        // The page sheet can already be up: a tap outside Site Settings closes only that menu, and
        // a tap on More under the sheet would land on whatever the sheet shows there. A popover on
        // its way out (the inner screen) still lists Settings, not hittable: wait for it to go.
        let leaving = NSPredicate(format: "exists == false OR hittable == true")
        _ = fastWait(for: [XCTNSPredicateExpectation(predicate: leaving, object: settings)], timeout: 3)
        if !(settings.exists && settings.isHittable) {
            XCTAssertTrue(app.buttons["more"].waitFor(timeout: 3))
            app.buttons["more"].tap()
            // On a wide screen the first tap can only end the field's editing: tap again.
            if !settings.waitFor(timeout: 2) { app.buttons["more"].tap() }
        }
        XCTAssertTrue(settings.waitFor(timeout: 3))
        settings.tap()
    }

    /// Settings > Appearance > `choice` (Plain's own colors), then Done.
    private func chooseAppearance(_ app: XCUIApplication, _ choice: String) {
        openSettings(app)
        chooseInSettings(app, row: "settings.appearance", choice)
        app.buttons["Done"].tap()
    }

    /// In open Settings, the picker row `row` > `choice`. The row is enabled once the settings
    /// have loaded, and waiting for that also lets a popover (the Duo's inner screen) land: a tap
    /// while it still moves misses the row.
    private func chooseInSettings(_ app: XCUIApplication, row identifier: String, _ choice: String) {
        let row = app.buttons[identifier]
        XCTAssertTrue(row.waitFor(timeout: 3))
        // On a short screen (the Duo's inner screen) a row can start below the sheet's fold.
        let landed = NSPredicate(format: "isEnabled == true")
        _ = fastWait(for: [XCTNSPredicateExpectation(predicate: landed, object: row)], timeout: 5)
        if !row.isHittable { app.swipeUp() }
        let ready = NSPredicate(format: "isEnabled == true AND isHittable == true")
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: ready, object: row)], timeout: 5), .completed)
        row.tap()
        XCTAssertTrue(app.buttons[choice].waitFor(timeout: 2), "\(choice) is in \(identifier)")
        app.buttons[choice].tap()
    }

    private func pageAppearanceRow(_ app: XCUIApplication) -> XCUIElement { app.buttons["settings.pageAppearance"] }

    /// Settings > Page Appearance > `choice` (the default for websites), then Done. On a short
    /// screen (the Duo's inner screen) the row starts below the sheet's fold.
    private func choosePageDefault(_ app: XCUIApplication, _ choice: String) {
        openSettings(app)
        chooseInSettings(app, row: "settings.pageAppearance", choice)
        app.buttons["Done"].tap()
    }

    private var suggestionWait: TimeInterval { 12 }

    private func suggestion(_ app: XCUIApplication) -> XCUIElement { app.buttons["darkPagesSuggestion.turnOn"] }

    /// The card's sentence, as VoiceOver reads it.
    private func suggestionWords(_ app: XCUIApplication, _ beginning: String = "Page Appearance.") -> XCUIElementQuery {
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", beginning))
    }

    /// The card whole: its glass where the container shows, else its sentence and buttons.
    private func suggestionFrame(_ app: XCUIApplication) -> CGRect {
        let container = app.otherElements["darkPagesSuggestion"]
        return container.exists ? container.frame
            : suggestionWords(app).firstMatch.frame.union(suggestion(app).frame).union(app.buttons["darkPagesSuggestion.noThanks"].frame)
    }
    private func control(_ app: XCUIApplication) -> XCUIElement { app.buttons["pill.pageAppearance"] }

    /// The control, where it should show. The phone bar's narrow pill gives the glyph's room to a
    /// host that would not fit beside it (the test server's "⚠ localhost:port" upright on most
    /// phones; docs/state-rules.md, "A host too long for the pill"), and Site Settings keeps the
    /// menu. These tests check the appearance rules, not the fit (PillReloadTests does): there the
    /// phone turns on its side, where the pill has the room, and stays so for the test.
    private func shown(_ app: XCUIApplication) -> XCUIElement {
        let glyph = control(app)
        if !glyph.waitFor(timeout: 3), XCUIDevice.shared.orientation == .portrait, app.onPhoneBar {
            addTeardownBlock { XCUIDevice.shared.orientation = .portrait }
            XCUIDevice.shared.orientation = .landscapeLeft
            _ = glyph.waitFor(timeout: 5)
        }
        return glyph
    }

    private func waitForValue(_ element: XCUIElement, _ value: String, timeout: TimeInterval = 8) -> Bool {
        let predicate = NSPredicate(format: "value == %@", value)
        return fastWait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    /// Picks `appearance` ("dark", "light", "off") from the control's menu in the pill.
    private func pick(_ app: XCUIApplication, _ appearance: String) {
        XCTAssertTrue(shown(app).waitFor(timeout: 8))
        control(app).tap()
        let item = app.buttons["pageAppearance.\(appearance)"]
        XCTAssertTrue(item.waitFor(timeout: 3), "\(appearance) is in the menu")
        item.tap()
    }

    /// Picks `appearance` from Site Settings > Page Appearance (the way in while the pill shows no
    /// control: the page as the site made it).
    private func pickFromSiteSettings(_ app: XCUIApplication, _ appearance: String) {
        app.buttons["more"].tap()
        let site = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Site Settings'")).firstMatch
        if site.waitFor(timeout: 2) { site.tap() }
        // Captioned "Appearance" there, under the site's name (`menu.pageAppearance`).
        let menu = app.buttons["menu.pageAppearance"].firstMatch
        XCTAssertTrue(menu.waitFor(timeout: 3), "Site Settings offers Page Appearance")
        menu.tap()
        let item = app.buttons["pageAppearance.\(appearance)"]
        XCTAssertTrue(item.waitFor(timeout: 3))
        item.tap()
    }


    private func leftForeground(_ app: XCUIApplication, timeout: TimeInterval = 5) -> Bool {
        waitUntil(timeout: timeout) { app.state != .runningForeground }
    }

    func testTurnOnMakesDarkTheDefaultAndASiteKeepsItsOwnChoice() throws {
        let app = try launch()
        chooseAppearance(app, "Dark")
        app.go(to: server.address("/light-site"), heading: "Light Only", timeout: 15)
        XCTAssertFalse(control(app).exists, "nothing chosen: nothing changed, nothing to show")
        XCTAssertTrue(suggestion(app).waitFor(timeout: suggestionWait), "a light page in dark colors suggests it")
        XCTAssertEqual(suggestion(app).label, "Use Dark")
        XCTAssertEqual(suggestionWords(app, "Page Appearance. Show every website dark").count, 1)
        suggestion(app).tap()
        XCTAssertTrue(waitForValue(shown(app), "Dark, all sites"), "the control shows the default it applies")

        // A site that looks wrong: Off for it alone, the default stays.
        pick(app, "off")
        XCTAssertTrue(waitForValue(shown(app), "Off, this site"))
        app.go(to: server.address("/light-site-2"), heading: "Light Only", timeout: 15)
        XCTAssertTrue(waitForValue(shown(app), "Off, this site"), "remembered for the site")
        app.go(to: otherSite("/light-site"), heading: "Light Only", timeout: 15)
        XCTAssertTrue(waitForValue(shown(app), "Dark, all sites"), "the default applies to a new site")
        XCTAssertFalse(suggestion(app).waitFor(timeout: 4), "answered: never again")
        openSettings(app)
        XCTAssertTrue(pageAppearanceRow(app).waitFor(timeout: 3))
        XCTAssertTrue(pageAppearanceRow(app).label.contains("Dark"), "Turn On is the default in Settings: \(pageAppearanceRow(app).label)")
        app.buttons["Done"].tap()
    }

    /// The Duo's inner screen (TestFlight lane capture, 2026-11-28: the card never showed there,
    /// as its light check let a full-width picture outvote the page): with two tabs the card shows
    /// once, under the top bar and the tab strip, centered on the page, in the upper half.
    /// Elsewhere (an iPhone, the outer screen) it skips.
    func testInnerScreenSuggestionShowsOnceUnderTheTopBarAndStrip() throws {
        try skipUnlessAWideWindowIsPossible()
        let app = try launch()
        let window = app.windows.firstMatch.frame
        try XCTSkipUnless(window.width >= 900, "needs the Duo's inner screen in landscape (window is \(Int(window.width)) pt wide)")
        chooseAppearance(app, "Dark")
        // A first tab with a dark design of its own (nothing to suggest), then the light page in a
        // second, so the strip shows.
        app.go(to: server.address("/dark-site"), heading: "Own Dark Design", timeout: 15)
        app.tapNewTab()
        app.go(to: server.address("/light-site"), heading: "Light Only", timeout: 15)
        let strip = app.otherElements["tabStrip"]
        XCTAssertTrue(strip.waitFor(timeout: 3), "two tabs: the strip shows")
        XCTAssertTrue(suggestion(app).waitFor(timeout: suggestionWait), "a light page in dark colors suggests it")
        suggestion(app).waitForStableFrame()
        XCTAssertEqual(suggestionWords(app).count, 1, "one card, in the window looked at")
        // The card's glass, padding and all; its sentence and buttons where VoiceOver shows no frame.
        let card = suggestionFrame(app)
        let pill = app.buttons["addressPill"].frame
        XCTAssertGreaterThanOrEqual(card.minY, pill.maxY, "under the top bar's row: \(card) vs pill \(pill)")
        XCTAssertGreaterThanOrEqual(card.minY, strip.frame.maxY, "not over the strip: \(card) vs strip \(strip.frame)")
        XCTAssertLessThan(card.maxY, window.midY, "by the bar, high on the screen")
        XCTAssertEqual(card.midX, window.midX, accuracy: 1, "centered on the page")
        XCTAssertTrue(window.contains(card))
        attachEveryScreen("dp-inner-suggestion")
        // Left alone it goes, and not again in this session.
        XCTAssertTrue(suggestion(app).waitForNonExistence(timeout: 14))
        app.go(to: otherSite("/light-site"), heading: "Light Only", timeout: 15)
        XCTAssertFalse(suggestion(app).waitFor(timeout: 6), "once a session")
    }

    /// A page's card never shows over Messages (team-chat-polish, 2026-12-18: the dark-pages card
    /// showed over the Plain Team chat in dark colors). Messages open over the window while the
    /// page's moment comes: nothing; Done, the page in front: its whole moment, the card shows.
    /// Phones only: beside the page (a wide window) the page stays in front.
    func testSuggestionWaitsWhileMessagesFillsTheWindow() throws {
        var app = try launch(["-PlainTestStore", "-PlainResetStore"])
        try XCTSkipIf(app.windows.firstMatch.frame.width >= 700, "Messages shows beside the page here")
        chooseAppearance(app, "Dark")
        app.terminate()
        app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainTestStore", "-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "list",
            "-PlainOpen", "http://" + server.address("/light-site"),
        ]
        app.launch()
        let done = app.buttons["messages.done"].firstMatch
        XCTAssertTrue(done.waitFor(timeout: 30), "Messages is open over the page")
        XCTAssertFalse(suggestion(app).waitFor(timeout: suggestionWait), "no page card over Messages")
        done.tap()
        XCTAssertTrue(suggestion(app).waitFor(timeout: suggestionWait), "the page in front: its moment comes")
        attachEveryScreen("dp-after-messages")
    }

    /// A swipe that lands on the card is the page's: the card goes, the next swipes scroll, and the
    /// bar is back at the page's end. At the accessibility sizes the card covers the page's middle
    /// and kept every swipe there (2026-12-21).
    func testASwipeOnTheCardGivesThePageBack() throws {
        let app = try launchDarkWithLargeText()
        app.textFields["searchField"].typeText(server.address("/footer") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Footer Page"].waitFor(timeout: 10))
        XCTAssertTrue(suggestion(app).waitFor(timeout: suggestionWait), "the card shows")
        let shownAt = Date()
        // Past its fade in, for the shot.
        pause(1)
        attachMainScreen("card-1-shown")
        let card = suggestionFrame(app)
        let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: card.midX, dy: card.midY))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -120)))
        XCTAssertTrue(suggestion(app).waitForNonExistence(timeout: 2), "the swipe takes the card away")
        XCTAssertLessThan(Date().timeIntervalSince(shownAt), 7.5, "before its own 8 s are up")
        attachMainScreen("card-2-swiped")
        for _ in 0..<12 { app.webViews.firstMatch.swipeUp(velocity: .fast) }
        let hittable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isHittable == true"), object: app.buttons["addressPill"])
        XCTAssertEqual(fastWait(for: [hittable], timeout: 5), .completed, "the bar is back at the page's end")
        attachMainScreen("card-3-page-end")
    }

    /// Page Appearance at an accessibility text size: the card's answers take a tap, and Site
    /// Settings and Settings both reach it, scrolled to where the larger rows push it down.
    func testPageAppearanceIsReachedAtALargeTextSize() throws {
        let app = try launchDarkWithLargeText()
        app.textFields["searchField"].typeText(server.address("/light-site") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Light Only"].waitFor(timeout: 15))
        XCTAssertTrue(suggestion(app).waitFor(timeout: suggestionWait), "the card shows")
        suggestion(app).waitForStableFrame()
        XCTAssertTrue(app.buttons["darkPagesSuggestion.noThanks"].isHittable, "No Thanks takes a tap")
        XCTAssertTrue(suggestion(app).isHittable, "Use Dark takes a tap")
        suggestion(app).tap()
        XCTAssertTrue(suggestion(app).waitForNonExistence(timeout: 3), "answered")

        app.buttons["more"].tap()
        let site = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Site Settings'")).firstMatch
        XCTAssertTrue(site.waitFor(timeout: 3))
        site.tap()
        pause(1)
        attachMainScreen("ax-1-site-settings")
        let menu = app.buttons["menu.pageAppearance"].firstMatch
        for _ in 0..<5 where !(menu.exists && menu.isHittable) { app.collectionViews.firstMatch.swipeUp(velocity: .slow) }
        attachMainScreen("ax-2-page-appearance")
        XCTAssertTrue(menu.exists && menu.isHittable, "Site Settings reaches Page Appearance")
        menu.tap()
        let off = app.buttons["pageAppearance.off"]
        XCTAssertTrue(off.waitFor(timeout: 3), "its choices show")
        // The last one is a scroll away where the menu is taller than the screen gives it (the closed Duo).
        for _ in 0..<4 where !off.isHittable { app.buttons["pageAppearance.light"].firstMatch.swipeUp(velocity: .slow) }
        attachMainScreen("ax-2b-choices")
        XCTAssertTrue(off.isHittable, "its choices take a tap")
        off.tap()
        pause(1)

        openSettings(app)
        pause(1)
        let row = pageAppearanceRow(app)
        for _ in 0..<6 where !(row.exists && row.isHittable) { app.windows.firstMatch.swipeUp(velocity: .slow) }
        attachMainScreen("ax-3-settings")
        XCTAssertTrue(row.exists && row.isHittable, "Settings reaches Page Appearance")
        XCTAssertTrue(row.label.contains("Dark"), "Use Dark is the default in Settings: \(row.label)")
    }

    /// Plain in dark colors at the third accessibility text size, whatever the simulator is on. Dark
    /// is Plain's own choice, made at the normal size and kept for the second launch: the simulator
    /// does not always follow `XCUIDevice.appearance`, and in light colors no card is due (2026-12-22).
    private func launchDarkWithLargeText() throws -> XCUIApplication {
        let first = try launch(["-PlainTestStore", "-PlainResetStore"])
        chooseAppearance(first, "Dark")
        first.terminate()
        return try launch(["-PlainTestStore", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"])
    }

    func testLightColorsSuggestNothing() throws {
        let app = try launch()
        // Appearance starts on System, so on a dark simulator Plain is dark and the suggestion is
        // right to show (testTurnOn… covers that). Light here makes the test mean what it says.
        chooseAppearance(app, "Light")
        app.go(to: server.address("/light-site"), heading: "Light Only", timeout: 15)
        XCTAssertFalse(suggestion(app).waitFor(timeout: 6), "a light page in light colors: nothing to suggest")
        XCTAssertFalse(control(app).exists)
    }

    // MARK: Light, the mirror

    /// Plain in light colors over a site made only in dark suggests Light, the same way dark Plain
    /// over a light site suggests Dark; Use Light makes it the default, and a site keeps its own.
    /// On every screen: by the pill, inside the window (above it at the bottom, under the top bar
    /// on the Duo's inner screen).
    func testLightIsSuggestedOnADarkOnlySiteAndBecomesTheDefault() throws {
        let app = try launch()
        chooseAppearance(app, "Light")
        app.go(to: server.address("/dark-only-site"), heading: "Dark Only", timeout: 15)
        XCTAssertFalse(control(app).exists, "nothing chosen: nothing changed, nothing to show")
        XCTAssertTrue(suggestion(app).waitFor(timeout: suggestionWait), "a dark page in light colors suggests Light")
        suggestion(app).waitForStableFrame()
        XCTAssertEqual(suggestion(app).label, "Use Light")
        XCTAssertEqual(suggestionWords(app, "Page Appearance. Show every website light").count, 1, "one card, in the same words")
        let window = app.windows.firstMatch.frame
        let card = suggestionFrame(app), pill = app.buttons["addressPill"].frame
        XCTAssertTrue(window.contains(card), "inside the window: \(card) in \(window)")
        let middle = app.chromeOnTop ? window.midX : pill.midX
        XCTAssertEqual(card.midX, middle, accuracy: 24, "centered on the page under a top bar, else on the pill")
        XCTAssertTrue(card.maxY <= pill.minY + 1 || card.minY >= pill.maxY - 1, "beside the pill, never over it: \(card) vs \(pill)")
        attachEveryScreen("pt-light-suggestion")
        suggestion(app).tap()
        XCTAssertTrue(waitForValue(shown(app), "Light, all sites"), "the control shows the default it applies")
        // Settle before the shot.
        pause(0.8)
        attachEveryScreen("pt-light-applied")

        // Plain's own Appearance is untouched: still Light, in its own row.
        openSettings(app)
        XCTAssertTrue(pageAppearanceRow(app).waitFor(timeout: 3))
        XCTAssertTrue(pageAppearanceRow(app).label.contains("Light"), "Use Light is the default in Settings: \(pageAppearanceRow(app).label)")
        XCTAssertTrue(app.buttons["settings.appearance"].label.contains("Light"), "Plain's own colors stay as chosen")
        app.buttons["Done"].tap()

        // A site that looks wrong: Off for it alone, the default stays.
        pick(app, "off")
        XCTAssertTrue(waitForValue(shown(app), "Off, this site"))
        app.go(to: otherSite("/dark-only-site"), heading: "Dark Only", timeout: 15)
        XCTAssertTrue(waitForValue(shown(app), "Light, all sites"), "the default applies to a new site")
        XCTAssertFalse(suggestion(app).waitFor(timeout: 4), "answered: never again")
        // Dark for this site: Plain stays light, the site shows as it was made.
        pick(app, "dark")
        XCTAssertTrue(waitForValue(shown(app), "Dark, this site"))
    }

    /// Light from Site Settings on a dark site, with nothing suggested first on a page that is
    /// dark for what it shows (a player), and the three choices in the menu worded as themes.
    func testLightOnADarkSiteFromSiteSettings() throws {
        let app = try launch()
        chooseAppearance(app, "Light")
        app.go(to: server.address("/dark-player-site"), heading: "Dark Player", timeout: 15)
        XCTAssertFalse(suggestion(app).waitFor(timeout: 6), "dark for what it shows: nothing to suggest")
        XCTAssertFalse(control(app).exists)
        app.go(to: otherSite("/dark-only-site"), heading: "Dark Only", timeout: 15)
        pickFromSiteSettings(app, "light")
        XCTAssertTrue(waitForValue(shown(app), "Light, this site"), "the first pick is this site's")
        control(app).tap()
        for (item, line) in [("dark", "Light sites turn dark"), ("light", "Dark sites turn light"), ("off", "As the site made it")] {
            let button = app.buttons["pageAppearance.\(item)"]
            XCTAssertTrue(button.waitFor(timeout: 3), "\(item) is in the menu")
            XCTAssertTrue(button.isEnabled, "\(item) is offered on a site made only in dark")
            XCTAssertTrue(button.label.contains(line), "\(item) says what it does: \(button.label)")
        }
        // Settle before the shot.
        pause(0.6)
        attachEveryScreen("pt-light-menu")
        app.buttons["pageAppearance.light"].tap()
        XCTAssertTrue(waitForValue(shown(app), "Light, this site"))
    }

    /// A pick on a page is that site's alone, the first one too (owner, 2026-12-26): another site
    /// shows as made, Settings keeps Original, and Use for All Sites is the menu's way to all.
    func testTheFirstPickStaysOnItsSite() throws {
        let app = try launch()
        // Plain light over a light page: no card.
        chooseAppearance(app, "Light")
        app.go(to: server.address("/light-site"), heading: "Light Only", timeout: 15)
        pickFromSiteSettings(app, "dark")
        XCTAssertTrue(waitForValue(shown(app), "Dark, this site"))
        XCTAssertFalse(app.buttons["This Site Only"].waitFor(timeout: 2), "no first-pick toast")
        control(app).tap()
        XCTAssertTrue(app.buttons["pageAppearance.useForAll"].waitFor(timeout: 3), "Use for All Sites is offered")
        // Settle before the shot.
        pause(0.8)
        attachEveryScreen("site-look-menu")
        app.buttons["pageAppearance.dark"].tap()
        app.go(to: otherSite("/light-site"), heading: "Light Only", timeout: 15)
        XCTAssertFalse(control(app).waitFor(timeout: 3), "the other site is as it was made")
        openSettings(app)
        XCTAssertTrue(pageAppearanceRow(app).waitFor(timeout: 3))
        XCTAssertTrue(pageAppearanceRow(app).label.contains("Original"), "no default was set: \(pageAppearanceRow(app).label)")
        app.buttons["Done"].tap()
    }

    /// The question beside a chat in the side pane, where the pill is narrowest: whole words, in
    /// English and Spanish, at the normal and the largest text. Dark rows only.
    /// Captures: scripts/matrix.sh --rows duo-inner-portrait-dark -only-testing:PlainUITests/DarkPagesUITests/testCaptureQuestionBesidePane
    func testCaptureQuestionBesidePane() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        executionTimeAllowance = 600
        server = try startTestServer()
        let languages = [("en", ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]), ("es", ["-AppleLanguages", "(es-419)", "-AppleLocale", "es_MX"])]
        let sizes = [("large", "UICTContentSizeCategoryL"), ("largest", "UICTContentSizeCategoryAccessibilityXXXL")]
        for (language, languageArguments) in languages {
            for (size, category) in sizes {
                let app = XCUIApplication.introSeen()
                app.launchArguments += [
                    "-PlainTestStore", "-PlainResetStore", "-PlainNoLaunchSearch", "-PlainMessagesDesign", "standard",
                    "-PlainMessagesOpen", "conversation:1", "-PlainOpen", "http://" + server.address("/light-site"),
                    "-UIPreferredContentSizeCategoryName", category,
                ] + languageArguments
                app.launch()
                XCTAssertTrue(suggestion(app).waitFor(timeout: 15), "the question came, \(language) \(size)")
                suggestion(app).waitForStableFrame()
                attachMainScreen("question-\(language)-\(size)")
                app.terminate()
            }
        }
    }

    /// Screenshots for review, before and after, in a light and a dark app: a dark-only site as
    /// made and lightened, a light-only site as made and darkened, the Light suggestion, the menu
    /// and Settings. Runs on request (`TEST_RUNNER_PLAIN_CAPTURE=1`).
    func testCapturePageThemes() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        // Capture: the pauses pace the shots.
        // A run's first launch on a slow simulator (the iPad Pro's) stays busy for minutes: every
        // action then waits 60 s for the app to idle, and the card (8 s) is gone before the test
        // looks. That launch is spent here, and the test runs on the next one.
        executionTimeAllowance = 600
        try launch().terminate()
        let app = try launch()
        chooseAppearance(app, "Light")
        app.go(to: server.address("/dark-only-site"), heading: "Dark Only", timeout: 15)
        XCTAssertTrue(suggestion(app).waitFor(timeout: suggestionWait), "the card shows for the capture")
        // Settle before the shot.
        pause(0.6)
        attachEveryScreen("pt-app-light-0-suggestion")
        app.buttons["darkPagesSuggestion.noThanks"].tap()
        for (appearance, tag) in [("Light", "app-light"), ("Dark", "app-dark")] {
            if appearance == "Dark" { chooseAppearance(app, "Dark") }
            let pages = [(server.address("/dark-only-site"), "Dark Only", "dark-site"), (otherSite("/light-site"), "Light Only", "light-site")]
            for (address, heading, site) in pages {
                app.go(to: address, heading: heading, timeout: 15)
                // Off (the default): the site's own choice from the round before goes.
                if control(app).waitFor(timeout: 2) {
                    pick(app, "off")
                    XCTAssertTrue(control(app).waitForNonExistence(timeout: 5), "Off is the default: nothing to show")
                }
                // Settle before the shot.
                pause(1.0)
                attachEveryScreen("pt-\(tag)-\(site)-1-off")
                pickFromSiteSettings(app, "light")
                XCTAssertTrue(waitForValue(shown(app), "Light, this site"))
                // Settle before the shot.
                pause(1.0)
                attachEveryScreen("pt-\(tag)-\(site)-2-light")
                pick(app, "dark")
                XCTAssertTrue(waitForValue(shown(app), "Dark, this site"))
                // Settle before the shot.
                pause(1.0)
                attachEveryScreen("pt-\(tag)-\(site)-3-dark")
            }
            control(app).tap()
            // Settle before the shot.
            pause(0.8)
            attachEveryScreen("pt-\(tag)-4-menu")
            app.buttons["pageAppearance.dark"].tap()
            // Settle before the shot.
            pause(0.6)
            openSettings(app)
            XCTAssertTrue(pageAppearanceRow(app).waitFor(timeout: 3))
            // Settle before the shot.
            pause(0.8)
            attachEveryScreen("pt-\(tag)-5-settings")
            app.buttons["Done"].tap()
        }
    }

    /// Plain light, a light page darkened by Page Appearance, scrolled under its white sticky
    /// header: the status area above follows the converted header, dark, as it does over a page
    /// made dark (docs/decisions.md, "The status area over a darkened page"). Phones, where the
    /// page runs under the status bar.
    func testStatusAreaFollowsADarkenedPagesTop() throws {
        let app = try launch()
        let window = app.windows.firstMatch
        try XCTSkipIf(window.frame.width >= 600, "the top bar covers the status area here")
        chooseAppearance(app, "Light")
        choosePageDefault(app, "Dark")
        continueAfterFailure = true
        var pages = [("/light-sticky-glass", "glass"), ("/sticky-solid", "solid"), ("/light-sticky-theme", "theme"),
                     ("/light-theme", "theme-plain"), ("/dark-header", "made-dark")].map { (server.address($0.0), $0.1) }
        if ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1" {
            pages.insert(("https://developer.apple.com/design/human-interface-guidelines/tab-bars", "live"), at: 0)
        }
        for (address, name) in pages {
            let field = app.textFields["searchField"]
            if !(field.exists && field.hasKeyboardFocus) {
                app.buttons["addressPill"].tap()
                XCTAssertTrue(field.waitFor(timeout: 2))
            }
            field.typeText(address + "\n")
            // The page paints; brightness comes from a screenshot, with no state to wait on.
            pause(name == "live" ? 6 : 2)
            attachEveryScreen("status-\(name)-top")
            print("status-area: \(name) top \(statusAreaBrightness(app))")
            let page = app.webViews.firstMatch
            let start = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -300)), withVelocity: .slow, thenHoldForDuration: 0.3)
            // The page paints; brightness comes from a screenshot, with no state to wait on.
            pause(1.5)
            attachEveryScreen("status-\(name)-scrolled")
            let brightness = statusAreaBrightness(app)
            print("status-area: \(name) scrolled \(brightness)")
            XCTAssertLessThan(brightness, 0.35, "the status area over \(name) is dark (\(brightness))")
            // The bar back for the next address.
            page.swipeDown(velocity: .fast)
            // The page paints; brightness comes from a screenshot, with no state to wait on.
            pause(1)
        }
    }

    /// The same, with the page darkened while it shows: a light page loaded, scrolled and back at
    /// its top, then Page Appearance Dark (and then Plain dark) chosen over it, with no reload.
    /// WebKit keeps its white fill there (dev: 1.0 at the top), so the shell draws the area
    /// (`updateStatusGround`).
    func testStatusAreaFollowsAPageDarkenedInPlace() throws {
        let app = try launch()
        try XCTSkipIf(app.windows.firstMatch.frame.width >= 600, "the top bar covers the status area here")
        continueAfterFailure = true
        chooseAppearance(app, "Light")
        var pages = [(server.address("/light-sticky-glass"), "glass")]
        if ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1" {
            pages.insert(("https://developer.apple.com/design/human-interface-guidelines/tab-bars", "live"), at: 0)
        }
        for (address, name) in pages {
            choosePageDefault(app, "Original")
            let field = app.textFields["searchField"]
            if !(field.exists && field.hasKeyboardFocus) {
                app.buttons["addressPill"].tap()
                XCTAssertTrue(field.waitFor(timeout: 2))
            }
            field.typeText(address + "\n")
            // The page paints; brightness comes from a screenshot, with no state to wait on.
            pause(name == "live" ? 6 : 2)
            let page = app.webViews.firstMatch
            let start = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -300)), withVelocity: .slow, thenHoldForDuration: 0.3)
            // The page paints; brightness comes from a screenshot, with no state to wait on.
            pause(1.5)
            print("status-area: inplace-\(name) light \(statusAreaBrightness(app))")
            page.swipeDown(velocity: .fast)
            // The page paints; brightness comes from a screenshot, with no state to wait on.
            pause(1)
            choosePageDefault(app, "Dark")
            // The page paints; brightness comes from a screenshot, with no state to wait on.
            pause(2.5)
            attachEveryScreen("status-inplace-\(name)-dark")
            let top = statusAreaBrightness(app)
            print("status-area: inplace-\(name) darkened top \(top)")
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -300)), withVelocity: .slow, thenHoldForDuration: 0.3)
            // The page paints; brightness comes from a screenshot, with no state to wait on.
            pause(1.5)
            attachEveryScreen("status-inplace-\(name)-dark-scrolled")
            let scrolled = statusAreaBrightness(app)
            print("status-area: inplace-\(name) darkened scrolled \(scrolled)")
            XCTAssertLessThan(max(top, scrolled), 0.35, "the status area over \(name), darkened in place, is dark")
            page.swipeDown(velocity: .fast)
            // The page paints; brightness comes from a screenshot, with no state to wait on.
            pause(1)
            chooseAppearance(app, "Dark")
            // The page paints; brightness comes from a screenshot, with no state to wait on.
            pause(2.5)
            attachEveryScreen("status-inplace-\(name)-plain-dark")
            let both = statusAreaBrightness(app)
            print("status-area: inplace-\(name) plain-dark \(both)")
            XCTAssertLessThan(both, 0.35, "and with Plain dark too")
            chooseAppearance(app, "Light")
        }
    }

    /// A light page left for another on its site, Dark chosen there, then Back: the page comes
    /// from the back-forward cache with its old choice and is darkened in place as it reports.
    /// WebKit's fill above it is the page as it first showed (white); the shell draws the area
    /// once its load ends (`reconcileDarkPages`).
    func testStatusAreaOverAPageBackFromTheCacheDarkenedOnReturn() throws {
        let app = try launch()
        try XCTSkipIf(app.windows.firstMatch.frame.width >= 600, "the top bar covers the status area here")
        continueAfterFailure = true
        chooseAppearance(app, "Light")
        choosePageDefault(app, "Original")
        app.go(to: server.address("/light-sticky-glass"), heading: "Sticky Nav", timeout: 15)
        // The page paints; brightness comes from a screenshot, with no state to wait on.
        pause(1)
        print("status-area: bfcache first \(statusAreaBrightness(app))")
        app.go(to: server.address("/sticky-solid"), heading: "Sticky Nav", timeout: 15)
        // The same heading as the first page: give the second time to replace it.
        pause(2)
        choosePageDefault(app, "Dark")
        // The page paints; brightness comes from a screenshot, with no state to wait on.
        pause(2.5)
        attachEveryScreen("status-bfcache-next-dark")
        app.buttons["back"].firstMatch.tap()
        // The page paints; brightness comes from a screenshot, with no state to wait on.
        pause(3)
        attachEveryScreen("status-bfcache-back")
        let back = statusAreaBrightness(app)
        print("status-area: bfcache back \(back)")
        XCTAssertLessThan(back, 0.35, "the status area over the page back from the cache, darkened, is dark (\(back))")
        chooseAppearance(app, "Light")
    }

    /// A bar swipe toward a tab whose page was darkened in place: its live preview slides in with
    /// the shell's ground over its status area, not WebKit's stale white. The motion itself is
    /// read from a screen recording made beside this test (`simctl io recordVideo`); the test
    /// holds the preview a third of the way for it and checks the end state.
    func testBarSwipeTowardAPageDarkenedInPlace() throws {
        let app = try launch()
        let window = app.windows.firstMatch
        try XCTSkipIf(window.frame.width >= 600, "the top bar covers the status area here")
        continueAfterFailure = true
        chooseAppearance(app, "Light")
        choosePageDefault(app, "Original")
        app.go(to: server.address("/light-sticky-glass"), heading: "Sticky Nav", timeout: 15)
        // The page paints; brightness comes from a screenshot, with no state to wait on.
        pause(1)
        choosePageDefault(app, "Dark")
        // The page paints; brightness comes from a screenshot, with no state to wait on.
        pause(2.5)
        // A second tab, a dark page of its own.
        app.openTabsMenu()
        let newTab = app.buttons["menu.newTab"]
        XCTAssertTrue(newTab.waitFor(timeout: 3))
        newTab.tap()
        app.go(to: server.address("/dark-header"), heading: "Dark Header Page", timeout: 15)
        // The page paints; brightness comes from a screenshot, with no state to wait on.
        pause(2)
        attachEveryScreen("status-swipe-0-second")
        // Toward the first tab (a finger moving right), held a third of the way, then let go:
        // it springs back.
        let pill = app.buttons["addressPill"].firstMatch
        let start = pill.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
        start.press(
            forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: window.frame.width * 0.35, dy: 0)),
            withVelocity: XCUIGestureVelocity(800), thenHoldForDuration: 1.5
        )
        // The page paints; brightness comes from a screenshot, with no state to wait on.
        pause(1)
        // All the way over.
        pill.swipeRight(velocity: .slow)
        // The page paints; brightness comes from a screenshot, with no state to wait on.
        pause(1.5)
        attachEveryScreen("status-swipe-1-first")
        let landed = statusAreaBrightness(app)
        print("status-area: swipe landed \(landed)")
        XCTAssertLessThan(landed, 0.35, "the status area over the first tab, darkened in place, is dark (\(landed))")
        chooseAppearance(app, "Light")
    }

    /// The median brightness (0 black, 1 white) of points across the status bar's band, clear of
    /// its clock and icons: along its top edge.
    private func statusAreaBrightness(_ app: XCUIApplication) -> CGFloat {
        let screenshot = XCUIScreen.main.screenshot()
        guard let image = screenshot.image.cgImage, let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return 1 }
        let scale = CGFloat(image.width) / app.windows.firstMatch.frame.width
        // Its top 2 pt: above the clock and icons on every phone (the SE's 20 pt bar too).
        let y = Int(2 * scale)
        let step = image.bitsPerPixel / 8
        var values: [CGFloat] = []
        for fraction in [0.02, 0.05, 0.3, 0.35, 0.65, 0.7, 0.95, 0.98] as [CGFloat] {
            let x = Int(CGFloat(image.width) * fraction)
            let offset = y * image.bytesPerRow + x * step
            let r = CGFloat(bytes[offset]), g = CGFloat(bytes[offset + 1]), b = CGFloat(bytes[offset + 2])
            values.append((0.299 * r + 0.587 * g + 0.114 * b) / 255)
        }
        return values.sorted()[values.count / 2]
    }

}
