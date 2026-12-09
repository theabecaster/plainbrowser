import XCTest

/// The guard on a test build that sits on real data (`TestBuildGuard`,
/// docs/research/passwords-probe.md): opened without the probe's two arguments it shows one
/// screen and none of the app. On a simulator the guard is switched on by its environment
/// override; on a phone it is the Debug build's production bundle id.
@MainActor
final class TestBuildGuardTests: XCTestCase {
    func testOpenedWithoutTheProbeItShowsOnlyTheStoppedScreen() throws {
        let app = XCUIApplication.introSeen()
        app.launchEnvironment["PLAIN_TEST_BUILD_GUARD"] = "1"
        app.launch()
        XCTAssertTrue(app.staticTexts["testBuild.stopped"].waitFor(timeout: 30), "the stopped screen did not show")
        XCTAssertEqual(app.staticTexts["testBuild.stopped"].label, "Open it from the Mac.")
        XCTAssertTrue(app.staticTexts["Test build"].exists)
        // None of the browser, and no probe.
        XCTAssertFalse(app.staticTexts["passwords.probe"].exists)
        XCTAssertEqual(app.textFields.count, 0)
        XCTAssertEqual(app.searchFields.count, 0)
        XCTAssertEqual(app.buttons.count, 0)
        XCTAssertEqual(app.webViews.count, 0)
    }

    func testWithBothArgumentsTheProbeRuns() throws {
        let app = XCUIApplication.introSeen()
        app.launchEnvironment["PLAIN_TEST_BUILD_GUARD"] = "1"
        app.launchArguments += ["-PlainPasswordSaveProbe"]
        app.launch()
        XCTAssertTrue(app.staticTexts["passwords.probe"].waitFor(timeout: 30), "the probe did not come up")
        XCTAssertFalse(app.staticTexts["testBuild.stopped"].exists)
    }
}
