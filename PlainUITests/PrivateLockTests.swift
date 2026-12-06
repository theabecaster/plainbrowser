import XCTest

/// Locked private browsing (docs/state-rules.md, "Private lock"): private tabs are covered while
/// the app is not active, lock when the app leaves or the window leaves private, open with Face
/// ID, Touch ID, Optic ID or the passcode (asked by itself once per appearance of the locked
/// screen), and a relaunch brings them back locked behind a regular screen. The simulator has no
/// passcode, so `-PlainPrivateLock <biometry>` makes the lock act as on a device with that
/// enrolled, and `-PlainPrivateLockAnswer cancel,unlock` answers the unlocks in turn (the last
/// one for every later unlock). Real Face ID and Touch ID are device-pass checks
/// (docs/polish-backlog.md).
@MainActor
final class PrivateLockTests: XCTestCase {
    private var server: TestServer!

    private func startServer() throws {
        continueAfterFailure = false
        guard server == nil else { return }
        server = try startTestServer()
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
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 10), "the private page")
        // The private page settles as the tab on screen before the app leaves
        pause(0.5)
        return app
    }

    private func leaveAndReturn(_ app: XCUIApplication) {
        XCUIApplication.leaveForAnotherApp()
        app.waitForBackground()
        app.activate()
    }

    private func unlockButton(_ app: XCUIApplication) -> XCUIElement { app.buttons["privateLock.unlock"] }

    /// Taps Unlock once the ask the locked screen made by itself is over (the button is off while
    /// an ask is up), so the tap is the retry, never the first ask.
    private func tapUnlock(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let unlock = unlockButton(app)
        XCTAssertTrue(unlock.waitFor(timeout: 3), file: file, line: line)
        // The locked screen starts its own first ask a moment after it shows; Unlock is enabled until then
        pause(0.8)
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == true"), object: unlock)
        XCTAssertEqual(fastWait(for: [enabled], timeout: 3), .completed, "the first ask ended", file: file, line: line)
        unlock.tap()
    }

    // MARK: Tests

    /// Leaving the app with a private page locks it; Unlock opens it where it was. (The first
    /// ask, the one the screen makes by itself, is cancelled, so the screen stays to be read.)
    func testLocksAfterLeavingAndUnlocks() throws {
        let app = try launchPrivatePage(answer: "cancel,unlock,cancel")
        XCTAssertFalse(unlockButton(app).exists, "not locked while in the app")
        leaveAndReturn(app)
        let unlock = unlockButton(app)
        XCTAssertTrue(unlock.waitFor(timeout: 3), "locked after leaving")
        XCTAssertTrue(app.staticTexts["Private Browsing is Locked"].exists)
        XCTAssertTrue(app.staticTexts["1 tab hidden"].exists, "the count of hidden tabs")
        XCTAssertEqual(unlock.label, "Unlock with Face ID")
        tapUnlock(app)
        XCTAssertTrue(waitForGone(unlock), "unlocked")
        XCTAssertTrue(waitForGone(app.otherElements["privateShield"]))
        XCTAssertTrue(app.webViews.staticTexts["Page A"].isHittable, "the page is back")
        // A second return locks again.
        leaveAndReturn(app)
        XCTAssertTrue(unlockButton(app).waitFor(timeout: 3))
    }

    /// A cancelled or failed unlock stays locked; Leave Private goes to the regular tabs with no
    /// unlock, and the private tabs stay locked behind the switcher's Private side.
    func testCancelStaysLockedAndLeavePrivate() throws {
        let app = try launchPrivatePage(answer: "cancel")
        leaveAndReturn(app)
        let unlock = unlockButton(app)
        XCTAssertTrue(unlock.waitFor(timeout: 3))
        tapUnlock(app)
        // Proves a cancel leaves it locked: there is no state to wait for
        pause(1)
        XCTAssertTrue(unlock.exists, "a cancel stays locked")
        app.buttons["privateLock.leave"].tap()
        XCTAssertTrue(waitForGone(unlock), "Leave Private needs no unlock")
        app.closeSearchSheet()
        let pill = app.buttons["addressPill"]
        XCTAssertTrue(pill.waitFor(timeout: 3))
        XCTAssertFalse(pill.label.contains("Private"), "out of private: \(pill.label)")
        // The switcher's Private side is still locked.
        app.buttons["tabs"].firstMatch.tap()
        let privateSide = app.buttons["galleryPrivate"]
        XCTAssertTrue(privateSide.waitFor(timeout: 3))
        privateSide.tap()
        XCTAssertTrue(unlockButton(app).waitFor(timeout: 3), "the private cards are covered")
    }

    /// Switching away from private in the app locks it too (Safari).
    func testLeavingPrivateInTheAppLocks() throws {
        let app = try launchPrivatePage(answer: "cancel,unlock")
        // The switcher's Tabs side over a private screen is not leaving yet: the page is under it.
        app.buttons["tabs"].firstMatch.tap()
        let regular = app.buttons["galleryRegular"]
        XCTAssertTrue(regular.waitFor(timeout: 3))
        regular.tap()
        app.buttons["galleryPrivate"].waitForStableFrame()
        app.buttons["galleryPrivate"].tap()
        // Proves nothing appears: there is no state to wait for
        pause(0.6)
        XCTAssertFalse(unlockButton(app).exists, "still in private: no lock")
        app.terminate()

        // Leave Private does leave: back to private asks again.
        let fresh = try launchPrivatePage(answer: "cancel,unlock")
        lockAfterLeavingPrivate(fresh)
    }

    private func lockAfterLeavingPrivate(_ app: XCUIApplication) {
        app.buttons["more"].firstMatch.tap()
        let leave = app.buttons["more.leavePrivate"]
        XCTAssertTrue(leave.waitFor(timeout: 3))
        leave.tap()
        // Proves nothing appears: there is no state to wait for
        pause(0.6)
        XCTAssertFalse(unlockButton(app).exists, "a regular tab shows as it is")
        app.closeSearchSheet()
        app.buttons["tabs"].firstMatch.tap()
        let privateSide = app.buttons["galleryPrivate"]
        XCTAssertTrue(privateSide.waitFor(timeout: 3))
        privateSide.tap()
        XCTAssertTrue(unlockButton(app).waitFor(timeout: 3), "back to private asks again")
        tapUnlock(app)
        XCTAssertTrue(waitForGone(unlockButton(app)))
    }

    /// An empty private tab has nothing to hide: it never locks. A test run without
    /// `-PlainPrivateLock` never locks either (as a device with no passcode: `PrivateLockRules`).
    func testNoLockWithoutAPageOrAPasscode() throws {
        var app = try launch(["-PlainPrivate", "-PlainPrivateLock", "faceID"])
        // The empty private tab settles before the app leaves
        pause(1)
        leaveAndReturn(app)
        // Proves nothing appears: there is no state to wait for
        pause(1)
        XCTAssertFalse(unlockButton(app).exists, "an empty private tab stays open")
        app.terminate()

        app = try launchPrivatePage(nil)
        leaveAndReturn(app)
        // Proves nothing appears: there is no state to wait for
        pause(1)
        XCTAssertFalse(unlockButton(app).exists, "a test run never asks for the owner's face")
        XCTAssertTrue(waitForGone(app.otherElements["privateShield"]), "the cover goes once active")
    }

    /// Private audio playing holds the lock off, as in Safari: leave and come back, still open.
    /// Once it stops, the next return locks.
    func testPlayingMediaHoldsTheLock() throws {
        try startServer()
        let app = try launch([
            "-PlainOpenPrivate", "http://" + server.address("/audio"), "-PlainPrivateLock", "faceID",
            "-PlainPrivateLockAnswer", "cancel",
        ])
        let play = app.webViews.buttons["Play Audio"]
        XCTAssertTrue(play.waitFor(timeout: 10), "the audio page")
        play.tap()
        XCTAssertTrue(app.webViews.staticTexts["Audio playing"].waitFor(timeout: 10), "the audio plays")
        // Playback runs a moment before the app leaves (the app reads it on leaving)
        pause(1)
        leaveAndReturn(app)
        // Proves nothing appears: there is no state to wait for
        pause(1)
        XCTAssertFalse(unlockButton(app).exists, "playing private media keeps private open")
        XCTAssertTrue(app.webViews.staticTexts["Audio playing"].exists, "it played on while away")
        // Stopped: the next time away locks.
        app.webViews.buttons["Pause Audio"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Audio paused"].waitFor(timeout: 5))
        // The pause reaches the app before it leaves (it reads playback on leaving)
        pause(1)
        leaveAndReturn(app)
        XCTAssertTrue(unlockButton(app).waitFor(timeout: 3), "nothing plays: locked")
    }

    /// Playback that ends while the app is away: the first return locks.
    func testMediaEndingWhileAwayLocksOnReturn() throws {
        try startServer()
        let app = try launch([
            "-PlainOpenPrivate", "http://" + server.address("/audio-tail"), "-PlainPrivateLock", "faceID",
            "-PlainPrivateLockAnswer", "cancel",
        ])
        let play = app.webViews.buttons["Play Audio"]
        XCTAssertTrue(play.waitFor(timeout: 10), "the audio page")
        play.tap()
        XCTAssertTrue(app.webViews.staticTexts["Audio playing"].waitFor(timeout: 10), "the audio plays")
        XCUIApplication.leaveForAnotherApp()
        // The tail is four seconds: it ends while Plain is away.
        pause(8)
        app.activate()
        XCTAssertTrue(unlockButton(app).waitFor(timeout: 5), "nothing plays any more: locked on return")
    }

    /// The button names what will ask.
    func testCopyPerBiometry() throws {
        let expected = ["touchID": "Unlock with Touch ID", "opticID": "Unlock with Optic ID", "none": "Unlock"]
        for (biometry, label) in expected.sorted(by: { $0.key < $1.key }) {
            let app = try launchPrivatePage(biometry, answer: "cancel")
            leaveAndReturn(app)
            let unlock = unlockButton(app)
            XCTAssertTrue(unlock.waitFor(timeout: 3), biometry)
            XCTAssertEqual(unlock.label, label)
            app.terminate()
        }
    }

    /// A relaunch keeps the private tabs, locked, behind a regular screen: a cold start is never
    /// private. The switcher's Private side shows the locked screen, which asks by itself; the
    /// unlocked tab has its page and its history back. Closing the last private tab leaves
    /// nothing for the next launch.
    func testRelaunchKeepsPrivateTabsLocked() throws {
        try startServer()
        var app = try launch([
            "-PlainTestStore", "-PlainResetStore", "-PlainPrivateLock", "faceID", "-PlainOpenPrivate", "http://" + server.address("/a"),
            // A regular page too, so every launch has the Tabs button.
            "-PlainOpen", "http://" + server.address("/c"),
        ])
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 10))
        // A second page in the same tab: its history comes back too.
        app.webViews.links["Go to B"].firstMatch.tap()
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 10))
        XCUIApplication.leaveForAnotherApp()
        // The app saves its tabs on leaving; nothing shows that from outside
        pause(2)
        app.terminate()

        app = try launch(["-PlainTestStore", "-PlainPrivateLock", "faceID", "-PlainPrivateLockAnswer", "cancel,unlock"])
        // Proves nothing appears: there is no state to wait for
        pause(1)
        XCTAssertFalse(unlockButton(app).exists, "a relaunch opens regular: nothing over it")
        app.closeSearchSheet()
        let pill = app.buttons["addressPill"]
        XCTAssertTrue(pill.waitFor(timeout: 3))
        XCTAssertFalse(pill.label.contains("Private"), "a relaunch is never private: \(pill.label)")
        app.buttons["tabs"].firstMatch.tap()
        let privateSide = app.buttons["galleryPrivate"]
        XCTAssertTrue(privateSide.waitFor(timeout: 3))
        privateSide.tap()
        let unlock = unlockButton(app)
        XCTAssertTrue(unlock.waitFor(timeout: 3), "the kept private tabs are locked")
        // Proves no second ask comes: there is no state to wait for
        pause(1)
        XCTAssertTrue(unlock.exists, "the ask it made by itself was cancelled: no second ask")
        tapUnlock(app)
        XCTAssertTrue(waitForGone(unlock), "unlocked")
        let card = app.descendants(matching: .any).matching(identifier: "tabCard").firstMatch
        XCTAssertTrue(card.waitFor(timeout: 3), "the kept private tab is in the list")
        card.tap()
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 10), "its page came back")
        app.buttons["back"].firstMatch.tap()
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 10), "and its history")

        // The last private tab closed: the next launch has none.
        app.buttons["tabs"].firstMatch.press(forDuration: 1.0)
        let close = app.buttons["menu.closeTab"]
        XCTAssertTrue(close.waitFor(timeout: 3))
        close.tap()
        // The close is saved before the app is killed; nothing shows that from outside
        pause(2)
        app.terminate()
        app = try launch(["-PlainTestStore", "-PlainPrivateLock", "faceID"])
        app.closeSearchSheet()
        app.buttons["tabs"].firstMatch.tap()
        XCTAssertTrue(app.buttons["galleryPrivate"].waitFor(timeout: 3))
        app.buttons["galleryPrivate"].tap()
        // Proves nothing appears: there is no state to wait for
        pause(1)
        XCTAssertFalse(unlockButton(app).exists, "nothing kept, nothing locked")
        let kept = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@ AND label BEGINSWITH %@", "tabCard", "Plain Test"))
        XCTAssertFalse(kept.firstMatch.exists, "no private tab came back")
    }

    /// A private split comes back as a split after a relaunch, locked like the other private
    /// tabs (owner, 2026-12-03). Wide windows only (a split needs two panes): an iPad.
    func testRelaunchKeepsAPrivateSplit() throws {
        try skipUnlessAWideWindowIsPossible()
        try startServer()
        var app = try launch([
            "-PlainTestStore", "-PlainResetStore", "-PlainPrivateLock", "faceID", "-PlainSplit",
            "-PlainOpen", "http://" + server.address("/c"),
            "-PlainOpenPrivate", "http://" + server.address("/a") + ",http://" + server.address("/b"),
        ])
        try XCTSkipUnless(app.windows.firstMatch.frame.width >= 700, "a split needs a wide window")
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 10))
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 15), "the private split shows both pages")
        XCUIApplication.leaveForAnotherApp()
        // The app saves its tabs on leaving; nothing shows that from outside
        pause(2)
        app.terminate()

        app = try launch(["-PlainTestStore", "-PlainPrivateLock", "faceID", "-PlainPrivateLockAnswer", "cancel,unlock"])
        app.closeSearchSheet()
        app.buttons["tabs"].firstMatch.tap()
        let privateSide = app.buttons["galleryPrivate"]
        XCTAssertTrue(privateSide.waitFor(timeout: 3))
        privateSide.tap()
        tapUnlock(app)
        XCTAssertTrue(waitForGone(unlockButton(app)), "unlocked")
        let splitClose = app.buttons.matching(identifier: "closeSplit").firstMatch
        XCTAssertTrue(splitClose.waitFor(timeout: 3), "the private split came back as one split card")
        app.descendants(matching: .any).matching(identifier: "tabCard").firstMatch.tap()
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 10), "its left page")
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 10), "and its right page, side by side")
    }

    /// The locked screen asks by itself once per appearance: a cancel stays locked with no second
    /// ask (no loop as the system's sheet comes and goes); the button asks again. The next
    /// return asks by itself again, and a yes opens the page with no tap.
    func testAsksByItselfOncePerAppearance() throws {
        let app = try launchPrivatePage(answer: "cancel,cancel,unlock")
        leaveAndReturn(app)
        let unlock = unlockButton(app)
        XCTAssertTrue(unlock.waitFor(timeout: 3), "locked")
        // Proves no second ask comes: there is no state to wait for
        pause(2)
        XCTAssertTrue(unlock.exists, "one ask per appearance: a cancel is not asked again")
        tapUnlock(app)
        // Proves a cancel leaves it locked: there is no state to wait for
        pause(1)
        XCTAssertTrue(unlock.exists, "the button asked: cancelled again")
        leaveAndReturn(app)
        XCTAssertTrue(waitForGone(app.otherElements["privateShield"], timeout: 5), "the return asked by itself and unlocked")
        XCTAssertTrue(app.webViews.staticTexts["Page A"].isHittable, "the page with no tap")
    }

    /// Closing a private tab while others remain is not leaving private: nothing locks (owner,
    /// 2026-12-03, item 4). From the tabs menu, as the strip, the sidebar and ⌘W close, and from
    /// the switcher.
    func testClosingAPrivateTabKeepsPrivateOpen() throws {
        try startServer()
        let app = try launch([
            "-PlainOpenPrivate", "http://" + server.address("/a") + ",http://" + server.address("/b") + ",http://" + server.address("/c"),
            "-PlainPrivateLock", "faceID", "-PlainPrivateLockAnswer", "cancel",
        ])
        XCTAssertTrue(app.webViews.staticTexts["Page C"].waitFor(timeout: 10))
        app.buttons["tabs"].firstMatch.press(forDuration: 1.0)
        let close = app.buttons["menu.closeTab"]
        XCTAssertTrue(close.waitFor(timeout: 3))
        close.tap()
        // Proves nothing appears: there is no state to wait for
        pause(1)
        XCTAssertFalse(unlockButton(app).exists, "a close that stays in private never locks")
        XCTAssertFalse(app.otherElements["privateShield"].exists)
        // The switcher's ×.
        app.buttons["tabs"].firstMatch.tap()
        let cardClose = app.buttons["closeTab"].firstMatch
        XCTAssertTrue(cardClose.waitFor(timeout: 3))
        cardClose.tap()
        // Proves nothing appears: there is no state to wait for
        pause(1)
        XCTAssertFalse(unlockButton(app).exists, "nor from the switcher")
    }

    /// A muted video that plays by itself (a news site's autoplay) is not media the user hears:
    /// it never holds the lock (owner, 2026-12-03, item 5).
    func testMutedAutoplayDoesNotHoldTheLock() throws {
        try startServer()
        let app = try launch([
            "-PlainOpenPrivate", "http://" + server.address("/autoplay"), "-PlainPrivateLock", "faceID",
            "-PlainPrivateLockAnswer", "cancel",
        ])
        XCTAssertTrue(app.webViews.staticTexts["Playing inline"].waitFor(timeout: 10), "the muted video plays")
        // Playback runs a moment before the app leaves (the app reads it on leaving)
        pause(1)
        leaveAndReturn(app)
        XCTAssertTrue(unlockButton(app).waitFor(timeout: 3), "muted playback: locked")
    }

    /// Captures for review (`PLAIN_CAPTURE=1`): the cover while Control Center makes the app
    /// inactive, and the locked screen with each button.
    func testCaptureLock() throws {
        // Capture only: the pauses pace the shots.
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        for biometry in ["faceID", "touchID", "opticID", "none"] {
            let app = try launchPrivatePage(biometry, answer: biometry == "faceID" ? "cancel,unlock" : "cancel")
            if biometry == "faceID" {
                attachEveryScreen("lock-0-page")
                // Control Center over the app: it resigns active and the cover goes up.
                let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
                let window = springboard.windows.firstMatch.frame
                springboard.coordinate(withNormalizedOffset: .zero)
                    .withOffset(CGVector(dx: window.width - 20, dy: 4))
                    .press(forDuration: 0.05, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.7)))
                pause(1)
                attachEveryScreen("lock-1-cover-control-center")
                XCUIApplication.leaveForAnotherApp()
                app.waitForBackground()
                app.activate()
            } else {
                leaveAndReturn(app)
            }
            XCTAssertTrue(unlockButton(app).waitFor(timeout: 3))
            pause(0.5)
            attachEveryScreen("lock-2-locked-\(biometry)")
            if biometry == "faceID" {
                XCUIDevice.shared.orientation = .landscapeLeft
                pause(1)
                attachEveryScreen("lock-2-locked-landscape")
                XCUIDevice.shared.orientation = .portrait
                pause(1)
                tapUnlock(app)
                pause(0.12)
                attachEveryScreen("lock-3-unlocking-fade")
                pause(0.6)
                attachEveryScreen("lock-4-unlocked")
            }
            app.terminate()
        }
    }

    /// The lock → unlock motion, for a 30 fps frame strip (`PLAIN_CAPTURE=1`; the run records
    /// the screen): the locked screen held, then Unlock and the fade back to the page.
    func testCaptureUnlockMotion() throws {
        // Capture only: the pauses pace the shots.
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = try launchPrivatePage(answer: "cancel,unlock")
        leaveAndReturn(app)
        XCTAssertTrue(unlockButton(app).waitFor(timeout: 3))
        pause(2)
        tapUnlock(app)
        XCTAssertTrue(waitForGone(app.otherElements["privateShield"]))
        pause(1.5)
    }

    private func waitForGone(_ element: XCUIElement, timeout: TimeInterval = 3) -> Bool {
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        return fastWait(for: [gone], timeout: timeout) == .completed
    }

}
