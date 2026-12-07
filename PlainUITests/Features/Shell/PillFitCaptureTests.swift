import XCTest

/// The resting pill's lead word beside the Messages glyph (store screenshots, 2026-12-07: "…ader —
/// longwalk.example"): Not Secure, Reader, private and private Reader on a host as long as the
/// store's. Skips itself unless `PLAIN_CAPTURE=1` reaches the runner. Run it through
/// `scripts/matrix.sh --rows se,17,duo-outer -only-testing:PlainUITests/PillFitCaptureTests`.
@MainActor
final class PillFitCaptureTests: XCTestCase {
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

    func testCaptureLeadWords() throws {
        // A host about as long as the store's "longwalk.example" (nip.io answers with the loopback
        // named in it), over http: the page is Not Secure until the reader takes the lead.
        let address = "http://lw.127.0.0.1.nip.io:\(server.port)/article"
        for (prefix, extra) in [("pill", [String]()), ("pill-private", ["-PlainPrivate"])] {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainMessagesDesign", "standard"] + extra
            app.launch()
            app.submit(address)
            app.waitForPage("The Quiet Page")
            // The glyph may give the host its room on the narrowest pill; the capture shows which.
            _ = app.buttons["pill.messages"].firstMatch.waitFor(timeout: 10)
            pause(2)
            shot("\(prefix)-not-secure")
            var opened = false
            for _ in 0..<2 where !opened {
                app.buttons["more"].tap()
                let show = app.buttons["menu.reader"]
                if show.waitFor(timeout: 3) {
                    show.tap()
                    opened = true
                } else {
                    app.tapInWindow(CGVector(dx: 0.5, dy: 0.08))
                    pause(1)
                }
            }
            XCTAssertTrue(app.webViews["readerView"].waitFor(timeout: 8), "the reader opened")
            pause(2)
            shot("\(prefix)-reader")
            app.terminate()
        }
    }

    private func shot(_ name: String) { attachEveryScreen(name) }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
