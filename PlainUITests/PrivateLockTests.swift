import XCTest

/// Locked private browsing (docs/state-rules.md, "Private lock"): private tabs are covered while
/// the app is not active, lock when the app leaves or the window leaves private, open with Face
/// ID, Touch ID, Optic ID or the passcode, and a relaunch is never private. The simulator has no
/// passcode, so `-PlainPrivateLock <biometry>` makes the lock act as on a device with that
/// enrolled, and `-PlainPrivateLockAnswer fail|cancel` answers the unlock. Real Face ID and Touch
/// ID are device-pass checks (docs/polish-backlog.md).
@MainActor
final class PrivateLockTests: XCTestCase {
    private var server: TestServer!

    private func startServer() throws {
        continueAfterFailure = false
        guard server == nil else { return }
        server = try TestServer()
        try server.start()
        addTeardownBlock { [server] in server?.stop() }
    }

    private func launch(_ arguments: [String]) throws -> XCUIApplication {
        try startServer()
        let app = XCUIApplication.isolated()
        app.launchArguments += arguments
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        return app
    }

    /// A private page on screen (`-PlainOpenPrivate`), locked by `biometry` (nil: no lock).
    private func launchPrivatePage(_ biometry: String? = "faceID", answer: String? = nil) throws -> XCUIApplication {
        try startServer()
        var arguments = ["-PlainOpenPrivate", "http://" + server.address("/a")]
        if let biometry { arguments += ["-PlainPrivateLock", biometry] }
        if let answer { arguments += ["-PlainPrivateLockAnswer", answer] }
        let app = try launch(arguments)
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitForExistence(timeout: 10), "the private page")
        Thread.sleep(forTimeInterval: 0.5)
        return app
    }

    private func leaveAndReturn(_ app: XCUIApplication) {
        XCUIApplication.leaveForAnotherApp()
        Thread.sleep(forTimeInterval: 1.5)
        app.activate()
    }

    private func unlockButton(_ app: XCUIApplication) -> XCUIElement { app.buttons["privateLock.unlock"] }

    // MARK: Tests

    /// Leaving the app with a private page locks it; Unlock opens it where it was.
    func testLocksAfterLeavingAndUnlocks() throws {
        let app = try launchPrivatePage()
        XCTAssertFalse(unlockButton(app).exists, "not locked while in the app")
        leaveAndReturn(app)
        let unlock = unlockButton(app)
        XCTAssertTrue(unlock.waitForExistence(timeout: 3), "locked after leaving")
        XCTAssertTrue(app.staticTexts["Private Browsing is Locked"].exists)
        XCTAssertEqual(unlock.label, "Unlock with Face ID")
        unlock.tap()
        XCTAssertTrue(waitForGone(unlock), "unlocked")
        XCTAssertTrue(waitForGone(app.otherElements["privateShield"]))
        XCTAssertTrue(app.webViews.staticTexts["Page A"].isHittable, "the page is back")
        // A second return locks again.
        leaveAndReturn(app)
        XCTAssertTrue(unlockButton(app).waitForExistence(timeout: 3))
    }

    /// A cancelled or failed unlock stays locked; Leave Private goes to the regular tabs with no
    /// unlock, and the private tabs stay locked behind the switcher's Private side.
    func testCancelStaysLockedAndLeavePrivate() throws {
        let app = try launchPrivatePage(answer: "cancel")
        leaveAndReturn(app)
        let unlock = unlockButton(app)
        XCTAssertTrue(unlock.waitForExistence(timeout: 3))
        unlock.tap()
        Thread.sleep(forTimeInterval: 1)
        XCTAssertTrue(unlock.exists, "a cancel stays locked")
        app.buttons["privateLock.leave"].tap()
        XCTAssertTrue(waitForGone(unlock), "Leave Private needs no unlock")
        app.closeSearchSheet()
        let pill = app.buttons["addressPill"]
        XCTAssertTrue(pill.waitForExistence(timeout: 3))
        XCTAssertFalse(pill.label.contains("Private"), "out of private: \(pill.label)")
        // The switcher's Private side is still locked.
        app.buttons["tabs"].firstMatch.tap()
        let privateSide = app.buttons["galleryPrivate"]
        XCTAssertTrue(privateSide.waitForExistence(timeout: 3))
        privateSide.tap()
        XCTAssertTrue(unlockButton(app).waitForExistence(timeout: 3), "the private cards are covered")
    }

    /// Switching away from private in the app locks it too (Safari).
    func testLeavingPrivateInTheAppLocks() throws {
        let app = try launchPrivatePage()
        // The switcher's Tabs side over a private screen is not leaving yet: the page is under it.
        app.buttons["tabs"].firstMatch.tap()
        let regular = app.buttons["galleryRegular"]
        XCTAssertTrue(regular.waitForExistence(timeout: 3))
        regular.tap()
        Thread.sleep(forTimeInterval: 0.6)
        app.buttons["galleryPrivate"].tap()
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertFalse(unlockButton(app).exists, "still in private: no lock")
        app.terminate()

        // Leave Private does leave: back to private asks again.
        let fresh = try launchPrivatePage()
        lockAfterLeavingPrivate(fresh)
    }

    private func lockAfterLeavingPrivate(_ app: XCUIApplication) {
        app.buttons["more"].firstMatch.tap()
        let leave = app.buttons["more.leavePrivate"]
        XCTAssertTrue(leave.waitForExistence(timeout: 3))
        leave.tap()
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertFalse(unlockButton(app).exists, "a regular tab shows as it is")
        app.closeSearchSheet()
        app.buttons["tabs"].firstMatch.tap()
        let privateSide = app.buttons["galleryPrivate"]
        XCTAssertTrue(privateSide.waitForExistence(timeout: 3))
        privateSide.tap()
        XCTAssertTrue(unlockButton(app).waitForExistence(timeout: 3), "back to private asks again")
        unlockButton(app).tap()
        XCTAssertTrue(waitForGone(unlockButton(app)))
    }

    /// An empty private tab has nothing to hide: it never locks. A test run without
    /// `-PlainPrivateLock` never locks either (as a device with no passcode: `PrivateLockRules`).
    func testNoLockWithoutAPageOrAPasscode() throws {
        var app = try launch(["-PlainPrivate", "-PlainPrivateLock", "faceID"])
        Thread.sleep(forTimeInterval: 1)
        leaveAndReturn(app)
        Thread.sleep(forTimeInterval: 1)
        XCTAssertFalse(unlockButton(app).exists, "an empty private tab stays open")
        app.terminate()

        app = try launchPrivatePage(nil)
        leaveAndReturn(app)
        Thread.sleep(forTimeInterval: 1)
        XCTAssertFalse(unlockButton(app).exists, "a test run never asks for the owner's face")
        XCTAssertTrue(waitForGone(app.otherElements["privateShield"]), "the cover goes once active")
    }

    /// Private audio playing holds the lock off, as in Safari: leave and come back, still open.
    /// Once it stops, the next return locks.
    func testPlayingMediaHoldsTheLock() throws {
        try startServer()
        let app = try launch([
            "-PlainOpenPrivate", "http://" + server.address("/audio"), "-PlainPrivateLock", "faceID",
        ])
        let play = app.webViews.buttons["Play Audio"]
        XCTAssertTrue(play.waitForExistence(timeout: 10), "the audio page")
        play.tap()
        XCTAssertTrue(app.webViews.staticTexts["Audio playing"].waitForExistence(timeout: 10), "the audio plays")
        Thread.sleep(forTimeInterval: 1)
        leaveAndReturn(app)
        Thread.sleep(forTimeInterval: 1)
        XCTAssertFalse(unlockButton(app).exists, "playing private media keeps private open")
        XCTAssertTrue(app.webViews.staticTexts["Audio playing"].exists, "it played on while away")
        // Stopped: the next time away locks.
        app.webViews.buttons["Pause Audio"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Audio paused"].waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 1)
        leaveAndReturn(app)
        XCTAssertTrue(unlockButton(app).waitForExistence(timeout: 3), "nothing plays: locked")
    }

    /// Playback that ends while the app is away: the first return locks.
    func testMediaEndingWhileAwayLocksOnReturn() throws {
        try startServer()
        let app = try launch([
            "-PlainOpenPrivate", "http://" + server.address("/audio-tail"), "-PlainPrivateLock", "faceID",
        ])
        let play = app.webViews.buttons["Play Audio"]
        XCTAssertTrue(play.waitForExistence(timeout: 10), "the audio page")
        play.tap()
        XCTAssertTrue(app.webViews.staticTexts["Audio playing"].waitForExistence(timeout: 10), "the audio plays")
        XCUIApplication.leaveForAnotherApp()
        // The tail is four seconds: it ends while Plain is away.
        Thread.sleep(forTimeInterval: 8)
        app.activate()
        XCTAssertTrue(unlockButton(app).waitForExistence(timeout: 5), "nothing plays any more: locked on return")
    }

    /// The button names what will ask.
    func testCopyPerBiometry() throws {
        let expected = ["touchID": "Unlock with Touch ID", "opticID": "Unlock with Optic ID", "none": "Unlock"]
        for (biometry, label) in expected.sorted(by: { $0.key < $1.key }) {
            let app = try launchPrivatePage(biometry)
            leaveAndReturn(app)
            let unlock = unlockButton(app)
            XCTAssertTrue(unlock.waitForExistence(timeout: 3), biometry)
            XCTAssertEqual(unlock.label, label)
            app.terminate()
        }
    }

    /// A cold start is never private, and never locked: private tabs are never kept.
    func testColdStartLandsInRegular() throws {
        try startServer()
        var app = try launch([
            "-PlainTestStore", "-PlainResetStore", "-PlainPrivateLock", "faceID", "-PlainOpenPrivate", "http://" + server.address("/a"),
        ])
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitForExistence(timeout: 10))
        XCUIApplication.leaveForAnotherApp()
        Thread.sleep(forTimeInterval: 2)
        app.terminate()

        app = try launch(["-PlainTestStore", "-PlainPrivateLock", "faceID"])
        Thread.sleep(forTimeInterval: 1)
        XCTAssertFalse(unlockButton(app).exists, "nothing to unlock after a relaunch")
        app.closeSearchSheet()
        let pill = app.buttons["addressPill"]
        XCTAssertTrue(pill.waitForExistence(timeout: 3))
        XCTAssertFalse(pill.label.contains("Private"), "a relaunch is never private: \(pill.label)")
    }

    /// Captures for review (`PLAIN_CAPTURE=1`): the cover while Control Center makes the app
    /// inactive, and the locked screen with each button.
    func testCaptureLock() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        for biometry in ["faceID", "touchID", "opticID", "none"] {
            let app = try launchPrivatePage(biometry)
            if biometry == "faceID" {
                shot("lock-0-page")
                // Control Center over the app: it resigns active and the cover goes up.
                let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
                let window = springboard.windows.firstMatch.frame
                springboard.coordinate(withNormalizedOffset: .zero)
                    .withOffset(CGVector(dx: window.width - 20, dy: 4))
                    .press(forDuration: 0.05, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.7)))
                Thread.sleep(forTimeInterval: 1)
                shot("lock-1-cover-control-center")
                XCUIApplication.leaveForAnotherApp()
                Thread.sleep(forTimeInterval: 1.5)
                app.activate()
            } else {
                leaveAndReturn(app)
            }
            XCTAssertTrue(unlockButton(app).waitForExistence(timeout: 3))
            Thread.sleep(forTimeInterval: 0.5)
            shot("lock-2-locked-\(biometry)")
            if biometry == "faceID" {
                unlockButton(app).tap()
                Thread.sleep(forTimeInterval: 0.12)
                shot("lock-3-unlocking-fade")
                Thread.sleep(forTimeInterval: 0.6)
                shot("lock-4-unlocked")
            }
            app.terminate()
        }
    }

    private func waitForGone(_ element: XCUIElement) -> Bool {
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        return XCTWaiter.wait(for: [gone], timeout: 3) == .completed
    }

    /// Every screen (the Duo's inner one too; the one that is off is black).
    private func shot(_ name: String) {
        for (index, screen) in XCUIScreen.screens.enumerated() {
            let attachment = XCTAttachment(screenshot: screen.screenshot())
            attachment.name = XCUIScreen.screens.count > 1 ? "\(name)-screen\(index)" : name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
