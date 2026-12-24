#if DEBUG
import XCTest

/// A tap on a commenter in Site Comments (docs/decisions.md, "Site Comments: a tap on a person"),
/// on the scripted thread (`-PlainTestComments loaded`) over the scripted Passport
/// (`-PlainPassport comments`): Robin reads; Ana is a friend, Leo asked Robin, Mira was asked,
/// Nadia is blocked, Jules is a stranger, Sam's account is gone.
@MainActor
final class CommentPersonTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        continueAfterFailure = false
        server = try TestServer()
        try server.start()
    }

    override func tearDown() async throws {
        server?.stop()
    }

    /// A friend: their card with Message, which leaves the thread for the conversation.
    func testAFriendsCardOffersMessage() throws {
        let app = CommentPersonScene.launch(server: server)
        let author = CommentPersonScene.author("ana", in: app)
        XCTAssertEqual(author.label, LF("@%@, commenter", "ana"))
        author.tap()
        let card = CommentPersonScene.card(in: app)
        XCTAssertTrue(card.waitFor(timeout: 10), "the username opens the person card")
        XCTAssertTrue(CommentPersonScene.person(in: app).hasPrefix("Ana"), "a friend's card shows their name")
        let action = app.buttons["foundAction"]
        XCTAssertEqual(action.label, L("Message"))
        action.tap()
        XCTAssertTrue(CommentPersonScene.sheet(in: app).waitForNonExistence(timeout: 10), "Message leaves the thread")
        app.terminate()
    }

    /// A stranger: Add sends the ordinary request and the card says Requested, with Message.
    func testAStrangersAddAnswersOnTheCard() throws {
        let app = CommentPersonScene.launch(server: server)
        CommentPersonScene.author("jules", in: app).tap()
        XCTAssertTrue(CommentPersonScene.card(in: app).waitFor(timeout: 10))
        let action = app.buttons["foundAction"]
        XCTAssertEqual(action.label, L("Add"))
        action.tap()
        XCTAssertTrue(CommentPersonScene.waitForPerson(containing: L("Requested"), in: app), "the card says Requested")
        XCTAssertEqual(action.label, L("Message"))
        app.terminate()
    }

    /// Leo asked Robin: Accept, then Friends. Mira was asked: Requested, no second Add.
    func testRequestsBothWays() throws {
        let app = CommentPersonScene.launch(server: server)
        CommentPersonScene.anasReplies(in: app).tap()
        CommentPersonScene.author("leo", in: app).tap()
        XCTAssertTrue(CommentPersonScene.card(in: app).waitFor(timeout: 10))
        let action = app.buttons["foundAction"]
        XCTAssertEqual(action.label, L("Accept"))
        action.tap()
        XCTAssertTrue(CommentPersonScene.waitForPerson(containing: L("Friends"), in: app), "the card says Friends")
        CommentPersonScene.close(app)
        CommentPersonScene.author("mira", in: app).tap()
        XCTAssertTrue(CommentPersonScene.card(in: app).waitFor(timeout: 10))
        XCTAssertTrue(CommentPersonScene.person(in: app).contains(L("Requested")))
        XCTAssertEqual(app.buttons["foundAction"].label, L("Message"))
        app.terminate()
    }

    /// Blocked: Unblock, no ••• (nothing to report or block from there).
    func testABlockedPersonOffersUnblock() throws {
        let app = CommentPersonScene.launch(server: server)
        CommentPersonScene.author("nadia", in: app).tap()
        XCTAssertTrue(CommentPersonScene.card(in: app).waitFor(timeout: 10))
        XCTAssertEqual(app.buttons["foundAction"].label, L("Unblock"))
        XCTAssertTrue(app.staticTexts[LF("You blocked @%@.", "nadia")].exists)
        XCTAssertFalse(app.buttons["foundMore"].exists)
        app.terminate()
    }

    /// Report… and Block from the card's •••; Report opens the comment's report.
    func testTheCardsMenuReportsTheComment() throws {
        let app = CommentPersonScene.launch(server: server)
        CommentPersonScene.author("jules", in: app).tap()
        XCTAssertTrue(CommentPersonScene.card(in: app).waitFor(timeout: 10))
        app.buttons["foundMore"].tap()
        XCTAssertTrue(app.buttons[LF("Block @%@", "jules")].waitFor(timeout: 5))
        app.buttons[L("Report…")].tap()
        XCTAssertTrue(app.descendants(matching: .any)["siteCommentReportSheet"].firstMatch.waitFor(timeout: 10),
                      "Report… opens the comment's report once the card has gone")
        app.terminate()
    }

    /// One's own username opens one's own Passport.
    func testOwnUsernameOpensThePassport() throws {
        let app = CommentPersonScene.launch(server: server)
        CommentPersonScene.author("robin", in: app).tap()
        XCTAssertTrue(app.descendants(matching: .any)["passportSheet"].firstMatch.waitFor(timeout: 10))
        app.terminate()
    }
}

/// Captures for the device matrix: the thread with its usernames, then the card in each state.
/// It skips itself unless `PLAIN_CAPTURE=1` reaches the runner
/// (`scripts/matrix.sh -only-testing:PlainUITests/CommentPersonCaptureTests`).
@MainActor
final class CommentPersonCaptureTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        executionTimeAllowance = 900
        server = try TestServer()
        try server.start()
    }

    override func tearDown() async throws {
        server?.stop()
    }

    func testCaptureCards() throws {
        let app = CommentPersonScene.launch(server: server)
        pause(1.5)
        shot("comment-person-thread")
        for (handle, name) in [("ana", "friend"), ("jules", "stranger"), ("nadia", "blocked")] {
            CommentPersonScene.author(handle, in: app).tap()
            XCTAssertTrue(CommentPersonScene.card(in: app).waitFor(timeout: 10), handle)
            pause(1)
            shot("comment-person-\(name)")
            if handle == "jules" {
                app.buttons["foundAction"].tap()
                pause(1.5)
                shot("comment-person-requested")
                app.buttons["foundMore"].tap()
                pause(1)
                shot("comment-person-menu")
                // Report… closes the card and opens the comment's report.
                app.buttons[L("Report…")].tap()
                XCTAssertTrue(app.descendants(matching: .any)["siteCommentReportSheet"].firstMatch.waitFor(timeout: 10))
                pause(1)
                shot("comment-person-report")
                app.buttons[L("Cancel")].firstMatch.tap()
                XCTAssertTrue(app.descendants(matching: .any)["siteCommentReportSheet"].firstMatch.waitForNonExistence(timeout: 10))
                pause(1)
                continue
            }
            CommentPersonScene.close(app)
        }
        CommentPersonScene.anasReplies(in: app).tap()
        CommentPersonScene.author("leo", in: app).tap()
        XCTAssertTrue(CommentPersonScene.card(in: app).waitFor(timeout: 10))
        pause(1)
        shot("comment-person-asked-you")
        CommentPersonScene.close(app)
        CommentPersonScene.author("sam_k", in: app).tap()
        XCTAssertTrue(CommentPersonScene.card(in: app).waitFor(timeout: 10))
        app.buttons["foundAction"].tap()
        pause(1.5)
        shot("comment-person-gone")
        CommentPersonScene.close(app)
        CommentPersonScene.author("robin", in: app).tap()
        XCTAssertTrue(app.descendants(matching: .any)["passportSheet"].firstMatch.waitFor(timeout: 10))
        pause(1.5)
        shot("comment-person-own")
        app.terminate()
    }

    /// The card opening and closing over the thread, as frames back to back (the proof's strip).
    func testCaptureOpenMotion() throws {
        let app = CommentPersonScene.launch(server: server)
        pause(1)
        let author = CommentPersonScene.author("ana", in: app)
        pause(0.8)
        author.tap()
        burst("comment-person-open", seconds: 1.2)
        XCTAssertTrue(CommentPersonScene.card(in: app).waitFor(timeout: 10))
        pause(0.5)
        CommentPersonScene.close(app, waits: false)
        burst("comment-person-close", seconds: 1.0)
        app.terminate()
    }

    /// Screenshots back to back for `seconds`, numbered.
    private func burst(_ name: String, seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        var frame = 0
        while Date() < end {
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = String(format: "\(name)-%02d", frame)
            attachment.lifetime = .keepAlways
            add(attachment)
            frame += 1
        }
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

/// The scene both classes start from.
@MainActor
enum CommentPersonScene {
    static func launch(server: TestServer) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainTestComments", "loaded", "-PlainTestCommentsHost", "nytimes.com", "-PlainTestCommentsOpen",
            "-PlainPassport", "comments",
        ]
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 20))
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 30))
        XCTAssertTrue(sheet(in: app).waitFor(timeout: 30), "the thread opens")
        XCTAssertTrue(author("ana", in: app).waitFor(timeout: 10), "the thread has loaded")
        return app
    }

    static func sheet(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["siteCommentsSheet"].firstMatch
    }

    static func card(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["foundCard"].firstMatch
    }

    /// The username's button, scrolled into view.
    static func author(_ handle: String, in app: XCUIApplication) -> XCUIElement {
        reveal(app.buttons.matching(NSPredicate(format: "label == %@", LF("@%@, commenter", handle))).firstMatch, in: app)
    }

    /// Ana's "2 Replies" (Leo and Mira under it), scrolled into view.
    static func anasReplies(in app: XCUIApplication) -> XCUIElement {
        reveal(app.buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@", "siteComment.replies", LF("%lld Replies", 2))).firstMatch, in: app)
    }

    /// `element` on screen: the list dragged from its lower part (not the header, which only
    /// moves the sheet), a screenful at most each time. Down first, the way a person reads; once
    /// a drag moves nothing (the thread's end, or the element is above), back up, and it stops at
    /// the top rather than pull the sheet down. An element the list already has goes straight
    /// the way it lies.
    static func reveal(_ element: XCUIElement, in app: XCUIApplication) -> XCUIElement {
        let list = sheet(in: app)
        // On screen means between the sheet's header and the composer: XCUITest calls a row under
        // the composer hittable, and a tap there lands on the field.
        func onScreen() -> Bool {
            guard element.exists, element.isHittable else { return false }
            let field = app.descendants(matching: .any)["siteComments.field"].firstMatch
            let bottom = field.exists ? field.frame.minY : list.frame.maxY
            let dones = app.buttons.matching(identifier: L("Done")).allElementsBoundByIndex.filter(\.exists)
            let top = dones.map(\.frame.maxY).min() ?? list.frame.minY
            return element.frame.minY >= top && element.frame.maxY <= bottom
        }
        _ = element.waitFor(timeout: 3)
        // A sheet still leaving over the thread (a card, a report) leaves it covered a moment.
        let deadline = Date().addingTimeInterval(2)
        while !onScreen(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.2)) }
        if onScreen() { return element }
        // The thread's first comment on screen: the list is at its top, and a drag down there
        // would pull the sheet down instead.
        let first = app.buttons.matching(NSPredicate(format: "label == %@", LF("@%@, commenter", "ana"))).firstMatch
        let authors = app.buttons.matching(identifier: "siteComment.author")
        func shown() -> [String] { authors.allElementsBoundByIndex.filter(\.isHittable).map { "\($0.label)@\(Int($0.frame.minY))" } }
        var downward = true
        var flipped = false
        for _ in 0..<24 {
            if onScreen() { break }
            if element.exists, !element.frame.isEmpty { downward = element.frame.midY > list.frame.midY }
            if !downward, first.exists, first.isHittable { break }
            let before = shown()
            let (from, to) = downward ? (0.8, 0.45) : (0.45, 0.8)
            list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: from))
                .press(forDuration: 0.05, thenDragTo: list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: to)))
            // Nothing moved (no username on screen proves nothing: a long comment can fill it).
            if !before.isEmpty, shown() == before {
                if flipped || !downward { break }
                downward = false
                flipped = true
            }
        }
        return element
    }

    /// What the card's top reads: the name, then the username and where things stand.
    static func person(in app: XCUIApplication) -> String {
        app.descendants(matching: .any)["foundPerson"].firstMatch.label
    }

    static func waitForPerson(containing text: String, in app: XCUIApplication) -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if person(in: app).contains(text) { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return false
    }

    /// Done on the card (the lowest Done on screen: the card sits over the thread's sheet); back
    /// to the thread.
    static func close(_ app: XCUIApplication, waits: Bool = true) {
        let card = card(in: app)
        let dones = app.buttons.matching(identifier: L("Done")).allElementsBoundByIndex.filter(\.exists)
        dones.max { $0.frame.minY < $1.frame.minY }?.tap()
        if waits { XCTAssertTrue(card.waitForNonExistence(timeout: 10)) }
    }
}
#endif
