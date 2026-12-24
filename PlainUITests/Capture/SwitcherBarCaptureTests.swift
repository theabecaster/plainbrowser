import XCTest

/// Pictures of the switcher's bar in every state it has, and that no control changes its place from
/// one to the next. For design review: skips itself unless `PLAIN_CAPTURE=1` reaches the runner.
/// `scripts/matrix.sh --record --rows 17,17-dark,duo-outer,duo-inner,ipad-mini -only-testing:PlainUITests/SwitcherBarCaptureTests`.
@MainActor
final class SwitcherBarCaptureTests: XCTestCase {
    private var places: [String: CGRect] = [:]

    func testCaptureTheBarInEveryState() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        let server = try startTestServer()
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainNoLaunchSearch", "-PlainPrivateLock", "noPasscode",
            "-PlainOpen", ["/a", "/b", "/c"].map { "http://" + server.address($0) }.joined(separator: ","),
        ]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        pause(2)

        app.openSwitcher()
        shot(app, "1-usual", shows: ["galleryMenu", "galleryNewTab", "galleryDone"])
        app.buttons["galleryPrivate"].tap()
        shot(app, "2-private-empty", shows: [])
        app.buttons["emptyNewTab"].tap()
        app.submit(server.address("/long"))
        app.waitForPage("Long Read", timeout: 25)
        app.openSwitcher()
        shot(app, "3-private", shows: ["galleryMenu", "galleryNewTab", "galleryDone"])
        app.buttons["galleryRegular"].tap()
        shot(app, "4-other-side", shows: ["galleryMenu", "galleryNewTab"])

        // A second profile with one tab: nothing for More to offer.
        app.buttons["galleryMenu"].tap()
        let newProfile = app.buttons[L("New Profile…")]
        XCTAssertTrue(newProfile.waitFor(timeout: 3))
        newProfile.tap()
        let field = app.alerts.textFields.firstMatch
        XCTAssertTrue(field.waitFor(timeout: 3))
        field.typeText("Work\n")
        XCTAssertTrue(app.buttons["emptyNewTab"].waitFor(timeout: 3))
        app.buttons["emptyNewTab"].tap()
        app.submit(server.address("/a"))
        app.waitForPage("Page A", timeout: 25)
        app.openSwitcher()
        shot(app, "5-no-more", shows: ["galleryNewTab", "galleryDone"])
        app.terminate()
    }

    private func shot(_ app: XCUIApplication, _ name: String, shows: Set<String>) {
        XCTAssertTrue(app.buttons["galleryPrivate"].waitFor(timeout: 5), name)
        // Capture: the pause lets the bar's change end.
        pause(1.2)
        for id in ["galleryMenu", "galleryNewTab", "galleryDone"] {
            XCTAssertEqual(app.buttons[id].exists, shows.contains(id), "\(name): \(id)")
        }
        for id in ["galleryPrivate", "galleryRegular"] + shows {
            let frame = app.buttons[id].frame
            if let place = places[id] { XCTAssertEqual(frame, place, "\(name): \(id) moved") }
            places[id] = frame
        }
        attachEveryScreen("switcher-bar-\(name)")
    }
}
