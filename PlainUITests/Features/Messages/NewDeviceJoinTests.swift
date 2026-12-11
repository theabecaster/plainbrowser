import XCTest

/// Use Another Device (docs/research/key-recovery-design.md §2, §4), on the scripted Passport
/// (`-PlainPassport <scene>`) and the made-up Messages list (`-PlainMessagesDesign <scenario>`):
/// the new device's card, its code, the scan landing; the old device's row and its question.
@MainActor
final class NewDeviceJoinTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// A scan can work: Use Another Device is the main button, Start Fresh the plain one; the code
    /// opens with one line; Cancel closes it and the card is as it was.
    func testUseAnotherDeviceShowsTheCodeAndCancelReturns() throws {
        let app = launchPassport("setup-join")
        let use = app.buttons["passportUseAnotherDevice"].firstMatch
        XCTAssertTrue(use.waitFor(timeout: 10), "no Use Another Device on a phone a scan can reach")
        XCTAssertTrue(app.buttons["passportStartFresh"].firstMatch.exists, "Start Fresh is gone")
        use.tap()
        XCTAssertTrue(app.descendants(matching: .any)["joinCode"].firstMatch.waitFor(timeout: 10), "no code")
        XCTAssertTrue(app.staticTexts["Scan This Code"].firstMatch.exists)
        XCTAssertTrue(app.staticTexts["On your other device, open Messages and tap Scan Code."].firstMatch.exists)
        app.buttons["joinCodeCancel"].firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["joinCode"].firstMatch.waitForNonExistence(timeout: 5), "Cancel did not close the code")
        XCTAssertTrue(use.waitFor(timeout: 5), "the card lost its choice")
        app.terminate()
    }

    /// No device can scan: Start Fresh is the main button, and nothing offers a scan.
    func testWithNoDeviceToScanStartFreshLeads() throws {
        let app = launchPassport("setup-missing")
        XCTAssertTrue(app.buttons["passportStartFresh"].firstMatch.waitFor(timeout: 10))
        XCTAssertFalse(app.buttons["passportUseAnotherDevice"].firstMatch.exists, "a scan offered where none can work")
        app.terminate()
    }

    /// The other device has an older Plain: the code's line says to update it.
    func testTheCodeAsksToUpdateTheOtherDevice() throws {
        let app = launchPassport("join-code-update")
        XCTAssertTrue(app.staticTexts["Update Plain on your other device, then tap Scan Code there."].firstMatch.waitFor(timeout: 10))
        app.terminate()
    }

    /// The scan lands: "Bringing your messages" (no Cancel), then the sheet closes and the card
    /// is gone.
    func testTheScanLandsAndMessagesIsReady() throws {
        let app = launchPassport("join-lands")
        // The code is one accessibility element (its picture, spoken as one label), not an image.
        XCTAssertTrue(app.descendants(matching: .any)["joinCode"].firstMatch.waitFor(timeout: 10), "no code picture")
        // The other phone answers: the fixture moves only when told (`JoinLandingTrigger`).
        Self.post("dev.plain.join.lands")
        XCTAssertTrue(app.descendants(matching: .any)["joinBringing"].firstMatch.waitFor(timeout: 10), "no Bringing your messages")
        XCTAssertFalse(app.buttons["joinCodeCancel"].firstMatch.exists, "Cancel while the key is set up")
        Self.post("dev.plain.join.ready")
        XCTAssertTrue(app.descendants(matching: .any)["joinCodeTitle"].firstMatch.waitForNonExistence(timeout: 10), "the sheet stayed")
        XCTAssertTrue(app.descendants(matching: .any)["passportSetupMissing"].firstMatch.waitForNonExistence(timeout: 10), "the card stayed after the key came")
        app.terminate()
    }

    /// A change of the window's width class while the key comes in (the largest iPhone turned on
    /// its side is a regular width) keeps the open code sheet as it was: still Bringing your
    /// messages, never a new code. The Passport once rebuilt on a width change, and the sheet's
    /// leaving stopped the join under way (matrix-r, `ScannerPresentation`). Proven on the `max`
    /// row; where the width class does not change, it checks a turn alone.
    func testAWidthChangeKeepsTheKeyComingIn() throws {
        let app = launchPassport("join-lands")
        addTeardownBlock { XCUIDevice.shared.orientation = .portrait }
        let code = app.descendants(matching: .any)["joinCode"].firstMatch
        let bringing = app.descendants(matching: .any)["joinBringing"].firstMatch
        XCTAssertTrue(code.waitFor(timeout: 10), "no code picture")
        Self.post("dev.plain.join.lands")
        XCTAssertTrue(bringing.waitFor(timeout: 10), "no Bringing your messages")
        for (orientation, wide) in [(UIDeviceOrientation.landscapeLeft, true), (.portrait, false)] {
            XCUIDevice.shared.orientation = orientation
            let window = app.windows.firstMatch
            let turned = NSPredicate { _, _ in wide == (window.frame.width > window.frame.height) }
            XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: turned, object: nil)], timeout: 10), .completed, "the window did not turn")
            XCTAssertFalse(code.waitFor(timeout: 3), "the sheet came up again with a new code: the join stopped")
            XCTAssertTrue(bringing.exists, "Bringing your messages is gone after the turn")
        }
        Self.post("dev.plain.join.ready")
        XCTAssertTrue(app.descendants(matching: .any)["joinCodeTitle"].firstMatch.waitForNonExistence(timeout: 10), "the sheet stayed")
        app.terminate()
    }

    /// Too many devices: Try Again, and Start Fresh under it, which asks first (never a dead end).
    func testTooManyDevicesStillOffersStartFresh() throws {
        let app = launchPassport("setup-many")
        XCTAssertTrue(app.buttons["passportSetupTryAgain"].firstMatch.waitFor(timeout: 10))
        let fresh = app.buttons["passportStartFresh"].firstMatch
        XCTAssertTrue(fresh.exists, "no way out at the device cap")
        fresh.tap()
        // "this iPhone" or "this iPad", by the device.
        let asked = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Start fresh on this'")).firstMatch
        XCTAssertTrue(asked.waitFor(timeout: 5), "Start Fresh at the cap asked nothing")
        app.terminate()
    }

    /// Offline: the line says so and the buttons wait.
    func testOfflineSaysSoAndTheButtonsWait() throws {
        let app = launchPassport("setup-offline")
        XCTAssertTrue(app.staticTexts["You're offline."].firstMatch.waitFor(timeout: 10))
        XCTAssertFalse(app.buttons["passportStartFresh"].firstMatch.isEnabled, "Start Fresh works offline")
        app.terminate()
    }

    /// The old device: the Scan Code row opens the scanner; the new device's code (read by the
    /// scanner's fixture) closes it and opens the question.
    func testTheScanRowOpensTheScannerAndTheQuestion() throws {
        let app = launchPassport("join-row", extra: ["-PlainScanFixture", Self.sampleCode])
        let row = app.buttons["passportJoinScan"].firstMatch
        XCTAssertTrue(row.waitFor(timeout: 10), "no Scan Code row")
        XCTAssertTrue(app.staticTexts["Scan Code for New iPhone"].firstMatch.exists)
        row.tap()
        XCTAssertTrue(app.staticTexts["Let another iPhone in?"].firstMatch.waitFor(timeout: 15), "the scan opened no question")
        app.terminate()
    }

    /// The old device's question: Allow sends, says it is set up, and closes.
    func testAllowSendsAndCloses() throws {
        let app = launchPassport("join-allow", extra: ["-PlainJoinSkipAuth"])
        XCTAssertTrue(app.staticTexts["Let another iPhone in?"].firstMatch.waitFor(timeout: 10), "no question")
        XCTAssertTrue(app.staticTexts["Allow only if you're holding it."].firstMatch.exists)
        app.buttons["joinAllow"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Your iPhone is set up."].firstMatch.waitFor(timeout: 10), "no done line")
        XCTAssertTrue(app.staticTexts["Your iPhone is set up."].firstMatch.waitForNonExistence(timeout: 10), "the sheet stayed")
        // The Passport's top row (Sign Out is under the fold on a short screen).
        XCTAssertTrue(app.buttons["passportProfile"].firstMatch.waitFor(timeout: 5), "the Passport is not back")
        app.terminate()
    }

    /// An expired code says where the new one is and offers Scan Again: the question closes, the
    /// scanner opens and reads the new code (the fixture), and the question is back.
    func testAnExpiredCodeScansAgain() throws {
        let app = launchPassport("join-refused", extra: ["-PlainScanFixture", Self.sampleCode])
        XCTAssertTrue(app.staticTexts["This code has expired."].firstMatch.waitFor(timeout: 10))
        XCTAssertTrue(app.staticTexts["The new code is on your other device."].firstMatch.exists, "no way on said")
        tapInTheSheet(app.buttons["joinAllowScanAgain"].firstMatch, shown: app.staticTexts["This code has expired."].firstMatch)
        XCTAssertTrue(app.staticTexts["This code has expired."].firstMatch.waitForNonExistence(timeout: 5), "the question stayed")
        XCTAssertTrue(app.staticTexts["Let another iPhone in?"].firstMatch.waitFor(timeout: 15), "Scan Again opened no scanner, or it read nothing")
        app.terminate()
    }

    /// The new phone closed its code: the line says how to get a new one there, and Scan Again
    /// opens the scanner, which reads it (the fixture).
    func testAClosedCodeScansAgain() throws {
        let app = launchPassport("join-stopped", extra: ["-PlainScanFixture", Self.sampleCode])
        XCTAssertTrue(app.staticTexts["Your iPhone closed its code."].firstMatch.waitFor(timeout: 10))
        XCTAssertTrue(app.staticTexts["On your iPhone, tap Use Another Device, then scan."].firstMatch.exists, "no way on said")
        tapInTheSheet(app.buttons["joinAllowScanAgain"].firstMatch, shown: app.staticTexts["Your iPhone closed its code."].firstMatch)
        XCTAssertTrue(app.staticTexts["Your iPhone closed its code."].firstMatch.waitForNonExistence(timeout: 5), "the sheet stayed")
        XCTAssertTrue(app.staticTexts["Let another iPhone in?"].firstMatch.waitFor(timeout: 15), "Scan Again opened no scanner, or it read nothing")
        app.terminate()
    }

    /// Done closes a refusal and opens nothing.
    func testDoneClosesARefusal() throws {
        let app = launchPassport("join-unfinished")
        XCTAssertTrue(app.staticTexts["Your iPhone couldn't finish."].firstMatch.waitFor(timeout: 10))
        XCTAssertTrue(app.buttons["joinAllowScanAgain"].firstMatch.exists, "no Scan Again")
        tapInTheSheet(app.buttons["joinAllowClose"].firstMatch, shown: app.staticTexts["Your iPhone couldn't finish."].firstMatch)
        XCTAssertTrue(app.staticTexts["Your iPhone couldn't finish."].firstMatch.waitForNonExistence(timeout: 5))
        // The Passport's top row (Sign Out is under the fold on a short screen).
        XCTAssertTrue(app.buttons["passportProfile"].firstMatch.waitFor(timeout: 5), "the Passport is not back")
        app.terminate()
    }

    /// A check the network failed: Try Again checks the same code again, and the question comes.
    func testANetworkFailureTriesAgain() throws {
        let app = launchPassport("join-failed")
        XCTAssertTrue(app.staticTexts["Couldn't check this code."].firstMatch.waitFor(timeout: 10))
        tapInTheSheet(app.buttons["joinAllowTryAgain"].firstMatch, shown: app.staticTexts["Couldn't check this code."].firstMatch)
        XCTAssertTrue(app.staticTexts["Let another iPhone in?"].firstMatch.waitFor(timeout: 10), "Try Again did not check again")
        app.terminate()
    }

    /// The way on is elsewhere (the account is full): the line says where, and OK closes it.
    func testAFullAccountSaysWhereAndOKCloses() throws {
        let app = launchPassport("join-full")
        XCTAssertTrue(app.staticTexts["Messages is on too many devices."].firstMatch.waitFor(timeout: 10))
        XCTAssertTrue(app.staticTexts["Sign out on one you don't use."].firstMatch.exists)
        tapInTheSheet(app.buttons["joinAllowOK"].firstMatch, shown: app.staticTexts["Messages is on too many devices."].firstMatch)
        XCTAssertTrue(app.staticTexts["Messages is on too many devices."].firstMatch.waitForNonExistence(timeout: 5))
        app.terminate()
    }

    /// No word from the new phone before the wait ran out: the line says where to look, and OK
    /// closes it (no code to scan again).
    func testAnUnconfirmedJoinSaysWhereAndOKCloses() throws {
        let app = launchPassport("join-unconfirmed")
        XCTAssertTrue(app.staticTexts["Your iPhone may still be setting up."].firstMatch.waitFor(timeout: 10))
        XCTAssertTrue(app.staticTexts["Check Messages on your iPhone."].firstMatch.exists)
        XCTAssertFalse(app.buttons["joinAllowScanAgain"].firstMatch.exists)
        tapInTheSheet(app.buttons["joinAllowOK"].firstMatch, shown: app.staticTexts["Your iPhone may still be setting up."].firstMatch)
        XCTAssertTrue(app.staticTexts["Your iPhone may still be setting up."].firstMatch.waitForNonExistence(timeout: 5))
        app.terminate()
    }

    /// The Messages list of a phone a scan can reach: Use Another Device, and Start Fresh under it.
    func testTheListOffersUseAnotherDevice() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "setup-join", "-PlainMessagesOpen", "list", "-PlainPassport", "setup-list"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30), "no Messages list")
        XCTAssertTrue(app.buttons.matching(identifier: "messages.setup.useAnotherDevice").firstMatch.waitFor(timeout: 10))
        XCTAssertTrue(app.buttons.matching(identifier: "messages.setup.startFresh").firstMatch.exists)
        app.terminate()
    }

    // MARK: Pieces

    /// `DeviceJoinSample.text`: the fixture's join code.
    static let sampleCode = "plainjoin1:AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8gISIjJCUmJygpKissLS4vMDEyMzQ1Njc4OTo7PD0-P0BBQkNERUZHSElKS0xNTk9QUVJTVFVWV1hZWltcXV5fYGFiY2RlZmdoaWprbG1ub3BxcnN0dXZ3eHl6e3x9fn8B"

    private func launchPassport(_ scene: String, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", scene] + extra
        app.launch()
        return app
    }

    /// Taps a button of the sheet that opened with the launch. The sheet takes no touches until
    /// its slide in has ended, which is later than its text shows: a tap then is lost (check-9,
    /// Try Again, 2026-12-10). So the button's frame must hold still first, and a tap that left
    /// `shown` on screen with the button still there is made once more, as a person would.
    private func tapInTheSheet(_ button: XCUIElement, shown: XCUIElement) {
        XCTAssertTrue(button.waitForStableFrame(timeout: 5, interval: 0.25), "the sheet never settled")
        button.tap()
        if !shown.waitForNonExistence(timeout: 2), button.exists, button.isHittable { button.tap() }
    }

    /// A Darwin notification to the app's fixture (`JoinLandingTrigger`).
    static func post(_ name: String) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(name as CFString), nil, nil, true)
    }
}

/// The screens of Use Another Device for the matrix and the frame strips (`PLAIN_CAPTURE=1`):
/// `scripts/matrix.sh --quick --rows se,17,max,duo-outer,duo-inner,ipad-mini,17-dark,17-ax3
/// -only-testing:PlainUITests/NewDeviceJoinCaptureTests`.
@MainActor
final class NewDeviceJoinCaptureTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
    }

    func testCapture1Card() throws {
        for scene in ["setup-join", "setup-join-update", "setup-missing", "setup-offline", "setup-many", "join-row"] {
            let app = launch(scene)
            pause(4)
            shot("jn-passport-\(scene)")
            app.terminate()
        }
    }

    func testCapture2Code() throws {
        for scene in ["join-code", "join-code-update", "join-code-failed", "join-code-offline"] {
            let app = launch(scene)
            pause(4)
            shot("jn-\(scene)")
            app.terminate()
        }
    }

    func testCapture3Allow() throws {
        for scene in ["join-allow", "join-refused", "join-other", "join-unfinished", "join-stopped", "join-unconfirmed", "join-failed", "join-full"] {
            let app = launch(scene)
            pause(3)
            shot("jn-\(scene)")
            app.terminate()
        }
        // Allow, then sending, then done (held for the shot: `-PlainJoinHoldDone`).
        let app = launch("join-allow", extra: ["-PlainJoinSkipAuth", "-PlainJoinHoldDone"])
        pause(3)
        app.buttons["joinAllow"].firstMatch.tap()
        pause(0.5)
        shot("jn-join-sending")
        _ = app.staticTexts["Your iPhone is set up."].firstMatch.waitForExistence(timeout: 10)
        pause(1)
        shot("jn-join-done")
        app.terminate()

        // The new phone: the code, the scan landing, and the key set up, each at rest.
        // Each state is asserted before its shot: a capture of the wrong state fails the row.
        let lands = launch("join-lands")
        XCTAssertTrue(lands.descendants(matching: .any)["joinCode"].firstMatch.waitForExistence(timeout: 10), "no code")
        pause(2)
        shot("jn-join-lands-code")
        NewDeviceJoinTests.post("dev.plain.join.lands")
        XCTAssertTrue(lands.descendants(matching: .any)["joinBringing"].firstMatch.waitForExistence(timeout: 10), "no Bringing your messages")
        pause(1)
        shot("jn-join-lands-bringing")
        NewDeviceJoinTests.post("dev.plain.join.ready")
        XCTAssertTrue(lands.descendants(matching: .any)["joinCodeTitle"].firstMatch.waitForNonExistence(timeout: 10), "the sheet stayed")
        pause(2)
        shot("jn-join-lands-ready")
        lands.terminate()
    }

    func testCapture4List() throws {
        for scenario in ["setup-join", "join-row"] {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainMessagesDesign", scenario, "-PlainMessagesOpen", "list"]
            app.launch()
            _ = app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30)
            closeSearch(app)
            // A keyboard on screen (the Duo opened keeps one in the tree, off screen).
            let keyboard = app.keyboards.firstMatch
            XCTAssertFalse(keyboard.exists && keyboard.frame.intersects(app.windows.firstMatch.frame), "the address field's search is still open")
            pause(2)
            shot("jn-list-\(scenario)")
            app.terminate()
        }
    }

    func testCapture5Intro() throws {
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainShowIntro", "-PlainIntroMessages", "-PlainIntroStart", "messages", "-PlainIntroPassport", "setup-join"]
        app.launch()
        _ = app.buttons["introMessagesContinue"].waitFor(timeout: 20)
        pause(3)
        shot("jn-intro-setup-join")
        app.terminate()
    }

    /// Frame strips (lane motion rule): the code appearing, the scan landing (Bringing your
    /// messages, then the code and the card going), and Allow's sending to done. At a tenth of
    /// the speed.
    func testCapture6Strips() throws {
        var app = launch("setup-join", extra: ["-PlainAnimationSpeed", "0.1"])
        pause(4)
        app.buttons["passportUseAnotherDevice"].firstMatch.tap()
        for frame in 0..<10 { shot(String(format: "jn-strip-code-%02d", frame), every: 0.25) }
        app.terminate()

        // The scan landing (Bringing your messages), then the key set up: the sheet and the card go.
        app = launch("join-lands", extra: ["-PlainAnimationSpeed", "0.1"])
        XCTAssertTrue(app.descendants(matching: .any)["joinCode"].firstMatch.waitForExistence(timeout: 10), "no code")
        pause(3)
        NewDeviceJoinTests.post("dev.plain.join.lands")
        for frame in 0..<6 { shot(String(format: "jn-strip-lands-%02d", frame), every: 0.4) }
        NewDeviceJoinTests.post("dev.plain.join.ready")
        for frame in 6..<18 { shot(String(format: "jn-strip-lands-%02d", frame), every: 0.5) }
        app.terminate()

        app = launch("join-allow", extra: ["-PlainJoinSkipAuth", "-PlainAnimationSpeed", "0.1"])
        pause(3)
        app.buttons["joinAllow"].firstMatch.tap()
        for frame in 0..<12 { shot(String(format: "jn-strip-allow-%02d", frame), every: 0.3) }
        app.terminate()
    }

    // MARK: Pieces

    private func launch(_ scene: String, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", scene] + extra
        app.launch()
        return app
    }

    /// Beside the page (a wide window) launch opens the address field's search: its handle
    /// (bottom pill) or Cancel (top bar) closes it, else Command-period (IPadCaptureTests).
    /// Closes the address field's search if it opened. The Duo opened reports its buttons
    /// not hittable in a rotated window, so a button is tapped where it is drawn; a few tries.
    private func closeSearch(_ app: XCUIApplication) {
        let close = app.buttons["search.close"].firstMatch, cancel = app.buttons["search.cancel"].firstMatch
        let keyboard = app.keyboards.firstMatch
        func open() -> Bool { keyboard.exists && keyboard.frame.intersects(app.windows.firstMatch.frame) }
        _ = close.waitFor(timeout: 3) || cancel.waitFor(timeout: 1)
        if close.exists, close.isHittable { close.tap() }
        // Only while the keyboard is on screen: a tap anywhere else could land on the list.
        for _ in 0..<3 where open() {
            if cancel.exists {
                cancel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            } else {
                app.typeKey(".", modifierFlags: .command)
            }
            _ = keyboard.waitForNonExistence(timeout: 3)
        }
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func shot(_ name: String, every interval: TimeInterval = 0) {
        if interval > 0 { pause(interval) }
        for screen in XCUIScreen.screens {
            let image = screen.screenshot()
            let size = image.image.size
            let suffix = XCUIScreen.screens.count > 1 ? "-\(Int(size.width))x\(Int(size.height))" : ""
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = "\(name)\(suffix)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
