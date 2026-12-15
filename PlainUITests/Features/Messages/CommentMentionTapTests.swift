#if DEBUG
import XCTest

/// A tap on a mention row (docs/research/comment-mentions-design.md §3): a new regular tab on the
/// card's page, with Site Comments open over it at the comment. The row's tap is made up
/// (`-PlainTestCommentMentionTap <host>/<comment> <page>`, Debug builds): it goes through the
/// app's pending route with a scripted account, catch-up and stored card, and the sheet is the
/// scripted thread (`-PlainTestComments`). At launch it is a cold start; with
/// `-PlainTestCommentMentionTapLater` it comes when the test posts the Darwin notification, on a
/// warm app. Each test names its §6 edge-case rows.
@MainActor
final class CommentMentionTapTests: XCTestCase {
    private static let comment = "00000000-0000-7000-8000-0000000000cc"
    /// Fixed id for Mira's reply in `shared-reply` (`SiteCommentsFixtures.sharedReplyID`).
    private static let replyComment = "00000000-0000-7000-8000-0000000000cd"
    private static let tapNotification = "dev.plain.test.commentMentionTap"

    private var server: TestServer!

    override func setUp() async throws {
        continueAfterFailure = false
        server = try startTestServer()
    }

    /// - Parameter tintHold: seconds the opened-at comment keeps its tint (long, for still shots).
    /// - Parameter restoreFails: the saved tabs' first read fails (`-PlainTestTabSessionReadFails`).
    private func launch(
        thread: String, comment: String = CommentMentionTapTests.comment, target: String? = nil, later: Bool = false, tintHold: String = "30",
        restoreFails: Bool = false
    ) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainTestComments", thread, "-PlainTestCommentsHost", "nytimes.com", "-PlainTestCommentsTintHold", tintHold,
            // The card's page: a full address, as a stored card's `page` is.
            "-PlainTestCommentMentionTap", "nytimes.com/\(comment)", "http://" + server.address("/long"),
        ]
        if let target { app.launchArguments += ["-PlainTestCommentsTarget", target] }
        if later { app.launchArguments.append("-PlainTestCommentMentionTapLater") }
        if restoreFails { app.launchArguments.append("-PlainTestTabSessionReadFails") }
        app.launch()
        return app
    }

    private func sheet(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["siteCommentsSheet"].firstMatch
    }

    /// The comment the scripted thread opens at (`SiteCommentsFixture.shared`).
    private func sharedComment(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Long reads are better in Reader here")).firstMatch
    }

    /// Waits until two screenshots in a row match: the thread's rows fade in after the comment
    /// is already in the tree, so a capture taken then shows an empty sheet.
    private func waitForStillScreen(timeout: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(timeout)
        var last = XCUIScreen.main.screenshot().pngRepresentation
        while Date() < deadline {
            let next = XCUIScreen.main.screenshot().pngRepresentation
            if next == last { return }
            last = next
        }
    }

    /// Posts the made-up row's tap to the running app.
    private func tapRow() {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(Self.tapNotification as CFString), nil, nil, true
        )
    }

    /// Done on the sheet.
    private func closeSheet(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        // The sheet's navigation bar may sit outside its identified view: the only Done on screen.
        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitFor(timeout: 10), "the sheet's Done", file: file, line: line)
        done.tap()
        XCTAssertTrue(sheet(app).waitForAbsence(timeout: 10), "the sheet closes", file: file, line: line)
    }

    /// The new tab loaded the card's page under the sheet.
    private func expectPage(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].firstMatch.waitFor(timeout: 30), "the card's page loads", file: file, line: line)
    }

    // MARK: Cold start

    /// Independent round 36, item 1, and Codex round 40, item 2: on a cold start whose saved
    /// tabs could not be read, the tap still opens the comment (the window is ready once the
    /// restore has ended, with the tabs or without). A route waiting for tabs that never come
    /// opens nothing, and this fails.
    func testAColdTapWithAFailedRestoreStillOpensTheComment() {
        let app = launch(thread: "shared", restoreFails: true)
        XCTAssertTrue(sheet(app).waitFor(timeout: 30), "the thread opens though the saved tabs could not be read")
        XCTAssertTrue(sharedComment(app).waitFor(timeout: 30), "at the comment")
        waitForStillScreen()
        attachEveryScreen("cold-restore-failed")
        closeSheet(app)
        expectPage(app)
    }

    /// Rows 30, 31, 34: the tap launched Plain. The route waits for the window and the saved
    /// tabs, then the page opens in a regular tab with the thread over it at the comment. The
    /// window's untouched fallback tab takes the page: one tab, not two.
    func test30_test31_test34_aColdTapOpensANewTabWithTheCommentsAtTheComment() throws {
        let app = launch(thread: "shared")
        XCTAssertTrue(sheet(app).waitFor(timeout: 60), "the thread opens over the new tab")
        XCTAssertTrue(sharedComment(app).waitFor(timeout: 30), "at the comment")
        waitForStillScreen()
        attachEveryScreen("cold-found")
        // Under the sheet: the card's page, in a regular tab.
        XCTAssertNotEqual(app.buttons["addressPill"].label, "Private Address")
        closeSheet(app)
        expectPage(app)
        attachEveryScreen("cold-page")
        app.buttons["tabs"].tap()
        let cards = app.scrollViews["tabGallery"].descendants(matching: .any).matching(identifier: "tabCard")
        XCTAssertTrue(waitUntil(timeout: 10) { cards.count == 1 }, "the fallback tab took the page")
    }

    /// Row 37: a mentioned reply opens under its parent. `shared-reply` gives Mira's reply an
    /// independently fixed id (independent round 43, item 5; Codex round 47, item 5), so
    /// `siteComment.openedAt` appears on Mira's reply only when the route delivered that exact id.
    func test37_aColdTapOnAReplyOpensItUnderItsParent() throws {
        let app = launch(thread: "shared-reply", comment: Self.replyComment, target: Self.replyComment)
        XCTAssertTrue(sheet(app).waitFor(timeout: 60), "the thread opens over the new tab")
        let opened = app.descendants(matching: .any)["siteComment.openedAt"].firstMatch
        XCTAssertTrue(opened.waitFor(timeout: 30), "the routed reply carries the opened-at marker")
        let reply = opened.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "Turn off its animations in the puzzle's settings.")
        ).firstMatch
        XCTAssertTrue(reply.exists, "the opened-at row is Mira's reply")
        let parent = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "The crossword page finally loads fast on a phone.")
        ).firstMatch
        XCTAssertTrue(parent.waitFor(timeout: 10), "the parent comment shows")
        XCTAssertTrue(
            waitUntil(timeout: 10) {
                !parent.frame.isEmpty && !opened.frame.isEmpty && parent.frame.minY < opened.frame.minY
            },
            "the reply sits under its parent: parent \(parent.frame), reply \(opened.frame)"
        )
        attachEveryScreen("cold-reply")
    }

    /// Rows 30, 31: the route's own comment, not the thread's. The `loaded` thread has no target
    /// of its own: the sheet opens at a comment only if the route passed the card's id. The
    /// list brings that comment fully into view between its top and the composer. Its row is the
    /// one marked `siteComment.openedAt`, an identifier VoiceOver never speaks. Where focus lands
    /// is not readable from XCUITest; the model test covers the row VoiceOver moves to.
    func test30_test31_theSheetOpensAtTheRoutedCommentFullyInView() throws {
        let app = launch(thread: "loaded")
        XCTAssertTrue(sheet(app).waitFor(timeout: 60), "the thread opens over the new tab")
        let opened = app.descendants(matching: .any)["siteComment.openedAt"].firstMatch
        XCTAssertTrue(opened.waitFor(timeout: 30), "a row is the one the sheet opened at")
        let words = opened.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Long reads are better in Reader here")).firstMatch
        XCTAssertTrue(words.exists, "the routed comment: the one the card names")
        let list = app.scrollViews["siteComments.list"].firstMatch
        let field = app.descendants(matching: .any)["siteComments.field"].firstMatch
        // Each named, with what does carry the identifier, so a failure says which and why (an
        // identifier around them once stood in for both).
        func carriers(_ id: String) -> String {
            app.descendants(matching: .any).matching(identifier: id).allElementsBoundByIndex
                .map { "\($0.elementType.rawValue)@\($0.frame)" }.joined(separator: ", ")
        }
        XCTAssertTrue(list.waitFor(timeout: 10), "the list; carriers: [\(carriers("siteComments.list"))]")
        XCTAssertTrue(field.waitFor(timeout: 10), "the composer; carriers: [\(carriers("siteComments.field"))]")
        // After the scroll: all of the row between the list's top and the composer, or its top at
        // the list's top when it is taller than that.
        XCTAssertTrue(
            waitUntil(timeout: 10) {
                // Half a point of give: a row at the list's very top can sit a rounding error
                // (1e-13) above it.
                let row = opened.frame.insetBy(dx: 0, dy: 0.5)
                let bottom = min(list.frame.maxY, field.frame.minY)
                // A comment taller than the room (the largest text sizes) shows from its top.
                if opened.frame.height > bottom - list.frame.minY { return abs(opened.frame.minY - list.frame.minY) < 1 }
                return row.minY >= list.frame.minY && row.maxY <= bottom
            },
            "the comment is fully in view: \(opened.frame) in \(list.frame), composer at \(field.frame.minY)"
        )
        attachEveryScreen("cold-routed")
    }

    /// The open, frame by frame, for the design review (`scripts/matrix.sh --rows 17,17-motion
    /// -only-testing:PlainUITests/CommentMentionTapTests/testCaptureTheOpenedAtStrip`): the sheet
    /// arriving at the routed comment, its tint coming in, held for the real second, and fading.
    /// A root comment (`loaded`), then a reply under its parent (`shared-reply`), each from a
    /// warm tap. Capture only.
    func testCaptureTheOpenedAtStrip() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        for thread in ["loaded", "shared-reply"] {
            // A warm tap on a page: the frames start the moment the row is tapped, with no query
            // in between (a query can take seconds on a slow runner, past the whole hold).
            let isReply = thread == "shared-reply"
            let app = launch(
                thread: thread, comment: isReply ? Self.replyComment : Self.comment,
                target: isReply ? Self.replyComment : nil, later: true, tintHold: "1"
            )
            app.go(to: server.address("/a"), heading: "Page A")
            tapRow()
            // As fast as the screen can be read (about 0.3 s a frame): the sheet arriving, the
            // tint in, held for its second, and gone.
            for frame in 0..<24 { attachMainScreen("opened-at-\(thread)-\(String(format: "%02d", frame))") }
            XCTAssertTrue(sheet(app).waitFor(timeout: 30), "the thread opened")
            app.terminate()
        }
    }

    /// Row 35: the comment is gone. The thread opens at its top with "This comment is no longer
    /// here."
    func test35_aColdTapOnAGoneCommentShowsTheNotice() throws {
        let app = launch(thread: "shared-gone")
        XCTAssertTrue(sheet(app).waitFor(timeout: 60), "the thread opens over the new tab")
        XCTAssertTrue(app.descendants(matching: .any)["siteComments.gone"].firstMatch.waitFor(timeout: 30), "the notice above the thread")
        attachEveryScreen("cold-gone")
    }

    // MARK: Warm

    /// Rows 30, 33: Plain is running with the switcher up; the tap closes it and opens a new tab
    /// beside the one there was, the thread over it.
    func test30_test33_aWarmTapGivesWayThroughTheSwitcher() throws {
        let app = launch(thread: "shared", later: true)
        app.go(to: server.address("/a"), heading: "Page A")
        app.buttons["tabs"].tap()
        XCTAssertTrue(app.scrollViews["tabGallery"].waitFor(timeout: 10), "the switcher is up")
        tapRow()
        XCTAssertTrue(sheet(app).waitFor(timeout: 30), "the thread opens")
        XCTAssertTrue(sharedComment(app).waitFor(timeout: 30), "at the comment")
        XCTAssertFalse(app.scrollViews["tabGallery"].exists, "the switcher gave way")
        waitForStillScreen()
        attachEveryScreen("warm-found")
        closeSheet(app)
        expectPage(app)
        // A new tab: Page A's is still there behind it.
        app.buttons["tabs"].tap()
        let cards = app.scrollViews["tabGallery"].descendants(matching: .any).matching(identifier: "tabCard")
        XCTAssertTrue(waitUntil(timeout: 10) { cards.count == 2 }, "two tabs: the one there was and the new one")
    }

    /// Row 32: from the private side the window changes to the regular side first, and the page
    /// opens in a regular tab.
    func test32_aTapFromThePrivateSideOpensARegularTab() throws {
        let app = launch(thread: "shared", later: true)
        app.go(to: server.address("/a"), heading: "Page A")
        // The switcher's Private side: the tabs menu is a long press, which the bar's large content
        // viewer takes at the accessibility text sizes (the 17-ax3 row), so it is not a way there
        // on every row.
        app.buttons["tabs"].tap()
        let toPrivate = app.buttons["galleryPrivate"].firstMatch
        XCTAssertTrue(toPrivate.waitFor(timeout: 10), "the switcher is up")
        toPrivate.tap()
        let newTab = app.buttons["emptyNewTab"].firstMatch
        XCTAssertTrue(newTab.waitFor(timeout: 5), "the private side has no tab yet")
        newTab.tap()
        XCTAssertTrue(waitUntil(timeout: 10) { app.buttons["addressPill"].label == "Private Address" }, "on the private side")
        tapRow()
        XCTAssertTrue(sheet(app).waitFor(timeout: 30), "the thread opens")
        XCTAssertTrue(sharedComment(app).waitFor(timeout: 30), "at the comment")
        waitForStillScreen()
        attachEveryScreen("private-found")
        closeSheet(app)
        expectPage(app)
        XCTAssertNotEqual(app.buttons["addressPill"].label, "Private Address", "the regular side")
        attachEveryScreen("private-page")
    }

    // MARK: Wide

    /// Row 40: a wide window (the Duo's inner screen, an iPad) opens the thread as the centered
    /// form sheet and the page as a tab of its own, alone in the window; the split stays an entry
    /// with A and B untouched (docs/state-rules.md, "A split's focused pane"; lead, 2026-12-11).
    /// The split is Page A beside Page B, B focused (Open in Other Pane).
    func test40_aWideWindowOpensThePageAsATabOfItsOwn() throws {
        try skipUnlessAWideWindowIsPossible()
        let app = launch(thread: "shared", later: true)
        let window = app.windows.firstMatch
        // The split this test builds needs two panes, which fit from 750 pt.
        try XCTSkipUnless(window.frame.width >= 750, "needs room for two panes (IPadSplitTests: 750 pt)")
        app.go(to: server.address("/a"), heading: "Page A")
        app.pickInTabsMenu("menu.newTab")
        app.go(to: server.address("/b"), heading: "Page B")
        let pill = app.buttons["addressPill"].firstMatch
        XCTAssertTrue(pill.waitFor(timeout: 5))
        pill.press(forDuration: 1.0)
        let otherPane = app.buttons["menu.otherPane"].firstMatch
        XCTAssertTrue(otherPane.waitFor(timeout: 5), "Open in Other Pane is in the page menu")
        otherPane.tap()
        let pageA = app.webViews.staticTexts["Page A"].firstMatch
        let pageB = app.webViews.staticTexts["Page B"].firstMatch
        XCTAssertTrue(waitUntil(timeout: 10) { pageA.exists && pageB.exists && pageA.frame.maxX <= pageB.frame.minX }, "Page A beside Page B")
        XCTAssertTrue(waitUntil(timeout: 10) { (pill.value as? String)?.hasSuffix("/b") == true }, "B's pane has the focus")
        let paneB = pageB.frame.minX

        tapRow()
        XCTAssertTrue(sheet(app).waitFor(timeout: 30), "the thread opens")
        XCTAssertTrue(sharedComment(app).waitFor(timeout: 30), "at the comment")
        let form = sheet(app).frame
        XCTAssertLessThan(form.width, window.frame.width, "a centered form sheet, not the whole window")
        attachEveryScreen("wide-found")
        closeSheet(app)
        // The page arrives as a tab of its own, alone in the window; the split stays an entry
        // (docs/state-rules.md, "A split's focused pane": a new tab from a split is its own).
        let page = app.webViews.staticTexts["Long Read"].firstMatch
        XCTAssertTrue(page.waitFor(timeout: 30), "the card's page loads")
        XCTAssertLessThan(page.frame.minX, paneB - 1, "alone in the window, not in B's pane: \(page.frame)")
        XCTAssertFalse(pageA.exists || pageB.exists, "neither half of the split is on screen")
        let strip = app.otherElements["tabStrip"]
        let split = strip.descendants(matching: .any).matching(identifier: "stripSplit").firstMatch
        XCTAssertTrue(split.waitFor(timeout: 10), "the split is still an entry in the strip")
        XCTAssertEqual(split.label, "Split, Plain Test A and Plain Test B", "A | B as they were")
        attachEveryScreen("wide-page")
        // A and B untouched: the split's entry brings them back side by side, B where it was.
        split.tap()
        XCTAssertTrue(waitUntil(timeout: 10) { pageA.exists && pageB.exists && pageA.frame.maxX <= pageB.frame.minX }, "the split comes back")
        XCTAssertEqual(pageB.frame.minX, paneB, accuracy: 1, "B in its pane")
    }

    /// Row 40, several windows (iPad): the route opens in the window in front when it runs; the
    /// other window keeps its page and gets no tab.
    func test40_twoWindowsOpenInTheFrontWindow() throws {
        try skipUnlessAWideWindowIsPossible()
        let app = launch(thread: "shared", later: true)
        app.go(to: server.address("/a"), heading: "Page A")
        app.buttons["tabs"].firstMatch.press(forDuration: 1.0)
        let open = app.buttons["menu.newWindow"].firstMatch
        try XCTSkipUnless(open.waitFor(timeout: 3), "the system takes no new window here")
        open.tap()
        let field = app.textFields["searchField"].firstMatch
        XCTAssertTrue(waitUntil(timeout: 10) { field.exists && field.hasKeyboardFocus && !app.webViews.staticTexts["Page A"].exists },
                      "the new window opened on search, in front")
        field.typeText(server.address("/b") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Page B"].firstMatch.waitFor(timeout: 10), "the front window's own page")

        tapRow()
        XCTAssertTrue(sheet(app).waitFor(timeout: 30), "the thread opens")
        XCTAssertTrue(sharedComment(app).waitFor(timeout: 30), "at the comment")
        attachEveryScreen("windows-found")
        closeSheet(app)
        expectPage(app)
        // The first window: still Page A, and no tab for the card's page.
        app.buttons["more"].firstMatch.tap()
        let others = app.buttons["menu.otherWindows"].firstMatch
        XCTAssertTrue(others.waitFor(timeout: 3), "More lists the other windows")
        others.tap()
        let first = app.buttons["menu.window.0"].firstMatch
        XCTAssertTrue(first.waitFor(timeout: 3), "the first window is in the list")
        first.tap()
        XCTAssertTrue(app.webViews.staticTexts["Page A"].firstMatch.waitFor(timeout: 10), "the first window came forward with its page")
        app.buttons["tabs"].firstMatch.tap()
        let cards = app.descendants(matching: .any).matching(identifier: "tabCard")
        XCTAssertTrue(waitUntil(timeout: 10) { cards.count == 1 }, "the first window has its one tab, none for the card")
        attachEveryScreen("windows-first")
    }
}
#endif
