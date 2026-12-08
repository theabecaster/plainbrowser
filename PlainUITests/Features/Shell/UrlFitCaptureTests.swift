import XCTest

/// The resting pill's host on every phone width (owner, 2026-12-07: "the url gets truncated
/// weird"): a short host, developer.apple.com, a long subdomain, a page that is not secure, the
/// reader, and the same in a private tab. Loads real sites, so it needs the network. Skips itself
/// unless `PLAIN_CAPTURE=1` reaches the runner. Run it through
/// `scripts/matrix.sh --rows se,17,max,duo-outer -only-testing:PlainUITests/UrlFitCaptureTests`.
@MainActor
final class UrlFitCaptureTests: XCTestCase {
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

    func testCaptureHosts() throws {
        // A trusted name in the subdomain of someone else's site, as a phishing address has it
        // (nip.io answers with the loopback named in it), over http: Not Secure, then the reader.
        let local = "http://accounts.apple.com.127.0.0.1.nip.io:\(server.port)/article"
        for (prefix, extra) in [("host", [String]()), ("host-private", ["-PlainPrivate"])] {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainMessagesDesign", "standard"] + extra
            app.launch()
            for (name, address) in [
                ("short", "https://example.com"), ("apple", "https://developer.apple.com/design/"),
                ("wikipedia", "https://en.m.wikipedia.org/wiki/URL"),
            ] {
                app.submit(address)
                _ = app.buttons["bar.messages"].firstMatch.waitFor(timeout: 10)
                pause(7)
                shot("\(prefix)-\(name)")
            }
            app.submit(local)
            app.waitForPage("The Quiet Page")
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

    /// Sites of growing length on the narrowest pill (the SE's): whole, drawn smaller, then
    /// fading at the head. Run with `--rows se,se-dark,17`.
    func testCaptureSiteLengths() throws {
        for (prefix, extra) in [("site", [String]()), ("site-private", ["-PlainPrivate"])] {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainMessagesDesign", "standard"] + extra
            app.launch()
            for (name, address) in [
                ("09-apple", "https://www.apple.com"), ("13-wikipedia", "https://www.wikipedia.org"),
                ("17-stackoverflow", "https://stackoverflow.com/questions"),
                ("20-nationaltrust", "https://www.nationaltrust.org.uk"),
            ] {
                app.submit(address)
                _ = app.buttons["bar.messages"].firstMatch.waitFor(timeout: 10)
                pause(7)
                shot("\(prefix)-\(name)")
            }
            app.terminate()
        }
    }

    private func shot(_ name: String) { attachEveryScreen(name) }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
