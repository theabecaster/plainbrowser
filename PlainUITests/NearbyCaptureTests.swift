import XCTest

/// Captures of People Nearby's states in the Passport (`-PlainPassport nearby-<scene>`, a scripted
/// radio and server: the simulator has no Bluetooth), for design review. Debug builds only; it
/// skips itself unless `PLAIN_CAPTURE=1` reaches the runner. Run it through
/// `scripts/matrix.sh --rows 17,17-dark,duo-inner,duo-inner-dark -only-testing:PlainUITests/NearbyCaptureTests`.
@MainActor
final class NearbyCaptureTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
    }

    func testCaptureNearby() throws {
        for scene in ["nearby-ask", "nearby-looking", "nearby-found", "nearby-denied", "nearby-off", "nearby-offline"] {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainPassport", scene]
            app.launch()
            let row = app.buttons["passportNearby"].firstMatch
            if row.waitForExistence(timeout: 10) {
                // The drop-down sits under the card: brought up so its rows show.
                var tries = 0
                while tries < 3, !(app.descendants(matching: .any)["passportNearbyLooking"].firstMatch.isHittable
                    || app.descendants(matching: .any)["passportNearbyLine"].firstMatch.isHittable
                    || app.buttons["passportNearbyContinue"].firstMatch.isHittable) {
                    app.swipeUp(velocity: .slow)
                    tries += 1
                }
            }
            pause(scene == "nearby-found" ? 4 : 2)
            shot(scene)
            app.terminate()
        }
    }

    private func shot(_ name: String) {
        for screen in XCUIScreen.screens {
            let image = screen.screenshot()
            let size = image.image.size
            let suffix = XCUIScreen.screens.count > 1 ? "-\(Int(size.width))x\(Int(size.height))" : ""
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = "\(name)\(suffix)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
