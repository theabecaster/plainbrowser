import XCTest

/// The update intro (docs/research/update-intro.md) and the intro's Messages step
/// (messages-placement.md §7), with screenshots of each state for the lead to read.
/// `-PlainShowUpdateIntro` makes it due whatever the keys say; the splash must play, since an
/// update intro comes in only as a splash ends on its own.
@MainActor
final class UpdateIntroTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    private func launchUpdate(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainIntroSeen", "YES", "-PlainShowUpdateIntro", "-PlainSplash"] + extra
        app.launch()
        return app
    }

    /// Every screen (the Duo's open state shows on its inner screen, not the main one).
    private func shot(_ name: String) {
        let screens = XCUIScreen.screens
        for screen in screens {
            let image = screen.screenshot()
            let size = image.image.size
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = screens.count > 1 ? "\(name)-\(Int(size.width))x\(Int(size.height))" : name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    private func pause(_ seconds: Double) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private var tag: String { ProcessInfo.processInfo.environment["PLAIN_CAPTURE_TAG"] ?? "light" }

    private func assertSearchFieldFocused(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitForExistence(timeout: 5), "no search field", file: file, line: line)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "keyboard is not up after the update intro", file: file, line: line)
        XCTAssertTrue(field.hasKeyboardFocus, "search field is not first responder", file: file, line: line)
        XCTAssertFalse(app.staticTexts["updateIntroNewInPlain"].exists, "the update intro is still up", file: file, line: line)
    }

    /// One slide: "New in Plain", no Skip; Not Now ends in the focused search, keyboard up.
    func testMessagesNotNowEndsInTheSearch() {
        let app = launchUpdate()
        XCTAssertTrue(app.staticTexts["updateIntroNewInPlain"].waitForExistence(timeout: 10), "the update intro did not show")
        XCTAssertFalse(app.buttons["introSkip"].exists, "one slide has no Skip")
        XCTAssertTrue(app.buttons["introMessagesApple"].exists)
        XCTAssertFalse(app.buttons["introMessagesPasskey"].exists, "Apple is the only way in")
        pause(1.2)
        shot("update-messages-\(tag)")
        app.buttons["introNotNow"].tap()
        assertSearchFieldFocused(app)
        pause(0.8)
        shot("update-closed-\(tag)")
    }

    /// Continue with Apple starts the sign-in and the step stays. An isolated run talks to the
    /// dev server, so what follows the tap depends on it: the server answers and the system's
    /// Apple sheet comes up over the step (the button busy under it), or it is out of reach and
    /// the step says Messages can't be reached. Either way the step and its Not Now stay.
    func testContinueWithAppleStartsTheSignIn() {
        let app = launchUpdate()
        let apple = app.buttons["introMessagesApple"]
        XCTAssertTrue(apple.waitForExistence(timeout: 10))
        apple.tap()
        let line = app.staticTexts["introMessagesLine"]
        let started = NSPredicate { _, _ in line.exists || (apple.value as? String) == "In progress" }
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: started, object: nil)], timeout: 8), .completed,
                       "the tap neither started the sign-in nor said Messages can't be reached")
        pause(0.6)
        shot("update-messages-line-\(tag)")
        XCTAssertTrue(app.staticTexts["updateIntroNewInPlain"].exists, "the step stays")
        XCTAssertTrue(app.buttons["introNotNow"].exists)
        // The system's alert (the simulator has no Apple Account) is SpringBoard's and outlives
        // the app: closed here, or it sits over the next test's launch.
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let close = springboard.alerts.buttons["Close"].exists ? springboard.alerts.buttons["Close"] : springboard.buttons["Close"]
        if close.waitForExistence(timeout: 5) {
            close.tap()
            XCTAssertTrue(close.waitForNonExistence(timeout: 5), "the system's sign-in alert stayed")
        }
        app.terminate()
    }

    /// Two slides (a fixture): the rings and Skip on the first, Next to the second, no Skip on
    /// the last; its own Not Now ends it.
    func testTwoSlideFixture() {
        let app = launchUpdate(["-PlainUpdateIntroFixture", "two"])
        XCTAssertTrue(app.staticTexts["updateIntroNewInPlain"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["introSkip"].exists, "Skip between slides")
        pause(1.2)
        shot("update-fixture-first-\(tag)")
        app.buttons["introNext"].tap()
        XCTAssertTrue(app.buttons["introMessagesApple"].waitForExistence(timeout: 5))
        pause(1.2)
        XCTAssertFalse(app.buttons["introSkip"].exists, "no Skip on the last slide")
        shot("update-fixture-last-\(tag)")
        app.buttons["introNotNow"].tap()
        assertSearchFieldFocused(app)
    }

    /// One informational slide: Done closes it.
    func testOneSlideFixtureDone() {
        let app = launchUpdate(["-PlainUpdateIntroFixture", "one"])
        let done = app.buttons["updateIntroDone"]
        XCTAssertTrue(done.waitForExistence(timeout: 10))
        pause(1.2)
        shot("update-fixture-one-\(tag)")
        done.tap()
        assertSearchFieldFocused(app)
    }

    /// No splash, no update intro: it only comes in as a splash ends.
    func testNoSplashNoUpdateIntro() {
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainIntroSeen", "YES", "-PlainShowUpdateIntro"]
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitForExistence(timeout: 5))
        pause(2)
        XCTAssertFalse(app.staticTexts["updateIntroNewInPlain"].exists)
    }

    /// Onboarding's Messages step: Not Now goes on (here it is the last step, so the intro ends).
    func testOnboardingMessagesStep() {
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainShowIntro", "-PlainIntroMessages", "-PlainIntroStart", "messages"]
        app.launch()
        XCTAssertTrue(app.buttons["introMessagesApple"].waitForExistence(timeout: 15), "the Messages step did not show")
        XCTAssertTrue(app.buttons["introSkip"].exists, "onboarding keeps Skip")
        pause(1.2)
        shot("onboarding-messages-\(tag)")
        app.buttons["introNotNow"].tap()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitForExistence(timeout: 8))
    }
}
