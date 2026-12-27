import XCTest

/// The address through the top bar's collapse, for a film (`scripts/matrix.sh --record`; owner,
/// 2026-12-26: a long host's text ran out of the shrinking capsule): slow drags held on the way,
/// a turn midway, a flick, the way back, and a page that loads while the bar is small. Loads a
/// real site for its subdomain, so it needs the network. `PLAIN_CAPTURE=1` only:
/// `scripts/matrix.sh --record --rows duo-inner-portrait -only-testing:PlainUITests/TopBandHostCaptureTests`.
@MainActor
final class TopBandHostCaptureTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        server = try TestServer()
        try server.start()
    }

    override func tearDown() async throws { server?.stop() }

    func testCaptureCollapse() throws {
        if ProcessInfo.processInfo.environment["PLAIN_MATRIX_ORIENTATION"] == "landscape" {
            XCUIDevice.shared.orientation = .landscapeLeft
        }
        let long = "http://appstoreconnect.apple.com.127.0.0.1.nip.io:\(server.port)/long"
        for (name, address, extra) in [
            ("site", "https://developer.apple.com/design/human-interface-guidelines/color", [String]()), ("lead", long, []),
            ("private", long, ["-PlainPrivate"]), ("localhost", "http://localhost:\(server.port)/long", []),
        ] {
            let app = XCUIApplication.introSeen()
            app.launchArguments += extra
            app.launch()
            app.submit(address)
            pause(name == "site" ? 8 : 4)
            attachEveryScreen("\(name)-1-rest")
            let page = app.webViews.firstMatch
            func drag(_ points: CGFloat, hold: TimeInterval = 0.8) {
                let start = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
                start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: points)), withVelocity: .slow, thenHoldForDuration: hold)
            }
            // Held at a few places on the way: the bar follows the finger's 56 points.
            for points in [CGFloat(-24), -36, -48] {
                drag(points, hold: 1.2)
                pause(1)
                drag(120)
                pause(1)
            }
            drag(-160)
            pause(1)
            attachEveryScreen("\(name)-2-small")
            if name != "site" {
                page.swipeUp(velocity: .fast)
                pause(1.5)
                page.swipeDown(velocity: .fast)
                pause(1.5)
            }
            attachEveryScreen("\(name)-3-back")
            app.terminate()
        }
    }

    private func pause(_ seconds: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
}
