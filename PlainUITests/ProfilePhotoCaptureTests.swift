import XCTest

/// Captures of profile photos (docs/decisions.md, "Messages: profile photos"): the profile
/// screen, its photo menu and the system picker, the crop circle, and friends' photos on every
/// avatar (the Passport, requests, the Messages list, a conversation and its info), on made-up
/// photos (`-PlainFixturePhotos`). Debug builds only; it skips itself unless `PLAIN_CAPTURE=1`
/// reaches the runner. Run it through
/// `scripts/matrix.sh --rows 17,17-dark,se,duo-inner -only-testing:PlainUITests/ProfilePhotoCaptureTests`.
@MainActor
final class ProfilePhotoCaptureTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
    }

    func testCapture1ProfileAndPicker() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", "profile", "-PlainFixturePhotos"]
        app.launch()
        pause(4)
        shot("photo-profile")
        let menu = app.buttons["profilePhotoMenu"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 8), "the profile offers a photo")
        menu.tap()
        pause(1)
        shot("photo-menu")
        let choose = app.buttons["profileChoosePhoto"].firstMatch
        if choose.waitForExistence(timeout: 4) {
            choose.tap()
            // The system's picker, out of process.
            pause(5)
            shot("photo-picker")
        }
        app.terminate()
    }

    func testCapture2Crop() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", "profile-crop", "-PlainFixturePhotos"]
        app.launch()
        let crop = app.buttons["photoCropChoose"].firstMatch
        XCTAssertTrue(crop.waitForExistence(timeout: 12), "the crop circle shows")
        pause(1.5)
        shot("photo-crop")
        app.windows.firstMatch.pinch(withScale: 2, velocity: 2)
        pause(1)
        let center = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: 60, dy: 40)))
        pause(1)
        shot("photo-crop-moved")
        crop.tap()
        pause(2.5)
        shot("photo-cropped")
        app.terminate()
    }

    func testCapture3Passport() throws {
        for scene in ["home", "requests"] {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainPassport", scene, "-PlainFixturePhotos"]
            app.launch()
            pause(4)
            shot("photo-passport-\(scene)")
            app.terminate()
        }
    }

    func testCapture4Messages() throws {
        for open in ["list", "conversation:0", "conversation:1", "info:1"] {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainMessagesOpen", open, "-PlainFixturePhotos"]
            app.launch()
            let cancel = app.buttons["search.cancel"].firstMatch
            if cancel.waitForExistence(timeout: 3), cancel.isHittable { cancel.tap() }
            pause(4)
            shot("photo-messages-\(open.replacingOccurrences(of: ":", with: "-"))")
            app.terminate()
        }
    }

    /// Frame strips of the two transitions: the crop circle opening over the profile, and Choose
    /// landing the new photo on the profile's avatar (`photo-frames-*`, about one every 0.1 s).
    func testCapture5Frames() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", "profile-crop", "-PlainFixturePhotos"]
        app.launch()
        for i in 0..<14 { shot(String(format: "photo-frames-open-%02d", i)) }
        let choose = app.buttons["photoCropChoose"].firstMatch
        XCTAssertTrue(choose.waitForExistence(timeout: 12))
        pause(1)
        choose.tap()
        for i in 0..<12 { shot(String(format: "photo-frames-choose-%02d", i)) }
        app.terminate()
    }

    private func shot(_ name: String) { attachEveryScreen(name) }
}
