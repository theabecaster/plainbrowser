import XCTest

/// Delete Account on the signed-in Passport (owner, 2026-12-09): a quiet red text button, last on
/// the screen and set apart from Sign Out, never in a menu (App Store 5.1.1(v)). It asks first with
/// the sentence that names the loss, then the fresh sign-in the account's kind needs. Every step
/// has a way out: the code alert's Cancel and Delete Account always work (they were dead while
/// the row was disabled, release blocker 2026-12-09), and a slow or failed step leaves the screen
/// usable. Scenes: `-PlainPassport delete-*` (`PassportHost.startDebug`).
@MainActor
final class PassportDeleteAccountTests: XCTestCase {
    private static let loss = "Your Passport, username and messages are deleted. Friends keep their copies."

    override func setUp() {
        continueAfterFailure = false
    }

    private func launch(_ scene: String) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", scene]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["passportCard"].firstMatch.waitFor(timeout: 10), "no card while signed in")
        // A swipe that starts while the sheet still comes in is dropped: the list never moved (an iPad, 2026-12-29).
        XCTAssertTrue(waitForPassportPresented(app), "the Passport is not up")
        return app
    }

    /// Scrolls to Delete Account, taps it and answers its confirmation with Delete Account.
    private func confirmDelete(_ app: XCUIApplication) {
        let delete = app.buttons["passportDelete"]
        scrollToEnd(app)
        XCTAssertTrue(delete.isHittable, "Delete Account can't be reached")
        delete.tap()
        XCTAssertTrue(app.staticTexts[Self.loss].firstMatch.waitFor(timeout: 5), "Delete Account did not ask first")
        let confirm = app.buttons.matching(NSPredicate(format: "label == %@ AND identifier != %@", "Delete Account", "passportDelete")).firstMatch
        XCTAssertTrue(confirm.waitFor(timeout: 3), "the confirmation has no Delete Account")
        // A tap while the dialog is still arriving can miss: tap until it has gone.
        for _ in 0..<3 where app.staticTexts[Self.loss].firstMatch.exists {
            if confirm.isHittable { confirm.tap() }
            _ = app.staticTexts[Self.loss].firstMatch.waitForNonExistence(timeout: 2)
        }
        XCTAssertFalse(app.staticTexts[Self.loss].firstMatch.exists, "the confirmation's Delete Account did not answer")
    }

    /// To the list's end, where Delete Account is the last thing (a footer can report itself
    /// hittable while it is still below the screen's edge).
    private func scrollToEnd(_ app: XCUIApplication) {
        for _ in 0..<4 { app.swipeUp() }
        _ = app.buttons["passportDelete"].waitFor(timeout: 2)
    }

    private func codeAlert(_ app: XCUIApplication, timeout: TimeInterval = 8) -> XCUIElement {
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitFor(timeout: timeout), "no code alert")
        return alert
    }

    private func enter(_ code: String, in alert: XCUIElement) {
        let field = alert.textFields.firstMatch
        XCTAssertTrue(field.waitFor(timeout: 3), "the code alert has no field")
        XCTAssertTrue(field.isEnabled, "the code field is disabled")
        field.tap()
        field.typeText(code)
        let button = alert.buttons["Delete Account"]
        XCTAssertTrue(button.isEnabled, "the code alert's Delete Account is disabled")
        button.tap()
    }

    /// Taps the alert's Cancel until the alert has gone (a tap as it arrives can miss), and
    /// says whether it went.
    private func cancel(_ alert: XCUIElement) -> Bool {
        let button = alert.buttons["Cancel"]
        for _ in 0..<3 where alert.exists {
            if button.waitFor(timeout: 2), button.isHittable { button.tap() }
            if alert.waitForNonExistence(timeout: 3) { return true }
        }
        return !alert.exists
    }

    private func assertSignedOut(_ app: XCUIApplication, _ why: String) {
        XCTAssertTrue(app.descendants(matching: .any)["passportContinueWithApple"].firstMatch.waitFor(timeout: 10), why)
    }

    func testDeleteAccountIsLastApartAndAsksFirst() {
        let app = launch("home")
        let delete = app.buttons["passportDelete"]
        let signOut = app.buttons["passportSignOut"]
        scrollToEnd(app)
        XCTAssertTrue(delete.isHittable, "Delete Account can't be reached on the screen")
        XCTAssertEqual(delete.label, "Delete Account")
        XCTAssertGreaterThanOrEqual(delete.frame.height, 44, "Delete Account's target is under 44 pt")
        XCTAssertTrue(signOut.exists)
        XCTAssertGreaterThanOrEqual(delete.frame.minY, signOut.frame.maxY, "Delete Account is not under Sign Out")
        // Apart, and only its words take a tap: beside them, or just under Sign Out, nothing asks.
        // (A footer reports its whole frame to accessibility, so this is measured by taps.)
        // The sheet's own edges: on an iPad a tap at the window's edge is outside it, and closes it.
        let sheet = app.descendants(matching: .any)["passport"].firstMatch.frame.intersection(app.windows.firstMatch.frame)
        let origin = app.coordinate(withNormalizedOffset: .zero)
        for (x, y) in [(sheet.minX + 12, delete.frame.midY), (sheet.maxX - 12, delete.frame.midY), (sheet.midX, signOut.frame.maxY + 12)] {
            origin.withOffset(CGVector(dx: x, dy: y)).tap()
            XCTAssertFalse(app.staticTexts[Self.loss].firstMatch.waitFor(timeout: 1.5), "a tap at \(x), \(y) asked to delete")
            XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Messages on this'")).firstMatch.exists, "a tap at \(x), \(y) asked to sign out")
        }

        delete.tap()
        let message = app.staticTexts[Self.loss].firstMatch
        XCTAssertTrue(message.waitFor(timeout: 5), "Delete Account did not ask first with the sentence that names the loss")
        XCTAssertGreaterThanOrEqual(app.buttons.matching(NSPredicate(format: "label == %@", "Delete Account")).count, 2,
                                    "the confirmation has no Delete Account")

        // Cancel (or a tap outside, where the dialog has no Cancel): the dialog goes, the account stays.
        let cancel = app.buttons["Cancel"].firstMatch
        if cancel.waitFor(timeout: 2) { cancel.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)).tap() }
        XCTAssertTrue(message.waitForNonExistence(timeout: 5), "the confirmation stayed")
        XCTAssertTrue(delete.exists, "the account went without the confirmation")
        XCTAssertTrue(signOut.exists)
    }

    /// An email account: the code alert's field and buttons work, and Cancel leaves the account.
    func testEmailAccountCancelAtTheCode() {
        let app = launch("delete-email")
        confirmDelete(app)
        let alert = codeAlert(app)
        XCTAssertTrue(alert.textFields.firstMatch.isEnabled, "the code field is disabled")
        XCTAssertTrue(alert.buttons["Delete Account"].isEnabled, "the code alert's Delete Account is disabled")
        XCTAssertTrue(alert.buttons["Cancel"].isEnabled, "the code alert's Cancel is disabled")
        XCTAssertTrue(cancel(alert), "Cancel did not close the code alert")
        let delete = app.buttons["passportDelete"]
        XCTAssertTrue(delete.waitFor(timeout: 3))
        XCTAssertTrue(delete.isEnabled, "Delete Account stayed disabled after Cancel")
        XCTAssertTrue(app.descendants(matching: .any)["passportCard"].firstMatch.exists, "the account went on Cancel")
    }

    /// The keys leave the whole alert free and its buttons answer the first tap (an iPad's number pad is a
    /// popover that covered its title and took that tap, 2026-12-29).
    func testTheCodesKeysLeaveTheAlertFree() {
        let app = launch("delete-email")
        confirmDelete(app)
        let alert = codeAlert(app)
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitFor(timeout: 5), "the code's keys are not up")
        XCTAssertTrue(alert.waitForStableFrame())
        XCTAssertTrue(keyboard.waitForStableFrame())
        XCTAssertFalse(keyboard.frame.intersects(alert.frame), "the keys cover the alert: \(keyboard.frame), \(alert.frame)")
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 3), "Cancel did not answer the first tap")
        XCTAssertTrue(app.buttons["passportDelete"].isEnabled, "Delete Account stayed disabled after Cancel")
    }

    /// An iPad's keys and a keyboard have more than digits: only those count.
    func testOnlyTheCodesDigitsCount() {
        let app = launch("delete-email")
        confirmDelete(app)
        enter("123a 4-56", in: codeAlert(app))
        assertSignedOut(app, "the code's digits did not delete the account")
    }

    /// A wrong code is asked again with the reason; the right one deletes.
    func testEmailAccountWrongCodeThenTheRightOne() {
        let app = launch("delete-email")
        confirmDelete(app)
        enter("000000", in: codeAlert(app))
        let again = codeAlert(app)
        XCTAssertTrue(again.staticTexts["That code didn't match. Try again."].waitFor(timeout: 3), "a wrong code was not asked again")
        enter("123456", in: again)
        assertSignedOut(app, "the right code did not delete the account")
    }

    /// App Review's account: no email comes; the fixed code from the review notes deletes it.
    func testReviewAccountDeletesWithItsFixedCode() {
        let app = launch("delete-review")
        confirmDelete(app)
        enter("731942", in: codeAlert(app))
        assertSignedOut(app, "the review account's fixed code did not delete it")
    }

    /// A Sign in with Apple account: Apple's sheet (scripted here), then the deletion.
    func testAppleAccountDeletes() {
        let app = launch("delete-apple")
        confirmDelete(app)
        XCTAssertFalse(app.alerts.firstMatch.waitFor(timeout: 2), "an Apple account was asked for an email code")
        assertSignedOut(app, "the Apple account was not deleted")
    }

    /// A slow network: while the code is on its way the Passport still closes (which stops it),
    /// and when the alert comes its Cancel works.
    func testSlowNetworkNeverLeavesADeadScreen() {
        let app = launch("delete-slow")
        confirmDelete(app)
        // Every call takes 5 s: Cancel at the code once it comes.
        let alert = codeAlert(app, timeout: 25)
        XCTAssertTrue(cancel(alert), "Cancel did not close the code alert")
        XCTAssertTrue(app.buttons["passportDelete"].isEnabled)
        // Again, and close the Passport while the code is on its way.
        confirmDelete(app)
        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitFor(timeout: 3), "no Done while the code is sent")
        // Once the confirmation's dialog has left. A tap where Done is, as a finger would: the
        // Passport must close whatever the accessibility tree says is on top.
        let hittable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isHittable == true"), object: done)
        if XCTWaiter.wait(for: [hittable], timeout: 4) != .completed {
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "tree-while-sending"
            tree.lifetime = .keepAlways
            add(tree)
        }
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: done.frame.midX, dy: done.frame.midY)).tap()
        XCTAssertTrue(app.descendants(matching: .any)["passportCard"].firstMatch.waitForNonExistence(timeout: 5), "Done did not close the Passport")
        XCTAssertFalse(app.alerts.firstMatch.waitFor(timeout: 8), "the code alert came up after the Passport closed")
    }

    /// Offline: a short line under Delete Account, and it works again.
    func testOfflineSaysSoAndStaysUsable() {
        let app = launch("delete-offline")
        confirmDelete(app)
        // The line is under Delete Account, at the foot of the list.
        let line = app.descendants(matching: .any)["passportLeaveLine"].firstMatch
        for _ in 0..<8 where !line.exists {
            app.swipeUp()
            _ = line.waitFor(timeout: 1)
        }
        XCTAssertTrue(line.exists, "no line after the code could not be sent")
        let delete = app.buttons["passportDelete"]
        XCTAssertTrue(delete.isEnabled, "Delete Account stayed disabled after a failure")
        confirmDelete(app)
        enter("123456", in: codeAlert(app))
        assertSignedOut(app, "Delete Account did not work after the failure")
    }
}
