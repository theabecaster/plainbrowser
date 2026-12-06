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
            capture(scene)
        }
    }

    /// The largest text size (AX5, above the matrix's AX3 rows): the found people with Add under
    /// the name, and the row collapsed again.
    func testCaptureNearbyLargestText() throws {
        capture("nearby-found", as: "nearby-found-ax5", textSize: "UICTContentSizeCategoryAccessibilityXXXL")
    }

    /// One scene: opened by the scene itself, then, for the found people, collapsed again by a
    /// tap on the row.
    private func capture(_ scene: String, as name: String? = nil, textSize: String? = nil) {
        let name = name ?? scene
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", scene]
        if let textSize { app.launchArguments += ["-UIPreferredContentSizeCategoryName", textSize] }
        app.launch()
        // The drop-down opens by itself in these scenes and brings its rows on screen.
        let row = app.buttons["passportNearby"].firstMatch
        _ = row.waitForExistence(timeout: 10)
        // At the accessibility sizes, and in the Duo's inner sheet, the scene opens it below the
        // fold: scrolled to by hand, on the Passport itself (a swipe on the app can land beside
        // the sheet on the inner screen).
        let passport = app.descendants(matching: .any)["passport"].firstMatch
        let surface = passport.exists ? passport : app
        // On screen: hittable and inside the sheet (a row under the inner sheet's foot can still
        // read as hittable).
        func onScreen() -> Bool { row.isHittable && (!passport.exists || passport.frame.contains(row.frame)) }
        var swipes = 0
        while !onScreen(), swipes < 10 {
            surface.swipeUp()
            swipes += 1
        }
        if swipes > 0 { surface.swipeUp() }
        pause(scene == "nearby-found" ? 4 : 2.5)
        shot(name)
        if scene == "nearby-found" {
            // Collapsed: the row alone, the people it found behind it.
            for _ in 0..<3 where !onScreen() {
                surface.swipeDown()
                pause(0.5)
            }
            if onScreen() { row.tap() }
            pause(1.5)
            shot("\(name)-collapsed")
        }
        app.terminate()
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
