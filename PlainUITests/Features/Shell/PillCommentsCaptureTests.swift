import XCTest

/// The pill's leading glyphs (owner, 2026-12-07, build 2612070846): Messages only while something
/// is unread, Site Comments on every page with a thread. A page with nothing unread and with
/// unread, the start screen, editing, private and the reader. Skips itself unless `PLAIN_CAPTURE=1`
/// reaches the runner. Run it through
/// `scripts/matrix.sh --rows se,17,duo-outer,duo-inner,se-dark,17-dark,duo-outer-dark,duo-inner-dark -only-testing:PlainUITests/PillCommentsCaptureTests`.
@MainActor
final class PillCommentsCaptureTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        server = try TestServer()
        try server.start()
    }

    override func tearDown() async throws {
        server?.stop()
    }

    /// "empty": nothing unread; "standard": Ana's 2 unread.
    func testCapturePillGlyphs() throws {
        for scenario in ["empty", "standard"] {
            let unread = scenario == "standard"
            let name = unread ? "unread" : "read"

            // A page with a thread (the scripted host stands in for the test server's address).
            var app = launch(scenario, [])
            app.go(to: server.address("/article"), heading: "The Quiet Page")
            let comments = app.buttons["pill.comments"].firstMatch
            let messages = app.buttons["pill.messages"].firstMatch
            if unread {
                // On the narrower pills the unread glyph takes Site Comments' spot.
                XCTAssertTrue(messages.waitFor(timeout: 10), "something unread: the Messages glyph is in the pill")
                pause(2)
            } else {
                XCTAssertTrue(comments.waitFor(timeout: 10), "a page with a thread has Site Comments")
                pause(2)
                XCTAssertFalse(messages.exists && messages.isHittable, "nothing unread: no Messages glyph")
            }
            shot("pill-page-\(name)")

            // Editing: the field takes the pill.
            let pill = app.descendants(matching: .any)["addressPill"].firstMatch
            if pill.waitFor(timeout: 5) { pill.tap() }
            pause(1.2)
            XCTAssertFalse(comments.isHittable, "Site Comments steps aside while typing")
            shot("pill-editing-\(name)")
            app.closeSearchSheet()
            pause(1)

            // The reader: the article's site keeps its thread.
            if openReader(app) {
                pause(2)
                shot("pill-reader-\(name)")
            }

            // A tap opens the thread (once, nothing unread).
            if !unread {
                app.terminate()
                app = launch(scenario, [])
                app.go(to: server.address("/article"), heading: "The Quiet Page")
                if comments.waitFor(timeout: 10) {
                    pause(1)
                    comments.tap()
                    XCTAssertTrue(app.descendants(matching: .any)["siteCommentsSheet"].firstMatch.waitFor(timeout: 8), "the thread opens")
                    pause(2)
                    shot("pill-comments-opened")
                }
            }
            app.terminate()

            // Private: no Site Comments (a private page has no thread).
            app = launch(scenario, ["-PlainPrivate"])
            app.go(to: server.address("/article"), heading: "The Quiet Page")
            pause(2)
            XCTAssertFalse(comments.exists && comments.isHittable, "private tabs have no Site Comments")
            shot("pill-private-\(name)")
            app.terminate()

            // The start screen, the keyboard down: no page, no Site Comments.
            app = launch(scenario, [])
            let field = app.textFields["searchField"]
            if field.waitFor(timeout: 8), field.hasKeyboardFocus { app.closeSearchSheet() }
            pause(1.5)
            XCTAssertFalse(comments.exists && comments.isHittable, "the start screen has no page to comment on")
            shot("pill-start-\(name)")
            app.terminate()
        }
    }

    // MARK: Helpers

    private func launch(_ scenario: String, _ extra: [String]) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", scenario, "-PlainTestComments", "loaded"] + extra
        app.launch()
        return app
    }

    /// The page sheet's Show Reader, as PillFitCaptureTests opens it.
    private func openReader(_ app: XCUIApplication) -> Bool {
        for _ in 0..<2 {
            let more = app.buttons["more"].firstMatch
            guard more.waitFor(timeout: 3) else { return false }
            more.tap()
            let show = app.buttons["menu.reader"]
            if show.waitFor(timeout: 3) {
                show.tap()
                return app.webViews["readerView"].waitFor(timeout: 8)
            }
            app.tapInWindow(CGVector(dx: 0.5, dy: 0.08))
            pause(1)
        }
        return false
    }

    private func shot(_ name: String) { attachEveryScreen(name) }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
