import XCTest

/// Sign-in on web pages (docs/research/sign-in.md): a login field brings up the keyboard with the
/// AutoFill passwords button (the web-browser entitlement). Pages come from the local TestServer.
/// The passkey fallback (a toast when a build lacks the entitlement) is covered by WebEngine's
/// SignInTests: the simulator app signs with the entitlement; only Plain Dev on a device lacks it.
@MainActor
final class SignInTests: XCTestCase {
    private var server: TestServer!

    private func launch() throws -> XCUIApplication {
        continueAfterFailure = false
        server = try TestServer()
        try server.start()
        addTeardownBlock { [server] in server?.stop() }
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore"]
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitForExistence(timeout: 5))
        return app
    }

    private func go(_ app: XCUIApplication, to path: String) {
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].tap()
            XCTAssertTrue(field.waitForExistence(timeout: 2))
        }
        field.typeText(server.address(path) + "\n")
    }

    private func attachScreenshot(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// The keyboard comes up for a login field with the page's own form bar: nothing of Plain's
    /// replaces or hides it. The suggestion bar's AutoFill button ("Passwords") is the system's
    /// call: on iOS 27.2 it shows for a native username field and in Safari, but not for a web
    /// field in an app without the web-browser entitlement (measured with a bare `WKWebView`,
    /// docs/research/sign-in.md). With the entitlement (2026-12-02) the simulator still shows none,
    /// so this skips there and the device checks cover the button.
    func testLoginFieldBringsUpTheKeyboard() throws {
        let app = try launch()
        go(app, to: "/login")
        // The username field, not the password one: iOS blanks the keyboard in screenshots while a
        // secure field is focused.
        let user = app.webViews.textFields.firstMatch
        XCTAssertTrue(user.waitForExistence(timeout: 10))
        user.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "the keyboard came up")
        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 2), "the page's form bar is there")
        let autoFill = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'password'")).firstMatch
        let shown = autoFill.waitForExistence(timeout: 3)
        attachScreenshot("login-keyboard")
        if !shown {
            // Measured 2026-12-02: the simulator shows no button even signed with the entitlement.
            // The device check in docs/research/sign-in.md ("After the grant") covers it.
            throw XCTSkip("No AutoFill button on the simulator; checked on the device")
        }
    }
}
