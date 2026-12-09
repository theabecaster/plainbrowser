import XCTest

/// The password save probe's screen (docs/research/passwords-probe.md), as far as a simulator can
/// show it: the screen comes up, says what build it is, and its test form reports a send. The
/// probe's real questions need a phone and a person (the simulator has no AutoFill bar), so
/// nothing here taps Call Save: an isolated run never writes to a password manager.
@MainActor
final class PasswordProbeTests: XCTestCase {
    func testTheProbeComesUpAndItsFormReportsASend() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPasswordSaveProbe"]
        app.launch()
        let report = app.staticTexts["passwords.probe"]
        XCTAssertTrue(report.waitFor(timeout: 30), "the probe did not come up")
        XCTAssertTrue(report.label.contains("api: available"), report.label)
        XCTAssertTrue(report.label.contains("entitlement (by bundle id):"), report.label)
        for button in ["passwords.probe.save", "passwords.probe.asked", "passwords.probe.notAsked", "passwords.probe.hide"] {
            XCTAssertTrue(app.buttons[button].exists, button)
        }

        app.buttons["passwords.probe.signUp"].tap()
        XCTAssertTrue(waitUntil(timeout: 20) { report.label.contains("page: loaded https://example.com/") }, report.label)
        // The sign-up form is taken by the page's script: no navigation, no network.
        let submit = app.webViews.buttons["Sign Up"]
        XCTAssertTrue(submit.waitFor(timeout: 20), "the form did not show")
        submit.tap()
        XCTAssertTrue(waitUntil(timeout: 20) { report.label.contains("signUp form sent") }, report.label)

        // The browser is still there under the probe, and the probe comes back.
        app.buttons["passwords.probe.hide"].tap()
        XCTAssertTrue(app.buttons["passwords.probe.show"].waitFor(timeout: 10))
        app.buttons["passwords.probe.show"].tap()
        XCTAssertTrue(app.buttons["passwords.probe.save"].waitFor(timeout: 10))
        print("[plain-measure] password probe (simulator): \(report.label.replacingOccurrences(of: "\n", with: "; "))")
    }
}
