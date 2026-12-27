import XCTest

/// Post View in a tab (docs/research/post-viewing.md, "Post View"; owner, 2026-12-08): a post's
/// link that stays in Plain shows the platform's embed under Plain's header, with Show Website
/// always on screen. The local test server stands in for the platforms
/// (`-PlainPostViewTestSite`): `/post-links` links to the posts, `/embed/...` are their embeds.
@MainActor
final class PostViewTests: XCTestCase {
    private var server: TestServer!

    private func launch(extra: [String] = [], waitForStore: Bool = false) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil { server = try startTestServer() }
        // The address as WebKit has it (the typed form has no scheme).
        let origin = "http://" + server.address("")
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainPostViewTestSite", origin] + extra
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        if waitForStore {
            XCTAssertTrue(app.waitForStoreReady(), "the store is attached before the first navigation")
        }
        let loads = try XCTUnwrap(app.noted("pageLoaded"), "the test marker notes page loads")
        go(app, to: "/post-links")
        XCTAssertTrue(app.waitForNote("pageLoaded", after: loads), "the links page loaded")
        XCTAssertTrue(app.webViews.staticTexts["Post Links"].waitFor(timeout: 5), "the links page shows")
        return app
    }

    /// Runs `action`, then waits for the app to note `event` once more: the moment itself (a page
    /// loaded, Post View shown, the embed loaded), whatever the load on the Mac.
    private func after(_ app: XCUIApplication, _ event: String, _ what: String, file: StaticString = #filePath,
                       line: UInt = #line, _ action: () -> Void) throws {
        let before = try XCTUnwrap(app.noted(event), "the test marker notes \(event)", file: file, line: line)
        action()
        XCTAssertTrue(app.waitForNote(event, after: before), what, file: file, line: line)
    }

    private func go(_ app: XCUIApplication, to path: String) {
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].tap()
            XCTAssertTrue(field.waitFor(timeout: 2))
        }
        field.typeText(server.address(path) + "\n")
    }

    private func postView(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["postFrame"].firstMatch
    }

    /// Every screen that shows something, named by size (`attachEveryScreen`): on the Duo the
    /// one in use may not be `main`.
    private func shot(_ name: String) {
        attachEveryScreen(name)
    }

    /// A tapped post link: Post View in the tab, with the embed, Show Website and the pill's
    /// "Post View"; a tap on the embed's own link to the post keeps it; Show Website loads the
    /// post's page; Back returns to the page the link was on.
    func testPostLinkShowsPostViewThenWebsite() throws {
        let app = try launch()
        let embedsBefore = try XCTUnwrap(app.noted("postFrameLoaded"), "the test marker notes embed loads")
        try after(app, "postView", "Post View took the page's place") { app.webViews.links["Shared post"].tap() }
        XCTAssertTrue(postView(app).waitFor(timeout: 5), "Post View shows")
        XCTAssertTrue(app.waitForNote("postFrameLoaded", after: embedsBefore), "the embed loaded")
        let embed = app.webViews.links["Embedded post ABC123"]
        XCTAssertTrue(embed.waitFor(timeout: 5), "the embed shows")
        let website = app.buttons["postFrame.open"].firstMatch
        XCTAssertTrue(website.exists)
        XCTAssertEqual(website.label, "Show Website")
        XCTAssertFalse(app.webViews.staticTexts["Post Website ABC123"].exists, "the site's page never loaded")
        let pill = app.buttons["addressPill"]
        let said = pill.value as? String ?? ""
        XCTAssertTrue(said.hasPrefix("Post View"), "the pill names the mode: \(said)")
        shot("post-view")

        // The embed's own link to the same post: Post View stays (no wall).
        try after(app, "postFrameSamePost", "a tap on the post itself was handled in Post View") { embed.tap() }
        XCTAssertTrue(postView(app).exists, "a tap on the post itself keeps Post View")
        XCTAssertFalse(app.webViews.staticTexts["Post Website ABC123"].exists)

        try after(app, "pageLoaded", "Show Website loaded the post's page") { website.tap() }
        XCTAssertTrue(app.webViews.staticTexts["Post Website ABC123"].waitFor(timeout: 5), "Show Website shows the post's page")
        let gone = postView(app)
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: gone)
        waitForExpectations(timeout: 5)
        shot("website")

        // Back: the page the link was tapped on (the website has its own place in history).
        try after(app, "pageLoaded", "Back loaded the links page") { app.buttons["back"].firstMatch.tap() }
        XCTAssertTrue(app.webViews.staticTexts["Post Links"].waitFor(timeout: 5), "Back returns to the links page")
        // The same link again: the website, never Post View for a post the user chose to see as one.
        let postViews = try XCTUnwrap(app.noted("postView"), "the test marker notes Post View")
        try after(app, "pageLoaded", "the link loaded a page") { app.webViews.links["Shared post"].tap() }
        XCTAssertEqual(app.noted("postView"), postViews, "Post View did not come back for this post in this tab")
        XCTAssertTrue(app.webViews.staticTexts["Post Website ABC123"].waitFor(timeout: 5), "Show Website is kept for this post in this tab")
        XCTAssertFalse(postView(app).exists)
    }

    /// History, opened: the list its rows are in. Callers wait for the visit's `pageLoaded` or
    /// `postFrameLoaded` note first, and `ShellHistoryStore` flushes queued visits before reading.
    private func openHistory(_ app: XCUIApplication) -> XCUIElement {
        app.buttons["more"].tap()
        let history = app.buttons["History"]
        XCTAssertTrue(history.waitFor(timeout: 3))
        history.tap()
        let pane = app.otherElements["sidePane"]
        let list: XCUIElement = pane.waitFor(timeout: 2) ? pane : app
        XCTAssertTrue(list.staticTexts["Post Links"].waitFor(timeout: 5), "History lists the visits")
        return list
    }

    private func rows(_ list: XCUIElement, titled title: String) -> Int {
        list.staticTexts.matching(NSPredicate(format: "label == %@", title)).count
    }

    /// Opening a post in Post View is one visit in History, as its page would have been, and
    /// Show Website on it is the same open, not a second visit.
    func testPostViewRecordsOneVisit() throws {
        let app = try launch(waitForStore: true)
        try after(app, "postFrameLoaded", "the embed loaded") { app.webViews.links["Shared post"].tap() }
        XCTAssertTrue(app.webViews.links["Embedded post ABC123"].waitFor(timeout: 5), "the embed shows")
        try after(app, "pageLoaded", "Show Website loaded the post's page") { app.buttons["postFrame.open"].firstMatch.tap() }
        XCTAssertTrue(app.webViews.staticTexts["Post Website ABC123"].waitFor(timeout: 5), "Show Website shows the post's page")
        let list = openHistory(app)
        shot("one-visit-history")
        XCTAssertEqual(rows(list, titled: "Instagram post"), 1, "one visit for one post")
        XCTAssertEqual(rows(list, titled: "Post Website"), 0, "Show Website added no second visit")
    }

    /// A post's address typed in the address bar: Post View too, and one visit. Every load Plain
    /// starts (a typed address, a link from another app or a chat) took the page it replaced
    /// for the post itself until 2026-12-08, so it loaded the website.
    func testTypedPostShowsPostView() throws {
        let app = try launch(waitForStore: true)
        let embeds = try XCTUnwrap(app.noted("postFrameLoaded"), "the test marker notes embed loads")
        try after(app, "postView", "Post View took the page's place") { go(app, to: "/post/www.instagram.com/p/ABC123/") }
        XCTAssertTrue(postView(app).waitFor(timeout: 5), "Post View shows")
        XCTAssertTrue(app.waitForNote("postFrameLoaded", after: embeds), "the embed loaded")
        XCTAssertTrue(app.webViews.links["Embedded post ABC123"].waitFor(timeout: 5), "the embed shows")
        shot("typed")
        let list = openHistory(app)
        XCTAssertEqual(rows(list, titled: "Instagram post"), 1, "one visit for one post typed")
    }

    /// A post's link that arrives from outside Plain (a widget's link here; another app with
    /// Plain as the default browser takes the same path, `open(externalURL:)`): the post's own
    /// page, never Post View (owner, 2026-12-09: "Real page for outside links"; Apple's rule for a
    /// default browser). The same post tapped on a page inside Plain still opens Post View.
    func testALinkFromOutsideLoadsThePostsPage() throws {
        let app = try launch()
        guard let scheme = Bundle(for: PostViewTests.self).object(forInfoDictionaryKey: "PlainLinkScheme") as? String,
              scheme.hasPrefix("plainbrowser") else { return XCTFail("PlainUITests/Info.plist has no PlainLinkScheme") }
        var link = URLComponents(string: "\(scheme)://open")!
        link.queryItems = [URLQueryItem(name: "url", value: "http://" + server.address("/post/www.instagram.com/p/ABC123/"))]
        let loads = try XCTUnwrap(app.noted("pageLoaded"), "the test marker notes page loads")
        XCUIDevice.shared.system.open(link.url!)
        let confirm = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"]
        if confirm.waitFor(timeout: 3) { confirm.tap() }
        XCTAssertTrue(app.waitForNote("pageLoaded", after: loads), "the post's own page loaded")
        XCTAssertTrue(app.webViews.staticTexts["Post Website ABC123"].waitFor(timeout: 5), "the post's own page loads")
        XCTAssertFalse(postView(app).exists, "no Post View for a link from outside")
        shot("outside-link")

        // Inside Plain, the same post on a page: Post View, as before.
        try after(app, "pageLoaded", "the links page loaded") { go(app, to: "/post-links") }
        XCTAssertTrue(app.webViews.staticTexts["Post Links"].waitFor(timeout: 5))
        try after(app, "postView", "a link tapped inside Plain still opens Post View") { app.webViews.links["Shared post"].tap() }
        XCTAssertTrue(postView(app).waitFor(timeout: 5))
    }

    /// A post that falls back to its page is one visit too: the page's.
    func testFallbackRecordsOneVisit() throws {
        let app = try launch(waitForStore: true)
        let loads = try XCTUnwrap(app.noted("pageLoaded"), "the test marker notes page loads")
        try after(app, "postView", "Post View ran before falling back to its page") { app.webViews.links["Removed post"].tap() }
        XCTAssertTrue(app.waitForNote("pageLoaded", after: loads), "the post's page loaded")
        XCTAssertTrue(app.webViews.staticTexts["Post Website GONE99"].waitFor(timeout: 5))
        let list = openHistory(app)
        shot("fallback-history")
        XCTAssertEqual(rows(list, titled: "Post Website"), 1, "the post's page is one visit")
        XCTAssertEqual(rows(list, titled: "Instagram post"), 0, "the stand-in left no visit of its own")
    }

    /// Back on Post View shows the page its link was tapped on, as it was.
    func testBackLeavesPostView() throws {
        let app = try launch()
        try after(app, "postView", "Post View took the page's place") { app.webViews.links["Shared post"].tap() }
        XCTAssertTrue(postView(app).waitFor(timeout: 5))
        let back = app.buttons["back"].firstMatch
        XCTAssertTrue(back.waitFor(timeout: 3) && back.isEnabled, "Back is there over the links page")
        back.tap()
        XCTAssertTrue(app.webViews.staticTexts["Post Links"].waitFor(timeout: 5), "the links page again")
        XCTAssertFalse(postView(app).exists)
    }

    /// A post the platform will not show: its real page takes Post View's place by itself.
    func testUnavailablePostFallsBackToItsPage() throws {
        let app = try launch()
        let loads = try XCTUnwrap(app.noted("pageLoaded"), "the test marker notes page loads")
        try after(app, "postView", "Post View ran before falling back to its page") { app.webViews.links["Removed post"].tap() }
        XCTAssertTrue(app.waitForNote("pageLoaded", after: loads), "the real page loaded")
        XCTAssertTrue(app.webViews.staticTexts["Post Website GONE99"].waitFor(timeout: 5), "the real page took its place")
        XCTAssertFalse(postView(app).exists, "never a broken frame")
        XCTAssertFalse(app.descendants(matching: .any)["postFrame.fallback"].firstMatch.exists)
    }

    /// The embed of the post named `link` on the links page, on screen.
    private func openPost(_ link: String, in app: XCUIApplication) throws {
        try after(app, "postFrameLoaded", "the embed of \(link) loaded") { app.webViews.links[link].tap() }
        XCTAssertTrue(postView(app).waitFor(timeout: 5), "Post View shows")
    }

    /// Scrolls the post up until it moves no more: its end.
    private func scrollToEnd(of line: XCUIElement, in app: XCUIApplication) {
        var last = CGFloat.infinity
        for _ in 0..<12 {
            postView(app).swipeUp(velocity: .fast)
            pause(0.6)
            let now = line.exists ? line.frame.minY : .infinity
            if now.isFinite, abs(now - last) < 1 { return }
            last = now
        }
    }

    /// A long post runs behind the address bar, as a page does, and at the end of its scroll its
    /// last line rests above the bar and answers a tap (owner, 2026-12-27).
    func testLongPostEndsAboveTheBar() throws {
        let app = try launch()
        try openPost("Long post", in: app)
        let line = app.webViews.links["Last line of LONG123"]
        XCTAssertTrue(line.waitFor(timeout: 5), "the post is in")
        scrollToEnd(of: line, in: app)
        let pill = app.buttons["addressPill"]
        XCTAssertTrue(line.isHittable, "the last line is on screen")
        if pill.frame.minY > postView(app).frame.midY {
            XCTAssertLessThanOrEqual(line.frame.maxY, pill.frame.minY, "the last line rests above the bar")
        }
        shot("long-end")
        try after(app, "postFrameSamePost", "the last line answers a tap") { line.tap() }
    }

    /// Where a post ends against the bar, for the device matrix: a long post at its top and end, a
    /// dark one, one shorter than the screen, and a video that fills its frame. Runs on request.
    func testCaptureUnderBar() throws {
        executionTimeAllowance = 300
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = try launch()
        func capture(_ link: String, _ name: String, end: String? = nil) throws {
            try openPost(link, in: app)
            pause(1.5)
            shot("under-bar-\(name)")
            if let end {
                scrollToEnd(of: app.webViews.links[end], in: app)
                pause(1)
                shot("under-bar-\(name)-end")
            }
            app.buttons["back"].firstMatch.tap()
            XCTAssertTrue(app.webViews.links[link].waitFor(timeout: 10))
            pause(0.5)
        }
        try capture("Long post", "long", end: "Last line of LONG123")
        try capture("Dark post", "dark", end: "Last line of 20")
        try capture("Short post", "short")
        try capture("Video post", "video")
    }

    /// The same in the post viewer over a chat, where no bar rests at the bottom: the post ends, and
    /// the player stands, above the home indicator. The card's zoom and the way back run at a tenth
    /// of their speed for the row's recording (`scripts/matrix.sh --record`): a tap returns only once
    /// the motion has ended, so no shot here shows it. Runs on request.
    func testCaptureUnderBarInViewer() throws {
        executionTimeAllowance = 300
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = false
        server = try startTestServer()
        let origin = "http://" + server.address("")
        for (name, path, end) in [
            ("long", "/post/www.instagram.com/p/LONG123/", "Last line of LONG123"),
            ("short", "/post/www.instagram.com/p/SHORT123/", nil),
            ("video", "/post/www.tiktok.com/@plain/video/7255379108241198378", nil),
        ] as [(String, String, String?)] {
            let app = XCUIApplication.isolated()
            app.launchArguments += [
                "-PlainInMemoryStore", "-PlainPostViewTestSite", origin, "-PlainMessagesDesign", "standard",
                "-PlainMessagesOpen", "conversation:3", "-PlainFixturePost", origin + path, "-PlainAnimationSpeed", "0.1",
            ]
            app.launch()
            let card = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Ivy Tran")).firstMatch
            XCTAssertTrue(card.waitFor(timeout: 30), "the card is on screen")
            pause(4)
            app.tapMiddle(of: card)
            XCTAssertTrue(postView(app).waitFor(timeout: 15), "the post shows in the viewer")
            pause(5)
            shot("viewer-\(name)")
            app.buttons["postViewer.close"].firstMatch.tap()
            XCTAssertTrue(waitUntil(timeout: 15) { !self.postView(app).exists && card.isHittable }, "back at the card")
            pause(2)
            shot("viewer-\(name)-back")
            app.tapMiddle(of: card)
            XCTAssertTrue(postView(app).waitFor(timeout: 15), "the post shows again")
            pause(2)
            if let end {
                scrollToEnd(of: app.webViews.links[end], in: app)
                pause(1)
                shot("viewer-\(name)-end")
            }
            app.terminate()
        }
    }

    /// The viewer over a chat, right to left: on the closed Duo the column can be on the other side.
    /// Runs on request.
    func testCaptureViewerRightToLeft() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = false
        server = try startTestServer()
        let origin = "http://" + server.address("")
        let app = XCUIApplication.isolated()
        app.launchArguments += [
            "-PlainInMemoryStore", "-PlainPostViewTestSite", origin, "-PlainMessagesDesign", "standard",
            "-PlainMessagesOpen", "conversation:3", "-PlainFixturePost", origin + "/post/www.instagram.com/p/LONG123/",
            "-AppleTextDirection", "YES", "-NSForceRightToLeftWritingDirection", "YES",
        ]
        app.launch()
        let card = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Ivy Tran")).firstMatch
        XCTAssertTrue(card.waitFor(timeout: 30), "the card is on screen")
        pause(2)
        shot("viewer-rtl-chat")
        app.tapMiddle(of: card)
        XCTAssertTrue(postView(app).waitFor(timeout: 15), "the post shows in the viewer")
        pause(2)
        shot("viewer-rtl")
    }

    /// The viewer while its post loads, then turned on its side and back: the card's picture and the
    /// spinner follow the screen. Runs on request.
    func testCaptureViewerWaiting() throws {
        executionTimeAllowance = 300
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = false
        server = try startTestServer()
        let origin = "http://" + server.address("")
        let orientation = XCUIDevice.shared.orientation
        addTeardownBlock { XCUIDevice.shared.orientation = orientation.isValidInterfaceOrientation ? orientation : .portrait }
        for (name, path) in [
            ("post", "/post/www.instagram.com/p/WAIT123/"), ("video", "/post/www.tiktok.com/@plain/video/7000000000000000000"),
        ] {
            let app = XCUIApplication.isolated()
            app.launchArguments += [
                "-PlainInMemoryStore", "-PlainPostViewTestSite", origin, "-PlainMessagesDesign", "standard",
                "-PlainMessagesOpen", "conversation:3", "-PlainFixturePost", origin + path,
            ]
            app.launch()
            let card = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Ivy Tran")).firstMatch
            XCTAssertTrue(card.waitFor(timeout: 30), "the card is on screen")
            pause(2)
            app.tapMiddle(of: card)
            XCTAssertTrue(app.buttons["postViewer.close"].firstMatch.waitFor(timeout: 15), "the viewer shows")
            pause(1)
            shot("waiting-\(name)")
            XCUIDevice.shared.orientation = .landscapeLeft
            pause(2)
            shot("waiting-\(name)-turned")
            XCUIDevice.shared.orientation = .portrait
            pause(2)
            shot("waiting-\(name)-turned-back")
            app.terminate()
        }
    }

    /// The Page Appearance question is the website's: over a light-only page in Plain's dark colors
    /// it is due, and a post keeps it away until Show Website. Runs on request.
    func testCaptureAppearanceQuestionWaits() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = try launch()
        // The question comes once a session, on any light-only page (the links page is one): Dark is
        // chosen over a page with its own dark design, and the post opened from there.
        go(app, to: "/dark-site")
        XCTAssertTrue(app.webViews.staticTexts["Own Dark Design"].waitFor(timeout: 10), "the dark page shows")
        for step in ["more", "menu.settings", "settings.appearance", "Dark", "Done"] {
            let button = app.buttons[step].firstMatch
            XCTAssertTrue(waitUntil(timeout: 5) { button.exists && button.isEnabled && button.isHittable }, step)
            button.tap()
        }
        XCTAssertTrue(waitUntil(timeout: 5) { app.buttons["addressPill"].isHittable }, "Settings closed")
        go(app, to: "/post/www.instagram.com/p/ABC123/")
        XCTAssertTrue(postView(app).waitFor(timeout: 10), "Post View shows")
        let question = app.buttons["darkPagesSuggestion.turnOn"]
        pause(4)
        shot("question-over-post")
        XCTAssertFalse(question.exists, "nothing is asked over a post")
        app.buttons["postFrame.open"].firstMatch.tap()
        XCTAssertTrue(question.waitFor(timeout: 15), "the website gets the question")
        shot("question-over-website")
    }

    /// The motion, slowed ten times (`-PlainAnimationSpeed 0.1`), as a strip of frames: the
    /// link's page crossfading to Post View, Show Website holding Post View's picture until the
    /// page has drawn and crossfading to it, and Back. Runs on request (`PLAIN_CAPTURE=1`).
    func testCaptureMotionStrip() throws {
        // Four motions at a tenth of their speed.
        executionTimeAllowance = 300
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = try launch(extra: ["-PlainAnimationSpeed", "0.1"])
        func strip(_ name: String, frames: Int) {
            for index in 1...frames {
                shot("\(name)-\(index)")
                pause(0.25)
            }
        }
        app.webViews.links["Shared post"].tap()
        strip("1-open", frames: 8)
        XCTAssertTrue(postView(app).waitFor(timeout: 10))
        pause(2)
        shot("2-post-view")
        // Back over Post View: the page the link was on, crossfaded.
        app.buttons["back"].firstMatch.tap()
        strip("3-back", frames: 8)
        XCTAssertTrue(app.webViews.links["Shared post"].waitFor(timeout: 10))
        app.webViews.links["Shared post"].tap()
        XCTAssertTrue(postView(app).waitFor(timeout: 10))
        pause(2)
        app.buttons["postFrame.open"].firstMatch.tap()
        strip("4-website", frames: 12)
        XCTAssertTrue(app.webViews.staticTexts["Post Website ABC123"].waitFor(timeout: 10))
        app.buttons["back"].firstMatch.tap()
        XCTAssertTrue(app.webViews.links["Removed post"].waitFor(timeout: 10))
        app.webViews.links["Removed post"].tap()
        strip("5-unavailable", frames: 20)
    }

    /// The three ways out of Post View at full speed, for a screen recording of the simulator
    /// (`xcrun simctl io recordVideo`): Back over the links page, Show Website, and a post the
    /// platform will not show falling back to its page. Each step rests 3 s so the recording's
    /// frames around it are easy to find. Runs on request (`PLAIN_CAPTURE=1`).
    func testCaptureCrossfades() throws {
        executionTimeAllowance = 240
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = try launch()
        pause(3)
        app.webViews.links["Shared post"].tap()
        XCTAssertTrue(app.webViews.links["Embedded post ABC123"].waitFor(timeout: 10))
        pause(3)
        app.buttons["back"].firstMatch.tap()
        XCTAssertTrue(app.webViews.links["Shared post"].waitFor(timeout: 10))
        pause(3)
        app.webViews.links["Shared post"].tap()
        XCTAssertTrue(app.webViews.links["Embedded post ABC123"].waitFor(timeout: 10))
        pause(3)
        app.buttons["postFrame.open"].firstMatch.tap()
        XCTAssertTrue(app.webViews.staticTexts["Post Website ABC123"].waitFor(timeout: 10))
        pause(3)
        app.buttons["back"].firstMatch.tap()
        XCTAssertTrue(app.webViews.links["Removed post"].waitFor(timeout: 10))
        pause(3)
        try after(app, "pageLoaded", "the real page loaded") { app.webViews.links["Removed post"].tap() }
        XCTAssertTrue(app.webViews.staticTexts["Post Website GONE99"].waitFor(timeout: 5))
        pause(3)
    }

    /// Post View's screens for the device matrix (`scripts/matrix.sh -only-testing:` this test):
    /// Post View over a page, and the website after Show Website. Runs on request.
    func testCaptureScreens() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = try launch()
        app.webViews.links["Shared post"].tap()
        XCTAssertTrue(app.webViews.links["Embedded post ABC123"].waitFor(timeout: 10))
        pause(1.5)
        shot("post-view")
        app.buttons["postFrame.open"].firstMatch.tap()
        XCTAssertTrue(app.webViews.staticTexts["Post Website ABC123"].waitFor(timeout: 10))
        pause(1.5)
        shot("post-view-website")
    }
}
