#if DEBUG
import XCTest

/// Passport > Your Name in Comments (docs/research/comment-mentions-design.md §1.4a) on a
/// scripted list (`-PlainPassport names`): the rows, Remove My Name, a row opening the comment
/// where it stands (the scripted thread, `-PlainTestComments shared`), the empty list, and the
/// ban notice's row. Captures on every matrix row (`attachEveryScreen`).
@MainActor
final class CommentNamesTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    /// The first row's comment (`CommentNamesFixtureSource`).
    private static let firstRowComment = "00000000-0000-7000-8000-0000000000CC"

    /// - Parameter target: the scripted thread's comment keeps this id and the sheet opens at
    ///   nothing by itself: only a route passing exactly it marks the comment.
    private func launch(_ scene: String, target: String? = nil) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainPassport", scene,
            "-PlainTestComments", "shared", "-PlainTestCommentsHost", "nytimes.com", "-PlainTestCommentsTintHold", "30",
        ]
        if let target { app.launchArguments += ["-PlainTestCommentsTarget", target] }
        app.launch()
        return app
    }

    private func list(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["commentNames"].firstMatch
    }

    private func rows(_ app: XCUIApplication) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(identifier: "commentNames.row")
    }

    /// The list: site, who wrote it and when, newest first; Remove My Name on a swipe takes the
    /// row at once, and the row's menu offers it too.
    func testTheListShowsEachCommentAndRemovesAName() {
        let app = launch("names")
        XCTAssertTrue(list(app).waitFor(timeout: 15), "the list opens")
        XCTAssertTrue(waitUntil(timeout: 10) { self.rows(app).count == 3 }, "three comments")
        let first = rows(app).element(boundBy: 0)
        XCTAssertTrue(first.label.hasPrefix("nytimes.com, by @ana,"), "site, author and time: \(first.label)")
        XCTAssertTrue(app.staticTexts["theverge.com"].exists)
        attachEveryScreen("names-list")

        let verge = rows(app).element(boundBy: 1)
        verge.swipeLeft()
        let remove = app.buttons["Remove My Name"].firstMatch
        XCTAssertTrue(remove.waitFor(timeout: 5), "Remove My Name on the swipe")
        remove.tap()
        XCTAssertTrue(waitUntil(timeout: 10) { self.rows(app).count == 2 }, "the row leaves at once")
        XCTAssertFalse(app.staticTexts["theverge.com"].exists)

        rows(app).element(boundBy: 1).press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["Remove My Name"].firstMatch.waitFor(timeout: 5), "and in the row's menu")
        attachEveryScreen("names-menu")
    }

    /// A tap opens the comment where it stands: the Passport gives way, a tab at the site, the
    /// sheet at the comment.
    func testARowOpensTheCommentWhereItStands() {
        // Codex round 39, item 2: the thread's comment has the first row's id, fixed, and is
        // marked only when the route brings exactly that id.
        let app = launch("names", target: Self.firstRowComment)
        XCTAssertTrue(waitUntil(timeout: 15) { self.rows(app).count == 3 }, "the list")
        rows(app).element(boundBy: 0).tap()
        let sheet = app.descendants(matching: .any)["siteCommentsSheet"].firstMatch
        XCTAssertTrue(sheet.waitFor(timeout: 30), "the thread opens")
        let comment = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Long reads are better in Reader here")).firstMatch
        XCTAssertTrue(comment.waitFor(timeout: 30), "at the comment")
        // Independent round 35, item 2: the row's own comment id reached the sheet (only a
        // comment opened at an id carries this mark; the thread alone would not).
        let opened = app.descendants(matching: .any)["siteComment.openedAt"].firstMatch
        XCTAssertTrue(opened.waitFor(timeout: 10), "the sheet opened at the row's comment")
        // Read the comment text on its child element so the row container does not repeat it to
        // VoiceOver (Codex round 56, item 3).
        let openedText = opened.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Long reads are better in Reader here")).firstMatch
        XCTAssertTrue(openedText.waitFor(timeout: 5), "that comment")
        XCTAssertFalse(list(app).exists, "the Passport gave way")
        XCTAssertTrue(sheet.waitForStableFrame(timeout: 5), "the sheet has settled")
        XCTAssertTrue(opened.waitForStableFrame(timeout: 5), "the opened comment has settled")
        // On iPhone the sheet opens at medium height scrolled to the comment, so the thread header
        // sits above the visible rows; check the opened comment itself is on screen so the sheet is
        // not blank when captured.
        let visibleComment = sheet.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Long reads are better in Reader here")).firstMatch
        XCTAssertTrue(waitUntil(timeout: 5) { visibleComment.exists && visibleComment.isHittable }, "the opened comment shows")
        attachEveryScreen("names-opened")
    }

    func testAnEmptyListSaysSo() {
        let app = launch("names-empty")
        XCTAssertTrue(app.staticTexts["No comments show your name."].waitFor(timeout: 15))
        attachEveryScreen("names-empty")
    }

    /// The ban notice carries the row above Sign Out: a banned account can still remove its name.
    func testTheBanNoticeHasTheRow() {
        let app = launch("names-banned")
        let row = app.buttons["banned.names"].firstMatch
        XCTAssertTrue(row.waitFor(timeout: 15), "Your Name in Comments on the ban notice")
        let signOut = app.buttons["banned.signOut"].firstMatch
        XCTAssertTrue(signOut.exists && row.frame.maxY <= signOut.frame.minY, "above Sign Out")
        attachEveryScreen("names-banned")
        row.tap()
        XCTAssertTrue(waitUntil(timeout: 15) { self.rows(app).count == 3 }, "the list over the notice")
    }
}
#endif
