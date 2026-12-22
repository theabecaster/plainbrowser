import XCTest

/// Walks the intro slowly for screen recordings and design review, attaching a screenshot of each
/// step. Runs only when `PLAIN_CAPTURE=1` reaches the runner (see CaptureTests).
@MainActor
final class IntroCaptureTests: XCTestCase {
    /// Every screen (the Duo's inner one shows only while open), named by size when there are two.
    private func shot(_ name: String, _ app: XCUIApplication) {
        for screen in XCUIScreen.screens {
            let image = screen.screenshot()
            let size = image.image.size
            let suffix = XCUIScreen.screens.count > 1 ? "-\(Int(size.width))x\(Int(size.height))" : ""
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = name + suffix
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    private func pause(_ seconds: Double) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    func testCaptureIntro() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainShowIntro", "-PlainForceDefaultBrowserPrompts", "-PlainAlternateIcons", "on"]
        // The music runs (output at zero), as it does for a real user: the captures show the intro
        // with it, and with the music's glyph.
        app.launchArguments += ["-PlainSoundtrack", "silent", "-PlainIntroHaptics", "fake"]
        // `TEST_RUNNER_PLAIN_CAPTURE_AI` adds the Browse for Me step in that state (`available`).
        if let ai = ProcessInfo.processInfo.environment["PLAIN_CAPTURE_AI"] { app.launchArguments += ["-PlainAIAvailability", ai] }
        app.launch()
        pause(0.5)
        shot("0-splash", app)
        let next = app.buttons["introNext"]
        XCTAssertTrue(next.waitFor(timeout: 5))
        pause(1.6)
        shot("1-promise", app)
        // The music glyph Off, then On again (its two looks).
        let music = app.descendants(matching: .any)["introMusicToggle"].firstMatch
        if music.exists {
            music.tap()
            pause(0.6)
            shot("1b-promise-music-off", app)
            music.tap()
            pause(0.4)
        }
        next.tap()
        pause(2.2)
        shot("2-inside", app)
        next.tap()
        pause(2.0)
        shot("3-icon", app)
        app.buttons["introIcon.Coral"].tap()
        pause(1.0)
        if app.alerts.firstMatch.exists { app.alerts.firstMatch.buttons.firstMatch.tap() }
        pause(1.0)
        shot("3b-icon-picked", app)
        app.buttons["introIcon.Dawn"].tap()
        pause(1.0)
        if app.alerts.firstMatch.exists { app.alerts.firstMatch.buttons.firstMatch.tap() }
        next.tap()
        pause(0.9)
        shot("4-blocking-cluttered", app)
        pause(2.0)
        shot("5-blocking-clean", app)
        app.switches["introBlockingToggle"].switches.firstMatch.tap()
        pause(1.5)
        shot("6-blocking-off", app)
        app.switches["introBlockingToggle"].switches.firstMatch.tap()
        pause(1.5)
        next.tap()
        // Browse for Me where Apple Intelligence can run (`PLAIN_CAPTURE_AI`, below), played out.
        if app.otherElements["intro.browseForMe"].waitFor(timeout: 2) {
            pause(5.0)
            shot("6b-browse", app)
            next.tap()
        }
        pause(2.0)
        shot("7-default", app)
        app.buttons["introNotNow"].tap()
        pause(0.35)
        shot("8-dissolve", app)
        pause(1.5)
        shot("9-search", app)
    }

    /// The tour's last look at Skip Tour, the setup pages (the default page asking and answered, the
    /// account page) and Settings' row. `matrix.sh --record` shows the answer arriving.
    func testCaptureSetupPages() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainShowIntro", "-PlainForceDefaultBrowserPrompts", "-PlainIntroMessages",
                                "-PlainDefaultBrowserAnswer", "default", "-PlainSoundtrack", "silent", "-PlainIntroHaptics", "fake"]
        app.launch()
        let skip = app.buttons["introSkip"]
        XCTAssertTrue(skip.waitFor(timeout: 10))
        pause(1.8)
        shot("setup-0-tour", app)
        skip.tap()
        let set = app.buttons["introSetDefault"]
        XCTAssertTrue(set.waitFor(timeout: 5))
        pause(4)
        shot("setup-1-default-asking", app)
        set.tap()
        app.leaveForSettingsAndReturn()
        XCTAssertTrue(app.buttons["introNext"].waitFor(timeout: 8), "the return did not reach the page")
        XCTAssertEqual(app.descendants(matching: .any)["introDefaultHeadline"].firstMatch.label, "Plain is your default")
        pause(2)
        shot("setup-2-default-done", app)
        app.buttons["introNext"].tap()
        XCTAssertTrue(app.buttons["introMessagesApple"].waitFor(timeout: 5))
        pause(2)
        shot("setup-3-account", app)
        app.buttons["introMessagesEmail"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 5))
        pause(2)
        shot("setup-3b-account-email", app)
        let top = app.buttons["introTopNotNow"]
        let way = top.exists ? top : app.buttons["introNotNow"]
        XCTAssertTrue(way.isHittable, "no way on with the email field open")
        way.tap()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 8))
        app.terminate()

        // The largest plain text size, where "Skip Tour" is widest beside the music's glyph.
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXXXL"]
        app.launch()
        XCTAssertTrue(skip.waitFor(timeout: 10))
        pause(1.8)
        shot("setup-5-tour-xxxl", app)
        let music = app.descendants(matching: .any)["introMusicToggle"].firstMatch
        XCTAssertLessThanOrEqual(music.frame.maxX, skip.frame.minX + 1, "the glyph runs into Skip Tour")
        XCTAssertLessThanOrEqual(skip.frame.maxX, app.windows.firstMatch.frame.maxX, "Skip Tour runs off the screen")
        skip.tap()
        XCTAssertTrue(set.waitFor(timeout: 5))
        pause(3)
        shot("setup-6-default-xxxl", app)
        app.terminate()

        let settings = XCUIApplication.isolated()
        settings.launchArguments += ["-PlainInMemoryStore", "-PlainForceDefaultBrowserPrompts"]
        settings.launch()
        XCTAssertTrue(settings.textFields["searchField"].waitFor(timeout: 8))
        openSettings(settings)
        // At the largest sizes the row is made only once scrolled to.
        let sheet = settings.otherElements["settingsSheet"]
        XCTAssertTrue(sheet.collectionViews.firstMatch.waitFor(timeout: 5))
        let row = settings.buttons["settings.defaultBrowser"]
        for _ in 0..<4 where !row.exists { settings.scroll(sheet) }
        XCTAssertTrue(row.exists)
        pause(1)
        shot("setup-4-settings", settings)
    }

    /// Settings > About > Intro Music: the music's credits as rows (never captured before).
    func testCaptureAboutCredits() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore"]
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 8))
        openSettings(app)
        let about = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'About'")).firstMatch
        // Wait for the list, not a row in it: rows below the first screen (About; Import too,
        // since AutoFill came above it) are made only once scrolled to.
        let sheet = app.otherElements["settingsSheet"]
        XCTAssertTrue(sheet.collectionViews.firstMatch.waitFor(timeout: 3), "Settings opened")
        for _ in 0..<8 where !(about.exists && about.isHittable) { app.scroll(sheet) }
        XCTAssertTrue(about.waitFor(timeout: 3))
        about.tap()
        let credits = app.buttons["Intro Music"]
        _ = credits.waitFor(timeout: 3)
        XCTAssertTrue(app.scroll(sheet, until: credits), "no Intro Music in About")
        credits.tap()
        pause(1.0)
        shot("11-about-credits", app)
        // To the end: a drag there moves nothing more.
        for _ in 0..<6 { app.scroll(sheet) }
        shot("11b-about-credits-end", app)
    }

    /// The music's one glyph beside Skip, on and off, for the device matrix.
    func testCaptureMusicGlyph() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = XCUIApplication.isolated()
        // The silent soundtrack and the haptic companion with a recorder in place of the Taptic
        // Engine: the glyph shows as on a real phone.
        app.launchArguments += ["-PlainInMemoryStore", "-PlainShowIntro", "-PlainAlternateIcons", "on", "-PlainSoundtrack", "silent", "-PlainIntroHaptics", "fake"]
        app.launch()
        let next = app.buttons["introNext"]
        XCTAssertTrue(next.waitFor(timeout: 8))
        pause(1.8)
        shot("h1-promise-on", app)
        let glyph = app.descendants(matching: .any)["introMusicToggle"].firstMatch
        if glyph.exists {
            glyph.tap()
            pause(0.6)
            shot("h2-promise-off", app)
        }
        next.tap()
        pause(2.2)
        shot("h3-inside", app)
    }

    /// The device's volume at zero (owner, 2026-12-17), for the device matrix: the glyph Off, the
    /// volume slider opening beside it (two shots apart), the glyph On once the volume is up,
    /// and the row after the slider tucked away.
    func testCaptureVolumeAtZero() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainShowIntro", "-PlainAlternateIcons", "on", "-PlainSoundtrack", "silent", "-PlainIntroHaptics", "fake", "-PlainSystemVolume", "0"]
        app.launch()
        XCTAssertTrue(app.buttons["introNext"].waitFor(timeout: 8))
        pause(1.8)
        shot("v1-volume-zero-off", app)
        let glyph = app.descendants(matching: .any)["introMusicToggle"].firstMatch
        XCTAssertTrue(glyph.waitFor(timeout: 3), "no music glyph")
        glyph.tap()
        pause(0.12)
        shot("v2a-slider-opening", app)
        pause(0.6)
        shot("v2b-slider-open", app)
        let slider = app.sliders["introVolumeSlider"]
        XCTAssertTrue(slider.waitFor(timeout: 2), "no volume slider")
        slider.adjust(toNormalizedSliderPosition: 0.6)
        pause(0.3)
        shot("v3-volume-up-on", app)
        pause(2.0)
        shot("v4-slider-tucked", app)
    }

    /// The Browse for Me step in one availability state, for the device matrix:
    /// `TEST_RUNNER_PLAIN_CAPTURE_AI` is the `-PlainAIAvailability` value (default `available`),
    /// `PLAIN_CAPTURE_TAG` names the shots.
    func testCaptureBrowseForMe() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let state = environment["PLAIN_CAPTURE_AI"] ?? "available"
        let tag = environment["PLAIN_CAPTURE_TAG"] ?? "shot"
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainShowIntro", "-PlainAIAvailability", state, "-PlainAlternateIcons", "on"]
        app.launch()
        let next = app.buttons["introNext"]
        XCTAssertTrue(next.waitFor(timeout: 5))
        for _ in 0..<4 {
            pause(0.9)
            next.tap()
        }
        pause(0.4)
        shot("ai-\(tag)-a-playing", app)
        pause(4.0)
        shot("ai-\(tag)-b-played", app)
        if app.buttons["introTurnOnAI"].exists {
            app.buttons["introTurnOnAI"].tap()
            _ = app.wait(for: .runningBackground, timeout: 10)
            pause(1.0)
            app.activate()
            pause(1.5)
            shot("ai-\(tag)-c-returned", app)
        } else if app.descendants(matching: .any)["introAIGettingReady"].exists {
            pause(3.0)
            shot("ai-\(tag)-c-ready", app)
        }
    }

    /// The start screen with the default-browser card (forced on), its card in the switcher, the
    /// start screen once the card is closed, and the private start screen.
    func testCaptureEmptyTabCard() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainForceDefaultBrowserPrompts"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        let field = app.textFields["searchField"]
        if field.exists, field.hasKeyboardFocus { app.closeSearchSheet() }
        XCTAssertTrue(app.buttons["defaultBrowserCardButton"].waitFor(timeout: 5))
        pause(1.2)
        shot("start-card-1", app)
        // A New Tab, so there is a tab to show as a card (no tab, no switcher).
        app.typeKey("t", modifierFlags: .command)
        pause(1.0)
        if field.exists, field.hasKeyboardFocus { app.closeSearchSheet() }
        pause(1.0)
        guard app.hasPhoneBar() || app.tabsButton.waitFor(timeout: 3) else { return }
        app.openSwitcher()
        pause(1.5)
        shot("start-card-2-switcher", app)
        let card = app.scrollViews["tabGallery"].descendants(matching: .any).matching(identifier: "tabCard").firstMatch
        if card.exists { card.tap() }
        pause(1.2)
        app.buttons["defaultBrowserCardClose"].tap()
        pause(1.2)
        shot("start-card-3-closed", app)
        let privateTab = app.buttons["start.privateTab"]
        if privateTab.waitFor(timeout: 2) {
            privateTab.tap()
            pause(0.8)
            if field.exists, field.hasKeyboardFocus { app.closeSearchSheet() }
            pause(1.2)
            shot("start-card-4-private", app)
        }
    }
}

/// The launch after a kill on a setup page that no longer applies: splash, then the browser. Proof is
/// the recording (`scripts/matrix.sh --record`).
final class IntroResumeCaptureTests: XCTestCase {
    @MainActor func testCaptureResumeWithNothingLeft() {
        continueAfterFailure = false
        var app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainTestStore", "-PlainResetStore", "-PlainRespectIntroSeen", "-PlainForceDefaultBrowserPrompts"]
        app.launch()
        XCTAssertTrue(app.buttons["introSkip"].waitFor(timeout: 10))
        app.buttons["introSkip"].tap()
        XCTAssertTrue(app.buttons["introSetDefault"].waitFor(timeout: 5))
        app.terminate()

        app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainTestStore", "-PlainRespectIntroSeen", "-PlainSplash"]
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 15))
        XCTAssertFalse(app.buttons["introSkip"].exists, "the tour does not come back")
    }
}

extension XCUIApplication {
    /// To the system's Settings and back, as the default page's trip goes.
    @MainActor func leaveForSettingsAndReturn() {
        XCUIApplication.leaveForAnotherApp()
        XCTAssertTrue(wait(for: .runningBackground, timeout: 10) || state == .runningBackgroundSuspended, "Plain did not leave")
        activate()
        XCTAssertTrue(wait(for: .runningForeground, timeout: 15), "Plain did not come back")
    }
}

/// Settings, from the bar's More menu (the search field closed first).
@MainActor
private func openSettings(_ app: XCUIApplication) {
    let field = app.textFields["searchField"]
    if field.exists && field.hasKeyboardFocus { app.closeSearchSheet() }
    XCTAssertTrue(app.buttons["more"].waitFor(timeout: 3))
    app.buttons["more"].tap()
    let settings = app.buttons["menu.settings"]
    XCTAssertTrue(settings.waitFor(timeout: 3))
    settings.tap()
}
