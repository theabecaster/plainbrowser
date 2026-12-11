#if DEBUG
import XCTest

/// Comment mentions in the Site Comments sheet (docs/research/comment-mentions-design.md §1.5,
/// §1.6, §2.1, §5), on the scripted thread (`-PlainTestComments mentions`, Debug builds):
/// composing a mention (the strip, the pick, the name as one token, the page capsule, leaving the
/// page out, Post) and what VoiceOver reads (edge case row 48). Screens are attached for review.
@MainActor
final class CommentMentionsTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    /// `@an` offers Ana; the pick puts her name in as one token; the page that would go shows
    /// above the field until it is left out; the posted comment shows her name as a mention.
    func testComposingAMention() throws {
        let app = try launch()
        let field = app.textViews["siteComments.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 10), "the comment field")
        field.tap()
        field.typeText("Thanks @an")
        let row = app.descendants(matching: .any).matching(identifier: "chat.mention.row")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Ana Martín")).firstMatch
        XCTAssertTrue(row.waitFor(timeout: 5), "the strip offers Ana")
        attachEveryScreen("comment-mention-strip")
        row.tap()
        XCTAssertEqual(field.value as? String, "Thanks Ana Martín ", "her name, one token, then a space")
        let page = app.descendants(matching: .any)["siteComments.page"].firstMatch
        XCTAssertTrue(page.waitFor(timeout: 5), "with a mention, the page that will be sent shows")
        XCTAssertEqual(page.label, "Page, www.nytimes.com/2026/12/09/technology/reader-mode-review.html?page=2")
        attachEveryScreen("comment-mention-token-page")

        // Backspace takes the name whole; the page goes with the last mention.
        field.typeText(XCUIKeyboardKey.delete.rawValue + XCUIKeyboardKey.delete.rawValue)
        XCTAssertEqual(field.value as? String, "Thanks ", "Backspace took the whole name")
        XCTAssertTrue(page.waitForAbsence(timeout: 5), "no mention: no page")
        field.typeText("@an")
        XCTAssertTrue(row.waitFor(timeout: 5))
        row.tap()
        XCTAssertTrue(page.waitFor(timeout: 5))

        let leaveOut = app.buttons["siteComments.removePage"].firstMatch
        XCTAssertEqual(leaveOut.label, "Leave Out Page")
        leaveOut.tap()
        XCTAssertTrue(page.waitForAbsence(timeout: 5), "left out: the capsule goes for this draft")
        field.typeText("for the tip")
        app.buttons["siteComments.post"].firstMatch.tap()
        let posted = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@", "siteComment.mention", "Ana Martín")).firstMatch
        XCTAssertTrue(posted.waitFor(timeout: 10), "the comment shows her name as a mention")
        let words = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Thanks Ana Martín for the tip")).firstMatch
        XCTAssertTrue(words.exists, "the comment reads her name in place")
        attachEveryScreen("comment-mention-posted")
        app.terminate()
    }

    /// Row 48: the strip says how many it offers, each row is a button; a mention in a comment is
    /// its own button with the name as its label; one's own mention is in the comment's menu as
    /// Remove My Name, which turns it into the plain words.
    func testVoiceOverAndRemoveMyName() throws {
        let app = try launch()
        let mine = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@", "siteComment.mention", "Robin García")).firstMatch
        XCTAssertTrue(mine.waitFor(timeout: 10), "a mention is a button named by the name")
        let comment = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Robin García you asked about this yesterday.")).firstMatch
        XCTAssertTrue(comment.exists, "the comment reads the name in place")
        attachEveryScreen("comment-mention-thread")

        let field = app.textViews["siteComments.field"].firstMatch
        field.tap()
        field.typeText("@")
        let rows = app.buttons.matching(identifier: "chat.mention.row")
        XCTAssertTrue(rows.firstMatch.waitFor(timeout: 5), "the strip's rows are buttons")
        XCTAssertEqual(rows.count, 3, "Ana, Leo and Noor: not a friend without a DM, not someone blocked")
        field.typeText(XCUIKeyboardKey.delete.rawValue)
        let gone = rows.firstMatch.waitForAbsence(timeout: 5)
        if !gone {
            let tree = app.debugDescription.components(separatedBy: "\n")
            var keep: [String] = []
            for (i, line) in tree.enumerated() where line.contains("chat.mention") || line.contains("siteComments.field") {
                keep += tree[max(0, i - 6)...i].map { $0.trimmingCharacters(in: .whitespaces) }
            }
            XCTFail("DIAG rows=\(rows.count) hittable=\(rows.allElementsBoundByIndex.map { "\($0.isHittable)@\($0.frame.integral)" }) TREE " + keep.joined(separator: " // "))
        }

        // Remove My Name, from the comment's menu.
        let more = app.buttons.matching(identifier: "siteComment.more").firstMatch
        XCTAssertTrue(more.waitFor(timeout: 5))
        more.tap()
        let remove = app.buttons["Remove My Name"].firstMatch
        XCTAssertTrue(remove.waitFor(timeout: 5), "the mentioned reader's menu has it")
        remove.tap()
        XCTAssertTrue(mine.waitForAbsence(timeout: 5), "the name is plain words again")
        let plain = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "@robin you asked about this yesterday.")).firstMatch
        XCTAssertTrue(plain.waitFor(timeout: 5))
        attachEveryScreen("comment-mention-removed")
        app.terminate()
    }

    // MARK: Pieces

    private func launch() throws -> XCUIApplication {
        let server = try startTestServer()
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainTestComments", "mentions", "-PlainTestCommentsHost", "nytimes.com", "-PlainTestCommentsTintHold", "30",
            "-PlainTestCommentsOpen",
        ]
        app.launch()
        let address = app.textFields["searchField"]
        XCTAssertTrue(address.waitFor(timeout: 20))
        address.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 30))
        XCTAssertTrue(app.descendants(matching: .any)["siteCommentsSheet"].firstMatch.waitFor(timeout: 30), "the thread opens")
        return app
    }
}
#endif
