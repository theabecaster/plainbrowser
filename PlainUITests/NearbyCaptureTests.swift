import XCTest

/// Captures of People Nearby's states in the Passport (`-PlainPassport nearby-<scene>`, a scripted
/// radio and server: captures need people around), for design review. Debug builds only; it
/// skips itself unless `PLAIN_CAPTURE=1` reaches the runner. Run it through
/// `scripts/matrix.sh --rows 17,17-dark,duo-inner,duo-inner-dark -only-testing:PlainUITests/NearbyCaptureTests`.
@MainActor
final class NearbyCaptureTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        // People Nearby moved from the Passport's drop-down into Add Friends (2026-12-07):
        // AddFriendsCaptureTests captures its states there.
        try XCTSkipIf(true, "People Nearby is a section of Add Friends now: AddFriendsCaptureTests")
        continueAfterFailure = true
    }

    func testCaptureNearby() throws {
        for scene in ["nearby-ask", "nearby-looking", "nearby-found", "nearby-denied", "nearby-off", "nearby-offline"] {
            capture(scene)
        }
    }

    /// The second build's states (2026-12-07): matched by network, Add sent, an add from nearby,
    /// friends, and nobody after the quiet wait. Its own test: the Duo's inner screen takes
    /// longer than one test's five minutes for all of them.
    func testCaptureNearbyAdds() throws {
        for scene in ["nearby-network", "nearby-sent", "nearby-incoming", "nearby-matched", "nearby-quiet"] {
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
        // The frame first: mid-update the row can have no frame yet, and asking whether it is
        // hittable then fails the test ("Activation point invalid", the Duo's inner sheet).
        func onScreen() -> Bool {
            guard row.exists, !row.frame.isEmpty, !passport.exists || passport.frame.contains(row.frame) else { return false }
            return row.isHittable
        }
        var swipes = 0
        while !onScreen(), swipes < 10 {
            surface.swipeUp()
            swipes += 1
        }
        if swipes > 0 { surface.swipeUp() }
        // The quiet line comes after `nearbyQuietAfter` (20 s) with nobody; the add scenes run a
        // couple of seconds after the people arrive.
        pause(scene == "nearby-quiet" ? 22 : ["nearby-sent", "nearby-incoming", "nearby-matched"].contains(scene) ? 5 : scene == "nearby-found" ? 4 : 2.5)
        shot(name)
        if scene == "nearby-found" {
            // Collapsed: the row alone, the people it found behind it. The row is brought back by
            // short drags, under the header and over the sheet's foot: a whole swipe down went
            // past it to the Passport's top on the Duo's inner sheet, and the tap never came.
            let done = app.buttons["Done"].firstMatch
            let top = { max(passport.exists ? passport.frame.minY : 0, done.exists ? done.frame.maxY : 0) + 8 }
            let bottom = { (passport.exists ? passport.frame : app.windows.firstMatch.frame).maxY - 8 }
            for _ in 0..<16 where !(onScreen() && row.frame.minY >= top() && row.frame.maxY <= bottom()) {
                let start = surface.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                // Out of the list's tree (scrolled well past, at the largest sizes), the row is
                // above the people it opened onto: the list goes down to it.
                let down = !row.exists || row.frame.minY < top()
                start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: down ? 200 : -120)),
                            withVelocity: .slow, thenHoldForDuration: 0.3)
                pause(0.5)
            }
            XCTAssertTrue(onScreen() && row.frame.minY >= top() && row.frame.maxY <= bottom(),
                          "\(name): People Nearby back in view to close it: \(row.exists ? row.frame : .null)")
            row.tap()
            pause(1.5)
            XCTAssertEqual(row.value as? String, "Collapsed", "\(name): a tap on the row closes it")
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
