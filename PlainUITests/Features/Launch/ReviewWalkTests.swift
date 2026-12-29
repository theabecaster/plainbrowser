import XCTest

/// The first steps of the App Review notes, in one go on a clean start: the introduction left with
/// Not Now, the address field it ends in put away, Messages, and the email sign-in. Each part has
/// its own tests; this is the way from one to the next, which a reviewer takes with no help.
@MainActor
final class ReviewWalkTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testFromTheIntroToTheEmailSignIn() {
        let app = XCUIApplication.isolated()
        app.launchArguments += [
            "-PlainInMemoryStore", "-PlainShowIntro", "-PlainAlternateIcons", "on", "-PlainForceDefaultBrowserPrompts", "-PlainIntroMessages",
        ]
        app.launch()
        let skip = app.buttons["introSkip"]
        XCTAssertTrue(skip.waitFor(timeout: 10), "the intro did not show")
        skip.tap()
        XCTAssertTrue(app.buttons["introSetDefault"].waitFor(timeout: 5), "Skip leads to the default page")
        app.buttons["introNotNow"].tap()
        XCTAssertTrue(app.buttons["introMessagesApple"].waitFor(timeout: 5), "then the account page")
        app.buttons["introNotNow"].tap()

        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5), "the intro ends in the address field")
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 5), "with the keyboard up")
        XCTAssertTrue(app.buttons["introNotNow"].waitForNonExistence(timeout: 5), "the intro has left")
        XCTAssertTrue(field.waitForStableFrame(), "the field comes to rest")
        attachEveryScreen("review-field-open")
        // The notes: swipe down on the field, or Cancel where the bar is at the top (an iPad).
        let cancel = app.buttons["search.cancel"]
        if cancel.exists { cancel.tap() } else { field.swipeDown() }
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "the notes' way out closes the field")

        let messages = app.buttons["bar.messages"].firstMatch
        XCTAssertTrue(messages.waitFor(timeout: 5), "Messages is beside the address field")
        XCTAssertTrue(messages.isHittable, "Messages can be tapped")
        attachEveryScreen("review-messages-button")
        messages.tap()
        let email = app.descendants(matching: .any)["passportContinueWithEmail"].firstMatch
        XCTAssertTrue(email.waitFor(timeout: 10), "the sign-in page did not open")
        XCTAssertTrue(email.waitForStableFrame(), "the sign-in page comes to rest")
        attachEveryScreen("review-sign-in")
    }
}
