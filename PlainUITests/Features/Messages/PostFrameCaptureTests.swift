import XCTest

/// On real posts, with checks of what the frame does on the way: the platform's embed under Plain's
/// header, the player after a real tap, Open in <platform> and Back to the frame, the fallback,
/// "Tap to reload", and a card's way in and back. It needs the network and skips itself unless
/// `PLAIN_CAPTURE=1` reaches the runner. Run it through
/// `scripts/matrix.sh --rows 17 -only-testing:PlainUITests/PostFrameCaptureTests`.
@MainActor
final class PostFrameCaptureTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
    }

    /// Show Website goes to the full site in the tab, and Back returns to the frame.
    func testCapture1InstagramPostOpenAndBack() throws {
        let app = launch("https://www.instagram.com/p/BJBGjUSDf2T/", author: "National Geographic")
        let frame = app.descendants(matching: .any)["postFrame"].firstMatch
        XCTAssertTrue(frame.waitFor(timeout: 30), "the post opens in the frame")
        pause(8)
        shot("frame-instagram-post")
        XCTAssertFalse(app.descendants(matching: .any)["postFrame.fallback"].firstMatch.exists, "the post shows, not the fallback")

        let open = app.buttons["postFrame.open"].firstMatch
        XCTAssertTrue(open.waitFor(timeout: 5), "the header has Show Website")
        XCTAssertEqual(open.label, L("Show Website"))
        open.tap()
        pause(6)
        XCTAssertFalse(frame.exists, "the full site takes the frame's place")
        shot("frame-instagram-full-site")

        let back = app.buttons["back"].firstMatch
        XCTAssertTrue(back.waitFor(timeout: 10) && back.isEnabled, "the full site has Back")
        back.tap()
        XCTAssertTrue(frame.waitFor(timeout: 10), "Back returns to the frame")
        pause(8)
        shot("frame-instagram-back-to-frame")
        app.terminate()
    }

    /// The platform's player runs after a real tap.
    func testCapture2InstagramReel() throws {
        let app = launch("https://www.instagram.com/reel/DDmBy_zRria/", author: "sunshinenateastro")
        let frame = app.descendants(matching: .any)["postFrame"].firstMatch
        XCTAssertTrue(frame.waitFor(timeout: 30))
        pause(8)
        shot("frame-instagram-reel")
        frame.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.42)).tap()
        pause(6)
        shot("frame-instagram-reel-tapped")
        app.terminate()
    }

    /// The player fills the frame's stage and plays after a real tap.
    func testCapture3TikTok() throws {
        let app = launch("https://www.tiktok.com/@nba/video/7255379108241198378", author: nil)
        let frame = app.descendants(matching: .any)["postFrame"].firstMatch
        XCTAssertTrue(frame.waitFor(timeout: 30))
        pause(8)
        shot("frame-tiktok")
        frame.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        pause(6)
        shot("frame-tiktok-tapped")
        app.terminate()
    }

    /// The post's own embed frame, sized by its message.
    func testCapture4X() throws {
        let app = launch("https://x.com/NASA/status/1383221042504638464", author: "NASA")
        let frame = app.descendants(matching: .any)["postFrame"].firstMatch
        XCTAssertTrue(frame.waitFor(timeout: 30))
        pause(8)
        shot("frame-x")
        app.terminate()
    }

    /// A deleted post: its real page takes Post View's place by itself.
    func testCapture5Fallback() throws {
        let app = launch("https://www.instagram.com/p/CU5Ok8WhUNm/", author: nil)
        let frame = app.descendants(matching: .any)["postFrame"].firstMatch
        XCTAssertTrue(frame.waitFor(timeout: 30))
        let gone = NSPredicate(format: "exists == false")
        expectation(for: gone, evaluatedWith: frame)
        waitForExpectations(timeout: 40)
        pause(2)
        shot("frame-fallback-website")
        app.terminate()
    }

    /// The embed's process ends.
    func testCapture6TapToReload() throws {
        let app = launch("https://www.instagram.com/p/BJBGjUSDf2T/", author: "National Geographic", extra: ["-PlainPostFrameKill"])
        let reload = app.buttons["postFrame.reload"].firstMatch
        XCTAssertTrue(reload.waitFor(timeout: 60), "a killed embed shows Tap to reload")
        pause(1)
        shot("frame-tap-to-reload")
        reload.tap()
        pause(8)
        XCTAssertFalse(reload.exists, "the tap reloads the embed")
        shot("frame-reloaded")
        app.terminate()
    }

    func testCapture7CardToFrameAndBack() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "conversation:3"]
        app.launch()
        let conversation = app.descendants(matching: .any)["chat.conversation"].firstMatch
        XCTAssertTrue(conversation.waitFor(timeout: 30))
        pause(2)
        // The card's own button: the list under the conversation also names Ivy Tran.
        let card = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Ivy Tran")).firstMatch
        XCTAssertTrue(card.waitFor(timeout: 5), "the card is on screen")
        card.tap()
        pause(0.25)
        shot("card-zoom-midway")
        let frame = app.descendants(matching: .any)["postFrame"].firstMatch
        XCTAssertTrue(frame.waitFor(timeout: 10), "an Instagram card opens in the frame")
        pause(6)
        shot("card-frame")
        // The card's post opens in the viewer over the chat: its close button returns to it.
        let close = app.buttons["postViewer.close"].firstMatch
        XCTAssertTrue(close.waitFor(timeout: 10), "the viewer has Close")
        close.tap()
        pause(1.5)
        XCTAssertTrue(conversation.waitFor(timeout: 10) && conversation.isHittable, "Close returns to the conversation")
        shot("card-back")
        app.terminate()
    }

    /// From the stored post, not the full site.
    func testCapture8FrameComesBackAfterRelaunch() throws {
        var app = XCUIApplication.isolated()
        app.launchArguments += [
            IsolatedApplication.testStoreArgument, "-PlainResetStore", "-PlainIntroSeen", "YES",
            "-PlainPostFrame", "https://www.instagram.com/p/BJBGjUSDf2T/", "-PlainPostFrameAuthor", "National Geographic",
        ]
        app.launch()
        let frame = app.descendants(matching: .any)["postFrame"].firstMatch
        XCTAssertTrue(frame.waitFor(timeout: 30))
        pause(6)
        // Home first: the tabs and the frame are saved as Plain leaves the screen.
        leaveApp(app)
        pause(3)
        app.terminate()

        app = XCUIApplication.isolated()
        app.launchArguments += [IsolatedApplication.testStoreArgument, "-PlainIntroSeen", "YES"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["postFrame"].firstMatch.waitFor(timeout: 30), "the frame is the tab's page again")
        pause(8)
        shot("frame-after-relaunch")
        XCTAssertTrue(app.buttons["postFrame.open"].firstMatch.exists)
        app.terminate()
    }

    /// On real posts: each shows in Post View, or falls back to its page by itself. `shown` says
    /// what must stay in Post View. Threads and Facebook answer a post they will not show with the
    /// same signs as a post they show; their document tells it, so those fall back too
    /// (`EmbedDocumentCheck`).
    func testCapture9NewSites() throws {
        executionTimeAllowance = 420
        let posts: [(name: String, address: String, shown: Bool)] = [
            ("reddit", "https://www.reddit.com/r/thespikegame/comments/1h8z1kd/enough_setters/", true),
            ("reddit-gone", "https://www.reddit.com/r/thespikegame/comments/zzzzzzz/x/", false),
            ("threads", "https://www.threads.com/@mosseri/post/C0j585AvsJq", true),
            ("threads-gone", "https://www.threads.com/@mosseri/post/C8QWTWWxKQH", false),
            ("facebook", "https://www.facebook.com/facebook/videos/10153231379946729/", true),
            ("facebook-gone", "https://www.facebook.com/NASA/videos/10155497958441772/", false),
            ("spotify", "https://open.spotify.com/track/4PTG3Z6ehGkBFwjybzWkR8", true),
        ]
        for post in posts {
            let app = launch(post.address, author: nil)
            let frame = app.descendants(matching: .any)["postFrame"].firstMatch
            // A refusal may fall back before Post View is ever found: only a shown post waits
            // for it.
            if post.shown { XCTAssertTrue(frame.waitFor(timeout: 30), "\(post.name): Post View") }
            // Past the measure wait (3 s after the embed's frame loads), the document's read and
            // a slow load.
            pause(post.shown ? 10 : 20)
            shot("new-\(post.name)")
            XCTAssertEqual(frame.exists, post.shown, "\(post.name): \(post.shown ? "stays in Post View" : "falls back to its page")")
            app.terminate()
        }
    }

    /// A landscape video: 16:9 at full width on Plain's ground, no black below it. Run it on the
    /// matrix's dark row too (`scripts/matrix.sh --rows 17-dark -only-testing:` this).
    func testCapture9FacebookDark() throws {
        let app = launch("https://www.facebook.com/facebook/videos/10153231379946729/", author: nil)
        XCTAssertTrue(app.descendants(matching: .any)["postFrame"].firstMatch.waitFor(timeout: 30))
        pause(10)
        shot("new-facebook-dark")
        app.terminate()
    }

    /// It fits the frame's width each time: laid out at a web view not yet placed, it can come out
    /// wider than the frame.
    func testCapture9ThreadsFiveTimes() throws {
        executionTimeAllowance = 300
        for run in 1...5 {
            let app = launch("https://www.threads.com/@mosseri/post/C0j585AvsJq", author: nil)
            XCTAssertTrue(app.descendants(matching: .any)["postFrame"].firstMatch.waitFor(timeout: 30), "run \(run)")
            pause(8)
            shot("threads-run-\(run)")
            app.terminate()
        }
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
