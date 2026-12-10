#if DEBUG
import XCTest

/// Plain Team's chat on the made-up data (`-PlainMessagesDesign team`, `team-ai`,
/// `team-untrusted`; docs/research/team-friend-design.md §2): the labels, the bylines, answers
/// with their cards, Send to Abe, the consent card, and a Plain Team whose key is not the
/// shipped one. Debug builds.
/// Captures and frame strips: `PlainTeamCaptureTests`.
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
        // The header's line is part of its title button's label.
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Plain Team, Automatic answers'")).firstMatch
            .waitFor(timeout: 5), "the header says answers are automatic")
        // The welcome is the first message: the chat opens at the newest, so it is further up.
        let messages = app.descendants(matching: .any)["chat.messages"].firstMatch
        let welcome = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "I made Plain.")).firstMatch
        for _ in 0..<4 where !welcome.exists { messages.swipeDown() }
        XCTAssertTrue(welcome.waitFor(timeout: 3), "the welcome")
        // Down through the chat: the cards come into view one screen at a time.
        let places = app.descendants(matching: .any).matching(identifier: "team.place")
        let autofill = places.matching(NSPredicate(format: "label BEGINSWITH 'AutoFill'")).firstMatch
        for _ in 0..<6 where !autofill.exists { messages.swipeUp(velocity: .slow) }
        XCTAssertTrue(autofill.exists, "the AutoFill card")
        let appearance = places.matching(NSPredicate(format: "label BEGINSWITH 'Appearance'")).firstMatch
        for _ in 0..<4 where !appearance.exists { messages.swipeUp(velocity: .slow) }
        XCTAssertTrue(appearance.exists, "the one-question form's cards")
        for _ in 0..<4 { messages.swipeUp() }
        let bylines = app.descendants(matching: .any).matching(identifier: "team.byline")
        XCTAssertFalse(bylines.matching(NSPredicate(format: "label == 'Abe'")).firstMatch.exists, "Abe's words carry no byline")
        XCTAssertTrue(bylines.matching(NSPredicate(format: "label == 'Automatic'")).firstMatch.exists, "automatic answers say so")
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

    /// A card's Open, tapped as a person taps it (no test hook): Settings rises over the chat with
    /// the card's row on screen. `HelpPlaceTests` cover every place through the hook.
    func testAPlaceCardOpensItsPlace() throws {
        let app = launch("team")
        XCTAssertTrue(open(app), "Plain Team opens")
        ask("how do I change my search engine to duckduckgo", in: app)
        let card = app.descendants(matching: .any).matching(identifier: "team.place").matching(NSPredicate(format: "label BEGINSWITH 'Search Engine'")).firstMatch
        XCTAssertTrue(card.waitFor(timeout: 3), "the Search Engine card")
        tapOnceStill(card, in: app)
        let row = app.descendants(matching: .any)["settings.searchEngine"].firstMatch
        XCTAssertTrue(row.waitFor(timeout: 10), "Settings with its Search Engine row")
        XCTAssertTrue(row.isHittable, "the row is on screen")
        shot("team-place-opened")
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
        tapOnceStill(yes, in: app)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Plain Team, Answers with AI'")).firstMatch
            .waitFor(timeout: 5), "the header follows")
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
        tapOnceStill(send, in: app)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "can't be reached safely")).firstMatch.waitFor(timeout: 3),
                      "it says so")
        shot("team-untrusted")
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

    /// Taps `element` once the chat has stopped moving under it. After a question the field keeps
    /// the focus, and on the simulator the keyboard typing had hidden comes back up a moment
    /// after the answer arrives: the chat rises with it (as it should), and a tap read before the
    /// rise lands where the card was (a run of testAnUntrustedPlainTeamShowsPlainText tapped the
    /// empty space under Send to Abe). The keyboard is up, or never came, then the card is still.
    private func tapOnceStill(_ element: XCUIElement, in app: XCUIApplication) {
        _ = app.keyboards.firstMatch.waitFor(timeout: 2)
        XCTAssertTrue(element.waitForStableFrame(), "it comes to rest")
        element.tap()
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
