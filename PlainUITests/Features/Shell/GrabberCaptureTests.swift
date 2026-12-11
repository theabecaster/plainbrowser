import XCTest

/// The phone bar's grabber over the grounds it must read on (lead, 2026-12-11): a white page, a
/// dark one, a mid-grey one (its own tone) and a busy, photo-like one, on the regular bar and the
/// private one. The matrix rows give light and dark appearance. Skips itself unless
/// `PLAIN_CAPTURE=1` reaches the runner. Run it through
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
}
