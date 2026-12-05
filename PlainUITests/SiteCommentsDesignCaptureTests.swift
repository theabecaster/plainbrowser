#if DEBUG
import XCTest

/// Captures of the Site Comments design prototype (docs/research/site-comments-design.md): every
/// state of the sheet on fake data (`-PlainDesign comments:<state>`, Debug builds), the page
/// sheet's row, a comment's menu and the Messages card, for design review. Not a test of
/// behavior: it skips itself unless `PLAIN_CAPTURE=1` reaches the runner. Run it through
/// `scripts/matrix.sh -only-testing:PlainUITests/SiteCommentsDesignCaptureTests`.
/// `PLAIN_DESIGN_STATES=a,b` captures only those states.
@MainActor
final class SiteCommentsDesignCaptureTests: XCTestCase {
    private var server: TestServer!

    /// The states, by their `SiteCommentsDesignScenario` name.
    private static let states = [
        "loaded", "expanded", "more-replies", "loading", "empty", "empty-signed-out", "signed-out", "offline", "failed",
        "host-off", "opted-out", "global-off", "read-only", "banned", "replying", "counter", "over-limit", "pending",
        "post-offline", "post-refused", "post-limit", "toast", "shared", "shared-reply", "shared-gone", "report",
    ]

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        server = try TestServer()
        try server.start()
    }

    override func tearDown() async throws {
        server?.stop()
    }

    func testCaptureStates() throws {
        let names = ProcessInfo.processInfo.environment["PLAIN_DESIGN_STATES"] ?? ""
        let picked = names.isEmpty ? nil : names.split(separator: ",").map(String.init)
        for state in Self.states where picked?.contains(state) ?? true {
            let app = launch(design: "comments:\(state)")
            // The report sheet covers the thread it was opened from.
            let shown = state == "report" ? app.descendants(matching: .any)["siteCommentReportSheet"].firstMatch : sheet(in: app)
            XCTAssertTrue(shown.waitForExistence(timeout: 30), "\(state): the sheet opens")
            // The scenario's own setup (a post, a sub-thread, the keyboard) runs after the read.
            pause(2.5)
            shot(state)
            app.terminate()
        }
    }

    /// The page sheet's row, then the sheet as a tap on the row opens it.
    func testCaptureEntry() throws {
        let app = launch(design: "row")
        let more = app.buttons["more"]
        XCTAssertTrue(more.waitForExistence(timeout: 20))
        pause(2)
        more.tap()
        let row = app.buttons["menu.siteComments"]
        XCTAssertTrue(row.waitForExistence(timeout: 10), "the page sheet has the Site Comments row")
        pause(1)
        shot("entry-row")
        row.tap()
        XCTAssertTrue(sheet(in: app).waitForExistence(timeout: 10), "the row opens the thread")
        pause(2)
        shot("entry-opened")
        app.terminate()
    }

    /// A comment's menu from its ellipsis button: someone else's, then one's own.
    func testCaptureMenus() throws {
        let app = launch(design: "comments:loaded")
        XCTAssertTrue(sheet(in: app).waitForExistence(timeout: 30))
        pause(2)
        let buttons = app.buttons.matching(identifier: "siteComment.more")
        buttons.element(boundBy: 0).tap()
        pause(1.2)
        shot("menu")
        app.buttons["Copy Text"].firstMatch.tap()
        pause(0.8)
        buttons.element(boundBy: 1).tap()
        pause(1.2)
        shot("menu-own")
        app.terminate()
    }

    func testCaptureCard() throws {
        let app = launch(design: "card")
        XCTAssertTrue(app.descendants(matching: .any)["siteCommentCardDesign"].firstMatch.waitForExistence(timeout: 30))
        pause(1.5)
        shot("card")
        app.terminate()
    }

    /// What VoiceOver reads (section 8, "Accessibility"), on the loaded thread.
    func testVoiceOverLabels() throws {
        let app = launch(design: "comments:loaded")
        XCTAssertTrue(sheet(in: app).waitForExistence(timeout: 30))
        pause(2)
        let comment = app.descendants(matching: .any).matching(
            NSPredicate(format: "label BEGINSWITH %@", "@ana, 4 hours ago, The crossword page")
        ).firstMatch
        XCTAssertTrue(comment.exists, "a comment reads its handle, age and text")
        XCTAssertTrue(comment.label.hasSuffix("12 likes, 2 replies"), comment.label)
        let like = app.buttons.matching(identifier: "siteComment.like").element(boundBy: 0)
        XCTAssertEqual(like.label, "Like")
        XCTAssertEqual(like.value as? String, "12")
        XCTAssertFalse(like.isSelected)
        let liked = app.buttons.matching(identifier: "siteComment.like").element(boundBy: 1)
        XCTAssertTrue(liked.isSelected, "a liked comment's heart is selected")
        let replies = app.buttons.matching(identifier: "siteComment.replies").element(boundBy: 0)
        XCTAssertEqual(replies.label, "2 Replies")
        XCTAssertEqual(replies.value as? String, "collapsed")
        replies.tap()
        pause(1)
        XCTAssertEqual(replies.value as? String, "expanded")
        let link = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "Link, nytimes.com")
        ).firstMatch
        XCTAssertTrue(app.staticTexts["Public. Not affiliated with this site."].exists)
        // At a large text size the second comment is below the fold.
        if !link.exists { sheet(in: app).swipeUp() }
        XCTAssertTrue(link.waitForExistence(timeout: 5), "a link reads as its host")
        app.terminate()
    }

    // MARK: Pieces

    private func launch(design: String) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainDesign", design, "-PlainDesignHost", "nytimes.com", "-PlainDesignAfterLoad", "-PlainDesignTintHold", "30"]
        app.launch()
        // The page the sheet opens over; the prototype waits for it.
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitForExistence(timeout: 20))
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitForExistence(timeout: 30))
        return app
    }

    private func sheet(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["siteCommentsSheet"].firstMatch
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
#endif
