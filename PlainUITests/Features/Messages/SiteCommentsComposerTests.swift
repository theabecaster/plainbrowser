#if DEBUG
import XCTest

/// Site Comments' composer keeps its taps: the thread scrolls on behind it, and nothing there may
/// answer a tap on the composer (a grey Post opened the menu of the comment behind it). On the
/// scripted thread (`-PlainTestComments <state>`), with a comment's action line behind the point
/// that is tapped.
@MainActor
final class SiteCommentsComposerTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        continueAfterFailure = false
        server = try startTestServer()
    }

    /// Waiting out a limit: Post is grey, and the line under the field says why.
    func testAGreyPostOpensNothingBehindIt() throws {
        let app = launch("post-limit")
        app.textViews["siteComments.field"].firstMatch.tap()
        let post = app.buttons["siteComments.post"].firstMatch
        XCTAssertTrue(post.waitForStableFrame(timeout: 10))
        XCTAssertFalse(post.isEnabled, "Post is dimmed while the limit lasts")
        XCTAssertEqual(post.label, L("Post"))
        try expectNoMenu(at: { CGPoint(x: post.frame.midX, y: post.frame.midY) }, "the grey Post", in: app)
        let notice = app.descendants(matching: .any)["siteComments.postFailure"].firstMatch
        try expectNoMenu(at: { CGPoint(x: post.frame.midX, y: notice.frame.midY) }, "beside the line under the field", in: app)
        // A comment's menu also opens from a hold anywhere on it.
        at(CGPoint(x: post.frame.midX, y: post.frame.midY), in: app).press(forDuration: 1.2)
        XCTAssertFalse(app.buttons[L("Copy Text")].waitFor(timeout: 2), "a hold on the grey Post opened the menu of the comment behind it")
    }

    /// A drag that starts on the composer is the thread's: up scrolls it, down pulls the keyboard away.
    func testADragFromTheGreyPostMovesTheThread() throws {
        let app = launch("post-limit")
        app.textViews["siteComments.field"].firstMatch.tap()
        let post = app.buttons["siteComments.post"].firstMatch
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 10))
        XCTAssertTrue(post.waitForStableFrame(timeout: 10))
        let author = app.buttons.matching(identifier: "siteComment.author").firstMatch
        let top = author.frame.minY
        let point = CGPoint(x: post.frame.midX, y: post.frame.midY)
        drag(from: point, by: -60, in: app)
        XCTAssertLessThan(author.frame.minY, top - 30, "a drag up scrolls the thread")
        drag(from: point, by: 260, in: app)
        XCTAssertTrue(app.keyboards.firstMatch.waitForAbsence(timeout: 5), "a drag down over the keyboard takes it away")
        XCTAssertTrue(post.exists, "the sheet stays")
    }

    /// Past the limit: the counter, over a comment's heart.
    func testTheCounterLikesNothingBehindIt() throws {
        let app = launch("over-limit")
        let post = app.buttons["siteComments.post"].firstMatch
        XCTAssertTrue(post.waitForStableFrame(timeout: 10))
        XCTAssertFalse(post.isEnabled, "Post is dimmed past the limit")
        try expectNoMenu(at: { CGPoint(x: post.frame.midX, y: post.frame.midY) }, "the grey Post", in: app)
        let heart = try put("siteComment.like", behind: { post.frame.midY }, in: app)
        let before = heart.isSelected
        // Where the counter covers the heart.
        let counter = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '12 '")).firstMatch
        let both = counter.frame.intersection(heart.frame)
        XCTAssertFalse(both.isEmpty, "the counter \(counter.frame) covers the heart \(heart.frame)")
        tap(CGPoint(x: both.midX, y: both.midY), in: app)
        // "Nothing happens": a short while for a like to show.
        pause(1)
        XCTAssertEqual(heart.isSelected, before, "the counter's tap liked the comment behind it")
    }

    /// The enabled Post, with the same comment behind it, posts.
    func testPostStillPosts() throws {
        let app = launch("counter")
        let post = app.buttons["siteComments.post"].firstMatch
        XCTAssertTrue(post.waitForStableFrame(timeout: 10))
        XCTAssertTrue(post.isEnabled)
        _ = try put("siteComment.more", behind: { post.frame.midY }, in: app)
        // Inside its enlarged 44 pt area, outside the field's 36 pt.
        tap(CGPoint(x: post.frame.midX, y: post.frame.midY + 20), in: app)
        XCTAssertTrue(post.waitForAbsence(timeout: 10), "posted: the field is empty, and Post goes")
        XCTAssertFalse(app.buttons[L("Copy Text")].exists)
        // The new comment comes in at the thread's top, as the reader's own first comment.
        let posted = app.descendants(matching: .any).matching(identifier: "siteComments.list").firstMatch
            .descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "The new reader is calmer than the old one")).firstMatch
        XCTAssertTrue(posted.waitFor(timeout: 10), "the comment is in the thread")
    }

    // MARK: The field after a Delete

    private static let own = "The new page is so easy to read."
    private static let next = "Welcome! What do you think of it?"

    /// One's own comment, alone in the thread, deleted from its ••• button; the read after it
    /// brings two others'. The field takes the next comment.
    func testTheFieldAfterADeleteFromTheButton() {
        let app = launchThread("own-alone")
        delete(in: app, byHold: false, leaving: 2)
        postNext(in: app)
    }

    /// The same from a hold on the comment, with the keyboard up before.
    func testTheFieldAfterADeleteFromAHoldWithTheKeyboardUp() {
        let app = launchThread("own-alone")
        app.textViews["siteComments.field"].firstMatch.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 10))
        delete(in: app, byHold: true, leaving: 2)
        postNext(in: app)
        // The field may have kept the caret above; a post takes it away, so this one needs a tap.
        post("And one more.", in: app)
    }

    /// The same, with Plain left and opened again before and after the Delete.
    func testTheFieldAfterADeleteBetweenTwoTripsToAnotherApp() {
        let app = launchThread("own-alone")
        leaveAppAndReturn(app)
        delete(in: app, byHold: true, leaving: 2)
        leaveAppAndReturn(app)
        postNext(in: app)
    }

    /// Refused after a moment: the comment comes back, and the field still takes words.
    func testTheFieldAfterARefusedDelete() {
        let app = launchThread("delete-refused")
        delete(in: app, byHold: false, leaving: 1)
        XCTAssertTrue(comment(Self.own, in: app).waitFor(timeout: 10), "the refused comment comes back")
        postNext(in: app)
    }

    /// Post, delete and post again in a thread with no comments.
    func testPostDeleteAndPostAgain() {
        let app = launchThread("empty")
        for byHold in [false, true] {
            post(Self.own, in: app)
            delete(in: app, byHold: byHold, leaving: 0)
        }
        postNext(in: app)
    }

    /// Opens the scripted thread and waits for its field.
    private func launchThread(_ state: String) -> XCUIApplication {
        let app = open(state)
        XCTAssertTrue(app.textViews["siteComments.field"].firstMatch.waitForStableFrame(timeout: 30), "\(state): the thread opens")
        return app
    }

    private func comment(_ words: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "siteComment")
            .containing(NSPredicate(format: "label CONTAINS %@", words)).firstMatch
    }

    /// Deletes one's own comment and waits until `left` comments are in the thread.
    private func delete(in app: XCUIApplication, byHold: Bool, leaving left: Int, file: StaticString = #filePath, line: UInt = #line) {
        let row = comment(Self.own, in: app)
        XCTAssertTrue(row.waitForStableFrame(timeout: 10), "one's own comment", file: file, line: line)
        if byHold {
            row.press(forDuration: 1)
        } else {
            row.buttons["siteComment.more"].firstMatch.tap()
        }
        let delete = app.buttons[L("Delete")].firstMatch
        XCTAssertTrue(delete.waitForStableFrame(timeout: 10), "its menu", file: file, line: line)
        delete.tap()
        XCTAssertTrue(delete.waitForAbsence(timeout: 10), "the menu closes", file: file, line: line)
        // The server's answer and the read after it have landed: the thread is as it stays.
        let rows = app.buttons.matching(identifier: "siteComment.more")
        XCTAssertTrue(
            waitUntil(timeout: 10) { rows.count == left && (left == 1 || !row.exists) }, "\(rows.count) comments, not \(left)", file: file, line: line
        )
    }

    private func postNext(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        post(Self.next, in: app, file: file, line: line)
    }

    /// Taps where "Add a comment" is drawn (a finger's way: the text view may be elsewhere), types
    /// and posts.
    private func post(_ words: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let sheet = app.descendants(matching: .any)["siteCommentsSheet"].firstMatch
        let field = app.textViews.matching(NSPredicate(format: "label == %@", L("Add a comment"))).firstMatch
        XCTAssertTrue(field.waitForStableFrame(timeout: 10), "the field", file: file, line: line)
        if !field.hasKeyboardFocus { tap(CGPoint(x: sheet.frame.midX, y: sheet.frame.maxY - 60), in: app) }
        XCTAssertTrue(waitUntil(timeout: 5) { field.hasKeyboardFocus }, "a tap on the field gives it no caret; it is at \(field.frame)", file: file, line: line)
        field.typeText(words)
        app.buttons["siteComments.post"].firstMatch.tap()
        XCTAssertTrue(comment(words, in: app).waitFor(timeout: 10), "posted", file: file, line: line)
        // The answer: a comment on its way has no menu.
        XCTAssertTrue(comment(words, in: app).buttons["siteComment.more"].firstMatch.waitFor(timeout: 10), "stored", file: file, line: line)
    }

    // MARK: Pieces

    private func launch(_ state: String) -> XCUIApplication {
        let app = open(state)
        XCTAssertTrue(app.buttons["siteComments.post"].firstMatch.waitFor(timeout: 30), "the thread opens with a draft")
        return app
    }

    /// Plain on the test page, with the scripted thread opening over it.
    private func open(_ state: String) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainTestComments", state, "-PlainTestCommentsHost", "nytimes.com", "-PlainTestCommentsOpen"]
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 20))
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 30))
        return app
    }

    /// A tap at `point`, with a comment's ellipsis button behind it, opens no menu.
    private func expectNoMenu(
        at point: () -> CGPoint, _ place: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let more = try put("siteComment.more", behind: { point().y }, in: app, file: file, line: line)
        XCTAssertTrue(more.frame.contains(point()), "the comment's menu button is behind \(place)", file: file, line: line)
        tap(point(), in: app)
        XCTAssertFalse(app.buttons[L("Copy Text")].waitFor(timeout: 2), "\(place) opened the menu of the comment behind it", file: file, line: line)
    }

    /// Scrolls the thread until an element with `identifier` has its middle at `y`.
    private func put(
        _ identifier: String, behind y: () -> CGFloat, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line
    ) throws -> XCUIElement {
        let elements = app.buttons.matching(identifier: identifier)
        let top = app.buttons[L("Done")].firstMatch
        for _ in 0..<12 {
            let target = y()
            let frames = elements.allElementsBoundByIndex.map(\.frame)
            if let index = frames.firstIndex(where: { abs($0.midY - target) < 10 }) { return elements.element(boundBy: index) }
            // The thread moves up only: the next one below comes to the place.
            let travel = min(frames.map { $0.midY - target }.filter { $0 > 0 }.min() ?? 60, 120)
            let composer = app.textViews["siteComments.field"].firstMatch.frame.minY - 20
            // 10 pt go to the drag's own start.
            drag(from: CGPoint(x: top.frame.midX - 120, y: composer), by: -(travel + 10), in: app)
        }
        XCTFail("no \(identifier) came behind the composer", file: file, line: line)
        throw XCTSkip("unreachable")
    }

    private func at(_ point: CGPoint, in app: XCUIApplication) -> XCUICoordinate {
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y))
    }

    private func tap(_ point: CGPoint, in app: XCUIApplication) { at(point, in: app).tap() }

    /// A slow drag that ends still, so nothing goes on scrolling.
    private func drag(from point: CGPoint, by distance: CGFloat, in app: XCUIApplication) {
        let start = at(point, in: app)
        start.press(
            forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: distance)), withVelocity: 150, thenHoldForDuration: 0.3
        )
        pause(0.3)
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
#endif
