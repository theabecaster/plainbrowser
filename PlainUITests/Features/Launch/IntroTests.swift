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
        XCTAssertTrue(field.waitFor(timeout: 5), "no search field after the intro", file: file, line: line)
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 5), "keyboard is not up after the intro", file: file, line: line)
        XCTAssertTrue(field.hasKeyboardFocus, "search field is not first responder after the intro", file: file, line: line)
        // The intro is gone, not just hidden behind the field.
        XCTAssertFalse(app.buttons["introSkip"].exists, file: file, line: line)
    }

    private func tapNext(_ app: XCUIApplication, step: String) {
        XCTAssertTrue(app.otherElements["intro.\(step)"].waitFor(timeout: 5) || app.buttons["introNext"].waitFor(timeout: 1),
                      "step \(step) did not show")
        let next = app.buttons["introNext"]
        XCTAssertTrue(next.waitFor(timeout: 5))
        next.tap()
    }

    func testSkipFromTheFirstStep() {
        let app = launch()
        let skip = app.buttons["introSkip"]
        XCTAssertTrue(skip.waitFor(timeout: 5), "the intro did not show")
        skip.tap()
        assertSearchFieldFocused(app)
    }

    /// "Made for iPhone Duo" shows only where the window can be a foldable's: the outer screen's
    /// vertical bar edge or a regular-by-regular window (`IntroRules`). The test tells the
    /// simulators apart by width only: a portrait iPhone is under 450 pt wide (440 at most); the
    /// Duo's outer screen (466) and inner screen (951 or 669) are not. An iPad never shows it.
    func testUnfoldRowOnlyOnAFoldable() {
        let app = launch()
        tapNext(app, step: "promise")
        XCTAssertTrue(app.staticTexts["Private Tabs"].waitFor(timeout: 5))
        let window = app.windows.firstMatch.frame
        let isDuo = window.width >= 450 && UIDevice.current.userInterfaceIdiom == .phone
        XCTAssertEqual(app.staticTexts["Made for iPhone Duo"].exists, isDuo)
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
        XCTAssertTrue(app.buttons["introNext"].waitFor(timeout: 8), "the tap did not end the splash")
    }

    func testFullPath() {
        // The test store, so the "seen" flag (in the isolated defaults) survives the relaunch below.
        let app = launch(["-PlainTestStore", "-PlainResetStore"])
        tapNext(app, step: "promise")
        tapNext(app, step: "inside")

        // Pick an icon, then put the default back. An isolated run keeps the choice in memory and
        // never changes the Home Screen icon, so no system alert comes up.
        let night = app.buttons["introIcon.Night"]
        XCTAssertTrue(night.waitFor(timeout: 5))
        night.tap()
        XCTAssertTrue(night.isSelected, "the picked icon is not selected")
        app.buttons["introIcon.Dawn"].tap()
        XCTAssertTrue(app.buttons["introIcon.Dawn"].isSelected, "the default icon is not selected again")
        tapNext(app, step: "icon")

        // The demo plays by itself (clean), then can be flipped back and forth.
        let toggle = app.switches["introBlockingToggle"]
        XCTAssertTrue(toggle.waitFor(timeout: 5))
        let on = NSPredicate(format: "value == '1'")
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: on, object: toggle)], timeout: 4), .completed,
                       "the demo did not turn blocking on")
        toggle.switches.firstMatch.tap()
        // The switch's value reaches the accessibility tree a moment after the touch: read too
        // soon it is still on (probed 2026-12-16: every tap turns it, and the demo's own play
        // never turns it back, before, during or after it).
        let off = NSPredicate(format: "value == '0'")
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: off, object: toggle)], timeout: 3), .completed,
                       "the tap did not turn blocking off")

        // Without the default-browser step, the demo is the last step.
        let go = app.buttons["introLetsGo"]
        XCTAssertTrue(go.waitFor(timeout: 2))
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
        XCTAssertTrue(app.buttons["introNext"].waitFor(timeout: 8), "the intro did not show")
        waitForSoundtrack(app, "started:audio")
        waitForSoundtrack(app, "scene:promise")
        for (step, scene) in [("promise", "inside"), ("inside", "icon"), ("icon", "blocking")] {
            tapNext(app, step: step)
            waitForSoundtrack(app, "scene:\(scene)")
        }
        let go = app.buttons["introLetsGo"]
        XCTAssertTrue(go.waitFor(timeout: 5))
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
        XCTAssertTrue(skip.waitFor(timeout: 8), "the intro did not show")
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

    /// The music's one glyph sits immediately before Skip, says "Music" and On or Off, turns the
    /// music and the haptic music off and on together (owner, 2026-12-05: one button), fades the
    /// sound on the same clock, keeps its place and choice across steps, and the music follows
    /// the steps to the end.
    func testMusicGlyphTurnsMusicAndHapticsTogether() throws {
        let app = launch(Self.hapticMusic)
        let glyph = app.descendants(matching: .any)["introMusicToggle"].firstMatch
        let skip = app.buttons["introSkip"]
        XCTAssertTrue(skip.waitFor(timeout: 8), "the intro did not show")
        XCTAssertTrue(glyph.waitFor(timeout: 3), "no music glyph: \(soundtrackLog(app))")
        XCTAssertEqual(glyph.label, "Music")
        XCTAssertEqual(glyph.value as? String, "On", "on by default")
        XCTAssertFalse(app.descendants(matching: .any)["introHapticsToggle"].firstMatch.exists, "a second glyph")
        // In Skip's row, immediately before it. The glyph draws tight (12 pt gaps) and its tap area
        // reaches `IntroLayout.targetOutset` (8 pt) past each side: a full 44 pt target.
        XCTAssertEqual(glyph.frame.midY, skip.frame.midY, accuracy: 1)
        XCTAssertGreaterThanOrEqual(glyph.frame.width + 2 * 8, 44)
        XCTAssertGreaterThanOrEqual(glyph.frame.height, 44)
        XCTAssertLessThanOrEqual(glyph.frame.maxX, skip.frame.minX + 1)
        XCTAssertLessThan(skip.frame.minX - glyph.frame.maxX, 12, "the glyph is not beside Skip")
        let place = glyph.frame
        let skipPlace = skip.frame
        // No Taptic Engine on an iPad: the glyph is the music's alone.
        let felt = UIDevice.current.userInterfaceIdiom == .phone
        waitForSoundtrack(app, "started:audio")
        if felt { waitForSoundtrack(app, "haptics:scene:promise:") }

        // Off: the sound fades on the same clock (no restart), and the feel stops with it.
        glyph.tap()
        XCTAssertEqual(glyph.value as? String, "Off")
        waitForSoundtrack(app, "music:muted")
        waitForSoundtrack(app, "silent:muted")
        if felt { waitForSoundtrack(app, "haptics:stop") }
        XCTAssertEqual(soundtrackLog(app).components(separatedBy: "started:").count - 1, 1, soundtrackLog(app))
        // Off's symbol (speaker.slash) is narrower than On's (speaker.wave.2): the glyph keeps
        // its trailing edge beside Skip, and its leading edge moves with the symbol.
        XCTAssertEqual(glyph.frame.maxX, place.maxX, accuracy: 1)
        let offPlace = glyph.frame
        // Off stays off on the next step, in the same place; Skip did not move either.
        tapNext(app, step: "promise")
        waitForSoundtrack(app, "scene:inside")
        XCTAssertEqual(glyph.value as? String, "Off")
        XCTAssertEqual(glyph.frame.minX, offPlace.minX, accuracy: 1)
        XCTAssertEqual(skip.frame.minX, skipPlace.minX, accuracy: 1)
        XCTAssertFalse(soundtrackLog(app).contains("haptics:scene:inside"), "felt while off: \(soundtrackLog(app))")

        // Ten quick taps end where an even count must: off. One more: on, heard and felt.
        for _ in 0..<10 { glyph.tap() }
        XCTAssertEqual(glyph.value as? String, "Off")
        // Only what the last tap brings counts (the ten taps logged their own).
        func count(_ needle: String) -> Int { soundtrackLog(app).components(separatedBy: needle).count - 1 }
        func waitForMore(_ needle: String, than before: Int) {
            for _ in 0..<50 where count(needle) <= before { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
            XCTAssertGreaterThan(count(needle), before, "no new \(needle): \(soundtrackLog(app))")
        }
        let unmuted = count("music:unmuted"), insideFelt = count("haptics:scene:inside:")
        glyph.tap()
        XCTAssertEqual(glyph.value as? String, "On")
        waitForMore("music:unmuted", than: unmuted)
        if felt { waitForMore("haptics:scene:inside:", than: insideFelt) }
        XCTAssertEqual(soundtrackLog(app).components(separatedBy: "started:").count - 1, 1, soundtrackLog(app))

        // A step change's figure is felt with its scene, and Let's Go ends on one pluck.
        tapNext(app, step: "inside")
        if felt { waitForSoundtrack(app, "haptics:scene:icon:") }
        tapNext(app, step: "icon")
        let go = app.buttons["introLetsGo"]
        XCTAssertTrue(go.waitFor(timeout: 5))
        go.tap()
        assertSearchFieldFocused(app)
        guard felt else { return }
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

    /// The device's volume at zero (owner, 2026-12-17): the music is not heard, so the glyph shows
    /// Off and nothing of the haptic music is felt. Its tap opens the volume slider beside it
    /// (a stand-in here: a simulator draws no system slider); sliding up turns the glyph On, the
    /// music is felt again, and the slider tucks away. The user's own choice is never changed.
    func testVolumeAtZeroShowsOffAndTheSliderBringsTheMusicBack() throws {
        let app = launch(Self.hapticMusic + ["-PlainSystemVolume", "0"])
        let glyph = app.descendants(matching: .any)["introMusicToggle"].firstMatch
        XCTAssertTrue(app.buttons["introSkip"].waitFor(timeout: 8), "the intro did not show")
        XCTAssertTrue(glyph.waitFor(timeout: 3), "no music glyph: \(soundtrackLog(app))")
        waitForSoundtrack(app, "started:audio")
        XCTAssertEqual(glyph.value as? String, "Off", "the volume is at zero")
        let felt = UIDevice.current.userInterfaceIdiom == .phone
        // Long enough for the promise's scene to have been felt, were it allowed.
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        XCTAssertFalse(soundtrackLog(app).contains("haptics:scene"), "felt at zero volume: \(soundtrackLog(app))")
        XCTAssertFalse(soundtrackLog(app).contains("music:muted"), "the user's choice changed: \(soundtrackLog(app))")

        glyph.tap()
        let slider = app.sliders["introVolumeSlider"]
        XCTAssertTrue(slider.waitFor(timeout: 2), "no volume slider")
        // Beside the glyph, on its row, before it (read once its spring has settled; its thumb's
        // shadow may reach into the glyph's padding).
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        XCTAssertEqual(slider.frame.midY, glyph.frame.midY, accuracy: 2)
        XCTAssertLessThan(slider.frame.midX, glyph.frame.minX)
        XCTAssertGreaterThan(slider.frame.width, 100)
        XCTAssertEqual(glyph.value as? String, "Off", "the tap alone sets no volume")

        slider.adjust(toNormalizedSliderPosition: 0.5)
        for _ in 0..<20 where glyph.value as? String != "On" { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        XCTAssertEqual(glyph.value as? String, "On", "the volume is up")
        if felt { waitForSoundtrack(app, "haptics:scene:promise:") }
        // It tucks away once the volume has settled.
        let gone = Date().addingTimeInterval(4)
        while slider.exists, Date() < gone { RunLoop.current.run(until: Date().addingTimeInterval(0.2)) }
        XCTAssertFalse(slider.exists, "the slider stayed")
        XCTAssertFalse(soundtrackLog(app).contains("music:muted"), "the user's choice changed: \(soundtrackLog(app))")
    }

    /// Never saved (owner, 2026-12-05): Off on one launch's intro is On again on the next, heard
    /// and felt from the start.
    func testMusicChoiceIsNotSaved() throws {
        let app = launch(Self.hapticMusic + ["-PlainTestStore", "-PlainResetStore"])
        let glyph = app.descendants(matching: .any)["introMusicToggle"].firstMatch
        XCTAssertTrue(glyph.waitFor(timeout: 10), "no music glyph")
        glyph.tap()
        XCTAssertEqual(glyph.value as? String, "Off")
        app.terminate()

        let again = XCUIApplication.isolated()
        again.launchArguments += ["-PlainTestStore", "-PlainShowIntro", "-PlainAlternateIcons", "on"] + Self.hapticMusic
        again.launch()
        let fresh = again.descendants(matching: .any)["introMusicToggle"].firstMatch
        XCTAssertTrue(fresh.waitFor(timeout: 10), "no music glyph after the relaunch")
        XCTAssertEqual(fresh.value as? String, "On")
        waitForSoundtrack(again, "started:audio")
        if UIDevice.current.userInterfaceIdiom == .phone { waitForSoundtrack(again, "haptics:engine") }
        again.buttons["introSkip"].tap()
        assertSearchFieldFocused(again)
    }

    /// Where the haptic music cannot play (no Taptic Engine: the simulator without the stand-in,
    /// every iPad), the one glyph is the music's alone and nothing is felt.
    func testWithoutATapticEngineTheGlyphIsTheMusics() {
        let app = launch(["-PlainSoundtrack", "silent"])
        XCTAssertTrue(app.buttons["introSkip"].waitFor(timeout: 8), "the intro did not show")
        waitForSoundtrack(app, "scene:promise")
        let glyph = app.descendants(matching: .any)["introMusicToggle"].firstMatch
        XCTAssertTrue(glyph.exists, "no music glyph")
        glyph.tap()
        waitForSoundtrack(app, "music:muted")
        XCTAssertFalse(soundtrackLog(app).contains("haptics:"), soundtrackLog(app))
    }

    /// Isolated runs make no soundtrack unless they ask: no engine, no log.
    func testNoSoundtrackInOrdinaryTestRuns() {
        let app = launch()
        XCTAssertTrue(app.buttons["introNext"].waitFor(timeout: 8), "the intro did not show")
        XCTAssertFalse(app.descendants(matching: .any)["soundtrackLog"].exists)
    }

    /// Where the icon can't change (an iPhone app on a Mac; `-PlainAlternateIcons off` here), the
    /// intro has no icon step: "What's inside" goes straight on to the blocking demo, and Settings
    /// has no App Icon row.
    func testNoIconPickerWhereTheIconCannotChange() {
        let app = launch(["-PlainAlternateIcons", "off"])
        tapNext(app, step: "promise")
        XCTAssertTrue(app.otherElements["intro.inside"].waitFor(timeout: 5), "no What's inside step")
        tapNext(app, step: "inside")
        XCTAssertTrue(app.otherElements["intro.blocking"].waitFor(timeout: 5), "the blocking demo does not follow What's inside")
        XCTAssertFalse(app.otherElements["intro.icon"].exists, "the icon step showed")
        XCTAssertFalse(app.buttons["introIcon.Dawn"].exists, "an icon tile showed")
        let go = app.buttons["introLetsGo"]
        XCTAssertTrue(go.waitFor(timeout: 5))
        go.tap()
        assertSearchFieldFocused(app)

        // Settings: the other rows, no App Icon.
        app.closeSearchSheet()
        let more = app.buttons["more"]
        XCTAssertTrue(more.waitFor(timeout: 3))
        more.tap()
        let settings = app.buttons["menu.settings"]
        XCTAssertTrue(settings.waitFor(timeout: 3))
        settings.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Appearance'")).firstMatch.waitFor(timeout: 5),
                      "Settings did not open")
        XCTAssertFalse(settingsHasRow(app, "settingsAppIcon"), "Settings offers App Icon where the icon can't change")
    }

    /// Where it can change, Settings has the App Icon row (the counterpart of the test above).
    func testSettingsOffersAppIconWhereTheIconCanChange() {
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainAlternateIcons", "on"]
        app.launch()
        let field = app.textFields["searchField"]
        if field.waitFor(timeout: 5), field.hasKeyboardFocus {
            app.closeSearchSheet()
        }
        let more = app.buttons["more"]
        XCTAssertTrue(more.waitFor(timeout: 3))
        more.tap()
        let settings = app.buttons["menu.settings"]
        XCTAssertTrue(settings.waitFor(timeout: 3))
        settings.tap()
        XCTAssertTrue(app.otherElements["settingsSheet"].waitFor(timeout: 5), "Settings did not open")
        XCTAssertTrue(settingsHasRow(app, "settingsAppIcon"), "no App Icon row in Settings")
    }

    /// Settings is a lazy list: a row below the sheet's fold (the Duo's inner screen in landscape
    /// shows five) is not in the tree until scrolled to. Scrolls down until `identifier` shows or
    /// the list ends, so a missing row is really missing, not just out of view.
    private func settingsHasRow(_ app: XCUIApplication, _ identifier: String) -> Bool {
        let sheet = app.otherElements["settingsSheet"]
        let row = app.buttons[identifier]
        for _ in 0..<6 {
            if row.waitFor(timeout: 1) { return true }
            sheet.swipeUp(velocity: .fast)
        }
        return row.exists
    }

    func testDefaultBrowserStepWhenPromptsAreOn() {
        let app = launch(["-PlainForceDefaultBrowserPrompts"])
        for step in ["promise", "inside", "icon", "blocking"] { tapNext(app, step: step) }
        let notNow = app.buttons["introNotNow"]
        XCTAssertTrue(notNow.waitFor(timeout: 5))
        XCTAssertTrue(app.buttons["introSetDefault"].exists)
        XCTAssertEqual(app.descendants(matching: .any)["introDefaultRoute"].firstMatch.label, "In Settings, choose Browser App, then Plain.")
        notNow.tap()
        assertSearchFieldFocused(app)
        // No second offer in the same launch: the start screen keeps its own sentence and Search.
        app.closeSearchSheet()
        XCTAssertTrue(app.buttons["emptyTabAction"].waitFor(timeout: 3), "the start screen's Search")
        XCTAssertFalse(app.buttons["defaultBrowserCardClose"].exists, "the default-browser card right after the intro's own step")
    }

    /// Skip Tour ends the tour, for the setup; there Not Now is each page's own way on, to the end.
    func testSkipTourThenNotNowTwice() {
        let app = launch(["-PlainForceDefaultBrowserPrompts", "-PlainIntroMessages"])
        let skip = app.buttons["introSkip"]
        XCTAssertTrue(skip.waitFor(timeout: 5), "the intro did not show")
        XCTAssertEqual(skip.label, "Skip Tour")
        skip.tap()
        XCTAssertTrue(app.buttons["introSetDefault"].waitFor(timeout: 5), "Skip Tour leads to the default page")
        XCTAssertTrue(app.staticTexts["introSetup"].exists, "the page says it is setup")
        XCTAssertFalse(skip.exists, "the tour is over")
        app.buttons["introNotNow"].tap()
        XCTAssertTrue(app.buttons["introMessagesApple"].waitFor(timeout: 5), "then the account page")
        XCTAssertFalse(skip.exists)
        app.buttons["introNotNow"].tap()
        assertSearchFieldFocused(app)
    }

    /// Back from Settings: not chosen, the page still asks; chosen, it says so, in place, and goes
    /// on only on a tap (`-PlainDefaultBrowserAnswer`: the script answers for the system).
    func testBackFromSettingsAsTheDefaultBrowser() {
        let app = launch(["-PlainForceDefaultBrowserPrompts", "-PlainDefaultBrowserAnswer", "not,default"])
        app.buttons["introSkip"].tap()
        let set = app.buttons["introSetDefault"]
        XCTAssertTrue(set.waitFor(timeout: 5))
        let headline = app.descendants(matching: .any)["introDefaultHeadline"].firstMatch
        XCTAssertEqual(headline.label, "Make Plain your default")

        set.tap()
        leaveAndReturn(app)
        XCTAssertTrue(set.waitFor(timeout: 5))
        let place = restingFrame(of: set)
        let title = headline.frame
        XCTAssertEqual(headline.label, "Make Plain your default", "not chosen: the page still asks")
        XCTAssertTrue(app.buttons["introNotNow"].exists)

        set.tap()
        leaveAndReturn(app)
        let go = app.buttons["introLetsGo"]
        XCTAssertTrue(go.waitFor(timeout: 5), "chosen: the page goes on")
        // A matrix run records the change: the page stays a moment before the tap.
        if ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1" { RunLoop.current.run(until: Date().addingTimeInterval(2)) }
        XCTAssertEqual(headline.label, "Plain is your default")
        XCTAssertFalse(app.buttons["introNotNow"].exists)
        XCTAssertEqual(restingFrame(of: go).midY, place.midY, accuracy: 1, "the button moved")
        XCTAssertEqual(headline.frame.midY, title.midY, accuracy: 1, "the headline moved")
        go.tap()
        assertSearchFieldFocused(app)
    }

    /// The element's frame once two looks in a row agree: iOS is still growing the app's window back
    /// for a moment after a return.
    private func restingFrame(of element: XCUIElement) -> CGRect {
        var last = element.frame
        for _ in 0..<10 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            let now = element.frame
            if now == last { return now }
            last = now
        }
        return last
    }

    /// The system gives no answer: the page claims nothing, and the way on is the button.
    func testBackFromSettingsWithNoAnswer() {
        let app = launch(["-PlainForceDefaultBrowserPrompts", "-PlainDefaultBrowserAnswer", "limited"])
        app.buttons["introSkip"].tap()
        XCTAssertTrue(app.buttons["introSetDefault"].waitFor(timeout: 5))
        app.buttons["introSetDefault"].tap()
        leaveAndReturn(app)
        XCTAssertTrue(app.buttons["introLetsGo"].waitFor(timeout: 5))
        XCTAssertEqual(app.descendants(matching: .any)["introDefaultHeadline"].firstMatch.label, "Make Plain your default")
        app.buttons["introLetsGo"].tap()
        assertSearchFieldFocused(app)
    }

    /// Plain killed on the setup: the next launch is back there, not at the start of the tour.
    func testKilledInTheSetupComesBackToIt() {
        let kept = ["-PlainTestStore", "-PlainRespectIntroSeen", "-PlainForceDefaultBrowserPrompts", "-PlainIntroMessages"]
        var app = XCUIApplication.isolated()
        app.launchArguments += kept + ["-PlainResetStore"]
        app.launch()
        XCTAssertTrue(app.buttons["introSkip"].waitFor(timeout: 10), "the intro did not show")
        app.buttons["introSkip"].tap()
        XCTAssertTrue(app.buttons["introSetDefault"].waitFor(timeout: 5))
        app.buttons["introNotNow"].tap()
        XCTAssertTrue(app.buttons["introMessagesApple"].waitFor(timeout: 5))
        app.terminate()

        app = XCUIApplication.isolated()
        app.launchArguments += kept
        app.launch()
        XCTAssertTrue(app.buttons["introMessagesApple"].waitFor(timeout: 10), "back at the account page")
        app.buttons["introNotNow"].tap()
        assertSearchFieldFocused(app)
    }

    /// A tap on Continue with Email by mistake: a way on is in sight and works with the keyboard up,
    /// also at a size where the form has no room for its own Not Now.
    func testTheAccountPageAlwaysHasAWayOn() {
        for size in ["UICTContentSizeCategoryL", "UICTContentSizeCategoryAccessibilityXL"] {
            let app = launch(["-PlainIntroMessages", "-UIPreferredContentSizeCategoryName", size])
            app.buttons["introSkip"].tap()
            XCTAssertTrue(app.buttons["introMessagesEmail"].waitFor(timeout: 5))
            app.buttons["introMessagesEmail"].tap()
            XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 5))
            RunLoop.current.run(until: Date().addingTimeInterval(1.5))
            let top = app.buttons["introTopNotNow"]
            let way = top.exists ? top : app.buttons["introNotNow"]
            XCTAssertTrue(way.isHittable, "no way on at \(size)")
            way.tap()
            assertSearchFieldFocused(app)
            app.terminate()
        }
    }

    /// Settings' own way to the choice, first in its section, whenever Plain is not the default.
    func testSettingsOffersTheDefaultBrowser() {
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainForceDefaultBrowserPrompts"]
        app.launch()
        let field = app.textFields["searchField"]
        if field.waitFor(timeout: 5), field.hasKeyboardFocus { app.closeSearchSheet() }
        app.buttons["more"].tap()
        let settings = app.buttons["menu.settings"]
        XCTAssertTrue(settings.waitFor(timeout: 3))
        settings.tap()
        let row = app.buttons["settings.defaultBrowser"]
        XCTAssertTrue(row.waitFor(timeout: 5))
        XCTAssertEqual(row.label, "Set as Default Browser")
        XCTAssertLessThan(row.frame.minY, app.staticTexts["Search Engine"].firstMatch.frame.minY)
    }

    /// To the system's Settings and back, as the trip goes.
    private func leaveAndReturn(_ app: XCUIApplication) {
        app.leaveForSettingsAndReturn()
    }

    // MARK: Browse for Me (Apple Intelligence)

    /// Walks to the Browse for Me step, which follows the blocking demo.
    private func reachBrowseForMe(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        for step in ["promise", "inside", "icon", "blocking"] { tapNext(app, step: step) }
        XCTAssertTrue(app.otherElements["intro.browseForMe"].waitFor(timeout: 5), "no Browse for Me step", file: file, line: line)
    }

    /// Available: nothing to set up; the step only shows the feature, and its row replays the demo.
    func testBrowseForMeWhenAvailable() {
        let app = launch(["-PlainAIAvailability", "available"])
        reachBrowseForMe(app)
        XCTAssertTrue(app.staticTexts["introAIAvailableLine"].waitFor(timeout: 3))
        // Where summaries run, the gesture that gets one from a page.
        XCTAssertTrue(app.descendants(matching: .any)["introPinchHint"].waitFor(timeout: 3))
        XCTAssertFalse(app.buttons["introTurnOnAI"].exists, "an available model needs no setup button")
        let demo = app.buttons["introBrowseDemo"]
        XCTAssertTrue(demo.waitFor(timeout: 3))
        demo.tap()
        let go = app.buttons["introLetsGo"]
        XCTAssertTrue(go.waitFor(timeout: 3))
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
        XCTAssertTrue(turnOn.waitFor(timeout: 3))
        XCTAssertTrue(app.staticTexts["introAITurnOnLine"].exists)
        XCTAssertTrue(app.buttons["introAINotNow"].exists)
        // The button is still rising into place as the step arrives; a tap during that can miss,
        // so a second tap goes in if Settings has not come up.
        turnOn.tap()
        if !app.wait(for: .runningBackground, timeout: 8), turnOn.exists { turnOn.tap() }
        // Settings comes up; coming back is what a user does after turning it on.
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 20), "Settings did not open")
        // The moment of the return, for a recording's strip (`matrix.sh --record`).
        print("intro-return-at \(Date().timeIntervalSince1970)")
        app.activate()
        XCTAssertTrue(app.descendants(matching: .any)["introAIReady"].waitFor(timeout: 5), "no check mark after returning")
        // What a person can tap: the one button, its words changed, and Turn On gone. The tap's
        // rule (never Settings once ready) is IntroGateTests'; here the accessibility snapshot
        // gets a moment to show the new name.
        XCTAssertFalse(app.buttons["introTurnOnAI"].exists)
        let go = app.buttons["introLetsGo"]
        let hittable = expectation(for: NSPredicate(format: "exists == true AND hittable == true"), evaluatedWith: go)
        XCTAssertEqual(XCTWaiter().wait(for: [hittable], timeout: 2), .completed, "the button can be tapped as the step is ready")
        // A matrix run records the swap: the step stays a moment before the tap.
        if ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1" { RunLoop.current.run(until: Date().addingTimeInterval(2)) }
        go.tap()
        assertSearchFieldFocused(app)
    }

    /// Off, and the user goes on without it: Not Now never blocks.
    func testBrowseForMeNotNow() {
        let app = launch(["-PlainAIAvailability", "off"])
        reachBrowseForMe(app)
        let notNow = app.buttons["introAINotNow"]
        XCTAssertTrue(notNow.waitFor(timeout: 3))
        XCTAssertFalse(app.descendants(matching: .any)["introPinchHint"].exists, "no pinch hint while summaries are off")
        notNow.tap()
        assertSearchFieldFocused(app)
    }

    /// Downloading: "getting ready" while the step is up, then the check mark by itself.
    func testBrowseForMeGettingReadyUpdates() {
        // Before the first step, on arriving, then two rechecks 2 s apart: ready about 4 s in.
        let app = launch(["-PlainAIAvailability", "notReady,notReady,notReady,available"])
        reachBrowseForMe(app)
        XCTAssertTrue(app.descendants(matching: .any)["introAIGettingReady"].waitFor(timeout: 3), "no getting-ready line")
        XCTAssertFalse(app.buttons["introTurnOnAI"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["introAIReady"].waitFor(timeout: 8), "the step did not update when the model was ready")
        app.buttons["introLetsGo"].tap()
        assertSearchFieldFocused(app)
    }

    /// A phone that can't run Apple Intelligence never sees the step: the demo is the last step.
    func testNoBrowseForMeStepWhenNotEligible() {
        let app = launch(["-PlainAIAvailability", "notEligible"])
        for step in ["promise", "inside", "icon"] { tapNext(app, step: step) }
        let go = app.buttons["introLetsGo"]
        XCTAssertTrue(go.waitFor(timeout: 5))
        XCTAssertTrue(app.otherElements["intro.blocking"].exists)
        go.tap()
        assertSearchFieldFocused(app)
    }

    /// With the default-browser step too, Browse for Me comes first and the default step ends.
    func testBrowseForMeBeforeDefaultBrowserStep() {
        let app = launch(["-PlainAIAvailability", "available", "-PlainForceDefaultBrowserPrompts"])
        reachBrowseForMe(app)
        tapNext(app, step: "browseForMe")
        XCTAssertTrue(app.buttons["introSetDefault"].waitFor(timeout: 5))
    }

}
