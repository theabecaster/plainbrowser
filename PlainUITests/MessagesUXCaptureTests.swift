#if DEBUG
import XCTest

/// Captures of the Messages surfaces around the conversation (docs/research/messages-ux-pass-rest.md):
/// report and block on the preview engine (`-PlainDesign safety:<screen>`), the update intro's
/// Messages slide, onboarding's Messages step, and Settings with its Music rows and the lobby
/// glyph. It skips itself unless `PLAIN_CAPTURE=1` reaches the runner. Run it through
/// `scripts/matrix.sh -only-testing:PlainUITests/MessagesUXCaptureTests`.
@MainActor
final class MessagesUXCaptureTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        executionTimeAllowance = 900
    }

    /// Every safety screen the preview engine can show.
    func testCaptureSafety() throws {
        for screen in ["report", "reportEmpty", "block", "blocked", "blockedEmpty", "privacy", "banned"] {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainDesign", "safety:\(screen)", "-PlainDesignDelay", "1.5"]
            app.launch()
            XCTAssertTrue(app.textFields["searchField"].waitForExistence(timeout: 20))
            pause(5)
            shot("safety-\(screen)")
            app.terminate()
        }
    }

    /// The update intro's one slide, as it comes in after the splash.
    func testCaptureUpdateIntro() throws {
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainIntroSeen", "YES", "-PlainShowUpdateIntro", "-PlainSplash"]
        app.launch()
        XCTAssertTrue(app.staticTexts["updateIntroNewInPlain"].waitForExistence(timeout: 15), "the update intro shows")
        pause(3)
        shot("update-intro")
        app.terminate()
    }

    /// Onboarding's Messages step.
    func testCaptureOnboardingStep() throws {
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainShowIntro", "-PlainIntroMessages", "-PlainIntroStart", "messages"]
        app.launch()
        XCTAssertTrue(app.buttons["introNotNow"].waitForExistence(timeout: 15), "the Messages step shows")
        pause(3)
        shot("onboarding-messages")
        app.terminate()
    }

    /// Settings: the lobby glyph before Done once the music plays, then the Music rows.
    func testCaptureSettingsMusic() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainSoundtrack", "silent", "-PlainIntroHaptics", "fake"]
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitForExistence(timeout: 20))
        if field.hasKeyboardFocus { app.closeSearchSheet() }
        XCTAssertTrue(app.buttons["more"].waitForExistence(timeout: 5))
        app.buttons["more"].tap()
        let settings = app.buttons["menu.settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        XCTAssertTrue(app.buttons["lobbyMusicGlyph"].waitForExistence(timeout: 10), "the glyph shows after the dwell")
        pause(1)
        shot("settings-glyph")
        let sound = app.descendants(matching: .any)["settings.music.sound"].firstMatch
        for _ in 0..<6 where !sound.isHittable { app.swipeUp() }
        pause(1)
        shot("settings-music")
        app.terminate()
    }

    // MARK: Pieces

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
#endif
