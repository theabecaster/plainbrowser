import XCTest

/// Signed out, the Passport never shows an empty card: the sign-in page offers one way in, which
/// each entry reaches and closes.
@MainActor
final class SignedOutPassportTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    private func any(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    /// On a fresh install that skipped sign-in. Done closes it; a second tap opens it again.
    func testMessagesButtonOpensTheSignInPageWithNoCard() {
        let app = XCUIApplication.introSeen()
        app.launch()
        let field = app.textFields["searchField"]
        if field.waitFor(timeout: 8), field.hasKeyboardFocus { app.closeSearchSheet() }
        let button = app.buttons["bar.messages"].firstMatch
        XCTAssertTrue(button.waitFor(timeout: 10), "no Messages button in the bar")
        for _ in 0..<2 {
            button.tap()
            XCTAssertTrue(any(app, "passportContinueWithApple").waitFor(timeout: 10), "the sign-in page did not open")
            XCTAssertTrue(any(app, "passportContinueWithEmail").exists)
            XCTAssertTrue(any(app, "passportHeading").exists)
            XCTAssertFalse(any(app, "passportCard").exists, "a card on the signed-out page")
            XCTAssertFalse(any(app, "passportSignUpCard").exists, "a card on the signed-out page")
            app.buttons["Done"].firstMatch.tap()
            XCTAssertTrue(any(app, "passportContinueWithApple").waitForNonExistence(timeout: 5), "Done did not close it")
        }
    }

    /// Never signed in, a session the server ended, an account deleted elsewhere, an email sign-in
    /// in progress.
    func testSignedOutStatesShowNoCard() {
        for scene in ["offer", "again-replaced", "deleted", "email-code"] {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainPassport", scene]
            app.launch()
            // The email sign-in in progress shows its code field; on a short screen (the Duo's
            // outer screen) the form scrolls to it and Continue with Apple goes off the list.
            let signIn = scene == "email-code" ? "passportCodeField" : "passportContinueWithApple"
            XCTAssertTrue(any(app, signIn).waitFor(timeout: 10), "\(scene): no sign-in")
            XCTAssertFalse(any(app, "passportCard").exists, "\(scene): a card while signed out")
            XCTAssertFalse(any(app, "passportSignUpCard").exists, "\(scene): a card while signed out")
            app.terminate()
        }
    }

    /// So Change beside the address answers the first tap: an iPad's number pad is a popover that
    /// would cover the address and take that tap.
    func testTheCodesKeysLeaveTheFormFree() {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", "email-code"]
        app.launch()
        XCTAssertTrue(waitForPassportPresented(app), "the Passport is not up")
        let code = any(app, "passportCodeField"), keyboard = app.keyboards.firstMatch
        XCTAssertTrue(code.waitFor(timeout: 10), "no code field")
        XCTAssertTrue(keyboard.waitFor(timeout: 5), "the code's keys are not up")
        XCTAssertTrue(keyboard.waitForStableFrame())
        XCTAssertTrue(code.waitForStableFrame())
        XCTAssertGreaterThanOrEqual(keyboard.frame.minY, code.frame.maxY - 1, "the keys cover the form: \(keyboard.frame), \(code.frame)")
        let change = any(app, "passportChangeEmail")
        XCTAssertTrue(change.waitFor(timeout: 3), "no Change")
        change.tap()
        XCTAssertTrue(code.waitForNonExistence(timeout: 3), "Change did not answer the first tap")
    }

    /// A new install whose old session cannot be handed over yet: the sign-in fails with its usual
    /// line, and the way in stays where it was. Never a screen with no way on.
    func testASignInTheKeychainRefusedSaysTryAgainAndTheSameTapWorks() {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", "signin-keychain"]
        app.launch()
        let apple = any(app, "passportContinueWithApple")
        XCTAssertTrue(apple.waitFor(timeout: 10), "no sign-in")
        apple.tap()
        let line = app.staticTexts["Couldn't sign in. Try again."].firstMatch
        XCTAssertTrue(line.waitFor(timeout: 10), "the failed sign-in said nothing")
        XCTAssertTrue(apple.isHittable, "no way to try again")
        apple.tap()
        XCTAssertTrue(apple.waitForNonExistence(timeout: 10), "the second sign-in did not get through")
        XCTAssertFalse(line.exists)
        app.terminate()
    }

    /// The sign-in page takes its place on the same sheet.
    func testSignOutTakesTheCardAway() {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", "motion-out"]
        app.launch()
        XCTAssertTrue(any(app, "passportCard").waitFor(timeout: 10), "no card while signed in")
        XCTAssertTrue(any(app, "passportContinueWithApple").waitFor(timeout: 10), "no sign-in after Sign Out")
        XCTAssertFalse(any(app, "passportCard").exists, "the card stayed after Sign Out")
    }

    /// By the server: the same, with its line.
    func testSessionEndedTakesTheCardAway() {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", "motion-ended"]
        app.launch()
        XCTAssertTrue(any(app, "passportCard").waitFor(timeout: 10), "no card while signed in")
        XCTAssertTrue(any(app, "passportContinueWithApple").waitFor(timeout: 10), "no sign-in after the session ended")
        XCTAssertFalse(any(app, "passportCard").exists, "the card stayed after the session ended")
    }

    /// From the signed-out page: the card arrives with the username step.
    func testNewAccountBringsTheCard() {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", "motion-in"]
        app.launch()
        XCTAssertTrue(any(app, "passportContinueWithApple").waitFor(timeout: 10))
        XCTAssertFalse(any(app, "passportSignUpCard").exists, "a card before the account")
        XCTAssertTrue(any(app, "passportSignUpCard").waitFor(timeout: 10), "the card did not arrive with the account")
    }
}
