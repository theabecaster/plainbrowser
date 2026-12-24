#if DEBUG
import UIKit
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
        // The screenshot can hide the keyboard for a moment and bring it back (the run's screen
        // recording, 2026-12-10), which moves the strip; tap the row once it is back in place.
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 5), "the keyboard is up")
        XCTAssertTrue(row.waitForStableFrame(timeout: 5), "the strip has settled above the keyboard")
        row.tap()
        XCTAssertTrue(waitUntil(timeout: 5) { field.value as? String == "Thanks Ana Martín " }, "her name, one token, then a space")
        XCTAssertEqual(field.value as? String, "Thanks Ana Martín ")
        let page = app.descendants(matching: .any)["siteComments.page"].firstMatch
        // Design §2.1: an address too long for 3 lines is never sent and shows no capsule. This
        // one takes about 4 at the accessibility sizes the matrix runs (its ax3 rows); the runner
        // shares the simulator's text size.
        let pageFits = UIApplication.shared.preferredContentSizeCategory < .accessibilityExtraLarge
        if pageFits {
            XCTAssertTrue(page.waitFor(timeout: 5), "with a mention, the page that will be sent shows")
            XCTAssertEqual(page.label, "Page, www.nytimes.com/2026/12/09/technology/reader-mode-review.html?page=2")
        } else {
            XCTAssertFalse(page.waitFor(timeout: 3), "too long for 3 lines at this text size: no capsule, no page")
        }
        attachEveryScreen("comment-mention-token-page")

        // Backspace takes the name whole; the page goes with the last mention.
        field.typeText(XCUIKeyboardKey.delete.rawValue + XCUIKeyboardKey.delete.rawValue)
        XCTAssertEqual(field.value as? String, "Thanks ", "Backspace took the whole name")
        XCTAssertTrue(page.waitForAbsence(timeout: 5), "no mention: no page")
        field.typeText("@an")
        XCTAssertTrue(row.waitFor(timeout: 5))
        // The screenshot above hides the keyboard too (the 2026-12-11 matrix's recordings: about
        // 1.5 s); tap once it is back and the strip has settled, as for the first pick.
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 5), "the keyboard is up")
        XCTAssertTrue(row.waitForStableFrame(timeout: 5), "the strip has settled above the keyboard")
        row.tap()
        XCTAssertTrue(waitUntil(timeout: 5) { field.value as? String == "Thanks Ana Martín " }, "picked again")
        if pageFits {
            XCTAssertTrue(page.waitFor(timeout: 5))
            let leaveOut = app.buttons["siteComments.removePage"].firstMatch
            XCTAssertEqual(leaveOut.label, "Leave Out Page")
            leaveOut.tap()
            XCTAssertTrue(page.waitForAbsence(timeout: 5), "left out: the capsule goes for this draft")
        }
        field.typeText("for the tip")
        app.buttons["siteComments.post"].firstMatch.tap()
        let posted = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@", "siteComment.mention", "Ana Martín")).firstMatch
        XCTAssertTrue(posted.waitFor(timeout: 10), "the comment shows her name as a mention")
        let words = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Thanks Ana Martín for the tip")).firstMatch
        XCTAssertTrue(words.exists, "the comment reads her name in place")
        attachEveryScreen("comment-mention-posted")
        app.terminate()
    }

    /// Row 48: each of the strip's rows is a button; a mention in a comment is its own button with
    /// the name as its label, read after the words; one's own mention is in the comment's menu as
    /// Remove My Name, which turns it into the plain words. The strip's spoken count and a
    /// mention's activation are proven in the package tests (`SiteCommentMentionFieldTests`, row 48):
    /// XCUITest can neither hear an announcement nor activate an element as VoiceOver does.
    func testVoiceOverAndRemoveMyName() throws {
        let app = try launch()
        let mine = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@", "siteComment.mention", "Robin García")).firstMatch
        XCTAssertTrue(mine.waitFor(timeout: 10), "a mention is a button named by the name")
        let comment = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Robin García you asked about this yesterday.")).firstMatch
        XCTAssertTrue(comment.exists, "the comment reads the name in place")
        // The order VoiceOver steps through the comment, from the app's accessibility tree: the
        // words with the name in place (the menu's items are that element's actions), then the
        // mention's own button, then the action line's menu.
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier IN %@", ["siteComment", "siteComment.openedAt"] as NSArray))
            .containing(.button, identifier: "siteComment.mention").firstMatch
        XCTAssertTrue(row.waitFor(timeout: 5), "the mentioned comment's row")
        let order = try readingOrder(row)
        let words = try XCTUnwrap(order.firstIndex { $0.label.contains("Robin García you asked about this yesterday.") }, "the words")
        let button = try XCTUnwrap(order.firstIndex { $0.identifier == "siteComment.mention" && $0.label == "Robin García" }, "the mention")
        let menu = try XCTUnwrap(order.firstIndex { $0.identifier == "siteComment.more" }, "the menu")
        XCTAssertTrue(words < button && button < menu, "the words, the mention, then the menu: \(order.map { $0.label })")
        attachEveryScreen("comment-mention-thread")

        let field = app.textViews["siteComments.field"].firstMatch
        field.tap()
        field.typeText("@")
        let rows = app.buttons.matching(identifier: "chat.mention.row")
        XCTAssertTrue(rows.firstMatch.waitFor(timeout: 5), "the strip's rows are buttons")
        XCTAssertEqual(rows.count, 3, "Ana, Leo and Noor: not a friend without a DM, not someone blocked")
        field.typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertTrue(
            rows.firstMatch.waitForAbsence(timeout: 5),
            "a closed strip's rows: \(rows.allElementsBoundByIndex.map { "\($0.label) \($0.frame) hittable \($0.isHittable)" })\n\(app.debugDescription)"
        )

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

    /// The elements under `element` in the accessibility tree's order, depth first: the order
    /// VoiceOver's swipes step through them.
    private func readingOrder(_ element: XCUIElement) throws -> [any XCUIElementSnapshot] {
        var order: [any XCUIElementSnapshot] = []
        func walk(_ node: any XCUIElementSnapshot) {
            order.append(node)
            node.children.forEach(walk)
        }
        try element.snapshot().children.forEach(walk)
        return order
    }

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
        let sheet = app.descendants(matching: .any)["siteCommentsSheet"].firstMatch
        XCTAssertTrue(sheet.waitFor(timeout: 30), "the thread opens")
        // The screens attached for review show the sheet in place, not on its way up (the
        // 2026-12-11 matrix caught the thread mid-reveal on 4 rows).
        XCTAssertTrue(sheet.waitForStableFrame(timeout: 5), "the sheet has settled")
        return app
    }
}
#endif
