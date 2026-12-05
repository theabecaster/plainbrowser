import XCTest

/// The first-run intro: skipping it and going through it both end in the focused search field.
/// `-PlainShowIntro` shows it even though the in-memory store would otherwise turn it off.
@MainActor
final class IntroTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    private func launch(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainShowIntro"] + extra
        // The icon step's walk-throughs assume the icon can change, whatever the simulator says.
        if !extra.contains("-PlainAlternateIcons") { app.launchArguments += ["-PlainAlternateIcons", "on"] }
        app.launch()
        return app
    }

    private func assertSearchFieldFocused(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitForExistence(timeout: 5), "no search field after the intro", file: file, line: line)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "keyboard is not up after the intro", file: file, line: line)
        XCTAssertTrue(field.hasKeyboardFocus, "search field is not first responder after the intro", file: file, line: line)
        // The intro is gone, not just hidden behind the field.
        XCTAssertFalse(app.buttons["introSkip"].exists, file: file, line: line)
    }

    private func tapNext(_ app: XCUIApplication, step: String) {
        XCTAssertTrue(app.otherElements["intro.\(step)"].waitForExistence(timeout: 5) || app.buttons["introNext"].waitForExistence(timeout: 1),
                      "step \(step) did not show")
        let next = app.buttons["introNext"]
        XCTAssertTrue(next.waitForExistence(timeout: 5))
        next.tap()
    }

    func testSkipFromTheFirstStep() {
        let app = launch()
        let skip = app.buttons["introSkip"]
        XCTAssertTrue(skip.waitForExistence(timeout: 5), "the intro did not show")
        skip.tap()
        assertSearchFieldFocused(app)
    }

    /// "Made for iPhone Duo" shows only where the window can be a foldable's: the outer screen's
    /// vertical bar edge or a regular-by-regular window (`IntroRules`). The test tells the
    /// simulators apart by width only: a portrait iPhone is under 450 pt wide (440 at most); the
    /// Duo's outer screen (466) and inner screen (951 or 669) are not.
    func testUnfoldRowOnlyOnAFoldable() {
        let app = launch()
        tapNext(app, step: "promise")
        XCTAssertTrue(app.staticTexts["Private Tabs"].waitForExistence(timeout: 5))
        let window = app.windows.firstMatch.frame
        let plainIPhone = window.width < 450
        XCTAssertEqual(app.staticTexts["Made for iPhone Duo"].exists, !plainIPhone)
    }

    func testTapSkipsTheSplash() {
        // `-PlainIntroSplashHold` keeps the splash until a tap, so only the tap can end it.
        let app = launch(["-PlainIntroSplashHold"])
        // Well past the mark's 1.1 s assembly: the splash is still up, no step has come.
        Thread.sleep(forTimeInterval: 3)
        XCTAssertFalse(app.buttons["introNext"].exists, "the splash ended without a tap")
        // A tap lands the mark at once; the promise step follows. The window's middle, not the app
        // element's: on the Duo's inner screen a tap on the app element missed the splash.
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["introNext"].waitForExistence(timeout: 8), "the tap did not end the splash")
    }

    func testFullPath() {
        // The test store, so the "seen" flag (in the isolated defaults) survives the relaunch below.
        let app = launch(["-PlainTestStore", "-PlainResetStore"])
        tapNext(app, step: "promise")
        tapNext(app, step: "inside")

        // Pick an icon, then put the default back. An isolated run keeps the choice in memory and
        // never changes the Home Screen icon, so no system alert comes up.
        let night = app.buttons["introIcon.Night"]
        XCTAssertTrue(night.waitForExistence(timeout: 5))
        night.tap()
        XCTAssertTrue(night.isSelected, "the picked icon is not selected")
        app.buttons["introIcon.Dawn"].tap()
        XCTAssertTrue(app.buttons["introIcon.Dawn"].isSelected, "the default icon is not selected again")
        tapNext(app, step: "icon")

        // The demo plays by itself (clean), then can be flipped back and forth.
        let toggle = app.switches["introBlockingToggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        let on = NSPredicate(format: "value == '1'")
        expectation(for: on, evaluatedWith: toggle)
        waitForExpectations(timeout: 4)
        toggle.switches.firstMatch.tap()
        XCTAssertEqual(toggle.value as? String, "0")

        // Without the default-browser step, the demo is the last step.
        let go = app.buttons["introLetsGo"]
        XCTAssertTrue(go.waitForExistence(timeout: 2))
        go.tap()
        assertSearchFieldFocused(app)

        // Seen: the next launch, where the saved flag decides as for a real user, goes straight to
        // the search field.
        app.terminate()
        let again = XCUIApplication.isolated()
        again.launchArguments += ["-PlainTestStore", "-PlainRespectIntroSeen"]
        again.launch()
        assertSearchFieldFocused(again)
    }

    // MARK: Soundtrack (docs/research/intro-sound.md)

    /// What the intro's music did, from the log `-PlainSoundtrack silent` shows: the whole engine
    /// runs with its output at zero, so the test Macs stay quiet.
    private func soundtrackLog(_ app: XCUIApplication) -> String {
        app.descendants(matching: .any)["soundtrackLog"].firstMatch.value as? String ?? ""
    }

    private func waitForSoundtrack(_ app: XCUIApplication, _ entry: String, timeout: TimeInterval = 8, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if soundtrackLog(app).contains(entry) { return }
            Thread.sleep(forTimeInterval: 0.2)
        }
        XCTFail("the soundtrack never logged \(entry): \(soundtrackLog(app))", file: file, line: line)
    }

    /// The music starts with the splash, moves to each step's scene with the step, resolves on
    /// Let's Go and is gone by itself. The intro moves exactly as without it.
    func testSoundtrackFollowsTheIntro() {
        let app = launch(["-PlainSoundtrack", "silent"])
        XCTAssertTrue(app.buttons["introNext"].waitForExistence(timeout: 8), "the intro did not show")
        waitForSoundtrack(app, "started:audio")
        waitForSoundtrack(app, "scene:promise")
        for (step, scene) in [("promise", "inside"), ("inside", "icon"), ("icon", "blocking")] {
            tapNext(app, step: step)
            waitForSoundtrack(app, "scene:\(scene)")
        }
        let go = app.buttons["introLetsGo"]
        XCTAssertTrue(go.waitForExistence(timeout: 5))
        go.tap()
        // The UI does not wait for the music: the search field is up while the ending rings.
        assertSearchFieldFocused(app)
        waitForSoundtrack(app, "ending:resolve")
        waitForSoundtrack(app, "clip:ending")
        // The ending rings out (about 5 s), then the engine is released.
        waitForSoundtrack(app, "stopped:ended", timeout: 12)
        // The footprint a moment after the engine is released, for the report.
        waitForSoundtrack(app, "memOff:")
        let log = soundtrackLog(app)
        print("SOUNDTRACK LOG: \(log)")
        XCTAssertTrue(log.contains(" off "), "the soundtrack is not off at the end: \(log)")
        XCTAssertTrue(log.contains("playing"), "it never played: \(log)")
        // Each scene in order, and a figure with a step change.
        let scenes = log.split(separator: " ").filter { $0.hasPrefix("scene:") }.map(String.init)
        XCTAssertEqual(scenes, ["scene:splash", "scene:promise", "scene:inside", "scene:icon", "scene:blocking"])
        XCTAssertTrue(log.contains("clip:step-"), "no figure on a step change: \(log)")
        // One transport for the whole intro.
        XCTAssertEqual(log.components(separatedBy: "started:").count - 1, 1, "the music restarted: \(log)")
    }

    /// Skip fades the music with no ending chord.
    func testSkipFadesTheSoundtrack() {
        let app = launch(["-PlainSoundtrack", "silent"])
        let skip = app.buttons["introSkip"]
        XCTAssertTrue(skip.waitForExistence(timeout: 8), "the intro did not show")
        waitForSoundtrack(app, "started:audio")
        skip.tap()
        assertSearchFieldFocused(app)
        waitForSoundtrack(app, "stopped:ended")
        waitForSoundtrack(app, " off")
        let log = soundtrackLog(app)
        XCTAssertTrue(log.contains("ending:fade"), log)
        XCTAssertFalse(log.contains("clip:ending"), "an ending chord on Skip: \(log)")
    }

    // MARK: Haptic music (docs/research/intro-haptics.md)

    /// `-PlainIntroHaptics fake`: the whole haptic companion with a recorder in place of the
    /// Taptic Engine (the simulator has none), following the silent soundtrack's clock.
    private static let hapticMusic = ["-PlainSoundtrack", "silent", "-PlainIntroHaptics", "fake"]

    /// The glyph sits immediately before Skip, says what it is and its state, turns the haptic
    /// music off and on, keeps its place and its state across steps, and the music follows the
    /// steps to the end.
    func testHapticMusicGlyph() throws {
        let app = launch(Self.hapticMusic)
        let glyph = app.descendants(matching: .any)["introHapticsToggle"].firstMatch
        let skip = app.buttons["introSkip"]
        XCTAssertTrue(skip.waitForExistence(timeout: 8), "the intro did not show")
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "no Taptic Engine on an iPad: no glyph (testNoHapticMusicGlyphWithoutATapticEngine)")
        XCTAssertTrue(glyph.waitForExistence(timeout: 3), "no haptic music glyph: \(soundtrackLog(app))")
        XCTAssertEqual(glyph.label, "Haptic Music")
        XCTAssertEqual(glyph.value as? String, "On", "on by default")
        // In Skip's row, immediately before it, a full 44 pt target.
        XCTAssertEqual(glyph.frame.midY, skip.frame.midY, accuracy: 1)
        XCTAssertGreaterThanOrEqual(glyph.frame.width, 44)
        XCTAssertGreaterThanOrEqual(glyph.frame.height, 44)
        XCTAssertLessThanOrEqual(glyph.frame.maxX, skip.frame.minX + 1)
        XCTAssertLessThan(skip.frame.minX - glyph.frame.maxX, 12, "the glyph is not beside Skip")
        let place = glyph.frame
        let skipPlace = skip.frame

        // The engine started with the music and the first step's scene is felt.
        waitForSoundtrack(app, "haptics:engine")
        waitForSoundtrack(app, "haptics:scene:promise:")

        glyph.tap()
        XCTAssertEqual(glyph.value as? String, "Off")
        waitForSoundtrack(app, "haptics:stop")
        // Off stays off on the next step, in the same place; Skip did not move either.
        tapNext(app, step: "promise")
        XCTAssertTrue(app.otherElements["intro.inside"].waitForExistence(timeout: 5) || app.buttons["introNext"].waitForExistence(timeout: 2))
        XCTAssertTrue(glyph.waitForExistence(timeout: 3))
        XCTAssertEqual(glyph.value as? String, "Off")
        XCTAssertEqual(glyph.frame.minX, place.minX, accuracy: 1)
        XCTAssertEqual(skip.frame.minX, skipPlace.minX, accuracy: 1)
        XCTAssertFalse(soundtrackLog(app).contains("haptics:scene:inside"), "felt while off: \(soundtrackLog(app))")

        // Ten quick taps end where an even count must: off. One more: on, and the scene is felt.
        for _ in 0..<10 { glyph.tap() }
        XCTAssertEqual(glyph.value as? String, "Off")
        glyph.tap()
        XCTAssertEqual(glyph.value as? String, "On")
        waitForSoundtrack(app, "haptics:scene:inside:")

        // A step change's figure is felt with its scene, and Let's Go ends on one pluck.
        tapNext(app, step: "inside")
        waitForSoundtrack(app, "haptics:scene:icon:")
        tapNext(app, step: "icon")
        let go = app.buttons["introLetsGo"]
        XCTAssertTrue(go.waitForExistence(timeout: 5))
        go.tap()
        assertSearchFieldFocused(app)
        waitForSoundtrack(app, "haptics:ending:ending:1")
        waitForSoundtrack(app, "haptics:release")
        let log = soundtrackLog(app)
        print("HAPTIC MUSIC LOG: \(log)")
        // One engine for the whole intro, released well before the music's own ring-out ends.
        XCTAssertEqual(log.components(separatedBy: "haptics:engine").count - 1, 1, log)
        let release = try XCTUnwrap(log.range(of: "haptics:release", options: .backwards))
        XCTAssertFalse(log[..<release.lowerBound].contains("stopped:ended"), "the engine outlived the music: \(log)")
        XCTAssertFalse(log[release.upperBound...].contains("haptics:"), "something after the release: \(log)")
    }

    /// One remembered choice: off on the intro is off on the next launch's intro.
    func testHapticMusicChoiceIsRemembered() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "no Taptic Engine on an iPad: no glyph")
        let app = launch(Self.hapticMusic + ["-PlainTestStore", "-PlainResetStore"])
        let glyph = app.descendants(matching: .any)["introHapticsToggle"].firstMatch
        XCTAssertTrue(glyph.waitForExistence(timeout: 10), "no haptic music glyph")
        XCTAssertEqual(glyph.value as? String, "On")
        glyph.tap()
        XCTAssertEqual(glyph.value as? String, "Off")
        app.terminate()

        let again = XCUIApplication.isolated()
        again.launchArguments += ["-PlainTestStore", "-PlainShowIntro", "-PlainAlternateIcons", "on"] + Self.hapticMusic
        again.launch()
        let remembered = again.descendants(matching: .any)["introHapticsToggle"].firstMatch
        XCTAssertTrue(remembered.waitForExistence(timeout: 10), "no haptic music glyph after the relaunch")
        XCTAssertEqual(remembered.value as? String, "Off")
        // Off from the start: the engine never started.
        waitForSoundtrack(again, "scene:promise")
        XCTAssertFalse(soundtrackLog(again).contains("haptics:engine"), soundtrackLog(again))
        // Skip with it off ends cleanly.
        again.buttons["introSkip"].tap()
        assertSearchFieldFocused(again)
    }

    /// Where the haptic music cannot play (no Taptic Engine: the simulator, every iPad), there
    /// is no glyph and Skip stands alone.
    func testNoHapticMusicGlyphWithoutATapticEngine() {
        let app = launch(["-PlainSoundtrack", "silent"])
        XCTAssertTrue(app.buttons["introSkip"].waitForExistence(timeout: 8), "the intro did not show")
        waitForSoundtrack(app, "scene:promise")
        XCTAssertFalse(app.descendants(matching: .any)["introHapticsToggle"].firstMatch.exists)
        XCTAssertFalse(soundtrackLog(app).contains("haptics:"), soundtrackLog(app))
    }

    // MARK: The music glyph (docs/research/intro-sound.md, "The music glyph")

    /// The sound's glyph sits before the haptics glyph in Skip's row, says "Music" and its
    /// choice, goes Automatic, Off, On, Off, fades the sound on the same clock, and keeps its
    /// place and choice across steps.
    func testMusicGlyph() throws {
        let app = launch(Self.hapticMusic)
        let glyph = app.descendants(matching: .any)["introMusicToggle"].firstMatch
        let skip = app.buttons["introSkip"]
        XCTAssertTrue(skip.waitForExistence(timeout: 8), "the intro did not show")
        XCTAssertTrue(glyph.waitForExistence(timeout: 3), "no music glyph: \(soundtrackLog(app))")
        XCTAssertEqual(glyph.label, "Music")
        XCTAssertEqual(glyph.value as? String, "Automatic", "Automatic by default")
        // In Skip's row, before it (and before the haptics glyph where there is one), 44 pt.
        XCTAssertEqual(glyph.frame.midY, skip.frame.midY, accuracy: 1)
        XCTAssertGreaterThanOrEqual(glyph.frame.width, 44)
        XCTAssertLessThanOrEqual(glyph.frame.maxX, skip.frame.minX + 1)
        let haptics = app.descendants(matching: .any)["introHapticsToggle"].firstMatch
        if haptics.exists {
            XCTAssertLessThanOrEqual(glyph.frame.maxX, haptics.frame.minX + 1)
            XCTAssertLessThan(haptics.frame.minX - glyph.frame.maxX, 4, "the two glyphs are not together")
        }
        let place = glyph.frame
        waitForSoundtrack(app, "started:audio")

        // Off: the sound fades on the same clock; no restart.
        glyph.tap()
        XCTAssertEqual(glyph.value as? String, "Off")
        waitForSoundtrack(app, "music:muted")
        waitForSoundtrack(app, "silent:muted")
        XCTAssertEqual(soundtrackLog(app).components(separatedBy: "started:").count - 1, 1, soundtrackLog(app))
        // On: back in, still the same clock.
        glyph.tap()
        XCTAssertEqual(glyph.value as? String, "On")
        waitForSoundtrack(app, "music:unmuted")
        XCTAssertEqual(soundtrackLog(app).components(separatedBy: "started:").count - 1, 1, soundtrackLog(app))
        // The next step keeps the choice and the place.
        tapNext(app, step: "promise")
        waitForSoundtrack(app, "scene:inside")
        XCTAssertEqual(glyph.value as? String, "On")
        XCTAssertEqual(glyph.frame.minX, place.minX, accuracy: 1)
        glyph.tap()
        XCTAssertEqual(glyph.value as? String, "Off")
        app.buttons["introSkip"].tap()
        assertSearchFieldFocused(app)
    }

    /// One remembered choice: Off on the intro is Off on the next launch's, which then runs the
    /// music's clock with no sound; On from there starts the sound from bar 1.
    func testMusicChoiceIsRemembered() throws {
        let app = launch(["-PlainSoundtrack", "silent", "-PlainTestStore", "-PlainResetStore"])
        let glyph = app.descendants(matching: .any)["introMusicToggle"].firstMatch
        XCTAssertTrue(glyph.waitForExistence(timeout: 10), "no music glyph")
        glyph.tap()
        XCTAssertEqual(glyph.value as? String, "Off")
        app.terminate()

        let again = XCUIApplication.isolated()
        again.launchArguments += ["-PlainTestStore", "-PlainShowIntro", "-PlainAlternateIcons", "on", "-PlainSoundtrack", "silent"]
        again.launch()
        let remembered = again.descendants(matching: .any)["introMusicToggle"].firstMatch
        XCTAssertTrue(remembered.waitForExistence(timeout: 10), "no music glyph after the relaunch")
        XCTAssertEqual(remembered.value as? String, "Off")
        waitForSoundtrack(again, "started:clock")
        XCTAssertFalse(soundtrackLog(again).contains("started:audio"), soundtrackLog(again))
        remembered.tap()
        XCTAssertEqual(remembered.value as? String, "On")
        waitForSoundtrack(again, "stopped:music")
        waitForSoundtrack(again, "started:audio")
        again.buttons["introSkip"].tap()
        assertSearchFieldFocused(again)
    }

    /// Settings > Music and the glyphs hold one saved choice (owner, 2026-12-05): Off in
    /// Settings is Off on the next intro, which still runs its clock and shows the glyph; the
    /// glyph's On is what Settings shows after.
    func testSettingsMusicAndTheGlyphShareOneChoice() throws {
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainTestStore", "-PlainResetStore", "-PlainSoundtrack", "silent"]
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        openSettings(app)
        let sound = app.buttons["settings.music.sound"]
        scrollIntoView(sound, in: app)
        XCTAssertTrue(sound.waitForExistence(timeout: 3), "no Settings > Music > Sound")
        XCTAssertTrue(sound.label.contains("Automatic"), sound.label)
        sound.tap()
        XCTAssertTrue(app.buttons["Off"].waitForExistence(timeout: 2))
        app.buttons["Off"].tap()
        app.buttons["Done"].tap()
        app.terminate()

        let intro = XCUIApplication.isolated()
        intro.launchArguments += ["-PlainTestStore", "-PlainShowIntro", "-PlainAlternateIcons", "on", "-PlainSoundtrack", "silent"]
        intro.launch()
        let glyph = intro.descendants(matching: .any)["introMusicToggle"].firstMatch
        XCTAssertTrue(glyph.waitForExistence(timeout: 10), "the glyph shows with the music Off: \(soundtrackLog(intro))")
        XCTAssertEqual(glyph.value as? String, "Off")
        waitForSoundtrack(intro, "started:clock")
        glyph.tap()
        XCTAssertEqual(glyph.value as? String, "On")
        intro.buttons["introSkip"].tap()
        assertSearchFieldFocused(intro)
        intro.terminate()

        let again = XCUIApplication.isolated()
        again.launchArguments += ["-PlainTestStore", "-PlainSoundtrack", "silent"]
        again.launch()
        XCTAssertTrue(again.textFields["searchField"].waitForExistence(timeout: 8))
        openSettings(again)
        let row = again.buttons["settings.music.sound"]
        scrollIntoView(row, in: again)
        XCTAssertTrue(row.waitForExistence(timeout: 3))
        XCTAssertTrue(row.label.contains("On"), "Settings shows the glyph's choice: \(row.label)")
    }

    /// Isolated runs make no soundtrack unless they ask: no engine, no log.
    func testNoSoundtrackInOrdinaryTestRuns() {
        let app = launch()
        XCTAssertTrue(app.buttons["introNext"].waitForExistence(timeout: 8), "the intro did not show")
        XCTAssertFalse(app.descendants(matching: .any)["soundtrackLog"].exists)
    }

    /// Where the icon can't change (an iPhone app on a Mac; `-PlainAlternateIcons off` here), the
    /// intro has no icon step: "What's inside" goes straight on to the blocking demo, and Settings
    /// has no App Icon row.
    func testNoIconPickerWhereTheIconCannotChange() {
        let app = launch(["-PlainAlternateIcons", "off"])
        tapNext(app, step: "promise")
        XCTAssertTrue(app.otherElements["intro.inside"].waitForExistence(timeout: 5), "no What's inside step")
        tapNext(app, step: "inside")
        XCTAssertTrue(app.otherElements["intro.blocking"].waitForExistence(timeout: 5), "the blocking demo does not follow What's inside")
        XCTAssertFalse(app.otherElements["intro.icon"].exists, "the icon step showed")
        XCTAssertFalse(app.buttons["introIcon.Dawn"].exists, "an icon tile showed")
        let go = app.buttons["introLetsGo"]
        XCTAssertTrue(go.waitForExistence(timeout: 5))
        go.tap()
        assertSearchFieldFocused(app)

        // Settings: the other rows, no App Icon.
        app.closeSearchSheet()
        let more = app.buttons["more"]
        XCTAssertTrue(more.waitForExistence(timeout: 3))
        more.tap()
        let settings = app.buttons["menu.settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 3))
        settings.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Appearance'")).firstMatch.waitForExistence(timeout: 5),
                      "Settings did not open")
        XCTAssertFalse(settingsHasRow(app, "settingsAppIcon"), "Settings offers App Icon where the icon can't change")
    }

    /// Where it can change, Settings has the App Icon row (the counterpart of the test above).
    func testSettingsOffersAppIconWhereTheIconCanChange() {
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainAlternateIcons", "on"]
        app.launch()
        let field = app.textFields["searchField"]
        if field.waitForExistence(timeout: 5), field.hasKeyboardFocus {
            app.closeSearchSheet()
        }
        let more = app.buttons["more"]
        XCTAssertTrue(more.waitForExistence(timeout: 3))
        more.tap()
        let settings = app.buttons["menu.settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 3))
        settings.tap()
        XCTAssertTrue(app.otherElements["settingsSheet"].waitForExistence(timeout: 5), "Settings did not open")
        XCTAssertTrue(settingsHasRow(app, "settingsAppIcon"), "no App Icon row in Settings")
    }

    /// Settings is a lazy list: a row below the sheet's fold (the Duo's inner screen in landscape
    /// shows five) is not in the tree until scrolled to. Scrolls down until `identifier` shows or
    /// the list ends, so a missing row is really missing, not just out of view.
    private func settingsHasRow(_ app: XCUIApplication, _ identifier: String) -> Bool {
        let sheet = app.otherElements["settingsSheet"]
        let row = app.buttons[identifier]
        for _ in 0..<6 {
            if row.waitForExistence(timeout: 1) { return true }
            sheet.swipeUp(velocity: .fast)
        }
        return row.exists
    }

    func testDefaultBrowserStepWhenPromptsAreOn() {
        let app = launch(["-PlainForceDefaultBrowserPrompts"])
        for step in ["promise", "inside", "icon", "blocking"] { tapNext(app, step: step) }
        let notNow = app.buttons["introNotNow"]
        XCTAssertTrue(notNow.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["introSetDefault"].exists)
        notNow.tap()
        assertSearchFieldFocused(app)
        // No second offer in the same launch: the start screen keeps its own sentence and Search.
        app.closeSearchSheet()
        XCTAssertTrue(app.buttons["emptyTabAction"].waitForExistence(timeout: 3), "the start screen's Search")
        XCTAssertFalse(app.buttons["defaultBrowserCardClose"].exists, "the default-browser card right after the intro's own step")
    }

    // MARK: Browse for Me (Apple Intelligence)

    /// Walks to the Browse for Me step, which follows the blocking demo.
    private func reachBrowseForMe(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        for step in ["promise", "inside", "icon", "blocking"] { tapNext(app, step: step) }
        XCTAssertTrue(app.otherElements["intro.browseForMe"].waitForExistence(timeout: 5), "no Browse for Me step", file: file, line: line)
    }

    /// Available: nothing to set up; the step only shows the feature, and its row replays the demo.
    func testBrowseForMeWhenAvailable() {
        let app = launch(["-PlainAIAvailability", "available"])
        reachBrowseForMe(app)
        XCTAssertTrue(app.staticTexts["introAIAvailableLine"].waitForExistence(timeout: 3))
        // Where summaries run, the gesture that gets one from a page.
        XCTAssertTrue(app.descendants(matching: .any)["introPinchHint"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["introTurnOnAI"].exists, "an available model needs no setup button")
        let demo = app.buttons["introBrowseDemo"]
        XCTAssertTrue(demo.waitForExistence(timeout: 3))
        demo.tap()
        let go = app.buttons["introLetsGo"]
        XCTAssertTrue(go.waitForExistence(timeout: 3))
        go.tap()
        assertSearchFieldFocused(app)
    }

    /// Off: one button opens Settings; back in Plain the step reads the answer again and shows
    /// its check mark, then goes on.
    func testBrowseForMeTurnOnThenReady() {
        // One answer before the first step, one on arriving at the step, one after Settings.
        let app = launch(["-PlainAIAvailability", "off,off,available"])
        reachBrowseForMe(app)
        let turnOn = app.buttons["introTurnOnAI"]
        XCTAssertTrue(turnOn.waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["introAITurnOnLine"].exists)
        XCTAssertTrue(app.buttons["introAINotNow"].exists)
        // The button is still rising into place as the step arrives; a tap during that can miss,
        // so a second tap goes in if Settings has not come up.
        turnOn.tap()
        if !app.wait(for: .runningBackground, timeout: 8), turnOn.exists { turnOn.tap() }
        // Settings comes up; coming back is what a user does after turning it on.
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 20), "Settings did not open")
        app.activate()
        XCTAssertTrue(app.descendants(matching: .any)["introAIReady"].waitForExistence(timeout: 5), "no check mark after returning")
        XCTAssertFalse(app.buttons["introTurnOnAI"].exists)
        let go = app.buttons["introLetsGo"]
        XCTAssertTrue(go.waitForExistence(timeout: 3))
        go.tap()
        assertSearchFieldFocused(app)
    }

    /// Off, and the user goes on without it: Not Now never blocks.
    func testBrowseForMeNotNow() {
        let app = launch(["-PlainAIAvailability", "off"])
        reachBrowseForMe(app)
        let notNow = app.buttons["introAINotNow"]
        XCTAssertTrue(notNow.waitForExistence(timeout: 3))
        XCTAssertFalse(app.descendants(matching: .any)["introPinchHint"].exists, "no pinch hint while summaries are off")
        notNow.tap()
        assertSearchFieldFocused(app)
    }

    /// Downloading: "getting ready" while the step is up, then the check mark by itself.
    func testBrowseForMeGettingReadyUpdates() {
        // Before the first step, on arriving, then two rechecks 2 s apart: ready about 4 s in.
        let app = launch(["-PlainAIAvailability", "notReady,notReady,notReady,available"])
        reachBrowseForMe(app)
        XCTAssertTrue(app.descendants(matching: .any)["introAIGettingReady"].waitForExistence(timeout: 3), "no getting-ready line")
        XCTAssertFalse(app.buttons["introTurnOnAI"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["introAIReady"].waitForExistence(timeout: 8), "the step did not update when the model was ready")
        app.buttons["introLetsGo"].tap()
        assertSearchFieldFocused(app)
    }

    /// A phone that can't run Apple Intelligence never sees the step: the demo is the last step.
    func testNoBrowseForMeStepWhenNotEligible() {
        let app = launch(["-PlainAIAvailability", "notEligible"])
        for step in ["promise", "inside", "icon"] { tapNext(app, step: step) }
        let go = app.buttons["introLetsGo"]
        XCTAssertTrue(go.waitForExistence(timeout: 5))
        XCTAssertTrue(app.otherElements["intro.blocking"].exists)
        go.tap()
        assertSearchFieldFocused(app)
    }

    /// With the default-browser step too, Browse for Me comes first and the default step ends.
    func testBrowseForMeBeforeDefaultBrowserStep() {
        let app = launch(["-PlainAIAvailability", "available", "-PlainForceDefaultBrowserPrompts"])
        reachBrowseForMe(app)
        tapNext(app, step: "browseForMe")
        XCTAssertTrue(app.buttons["introSetDefault"].waitForExistence(timeout: 5))
    }

}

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
        // with it, and with both music glyphs (the haptics glyph needs a stand-in Taptic Engine).
        app.launchArguments += ["-PlainSoundtrack", "silent", "-PlainIntroHaptics", "fake"]
        // `TEST_RUNNER_PLAIN_CAPTURE_AI` adds the Browse for Me step in that state (`available`).
        if let ai = ProcessInfo.processInfo.environment["PLAIN_CAPTURE_AI"] { app.launchArguments += ["-PlainAIAvailability", ai] }
        app.launch()
        pause(0.5)
        shot("0-splash", app)
        let next = app.buttons["introNext"]
        XCTAssertTrue(next.waitForExistence(timeout: 5))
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
        if app.otherElements["intro.browseForMe"].waitForExistence(timeout: 2) {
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
        // Settings > Music: the saved choice the glyphs also change.
        openSettings(app)
        let musicRow = app.buttons["settings.music.sound"]
        scrollIntoView(musicRow, in: app)
        if musicRow.waitForExistence(timeout: 3) {
            pause(0.6)
            shot("10-settings-music", app)
        }
    }

    /// Settings > About > Intro Music: the music's credits as rows (never captured before).
    func testCaptureAboutCredits() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore"]
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitForExistence(timeout: 8))
        openSettings(app)
        let about = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'About'")).firstMatch
        // The last row: the list makes it only once scrolled to. (Music may be past the fold too:
        // the list itself says Settings is up.)
        XCTAssertTrue(app.collectionViews.firstMatch.waitForExistence(timeout: 3))
        for _ in 0..<8 where !(about.exists && about.isHittable) { app.collectionViews.firstMatch.swipeUp() }
        XCTAssertTrue(about.waitForExistence(timeout: 3))
        about.tap()
        let credits = app.buttons["Intro Music"]
        XCTAssertTrue(credits.waitForExistence(timeout: 3), "no Intro Music in About")
        credits.tap()
        pause(1.0)
        shot("11-about-credits", app)
        app.swipeUp(velocity: .slow)
        pause(0.8)
        shot("11b-about-credits-end", app)
    }

    /// The haptic music's glyph beside Skip, on and off, for the device matrix (iPads show none).
    func testCaptureHapticMusicGlyph() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = XCUIApplication.isolated()
        // The haptic companion with a recorder in place of the Taptic Engine, on the silent
        // soundtrack's clock: the glyph shows as on a real phone.
        app.launchArguments += ["-PlainInMemoryStore", "-PlainShowIntro", "-PlainAlternateIcons", "on", "-PlainSoundtrack", "silent", "-PlainIntroHaptics", "fake"]
        app.launch()
        let next = app.buttons["introNext"]
        XCTAssertTrue(next.waitForExistence(timeout: 8))
        pause(1.8)
        shot("h1-promise-on", app)
        let glyph = app.descendants(matching: .any)["introHapticsToggle"].firstMatch
        if glyph.exists {
            glyph.tap()
            pause(0.6)
            shot("h2-promise-off", app)
        }
        next.tap()
        pause(2.2)
        shot("h3-inside", app)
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
        XCTAssertTrue(next.waitForExistence(timeout: 5))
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
        XCTAssertTrue(app.buttons["defaultBrowserCardButton"].waitForExistence(timeout: 5))
        pause(1.2)
        shot("start-card-1", app)
        // A New Tab, so there is a tab to show as a card (no tab, no switcher).
        app.typeKey("t", modifierFlags: .command)
        pause(1.0)
        if field.exists, field.hasKeyboardFocus { app.closeSearchSheet() }
        pause(1.0)
        guard app.buttons["tabs"].firstMatch.waitForExistence(timeout: 3) else { return }
        app.buttons["tabs"].firstMatch.tap()
        pause(1.5)
        shot("start-card-2-switcher", app)
        let card = app.scrollViews["tabGallery"].descendants(matching: .any).matching(identifier: "tabCard").firstMatch
        if card.exists { card.tap() }
        pause(1.2)
        app.buttons["defaultBrowserCardClose"].tap()
        pause(1.2)
        shot("start-card-3-closed", app)
        let privateTab = app.buttons["start.privateTab"]
        if privateTab.waitForExistence(timeout: 2) {
            privateTab.tap()
            pause(0.8)
            if field.exists, field.hasKeyboardFocus { app.closeSearchSheet() }
            pause(1.2)
            shot("start-card-4-private", app)
        }
    }
}

/// Settings, from the bar's More menu (the search field closed first).
@MainActor
private func openSettings(_ app: XCUIApplication) {
    let field = app.textFields["searchField"]
    if field.exists && field.hasKeyboardFocus { app.closeSearchSheet() }
    XCTAssertTrue(app.buttons["more"].waitForExistence(timeout: 3))
    app.buttons["more"].tap()
    let settings = app.buttons["menu.settings"]
    XCTAssertTrue(settings.waitForExistence(timeout: 3))
    settings.tap()
}

/// Scrolls Settings' list until `element` sits well inside the screen (a row under the fold).
/// The list makes a row only once it comes on screen, so a row past the fold (Music, on the Duo's
/// short outer screen) does not exist until then: scroll first, check after.
@MainActor
private func scrollIntoView(_ element: XCUIElement, in app: XCUIApplication) {
    // The sheet's list, once it is up, before the first look at the row.
    _ = app.collectionViews.firstMatch.waitForExistence(timeout: 3)
    let bottom = app.windows.firstMatch.frame.maxY - 120
    for _ in 0..<6 where !element.exists || element.frame.maxY > bottom {
        app.collectionViews.firstMatch.swipeUp(velocity: .slow)
    }
}
