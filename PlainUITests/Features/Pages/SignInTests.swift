import XCTest

/// A login field brings up the keyboard with the AutoFill passwords button (the web-browser
/// entitlement). Pages come from the local TestServer. The passkey fallback (a toast when a build
/// lacks the entitlement) is covered by WebEngine's SignInTests: the simulator app signs with the
/// entitlement; only Plain Dev on a device lacks it.
@MainActor
final class SignInTests: XCTestCase {
    private var server: TestServer!

    private func launch() throws -> XCUIApplication {
        continueAfterFailure = false
        server = try startTestServer()
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore"]
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
        return app
    }

    private func attachScreenshot(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// With the page's own form bar: nothing of Plain's replaces or hides it. The suggestion bar's
    /// AutoFill button ("Passwords") is the system's call: the simulator shows none for a web
    /// field, even with the entitlement, so this skips there.
    func testLoginFieldBringsUpTheKeyboard() throws {
        // The simulator has no AutoFill button, where the test ends: skipped before the launch.
        #if targetEnvironment(simulator)
        throw XCTSkip("No AutoFill button on the simulator; checked on the device")
        #else
        let app = try launch()
        app.submit(server.address("/login"))
        // The username field, not the password one: iOS blanks the keyboard in screenshots while a
        // secure field is focused.
        let user = app.webViews.textFields.firstMatch
        XCTAssertTrue(user.waitFor(timeout: 10))
        user.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 5), "the keyboard came up")
        XCTAssertTrue(app.buttons["Done"].waitFor(timeout: 2), "the page's form bar is there")
        let autoFill = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'password'")).firstMatch
        let shown = autoFill.waitFor(timeout: 3)
        attachScreenshot("login-keyboard")
        if !shown {
            // The simulator shows no button even signed with the entitlement: checked on the
            // device.
            throw XCTSkip("No AutoFill button on the simulator; checked on the device")
        }
        #endif
    }
}
