import XCTest

/// Captures of the Passport's scripted scenes (`-PlainPassport <scenario>`), Messages' safety
/// screens (`-PlainDesign safety:<screen>`) and the lobby music glyph in Messages, for design
/// review. Debug builds only (the scenes are Debug hooks); it skips itself unless
/// `PLAIN_CAPTURE=1` reaches the runner. Run it through
/// `scripts/matrix.sh --rows 17,17-dark -only-testing:PlainUITests/PassportCaptureTests`.
@MainActor
final class PassportCaptureTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
    }

    /// Sign-up, the card, add friend, scan, a found person, requests and the profile.
    func testCapture1Passport() throws {
        let scenes = ["offer", "offer-closed", "email", "email-typo", "email-code", "email-wrong", "handle", "handle-taken",
                      "print", "home", "mycode", "scanned", "add", "find:ben", "found:ben", "requests", "requests-busy",
                      "requests-failed", "banned", "profile", "camera-off"]
        for scene in scenes {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainPassport", scene]
            app.launch()
            // The print goes on to the card by itself: caught as its stamp lands.
            pause(scene == "scanned" ? 6 : scene == "print" ? 2.2 : 4)
            shot("passport-\(scene.replacingOccurrences(of: ":", with: "-"))")
            if scene == "camera-off" { answerCameraPrompt() }
            // A request's menu: Report and Block without accepting.
            if scene == "requests" {
                let more = app.buttons["addFriends.requestMore"].firstMatch
                if more.waitFor(timeout: 5) {
                    more.tap()
                    pause(1)
                    shot("passport-requests-menu")
                }
            }
            app.terminate()
        }
    }

    /// The signed-out Passport (owner, 2026-12-08: never an empty card): never signed in, the
    /// session ended by the server, an update to make, the email step, and Sign Out's end state.
    func testCapture1SignedOut() throws {
        for (scene, wait) in [("offer", 4.0), ("again-replaced", 4.0), ("update", 4.0), ("email", 4.0), ("motion-out", 9.0)] {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainPassport", scene]
            app.launch()
            pause(wait)
            shot("passport-signedout-\(scene)")
            app.terminate()
        }
    }

    /// The safety lane's scenes alone (review package 4): requests with their menu, progress and
    /// failure line, the ban notice, and the card's Notifications row.
    func testCapture5SafetyScenes() throws {
        for scene in ["home", "requests", "requests-busy", "requests-failed", "banned"] {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainPassport", scene]
            app.launch()
            pause(4)
            shot("passport-\(scene)")
            if scene == "requests" {
                let more = app.buttons["addFriends.requestMore"].firstMatch
                if more.waitFor(timeout: 5) {
                    more.tap()
                    pause(1)
                    shot("passport-requests-menu")
                }
            }
            app.terminate()
        }
    }

    /// A returning account whose profile did not come back (protocol §9A): the name step, on the
    /// sheet and on the intro's Messages step.
    func testCapture5NameStep() throws {
        let sheet = XCUIApplication.introSeen()
        sheet.launchArguments += ["-PlainPassport", "name"]
        sheet.launch()
        pause(4)
        shot("passport-name")
        sheet.terminate()
        let intro = XCUIApplication.isolated()
        intro.launchArguments += ["-PlainShowIntro", "-PlainIntroMessages", "-PlainIntroStart", "messages", "-PlainIntroPassport", "name"]
        intro.launch()
        _ = intro.buttons["introNotNow"].waitFor(timeout: 20)
        pause(3.5)
        shot("intro-messages-name")
        intro.terminate()
    }

    /// A phone without the account key (review B3): the wait, the choice and its confirmation;
    /// why a session ended; a sign-in that reached another account (M10, M14).
    func testCapture6Lifecycle() throws {
        for scene in ["setup-waiting", "setup-missing", "setup-confirm", "setup-many", "again-replaced", "again-email", "deleted", "switch"] {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainPassport", scene == "setup-confirm" ? "setup-missing" : scene]
            app.launch()
            pause(4)
            // The other account's question comes once the made-up sign-in has run, later on a
            // slower screen (duo-inner-ax5 caught the code step): the shot waits for it.
            if scene == "switch" {
                let asked = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", L("This is a different account"))).firstMatch
                XCTAssertTrue(asked.waitFor(timeout: 20), "the switch scene never asked")
                pause(1)
            }
            if scene == "setup-confirm" {
                let button = app.buttons["passportStartFresh"]
                if button.waitFor(timeout: 5) { button.tap() }
                pause(1.5)
            }
            shot("passport-\(scene)")
            app.terminate()
        }
    }

    /// The end of the signed-in Passport (owner, 2026-12-09): Sign Out, then Delete Account apart,
    /// and Delete Account's confirmation over it.
    func testCapture7DeleteAccount() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", "home"]
        app.launch()
        let delete = app.buttons["passportDelete"]
        _ = app.descendants(matching: .any)["passportCard"].firstMatch.waitFor(timeout: 10)
        pause(2)
        // To the list's end: the last thing on the screen shows whole.
        XCTAssertTrue(app.scroll(app.descendants(matching: .any)["passport"].firstMatch, until: delete), "Delete Account is on screen")
        shot("passport-end")
        if delete.isHittable {
            delete.tap()
            pause(1.2)
            shot("passport-delete-confirm")
        }
        app.terminate()
        // An email account's code step, then a wrong code asked again.
        let email = XCUIApplication.introSeen()
        email.launchArguments += ["-PlainPassport", "delete-email"]
        email.launch()
        _ = email.descendants(matching: .any)["passportCard"].firstMatch.waitFor(timeout: 10)
        let button = email.buttons["passportDelete"]
        XCTAssertTrue(email.scroll(email.descendants(matching: .any)["passport"].firstMatch, until: button), "Delete Account is on screen")
        guard button.isHittable else { return }
        button.tap()
        pause(1)
        func confirm(in app: XCUIApplication) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "label == %@ AND identifier != %@", L("Delete Account"), "passportDelete")).firstMatch
        }
        guard confirm(in: email).waitFor(timeout: 3) else { return }
        confirm(in: email).tap()
        let alert = email.alerts.firstMatch
        guard alert.waitFor(timeout: 8) else { return }
        pause(0.6)
        shot("passport-delete-code")
        let field = alert.textFields.firstMatch
        field.tap()
        field.typeText("000000")
        alert.buttons[L("Delete Account")].tap()
        // The alert goes, then comes back with why.
        _ = alert.waitForNonExistence(timeout: 3)
        _ = email.alerts.firstMatch.waitFor(timeout: 5)
        pause(0.8)
        shot("passport-delete-code-wrong")
        email.terminate()
        // The wait beside the words, while the code is on its way (5 s in this scene): a phone's keys cover it later.
        let slow = XCUIApplication.introSeen()
        slow.launchArguments += ["-PlainPassport", "delete-slow"]
        slow.launch()
        XCTAssertTrue(waitForPassportPresented(slow), "the Passport is up")
        let row = slow.buttons["passportDelete"]
        XCTAssertTrue(slow.scroll(slow.descendants(matching: .any)["passport"].firstMatch, until: row), "Delete Account is on screen")
        row.tap()
        guard confirm(in: slow).waitFor(timeout: 5) else { return XCTFail("no question") }
        pause(1)
        confirm(in: slow).tap()
        pause(1.2)
        shot("passport-delete-wait")
        slow.terminate()
    }

    /// The camera scene asks for the camera: answered at once, or the system's alert sits over
    /// every later capture.
    private func answerCameraPrompt() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for label in ["Don’t Allow", "Don't Allow"] {
            let button = springboard.buttons[label].firstMatch
            if button.waitFor(timeout: 2) {
                button.tap()
                return
            }
        }
    }

    /// Report, block and the Blocked list, the privacy rows and the ban notice.
    func testCapture2Safety() throws {
        for screen in ["report", "reportEmpty", "block", "blocked", "blockedEmpty", "privacy", "notifications", "banned"] {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainDesign", "safety:\(screen)", "-PlainDesignDelay", "1"]
            app.launch()
            pause(4)
            shot("safety-\(screen)")
            app.terminate()
        }
    }

    /// The intro's Messages step, the same sign-in page in place: the start, then each part it
    /// opens into (`-PlainIntroPassport <scene>`, a scripted account).
    func testCapture4IntroMessages() throws {
        let scenes = ["offer", "email", "email-typo", "email-code", "email-wrong", "handle", "handle-taken", "print"]
        for scene in scenes {
            let app = XCUIApplication.isolated()
            app.launchArguments += ["-PlainShowIntro", "-PlainIntroMessages", "-PlainIntroStart", "messages", "-PlainIntroPassport", scene]
            app.launch()
            _ = app.buttons["introNotNow"].waitFor(timeout: 20)
            if scene == "print" {
                // Caught as its stamp lands, then on the card at rest.
                pause(2.6)
                shot("intro-messages-print")
                pause(0.5)
                shot("intro-messages-print-landed")
            } else {
                pause(scene == "offer" ? 2.5 : 3.5)
                shot("intro-messages-\(scene)")
            }
            app.terminate()
        }
    }

    /// Every step of the one sign-in page that reveals itself, on the Passport's sheet and on the
    /// intro's Messages step: the start, the email field, a typo, the code, a wrong code, the
    /// profile, a taken username and the print. The sign-in lane's review set, quicker than
    /// `testCapture1Passport` and `testCapture4IntroMessages` together.
    func testCapture5SignIn() throws {
        let steps = ["offer", "email", "email-typo", "email-code", "email-wrong", "handle", "handle-taken", "print"]
        for scene in steps {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainPassport", scene]
            app.launch()
            if scene == "print" {
                // The print lasts under two seconds: caught rising, stamped, and on the card.
                for (index, wait) in [0.6, 0.6, 0.8].enumerated() {
                    pause(wait)
                    shot("signin-sheet-print-\(index + 1)")
                }
            } else {
                pause(4)
                shot("signin-sheet-\(scene)")
            }
            app.terminate()
        }
        for scene in steps {
            let app = XCUIApplication.isolated()
            app.launchArguments += ["-PlainShowIntro", "-PlainIntroMessages", "-PlainIntroStart", "messages", "-PlainIntroPassport", scene]
            app.launch()
            _ = app.buttons["introNotNow"].waitFor(timeout: 20)
            if scene == "print" {
                for (index, wait) in [1.0, 0.6, 0.6].enumerated() {
                    pause(wait)
                    shot("signin-intro-print-\(index + 1)")
                }
            } else {
                pause(scene == "offer" ? 2.5 : 3.5)
                shot("signin-intro-\(scene)")
            }
            app.terminate()
        }
    }

    private func shot(_ name: String) {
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

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
