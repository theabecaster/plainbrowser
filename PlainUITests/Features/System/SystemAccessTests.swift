import XCTest

/// Features switched off for Plain: what iOS reports comes from the simulator's own privacy
/// settings where it can (`xcrun simctl privacy <udid> revoke …`), and otherwise from Debug's
/// `-PlainSystemAccess` (the simulator has no camera and no cellular). Local pages can't reach
/// WebKit's own prompts (they need a secure page), so the remembered answers Site Settings lists
/// are seeded.
@MainActor
final class SystemAccessTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ extra: [String] = []) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil {
            server = try TestServer()
            try server.start()
            addTeardownBlock { [server] in server?.stop() }
        }
        let app = XCUIApplication.isolated()
        app.launchArguments += extra
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
        return app
    }

    private func go(_ app: XCUIApplication, to path: String, heading: String) {
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].tap()
            XCTAssertTrue(field.waitFor(timeout: 2))
        }
        field.typeText(server.address(path) + "\n")
        XCTAssertTrue(app.webViews.staticTexts[heading].waitFor(timeout: 10), "page \"\(heading)\" did not show")
    }

    private var site: String { "http://localhost:\(server.port)" }

    /// One toast with Settings, and not again on the site's next page.
    func testLocationOffSaysSoOncePerSite() throws {
        let app = try launch(["-PlainSystemAccess", "location=denied"])
        go(app, to: "/location", heading: "Location denied")
        let toast = app.staticTexts["Location is off for Plain"]
        XCTAssertTrue(toast.waitFor(timeout: 3))
        XCTAssertEqual(app.buttons["toastButton"].label, "Settings")
        shot("l1-location-off")
        XCTAssertTrue(toast.waitForNonExistence(timeout: 8))

        go(app, to: "/location", heading: "Location denied")
        XCTAssertFalse(toast.waitFor(timeout: 2), "no nag on the next page")
    }

    /// Off for the whole phone: the line says where, with no button, since Plain's page in Settings
    /// has no switch for them. The site's row is dimmed, and a tap on it leaves Plain on screen.
    func testLocationServicesOffHasNoWayToPlainsSettings() throws {
        server = try TestServer()
        try server.start()
        addTeardownBlock { [server] in server?.stop() }
        let app = try launch([
            "-PlainSystemAccess", "location=servicesOff",
            "-PlainSeedSitePermissions", site, "location=true",
        ])
        go(app, to: "/location", heading: "Location denied")
        let toast = app.staticTexts[L("Location Services are off. Turn them on in Settings.")]
        XCTAssertTrue(toast.waitFor(timeout: 3))
        XCTAssertFalse(app.buttons["toastButton"].isHittable)
        attachShowingScreen("l3-location-services-off")
        XCTAssertTrue(toast.waitForNonExistence(timeout: 14))

        app.openSiteSettings()
        let row = app.buttons["menu.permission.location"].firstMatch
        // The menu's last row: at the largest text sizes the menu scrolls, here to its end.
        if !row.waitFor(timeout: 3) {
            var before = CGRect.null
            for _ in 0 ..< 8 {
                app.windowPoint(CGVector(dx: 0.5, dy: 0.7)).press(
                    forDuration: 0.05, thenDragTo: app.windowPoint(CGVector(dx: 0.5, dy: 0.35)),
                    withVelocity: .slow, thenHoldForDuration: 0.1
                )
                guard row.exists else { continue }
                if row.waitForStableFrame(), row.frame == before { break }
                before = row.frame
            }
        }
        XCTAssertTrue(row.exists)
        let value = L("Location Services are off")
        XCTAssertTrue(row.label.contains(value) || (row.value as? String)?.contains(value) == true, row.label)
        XCTAssertFalse(row.isEnabled)
        XCTAssertTrue(row.waitForStableFrame())
        attachShowingScreen("s2-location-services-off-row")
        row.tap()
        XCTAssertFalse(app.waitForBackground(timeout: 2))
    }

    /// Switched off in Settings while Plain was away (here `-PlainSystemAccessOnReturn`): an iframe
    /// already loaded is watched at once, without a reload.
    func testFrameLoadedBeforeLocationWentOffSaysSo() throws {
        let app = try launch(["-PlainSystemAccessOnReturn", "location=denied"])
        go(app, to: "/framed-location", heading: "Framed Location")
        XCTAssertTrue(app.webViews.staticTexts["Frame ready"].waitFor(timeout: 5))
        leaveAppAndReturn(app)
        XCTAssertTrue(app.webViews.staticTexts["Frame ready"].waitFor(timeout: 5))
        Thread.sleep(forTimeInterval: 1)
        app.webViews.buttons["Find Me"].tap()
        XCTAssertTrue(app.staticTexts["Location is off for Plain"].waitFor(timeout: 4))
        shot("l2-frame-location-off")
        // The simulator really has location undecided, so the request may still raise the
        // system's question: answer it, or it stays up into the next test's launch.
        let dontAllow = app.alerts.buttons["Don't Allow"]
        if dontAllow.waitFor(timeout: 3) { dontAllow.tap() }
    }

    /// One line names both.
    func testCameraAndMicrophoneOff() throws {
        let app = try launch(["-PlainSystemAccess", "camera=denied,microphone=denied"])
        go(app, to: "/camera", heading: "Camera denied")
        XCTAssertTrue(app.staticTexts["Camera and mic are off for Plain"].waitFor(timeout: 3))
        XCTAssertTrue(app.buttons["toastButton"].exists)
        shot("c1-camera-off")
    }

    /// Plain's page in Settings can't change it.
    func testScreenTimeRestrictionHasNoButton() throws {
        let app = try launch(["-PlainSystemAccess", "camera=restricted,microphone=restricted"])
        go(app, to: "/camera", heading: "Camera denied")
        XCTAssertTrue(app.staticTexts["Camera and mic are restricted"].waitFor(timeout: 3))
        XCTAssertFalse(app.buttons["toastButton"].isHittable)
        shot("c2-camera-restricted")
    }

    /// Everything on (or never asked): the page's own answer, nothing of Plain's.
    func testNothingWhileNotSwitchedOff() throws {
        // Location on for Plain: the site gets Plain's own question (on a simulator WebKit may ask
        // it even with the switch off), and no line of Plain's about a switch.
        let app = try launch(["-PlainSystemAccess", "location=allowed"])
        let field = app.textFields["searchField"]
        field.typeText(server.address("/location") + "\n")
        let dontAllow = app.alerts.buttons["Don't Allow"]
        if dontAllow.waitFor(timeout: 5) { dontAllow.tap() }
        XCTAssertTrue(app.webViews.staticTexts["Location denied"].waitFor(timeout: 10))
        XCTAssertFalse(app.otherElements["toast"].waitFor(timeout: 2))
    }

    /// With no Wi-Fi. `-PlainSystemAccess cellular=denied` counts any connection failure as the
    /// network's, as the phone reports it offline.
    func testCellularOffErrorPage() throws {
        let app = try launch(["-PlainSystemAccess", "cellular=denied"])
        let field = app.textFields["searchField"]
        // A closed port that isn't one WebKit refuses outright (port 1 is restricted).
        field.typeText("localhost:65530/nothing\n")
        XCTAssertTrue(app.staticTexts["Cellular data is off for Plain."].waitFor(timeout: 10))
        XCTAssertEqual(app.buttons["pageState.button"].label, "Open Settings")
        XCTAssertEqual(app.buttons["pageState.secondary"].label, "Reload")
        shot("n1-cellular-off")
    }

    /// The camera the site was allowed is "Off in Settings" while the camera is off for Plain; the
    /// location it was refused is "Not Allowed".
    func testSiteSettingsShowOffInSettings() throws {
        // The server's port is known only once it runs: start it before the seed argument.
        server = try TestServer()
        try server.start()
        addTeardownBlock { [server] in server?.stop() }
        let app = try launch([
            "-PlainSystemAccess", "camera=denied,location=allowed",
            "-PlainSeedSitePermissions", site, "camera=true,location=false",
        ])
        go(app, to: "/a", heading: "Page A")
        Thread.sleep(forTimeInterval: 1)
        app.buttons["more"].tap()
        let siteSettings = app.buttons["menu.siteSettings"]
        XCTAssertTrue(siteSettings.waitFor(timeout: 3))
        siteSettings.tap()
        let camera = app.buttons["menu.permission.camera"]
        XCTAssertTrue(camera.waitFor(timeout: 3))
        XCTAssertTrue(camera.label.contains("Off in Settings") || (camera.value as? String)?.contains("Off in Settings") == true, camera.label)
        let location = app.buttons["menu.permission.location"]
        XCTAssertTrue(location.label.contains("Not Allowed") || (location.value as? String)?.contains("Not Allowed") == true, location.label)
        XCTAssertFalse(app.buttons["menu.permission.microphone"].exists, "a permission the site never asked for has no row")
        shot("s1-site-settings")
    }

    /// The page still on screen lists none, without a reload.
    func testClearHistoryForgetsSiteSettingsAnswersAtOnce() throws {
        server = try TestServer()
        try server.start()
        addTeardownBlock { [server] in server?.stop() }
        let app = try launch([
            "-PlainSystemAccess", "camera=allowed",
            "-PlainSeedSitePermissions", site, "camera=true",
        ])
        go(app, to: "/a", heading: "Page A")
        Thread.sleep(forTimeInterval: 1)
        let camera = app.buttons["menu.permission.camera"]
        openSiteSettings(app)
        XCTAssertTrue(camera.waitFor(timeout: 3), "the seeded answer is listed")
        closeMenus(app)

        app.buttons["more"].tap()
        let settings = app.buttons["menu.settings"]
        XCTAssertTrue(settings.waitFor(timeout: 3))
        settings.tap()
        let clear = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Clear History and Data'"))
        // The row sits low in Settings, past the fold; a list makes rows only as they come on
        // screen.
        for _ in 0..<6 where !clear.firstMatch.waitFor(timeout: 1) {
            app.otherElements["settingsSheet"].exists ? app.otherElements["settingsSheet"].swipeUp() : app.swipeUp()
        }
        XCTAssertTrue(clear.firstMatch.waitFor(timeout: 3))
        clear.firstMatch.tap()
        // The confirmation's own button, over the row of the same name.
        let confirm = app.sheets.buttons["Clear History and Data"].exists
            ? app.sheets.buttons["Clear History and Data"] : clear.element(boundBy: clear.count - 1)
        XCTAssertTrue(confirm.waitFor(timeout: 3))
        confirm.tap()
        Thread.sleep(forTimeInterval: 2)
        shot("c1-cleared")
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(settings.waitForNonExistence(timeout: 3))

        openSiteSettings(app)
        XCTAssertTrue(app.buttons["menu.siteSettings"].exists || app.buttons["menu.settings"].exists)
        XCTAssertFalse(camera.waitFor(timeout: 2), "no answer is left after the clear")
        shot("c2-site-settings-after-clear")
    }

    private func openSiteSettings(_ app: XCUIApplication) {
        app.buttons["more"].tap()
        let siteSettings = app.buttons["menu.siteSettings"]
        XCTAssertTrue(siteSettings.waitFor(timeout: 3))
        siteSettings.tap()
    }

    /// A tap outside closes the Site Settings menu first, then the sheet under it.
    private func closeMenus(_ app: XCUIApplication) {
        for _ in 0..<3 {
            app.tapOutsideOverlay()
            if app.buttons["menu.settings"].waitForNonExistence(timeout: 1.5) { return }
        }
    }

    /// `-PlainSystemAccess photos=denied`; on the device, Settings > Plain > Photos > None. The
    /// simulator's synthesized long press doesn't always open WebKit's link menu: then the test
    /// skips, and the line itself is covered by `SystemAccessTests.photos` in BrowserCoreTests.
    func testSaveImageWithPhotosOff() throws {
        // The link's live preview keeps the app from idling for about a minute, and XCUITest waits
        // for idle before the press ends and again before the tap: more than the default two.
        executionTimeAllowance = 240
        let app = try launch(["-PlainSystemAccess", "photos=denied"])
        go(app, to: "/photo", heading: "Photo")
        Thread.sleep(forTimeInterval: 1)
        app.webViews.links.firstMatch.press(forDuration: 1.2)
        let save = app.buttons["Save Image"]
        guard save.waitFor(timeout: 6) else { throw XCTSkip("the link menu didn't open on this simulator") }
        save.tap()
        XCTAssertTrue(app.staticTexts["Saving to Photos is off for Plain"].waitFor(timeout: 4))
        XCTAssertEqual(app.buttons["toastButton"].label, "Settings")
        shot("p1-photos-off")
    }

    /// In the background, with a summary on its way: on the way back the summary ends in one line,
    /// and Browse for Me is gone from the search field.
    func testSummaryEndsWhenTheModelGoesAway() throws {
        let app = try launch(["-PlainTestSummaries", "-PlainAIGoesAwayInBackground"])
        let field = app.textFields["searchField"]
        field.typeText("trail running shoes")
        let row = app.buttons["browseForMe"]
        XCTAssertTrue(row.waitFor(timeout: 3))
        row.tap()
        XCTAssertTrue(app.otherElements["summaryScreen"].firstMatch.waitFor(timeout: 5))
        leaveAppAndReturn(app, away: 1)
        let failure = app.staticTexts["summaryFailure"]
        XCTAssertTrue(failure.waitFor(timeout: 5))
        XCTAssertEqual(failure.label, "Summaries aren't available right now.")
        XCTAssertFalse(app.buttons["summaryTryAgain"].exists)
        shot("a1-summary-ended")
        app.buttons["Done"].tap()
        app.buttons["addressPill"].tap()
        XCTAssertTrue(field.waitFor(timeout: 2))
        field.typeText("trail running shoes")
        XCTAssertFalse(row.waitFor(timeout: 2), "the entry is gone while the model can't run")
        shot("a2-row-gone")
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
