import XCTest

/// App Store guidelines 1.2 and 5.1.1(i) in the app (docs/app-store-readiness.md): the sign-in
/// form says continuing agrees to the terms, with the terms and the privacy policy one tap away,
/// and Settings > About links the privacy policy, the terms and the support page. Each test
/// attaches its screen for review.
@MainActor
final class StoreReadinessUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// The Passport's sign-in, signed out: the terms line under Continue with Apple and Email.
    func testSignInAgreesToTheTerms() {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", "offer"]
        app.launch()
        let terms = app.descendants(matching: .any)["passportTerms"].firstMatch
        XCTAssertTrue(terms.waitFor(timeout: 10), "no terms line under the sign-in buttons")
        XCTAssertTrue(app.descendants(matching: .any)["passportContinueWithApple"].firstMatch.exists)
        XCTAssertTrue(terms.label.contains("By continuing, you agree to the Terms of Use and Privacy Policy."), terms.label)
        XCTAssertTrue(app.links["Terms of Use"].exists, "the terms are not a link")
        XCTAssertTrue(app.links["Privacy Policy"].exists, "the privacy policy is not a link")
        shot("store-signin-terms")
    }

    /// Settings > About: Privacy Policy, Terms of Use and Support rows.
    func testAboutLinksThePolicyTermsAndSupport() {
        let app = XCUIApplication.introSeen()
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 8))
        if field.hasKeyboardFocus { app.closeSearchSheet() }
        XCTAssertTrue(app.buttons["more"].waitFor(timeout: 3))
        app.buttons["more"].tap()
        let settings = app.buttons["menu.settings"]
        XCTAssertTrue(settings.waitFor(timeout: 3))
        settings.tap()
        let about = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'About'")).firstMatch
        // The list, not a row in it: rows below the first screen (Import, since AutoFill came
        // above it) are made only once scrolled to.
        XCTAssertTrue(app.collectionViews.firstMatch.waitFor(timeout: 3), "Settings opened")
        for _ in 0..<8 where !(about.exists && about.isHittable) { app.collectionViews.firstMatch.swipeUp() }
        about.tap()
        for id in ["aboutPrivacy", "aboutTerms", "aboutSupport"] {
            XCTAssertTrue(app.descendants(matching: .any)[id].firstMatch.waitFor(timeout: 3), "no \(id) in About")
        }
        shot("store-about-links")
    }
}
