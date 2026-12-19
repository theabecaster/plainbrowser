#if DEBUG
import XCTest

/// Captures of the Messages surfaces around the conversation (docs/research/messages-ux-pass-rest.md):
/// report and block on the preview engine (`-PlainDesign safety:<screen>`), the update intro's
/// Messages slide and onboarding's Messages step. It skips itself unless `PLAIN_CAPTURE=1`
/// reaches the runner. Run it through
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
            // The screen's sheet can cover the address bar (a phone): wait for the store instead.
            XCTAssertTrue(app.waitForStoreReady(timeout: 20))
            pause(5)
            shot("safety-\(screen)")
            app.terminate()
        }
    }

    /// The Messages slide under the update intro's flavor, as it comes in after the splash (a
    /// fixture since Packages replaced Messages' intro).
    func testCaptureUpdateIntro() throws {
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainIntroSeen", "YES", "-PlainShowUpdateIntro", "-PlainSplash", "-PlainUpdateIntroFixture", "messages"]
        app.launch()
        XCTAssertTrue(app.staticTexts["updateIntroNewInPlain"].waitFor(timeout: 15), "the update intro shows")
        pause(3)
        shot("update-intro")
        app.terminate()
    }

    /// Onboarding's Messages step.
    func testCaptureOnboardingStep() throws {
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainShowIntro", "-PlainIntroMessages", "-PlainIntroStart", "messages"]
        app.launch()
        XCTAssertTrue(app.buttons["introNotNow"].waitFor(timeout: 15), "the Messages step shows")
        pause(3)
        shot("onboarding-messages")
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
