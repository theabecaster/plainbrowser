#if DEBUG
import XCTest

/// Plain Team's chat on the made-up data (`-PlainMessagesDesign team`, `team-ai`,
/// `team-untrusted`; docs/research/team-friend-design.md §2): the labels, the bylines, answers
/// with their cards, Send to Abe, the consent card, and a Plain Team whose key is not the
/// shipped one. Debug builds.
///
/// With `PLAIN_CAPTURE=1`, `testCaptureAnswerArriving` shoots the frame strip of an answer and its
/// card arriving, at a quarter speed.
@MainActor
final class PlainTeamTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    /// Every answer state at once: the header's line, Abe's welcome and reply with his name, the
    /// automatic answers with theirs, a place card, the one-question form's two cards, a report
    /// card ready and one sent.
    func testTheChatShowsWhoWroteWhatAndItsCards() throws {
        let app = launch("team")
        XCTAssertTrue(open(app), "Plain Team opens")
        XCTAssertTrue(app.staticTexts["Automatic answers"].firstMatch.waitFor(timeout: 5), "the header says answers are automatic")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Hi, I'm Abe, I made Plain.")).firstMatch.exists,
                      "the welcome")
        let bylines = app.descendants(matching: .any).matching(identifier: "team.byline")
        XCTAssertTrue(bylines.matching(NSPredicate(format: "label == 'Abe'")).firstMatch.exists, "Abe's words carry his name")
        XCTAssertTrue(bylines.matching(NSPredicate(format: "label == 'Automatic'")).firstMatch.exists, "automatic answers say so")
        let places = app.descendants(matching: .any).matching(identifier: "team.place")
        XCTAssertTrue(places.matching(NSPredicate(format: "label BEGINSWITH 'AutoFill'")).firstMatch.exists, "the AutoFill card")
        XCTAssertGreaterThanOrEqual(places.count, 3, "AutoFill, and the two Appearance cards")
        XCTAssertTrue(app.buttons["team.report.send"].firstMatch.exists, "a report card ready")
        XCTAssertTrue(app.descendants(matching: .any)["team.report.state"].firstMatch.exists, "a report sent")
        XCTAssertFalse(app.buttons["chat.composer.attach"].exists, "no + button")
        shot("team-chat")
    }

    /// A question is answered at once, on the phone, with the place's card.
    func testAQuestionIsAnsweredAtOnceWithItsCard() throws {
        let app = launch("team")
        XCTAssertTrue(open(app), "Plain Team opens")
        ask("how do I change my search engine to duckduckgo", in: app)
        let card = app.descendants(matching: .any).matching(identifier: "team.place").matching(NSPredicate(format: "label BEGINSWITH 'Search Engine'")).firstMatch
        XCTAssertTrue(card.waitFor(timeout: 3), "the Search Engine card")
        shot("team-answer")
    }

    /// Send to Abe: the card's button, then "Sent" once taken, and the assistant says so.
    func testSendToAbe() throws {
        let app = launch("team")
        XCTAssertTrue(open(app), "Plain Team opens")
        let send = app.buttons["team.report.send"].firstMatch
        XCTAssertTrue(send.waitFor(timeout: 5), "the ready card")
        send.tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Sent. Abe reads these himself.")).element(boundBy: 1)
            .waitFor(timeout: 5), "the second Sent line")
        shot("team-sent")
    }

    /// Cloud answers offered: the first question shows the consent card naming the provider;
    /// Continue sends it and the answer comes back with its card.
    func testTheConsentCardThenACloudAnswer() throws {
        let app = launch("team-ai")
        XCTAssertTrue(open(app), "Plain Team opens")
        ask("where do I keep my cards", in: app)
        let yes = app.buttons["team.consent.yes"].firstMatch
        XCTAssertTrue(yes.waitFor(timeout: 3), "the consent card")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "OpenAI's AI can answer here")).firstMatch.exists,
                      "it names the provider")
        shot("team-consent")
        yes.tap()
        XCTAssertTrue(app.staticTexts["Answers with AI"].firstMatch.waitFor(timeout: 5), "the header follows")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "That's AutoFill.")).firstMatch.waitFor(timeout: 5),
                      "the cloud's answer")
        shot("team-cloud")
    }

    /// Plain Team's key is not the shipped one: no bylines, and Send to Abe sends nothing.
    func testAnUntrustedPlainTeamShowsPlainText() throws {
        let app = launch("team-untrusted")
        XCTAssertTrue(open(app), "Plain Team opens")
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "team.byline").firstMatch.waitFor(timeout: 2), "no byline")
        ask("tell Abe the share sheet is slow", in: app)
        let send = app.buttons["team.report.send"].firstMatch
        XCTAssertTrue(send.waitFor(timeout: 3), "the report card")
        send.tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "can't be reached safely")).firstMatch.waitFor(timeout: 3),
                      "it says so")
        shot("team-untrusted")
    }

    /// The frame strip: a question, then its answer and card arriving together.
    func testCaptureAnswerArriving() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = launch("team", extra: ["-PlainAnimationSpeed", "0.25"])
        XCTAssertTrue(open(app), "Plain Team opens")
        let field = app.textViews["chat.composer.field"].firstMatch
        field.tap()
        field.typeText("can I save my credit card")
        app.buttons["chat.composer.send"].firstMatch.tap()
        let start = Date()
        var index = 0
        while Date().timeIntervalSince(start) < 4 {
            shot(String(format: "team-arrive-%02d", index))
            index += 1
        }
    }

    // MARK: Helpers

    private func launch(_ scenario: String, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", scenario, "-PlainMessagesOpen", "list"] + extra
        app.launch()
        return app
    }

    private func open(_ app: XCUIApplication) -> Bool {
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        guard list.waitFor(timeout: 30) else { return false }
        pause(1)
        if app.keyboards.firstMatch.exists {
            app.closeSearchSheet()
            pause(1)
        }
        let match = NSPredicate(format: "label BEGINSWITH %@", "Plain Team")
        let pinned = app.descendants(matching: .any).matching(identifier: "messages.pinned").matching(match).firstMatch
        let row = app.descendants(matching: .any).matching(identifier: "messages.row").matching(match).firstMatch
        for _ in 0..<4 where !(pinned.exists && pinned.isHittable) && !(row.exists && row.isHittable) {
            list.swipeUp()
            pause(0.5)
        }
        if pinned.exists, pinned.isHittable { pinned.tap() } else if row.exists { row.tap() } else { return false }
        return app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 10)
    }

    private func ask(_ text: String, in app: XCUIApplication) {
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 5), "the field")
        field.tap()
        field.typeText(text)
        app.buttons["chat.composer.send"].firstMatch.tap()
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
}
#endif
