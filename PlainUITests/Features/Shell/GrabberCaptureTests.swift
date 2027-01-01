import XCTest

/// Over the grounds a page gives the bar: white, dark, mid-grey and busy, on the regular bar and
/// the private one; and Start with another tab. Skips itself unless `PLAIN_CAPTURE=1` reaches the
/// runner. Run it through
/// `scripts/matrix.sh --rows 17,se,17-dark,se-dark -only-testing:PlainUITests/GrabberCaptureTests`.
@MainActor
final class GrabberCaptureTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        server = try TestServer()
        try server.start()
    }

    override func tearDown() async throws {
        server?.stop()
    }

    func testCaptureGrabberGrounds() throws {
        for (prefix, extra) in [("grabber", [String]()), ("grabber-private", ["-PlainPrivate"])] {
            let app = XCUIApplication.isolated()
            app.launchArguments += ["-PlainInMemoryStore"] + extra
            app.launch()
            for (name, path, heading) in [
                ("white", "/a", "Page A"), ("dark", "/ground-dark", "Ground"),
                ("grey", "/ground-grey", "Ground"), ("busy", "/ground-busy", "Ground"),
            ] {
                app.submit(server.address(path))
                app.waitForPage(heading)
                pause(1.5)
                attachEveryScreen("\(prefix)-\(name)")
            }
            app.terminate()
        }
    }

    /// The grabber is in Start's pill. More's hold is the tabs menu there.
    func testCaptureStartWithTabs() throws {
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainUITestNoMenuDrag"]
        app.launch()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        app.buttons["more"].firstMatch.press(forDuration: 1.2)
        let newTab = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'New Tab'")).firstMatch
        XCTAssertTrue(newTab.waitFor(timeout: 3), "the tabs menu opens from More's hold")
        attachEveryScreen("grabber-tabs-menu-on-more")
        newTab.tap()
        app.closeSearchSheet()
        pause(1.5)
        attachEveryScreen("grabber-start-with-tabs")
    }
}
