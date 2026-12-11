#if DEBUG
import XCTest

/// Captures of Site Comments (docs/research/site-comments-design.md): every state of the sheet
/// on a scripted client (`-PlainTestComments <state>`, Debug builds), the page sheet's row and a
/// comment's menu, for design review, plus what VoiceOver reads. It skips itself unless
/// `PLAIN_CAPTURE=1` reaches the runner. Run it through
/// `scripts/matrix.sh -only-testing:PlainUITests/SiteCommentsCaptureTests`.
/// `PLAIN_DESIGN_STATES=a,b` captures only those states.
@MainActor
final class SiteCommentsCaptureTests: XCTestCase {
    private var server: TestServer!

    /// The states, by their `SiteCommentsFixture` name.
    private static let states = [
        "loaded", "expanded", "more-replies", "loading", "empty", "empty-signed-out", "signed-out", "offline", "failed",
        "host-off", "opted-out", "global-off", "read-only", "banned", "replying", "counter", "over-limit", "pending",
        "post-offline", "post-refused", "post-limit", "toast", "shared", "shared-reply", "shared-gone", "report",
    ]

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        // 26 launches in one test.
        executionTimeAllowance = 900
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
            let app = launch(state: state)
            // The report sheet covers the thread it was opened from.
            let shown = state == "report" ? app.descendants(matching: .any)["siteCommentReportSheet"].firstMatch : sheet(in: app)
            XCTAssertTrue(shown.waitFor(timeout: 30), "\(state): the sheet opens")
            // The scenario's own setup (a post, a sub-thread, the keyboard) runs after the read.
            pause(2.5)
            shot(state)
            app.terminate()
        }
    }

    /// The page sheet's row, then the sheet as a tap on the row opens it.
    func testCaptureEntry() throws {
        let app = launch(state: "loaded", opens: false)
        let more = app.buttons["more"]
        XCTAssertTrue(more.waitFor(timeout: 20))
        pause(2)
        more.tap()
        let row = app.buttons["menu.siteComments"]
        XCTAssertTrue(row.waitFor(timeout: 10), "the page sheet has the Site Comments row")
        pause(1)
        shot("entry-row")
        row.tap()
        XCTAssertTrue(sheet(in: app).waitFor(timeout: 10), "the row opens the thread")
        pause(2)
        shot("entry-opened")
        app.terminate()
    }

    /// A comment's menu from its ellipsis button: someone else's, then one's own.
    func testCaptureMenus() throws {
        let app = launch(state: "loaded")
        XCTAssertTrue(sheet(in: app).waitFor(timeout: 30))
        pause(2)
        let buttons = app.buttons.matching(identifier: "siteComment.more")
        buttons.element(boundBy: 0).tap()
        pause(1.2)
        shot("menu")
        app.buttons[L("Copy Text")].firstMatch.tap()
        pause(0.8)
        buttons.element(boundBy: 1).tap()
        pause(1.2)
        shot("menu-own")
        app.terminate()
    }

    /// What VoiceOver reads (section 8, "Accessibility"), on the loaded thread.
    func testVoiceOverLabels() throws {
        let app = launch(state: "loaded")
        XCTAssertTrue(sheet(in: app).waitFor(timeout: 30))
        pause(2)
        // The username is its own element (a button where it opens the person), then the comment.
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", LF("@%@, commenter", "ana"))).firstMatch.exists)
        let comment = app.descendants(matching: .any).matching(
            NSPredicate(format: "label BEGINSWITH %@", spokenAge(hours: 4) + ", The crossword page")
        ).firstMatch
        XCTAssertTrue(comment.exists, "a comment reads its age and text")
        XCTAssertTrue(comment.label.hasSuffix(LF("%lld likes", 12) + ", " + LF("%lld replies", 2)), comment.label)
        let like = app.buttons.matching(identifier: "siteComment.like").element(boundBy: 0)
        XCTAssertEqual(like.label, L("Like"))
        XCTAssertEqual(like.value as? String, "12")
        XCTAssertFalse(like.isSelected)
        let liked = app.buttons.matching(identifier: "siteComment.like").element(boundBy: 1)
        XCTAssertTrue(liked.isSelected, "a liked comment's heart is selected")
        let replies = app.buttons.matching(identifier: "siteComment.replies").element(boundBy: 0)
        XCTAssertEqual(replies.label, LF("%lld Replies", 2))
        XCTAssertEqual(replies.value as? String, L("collapsed"))
        replies.tap()
        pause(1)
        XCTAssertEqual(replies.value as? String, L("expanded"))
        let link = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", LF("Link, %@", "nytimes.com"))
        ).firstMatch
        XCTAssertTrue(app.staticTexts[LF("Public comments from people who use Plain. Not run by %@.", "nytimes.com")].exists)
        // At a large text size the second comment is below the fold.
        if !link.exists { sheet(in: app).swipeUp() }
        XCTAssertTrue(link.waitFor(timeout: 5), "a link reads as its host")
        app.terminate()
    }

    // MARK: Pieces

    /// - Parameter opens: the state opens by itself once the page has loaded; else the page
    ///   sheet's row opens it.
    private func launch(state: String, opens: Bool = true) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainTestComments", state, "-PlainTestCommentsHost", "nytimes.com", "-PlainTestCommentsTintHold", "30"]
        if opens { app.launchArguments.append("-PlainTestCommentsOpen") }
        app.launch()
        // The page the sheet opens over; the scripted run waits for it.
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 20))
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 30))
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

/// A comment's age as VoiceOver reads it ("4 hours ago", "hace 4 horas"): the system's relative
/// formatter in the run's language, as the app makes it (`SiteCommentsWording.spokenAge`). The
/// double-length run keeps English: the formatter does not go through the catalog.
private func spokenAge(hours: Int) -> String {
    let formatter = RelativeDateTimeFormatter()
    formatter.unitsStyle = .full
    formatter.locale = Locale(identifier: testLanguage == "es" ? "es" : "en")
    return formatter.localizedString(fromTimeInterval: -Double(hours) * 3600)
}
