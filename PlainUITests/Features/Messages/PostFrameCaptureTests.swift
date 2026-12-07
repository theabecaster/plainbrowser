import XCTest

/// Captures of the post frame on real posts (the link sets of docs/research/messages-proofs.md),
/// with checks of what the frame does on the way: the platform's embed under Plain's header, the
/// player after a real tap, Open in <platform> and Back to the frame, the fallback, "Tap to
/// reload", and a card's way in and back. It needs the network and skips itself unless
/// `PLAIN_CAPTURE=1` reaches the runner. Run it through
/// `scripts/matrix.sh --rows 17 -only-testing:PlainUITests/PostFrameCaptureTests`.
@MainActor
final class PostFrameCaptureTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
    }

    /// An Instagram post: the embed shows, Open in Instagram goes to the full site in the tab
    /// (no app on a simulator), and Back returns to the frame.
    func testCapture1InstagramPostOpenAndBack() throws {
        let app = launch("https://www.instagram.com/p/BJBGjUSDf2T/", author: "National Geographic")
        let frame = app.descendants(matching: .any)["postFrame"].firstMatch
        XCTAssertTrue(frame.waitForExistence(timeout: 30), "the post opens in the frame")
        pause(8)
        shot("frame-instagram-post")
        XCTAssertFalse(app.descendants(matching: .any)["postFrame.fallback"].firstMatch.exists, "the post shows, not the fallback")

        let open = app.buttons["postFrame.open"].firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 5), "the header has Open in Instagram")
        XCTAssertEqual(open.label, "Open in Instagram")
        open.tap()
        pause(6)
        XCTAssertFalse(frame.exists, "the full site takes the frame's place")
        shot("frame-instagram-full-site")

        let back = app.buttons["back"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 10) && back.isEnabled, "the full site has Back")
        back.tap()
        XCTAssertTrue(frame.waitForExistence(timeout: 10), "Back returns to the frame")
        pause(8)
        shot("frame-instagram-back-to-frame")
        app.terminate()
    }

    /// A reel: the embed shows, and the platform's player runs after a real tap.
    func testCapture2InstagramReel() throws {
        let app = launch("https://www.instagram.com/reel/DDmBy_zRria/", author: "sunshinenateastro")
        let frame = app.descendants(matching: .any)["postFrame"].firstMatch
        XCTAssertTrue(frame.waitForExistence(timeout: 30))
        pause(8)
        shot("frame-instagram-reel")
        frame.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.42)).tap()
        pause(6)
        shot("frame-instagram-reel-tapped")
        app.terminate()
    }

    /// TikTok: the player fills the frame's stage and plays after a real tap.
    func testCapture3TikTok() throws {
        let app = launch("https://www.tiktok.com/@nba/video/7255379108241198378", author: nil)
        let frame = app.descendants(matching: .any)["postFrame"].firstMatch
        XCTAssertTrue(frame.waitForExistence(timeout: 30))
        pause(8)
        shot("frame-tiktok")
        frame.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        pause(6)
        shot("frame-tiktok-tapped")
        app.terminate()
    }

    /// X: the post's own embed frame, sized by its message.
    func testCapture4X() throws {
        let app = launch("https://x.com/NASA/status/1383221042504638464", author: "NASA")
        let frame = app.descendants(matching: .any)["postFrame"].firstMatch
        XCTAssertTrue(frame.waitForExistence(timeout: 30))
        pause(8)
        shot("frame-x")
        app.terminate()
    }

    /// A post Instagram will not show (deleted): Plain's fallback, with the way to the full site.
    func testCapture5Fallback() throws {
        let app = launch("https://www.instagram.com/p/CU5Ok8WhUNm/", author: nil)
        let fallback = app.descendants(matching: .any)["postFrame.fallback"].firstMatch
        XCTAssertTrue(fallback.waitForExistence(timeout: 40), "a removed post shows the fallback")
        pause(1)
        shot("frame-fallback")
        XCTAssertTrue(app.buttons["postFrame.fallback.open"].firstMatch.exists)
        XCTAssertFalse(app.buttons["postFrame.open"].firstMatch.exists, "one way out on screen, not two")
        app.terminate()
    }

    /// The embed's process ends: "Tap to reload", and a tap brings the post back.
    func testCapture6TapToReload() throws {
        let app = launch("https://www.instagram.com/p/BJBGjUSDf2T/", author: "National Geographic", extra: ["-PlainPostFrameKill"])
        let reload = app.buttons["postFrame.reload"].firstMatch
        XCTAssertTrue(reload.waitForExistence(timeout: 60), "a killed embed shows Tap to reload")
        pause(1)
        shot("frame-tap-to-reload")
        reload.tap()
        pause(8)
        XCTAssertFalse(reload.exists, "the tap reloads the embed")
        shot("frame-reloaded")
        app.terminate()
    }

    /// A card in a conversation zooms into its frame, and Back returns to the conversation.
    func testCapture7CardToFrameAndBack() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "conversation:3"]
        app.launch()
        let conversation = app.descendants(matching: .any)["chat.conversation"].firstMatch
        XCTAssertTrue(conversation.waitForExistence(timeout: 30))
        pause(2)
        // The card's own button: the list under the conversation also names Ivy Tran.
        let card = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Ivy Tran")).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 5), "the card is on screen")
        card.tap()
        pause(0.25)
        shot("card-zoom-midway")
        let frame = app.descendants(matching: .any)["postFrame"].firstMatch
        XCTAssertTrue(frame.waitForExistence(timeout: 10), "an Instagram card opens in the frame")
        pause(6)
        shot("card-frame")
        let back = app.buttons["back"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 10), "the post's tab has Back")
        let beside = app.descendants(matching: .any)["sidePane"].firstMatch.exists
        back.tap()
        pause(1.5)
        if !beside {
            XCTAssertTrue(conversation.waitForExistence(timeout: 10) && conversation.isHittable, "Back returns to the conversation")
        }
        shot("card-back")
        app.terminate()
    }

    /// A relaunch brings the tab back in its frame, from the stored post: not the full site.
    func testCapture8FrameComesBackAfterRelaunch() throws {
        var app = XCUIApplication.isolated()
        app.launchArguments += [
            IsolatedApplication.testStoreArgument, "-PlainResetStore", "-PlainIntroSeen", "YES",
            "-PlainPostFrame", "https://www.instagram.com/p/BJBGjUSDf2T/", "-PlainPostFrameAuthor", "National Geographic",
        ]
        app.launch()
        let frame = app.descendants(matching: .any)["postFrame"].firstMatch
        XCTAssertTrue(frame.waitForExistence(timeout: 30))
        pause(6)
        // Home first: the tabs and the frame are saved as Plain leaves the screen.
        XCUIDevice.shared.press(.home)
        pause(3)
        app.terminate()

        app = XCUIApplication.isolated()
        app.launchArguments += [IsolatedApplication.testStoreArgument, "-PlainIntroSeen", "YES"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["postFrame"].firstMatch.waitForExistence(timeout: 30), "the frame is the tab's page again")
        pause(8)
        shot("frame-after-relaunch")
        XCTAssertTrue(app.buttons["postFrame.open"].firstMatch.exists)
        app.terminate()
    }

    // MARK: Pieces

    private func launch(_ address: String, author: String?, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPostFrame", address]
        if let author { app.launchArguments += ["-PlainPostFrameAuthor", author] }
        app.launchArguments += extra
        app.launch()
        return app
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
