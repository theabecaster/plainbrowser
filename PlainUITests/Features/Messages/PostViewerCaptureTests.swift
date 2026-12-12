import XCTest

/// The post viewer on real posts (docs/research/post-viewing.md): a card's tap opens its post
/// over the chat, the platform's player runs after a real tap, "Open as Tab" hands the same page
/// to a tab with no load, and Close (or a swipe down) returns to the card. The frames of each
/// step are kept as a strip. It needs the network and skips itself unless `PLAIN_CAPTURE=1`
/// reaches the runner. Run it through
/// `scripts/matrix.sh --rows 17,se,17-dark,se-dark -only-testing:PlainUITests/PostViewerCaptureTests`.
@MainActor
final class PostViewerCaptureTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
    }

    /// The strip: open, play, Open as Tab with no reload. An Instagram reel, in the post frame.
    func testCapture1ReelOpenPlayOpenAsTab() throws {
        let app = launch("https://www.instagram.com/reel/DDmBy_zRria/")
        let viewer = openCard(in: app, strip: "strip-reel")
        XCTAssertTrue(app.descendants(matching: .any)["postFrame"].firstMatch.waitFor(timeout: 30), "a reel opens in the post frame, inside the viewer")
        XCTAssertFalse(app.buttons["back"].firstMatch.isHittable, "no tab's bar shows: the viewer is not a tab")
        pause(8)
        logReady("instagram-reel", in: app)
        shot("strip-reel-3-open")
        viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        pause(6)
        shot("strip-reel-4-playing")
        promote(in: app, viewer: viewer)
        pause(0.3)
        shot("strip-reel-5-as-tab-landing")
        XCTAssertTrue(app.descendants(matching: .any)["postFrame"].firstMatch.exists, "the tab shows the same post frame")
        pause(3)
        shot("strip-reel-6-as-tab-playing")
        app.terminate()
    }

    /// The strip: open, Close; the same card again within the minute shows at once; a swipe down
    /// closes it too.
    func testCapture2OpenCloseReopenSwipe() throws {
        let app = launch("https://www.instagram.com/p/BJBGjUSDf2T/")
        let conversation = app.descendants(matching: .any)["chat.conversation"].firstMatch
        let viewer = openCard(in: app, strip: "strip-close")
        pause(8)
        shot("strip-close-3-open")
        app.buttons["postViewer.close"].firstMatch.tap()
        pause(0.2)
        shot("strip-close-4-closing")
        XCTAssertTrue(conversation.waitFor(timeout: 10) && conversation.isHittable, "Close returns to the conversation")
        XCTAssertFalse(viewer.exists, "the viewer is gone")
        pause(1)
        shot("strip-close-5-closed")

        // Within the minute: the page was kept, so the post is there as the zoom lands.
        card(in: app).tap()
        XCTAssertTrue(viewer.waitFor(timeout: 10))
        pause(0.8)
        logReady("instagram-post-warm", in: app)
        shot("strip-close-6-reopened-warm")
        XCTAssertFalse(app.descendants(matching: .any)["postFrame.fallback"].firstMatch.exists)

        let header = app.descendants(matching: .any)["postViewer.header"].firstMatch
        // From the header's lower part: on a phone with a Home button the header sits right under
        // the status bar, and a drag that starts at the very top is Notification Center's.
        let start = header.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.85))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 420)), withVelocity: .default, thenHoldForDuration: 0)
        XCTAssertTrue(conversation.waitFor(timeout: 10) && conversation.isHittable, "a swipe down closes the viewer")
        pause(1)
        XCTAssertFalse(viewer.exists)
        shot("strip-close-7-swiped-closed")
        app.terminate()
    }

    /// A page (YouTube's own mobile page): it plays in the viewer, and Open as Tab keeps it.
    func testCapture3YouTubePageOpenAsTab() throws {
        let app = launch("https://www.youtube.com/watch?v=dQw4w9WgXcQ")
        let viewer = openCard(in: app, strip: "strip-youtube")
        pause(10)
        logReady("youtube", in: app)
        shot("strip-youtube-3-open")
        viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).tap()
        pause(6)
        shot("strip-youtube-4-playing")
        promote(in: app, viewer: viewer)
        pause(3)
        shot("strip-youtube-5-as-tab")
        XCTAssertTrue(app.buttons["back"].firstMatch.waitFor(timeout: 10), "the tab's bar is back")
        app.terminate()
    }

    /// The viewer's menu: Share and Copy Link.
    func testCapture4Menu() throws {
        let app = launch("https://www.instagram.com/p/BJBGjUSDf2T/")
        _ = openCard(in: app, strip: nil)
        pause(6)
        app.buttons["postViewer.more"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Copy Link"].firstMatch.waitFor(timeout: 5))
        XCTAssertTrue(app.buttons["Share…"].firstMatch.exists)
        pause(0.6)
        shot("viewer-menu")
        app.buttons["Copy Link"].firstMatch.tap()
        pause(1)
        app.terminate()
    }

    /// Every platform of the audit: what its post looks like in the viewer, signed out. Three
    /// tests of four posts each: a post takes 40 to 65 s on a loaded test Mac (two window sizes
    /// on the Duo's inner screen), so twelve in one test ran past its 10-minute allowance before
    /// the last ones (2026-12-11). Each part fits with room to spare; the allowance stays.
    func testCapture5PlatformsVideo() throws {
        capturePlatforms([
            ("instagram-post", "https://www.instagram.com/p/BJBGjUSDf2T/", 0.5),
            ("instagram-reel", "https://www.instagram.com/reel/DDmBy_zRria/", 0.5),
            ("youtube-video", "https://www.youtube.com/watch?v=dQw4w9WgXcQ", 0.4),
            ("tiktok", "https://www.tiktok.com/@nba/video/7255379108241198378", 0.5),
        ])
    }

    func testCapture5PlatformsSocial() throws {
        capturePlatforms([
            ("youtube-short", "https://www.youtube.com/shorts/tPEE9ZwTmy0", 0.5),
            ("x", "https://x.com/NASA/status/1383221042504638464", 0),
            ("reddit", "https://www.reddit.com/r/space/comments/1bq1s8a/", 0),
            ("facebook", "https://www.facebook.com/NASA/", 0),
        ])
    }

    func testCapture5PlatformsPagesAndMusic() throws {
        capturePlatforms([
            ("threads", "https://www.threads.com/@zuck", 0),
            ("spotify", "https://open.spotify.com/track/4PTG3Z6ehGkBFwjybzWkR8", 0),
            ("apple-music", "https://music.apple.com/us/album/never-gonna-give-you-up/1559885420?i=1559885421", 0),
            ("article", "https://arstechnica.com/", 0),
        ])
    }

    /// Each post's viewer, shot once it is ready, and again after a tap where `tapY` is set.
    private func capturePlatforms(_ posts: [(name: String, address: String, tapY: CGFloat)]) {
        executionTimeAllowance = 600
        for (name, address, tapY) in posts {
            let app = launch(address)
            // A post whose app is installed opens in that app (a universal link, on a device):
            // that is the card's first choice, not a failure.
            if leavesForApp(app) {
                print("POSTVIEWER_READY \(name) app")
                continue
            }
            let viewer = openCard(in: app, strip: nil)
            pause(10)
            logReady(name, in: app)
            shot("platform-\(name)")
            if tapY > 0 {
                viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: tapY)).tap()
                pause(6)
                shot("platform-\(name)-tapped")
            }
            app.terminate()
        }
    }

    // MARK: Pieces

    private func launch(_ address: String) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "conversation:3", "-PlainFixturePost", address,
        ]
        app.launch()
        return app
    }

    /// Taps the card and reports whether iOS handed it to another app.
    private func leavesForApp(_ app: XCUIApplication) -> Bool {
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 30))
        pause(2)
        guard card(in: app).waitFor(timeout: 5) else { return false }
        card(in: app).tap()
        pause(3)
        guard app.state != .runningForeground else {
            // Still in Plain: back to the chat, for `openCard`.
            app.terminate()
            app.launch()
            return false
        }
        app.terminate()
        return true
    }

    /// The card's own button: the list under the conversation also names Ivy Tran.
    private func card(in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Ivy Tran")).firstMatch
    }

    /// Taps the card and waits for the viewer. With `strip`, keeps the frames before the tap and
    /// mid-zoom.
    private func openCard(in app: XCUIApplication, strip: String?) -> XCUIElement {
        let conversation = app.descendants(matching: .any)["chat.conversation"].firstMatch
        XCTAssertTrue(conversation.waitFor(timeout: 30))
        pause(2)
        let card = card(in: app)
        XCTAssertTrue(card.waitFor(timeout: 5), "the card is on screen")
        if let strip { shot("\(strip)-1-card") }
        card.tap()
        if let strip {
            pause(0.15)
            shot("\(strip)-2-zoom")
        }
        let viewer = app.descendants(matching: .any)["postViewer"].firstMatch
        XCTAssertTrue(viewer.waitFor(timeout: 10), "the card opens the viewer over the chat")
        XCTAssertTrue(app.buttons["postViewer.openAsTab"].firstMatch.waitFor(timeout: 5), "the viewer offers Open as Tab")
        return viewer
    }

    /// Open as Tab: the viewer goes, a tab shows the page, and nothing loaded on the way.
    private func promote(in app: XCUIApplication, viewer: XCUIElement) {
        app.buttons["postViewer.openAsTab"].firstMatch.tap()
        let promoted = app.descendants(matching: .any)["postViewer.promoted"].firstMatch
        XCTAssertTrue(promoted.waitFor(timeout: 10), "Open as Tab made a tab")
        XCTAssertEqual(promoted.value as? String, "same", "the page did not load again: the same web view moved")
        XCTAssertFalse(viewer.exists, "the viewer is gone")
    }

    /// The tap-to-ready time the app measured (`postViewer.ready`: the page's load ended, or the
    /// embed shows the post), written to the log as `POSTVIEWER_READY <name> <how> <ms>`.
    private func logReady(_ name: String, in app: XCUIApplication) {
        let ready = app.descendants(matching: .any)["postViewer.ready"].firstMatch
        let value = ready.exists ? (ready.value as? String ?? "none") : "none"
        print("POSTVIEWER_READY \(name) \(value)")
        XCTContext.runActivity(named: "POSTVIEWER_READY \(name) \(value)") { _ in }
    }

    private func shot(_ name: String) {
        // A real phone can capture only the screen in use (BlockedPageCaptureTests).
        #if targetEnvironment(simulator)
        let screens = XCUIScreen.screens
        #else
        let screens = [XCUIScreen.main]
        #endif
        for screen in screens {
            let image = screen.screenshot()
            let size = image.image.size
            let suffix = screens.count > 1 ? "-\(Int(size.width))x\(Int(size.height))" : ""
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
