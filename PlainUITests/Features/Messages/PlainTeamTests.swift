#if DEBUG
import XCTest

/// Plain Team's chat on the made-up data (`-PlainMessagesDesign team`, `team-ai`,
/// `team-untrusted`, `team-device`; docs/research/team-friend-design.md §2): the labels, the
/// bylines, answers with their cards, Send to the Team, the device card, and a Plain
/// Team whose key is not the shipped one. Debug builds.
/// Captures and frame strips: `PlainTeamCaptureTests`.
@MainActor
final class PlainTeamTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    /// Every answer state at once: the header's line, the welcome and a reply with no byline, the
    /// automatic answers with theirs, a place card, the one-question form's two cards, a report
    /// card ready and one sent.
    func testTheChatShowsWhoWroteWhatAndItsCards() throws {
        let app = launch("team")
        XCTAssertTrue(open(app), "Plain Team opens")
        // The header's line is part of its title button's label.
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Plain Team, Answers with AI'")).firstMatch
            .waitFor(timeout: 5), "the header says the AI answers")
        // The welcome is the first message: the chat opens at the newest, so it is further up.
        let messages = app.descendants(matching: .any)["chat.messages"].firstMatch
        let welcome = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "this is Plain Team")).firstMatch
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

    /// After its chat is deleted, New Message offers Plain Team itself, never "Add @plain.team"
    /// (the live run of 2026-12-16 met the Add row), and a tap opens its chat again, empty.
    func testAfterADeleteNewMessageOffersPlainTeam() throws {
        let app = launch("team")
        XCTAssertTrue(open(app), "Plain Team opens")
        app.descendants(matching: .any).matching(identifier: "chat.title").firstMatch.tap()
        let more = app.buttons["chat.info.more"].firstMatch
        XCTAssertTrue(more.waitFor(timeout: 10), "Info's More")
        more.tap()
        let delete = app.buttons["Delete Conversation"].firstMatch
        XCTAssertTrue(delete.waitFor(timeout: 5), "Delete Conversation")
        delete.tap()
        let confirm = app.alerts.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Delete'")).firstMatch
        if confirm.waitFor(timeout: 5) { confirm.tap() } else {
            app.sheets.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Delete'")).firstMatch.tap()
        }
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        XCTAssertTrue(list.waitFor(timeout: 10), "back on the list")
        let teamRow = app.descendants(matching: .any).matching(identifier: "messages.row").matching(NSPredicate(format: "label BEGINSWITH 'Plain Team'")).firstMatch
        XCTAssertTrue(teamRow.waitForAbsence(timeout: 10), "the chat is gone")

        app.buttons["messages.new"].firstMatch.tap()
        let search = app.descendants(matching: .any)["messages.people.search"].firstMatch
        XCTAssertTrue(search.waitFor(timeout: 10), "New Message's search")
        search.tap()
        search.typeText("plain.team")
        let people = app.buttons.matching(identifier: "messages.people.row").matching(NSPredicate(format: "label CONTAINS 'Plain Team'"))
        let person = people.firstMatch
        XCTAssertTrue(person.waitFor(timeout: 5), "Plain Team, to message")
        XCTAssertEqual(people.count, 1, "once")
        XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Add @plain.team'")).firstMatch.exists, "never an Add row for it")
        shot("team-new-message")
        person.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 10), "its chat again")
        let title = app.descendants(matching: .any).matching(identifier: "chat.title").firstMatch
        XCTAssertTrue(title.waitFor(timeout: 5) && title.label.contains("Plain Team"), "Plain Team's chat: \(title.label)")
        let bubbles = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'chat.bubble'"))
        XCTAssertEqual(bubbles.count, 0, "empty: no message, the welcome included")
    }

    /// Blocked, Plain Team is as offline (lead, 2026-12-16): no question goes to the AI; a question
    /// gets the blocked line at once, and "tell the team" offers no Send to the Team.
    func testABlockedPlainTeamAnswersOnThePhone() throws {
        let app = launch("team-ai", extra: ["-PlainFixtureTeamBlocked"])
        XCTAssertTrue(open(app), "Plain Team opens")
        ask("how do I change my search engine to duckduckgo", in: app)
        let blocked = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'You blocked Plain Team'")).firstMatch
        XCTAssertTrue(blocked.waitFor(timeout: 3), "the blocked line, at once")
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "team.place").firstMatch.exists, "no answer of the phone's own")
        ask("tell Abe the share sheet is slow", in: app)
        XCTAssertFalse(app.buttons["team.report.send"].firstMatch.waitFor(timeout: 3), "no Send to the Team while blocked")
        let bylines = app.descendants(matching: .any).matching(identifier: "team.byline")
        XCTAssertFalse(bylines.matching(NSPredicate(format: "label == 'Automatic'")).firstMatch.exists, "no caption under the blocked line")
        shot("team-blocked")
    }

    /// A chat started again after a delete shows no welcome dots: its welcome came once.
    func testAChatStartedAgainHasNoWelcomeDots() throws {
        let app = launch("team")
        XCTAssertTrue(open(app), "Plain Team opens")
        app.descendants(matching: .any).matching(identifier: "chat.title").firstMatch.tap()
        let more = app.buttons["chat.info.more"].firstMatch
        XCTAssertTrue(more.waitFor(timeout: 10), "Info's More")
        more.tap()
        let delete = app.buttons["Delete Conversation"].firstMatch
        XCTAssertTrue(delete.waitFor(timeout: 5), "Delete Conversation")
        delete.tap()
        let confirm = app.alerts.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Delete'")).firstMatch
        if confirm.waitFor(timeout: 5) { confirm.tap() } else {
            app.sheets.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Delete'")).firstMatch.tap()
        }
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 10), "back on the list")
        app.buttons["messages.new"].firstMatch.tap()
        let search = app.descendants(matching: .any)["messages.people.search"].firstMatch
        XCTAssertTrue(search.waitFor(timeout: 10), "New Message's search")
        search.tap()
        search.typeText("plain.team")
        let person = app.buttons.matching(identifier: "messages.people.row").matching(NSPredicate(format: "label CONTAINS 'Plain Team'")).firstMatch
        XCTAssertTrue(person.waitFor(timeout: 5), "Plain Team, to message")
        person.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 10), "its chat again")
        XCTAssertFalse(app.descendants(matching: .any)["chat.typing"].firstMatch.waitFor(timeout: 3), "no welcome dots")
    }

    /// Plain Team is never offered for a group (New Group in New Message).
    func testANewGroupNeverOffersPlainTeam() throws {
        let app = launch("team")
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        XCTAssertTrue(list.waitFor(timeout: 30), "the list")
        if app.keyboards.firstMatch.exists { app.closeSearchSheet() }
        app.buttons["messages.new"].firstMatch.tap()
        // While its chat exists it is offered once for a new chat.
        let firstSearch = app.descendants(matching: .any)["messages.people.search"].firstMatch
        XCTAssertTrue(firstSearch.waitFor(timeout: 10), "the search")
        firstSearch.tap()
        firstSearch.typeText("plain")
        let teamRows = app.buttons.matching(identifier: "messages.people.row").matching(NSPredicate(format: "label CONTAINS 'Plain Team'"))
        XCTAssertTrue(teamRows.firstMatch.waitFor(timeout: 5), "Plain Team for a new chat")
        XCTAssertEqual(teamRows.count, 1, "once")
        firstSearch.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 5))
        let newGroup = app.buttons["messages.people.newGroup"].firstMatch
        XCTAssertTrue(newGroup.waitFor(timeout: 10), "New Group")
        newGroup.tap()
        let search = app.descendants(matching: .any)["messages.people.search"].firstMatch
        XCTAssertTrue(search.waitFor(timeout: 5), "the search")
        search.tap()
        search.typeText("plain")
        let rows = app.descendants(matching: .any).matching(identifier: "messages.people.row")
        XCTAssertFalse(rows.matching(NSPredicate(format: "label CONTAINS 'Plain Team'")).firstMatch.waitFor(timeout: 2), "no Plain Team in a group")
    }

    /// Every question goes to Plain Team's AI (owner, 2026-12-17): the typing dots, then its
    /// answer with the place's card and the AI byline. No help answer of the phone's own.
    func testAQuestionIsAnsweredByTheAIWithItsCard() throws {
        let app = launch("team")
        XCTAssertTrue(open(app), "Plain Team opens")
        let cards = app.descendants(matching: .any).matching(identifier: "team.place").matching(NSPredicate(format: "label BEGINSWITH 'AutoFill'"))
        let before = cards.count
        ask("where do I keep my cards", in: app)
        let answer = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "That's AutoFill.")).firstMatch
        XCTAssertTrue(answer.waitFor(timeout: 8), "the AI's answer")
        XCTAssertTrue(waitUntil(timeout: 3) { cards.count > before }, "its own card, under it")
        shot("team-answer")
    }

    /// No network: the unavailable line with Send to the Team, at once (owner's words, 2026-12-17).
    func testOfflineGetsTheUnavailableLineAndTheCard() throws {
        let app = launch("team-offline")
        XCTAssertTrue(open(app), "Plain Team opens")
        ask("how do I change my search engine to duckduckgo", in: app)
        let line = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Can't answer right now, sorry.")).firstMatch
        XCTAssertTrue(line.waitFor(timeout: 3), "the unavailable line")
        XCTAssertTrue(app.buttons["team.report.send"].firstMatch.waitFor(timeout: 3), "Send to the Team under it")
        let bylines = app.descendants(matching: .any).matching(identifier: "team.byline")
        XCTAssertFalse(bylines.matching(NSPredicate(format: "label == 'Automatic'")).firstMatch.exists, "no caption under the unavailable line")
        shot("team-unavailable")
    }

    /// A card's Open, tapped as a person taps it (no test hook): Settings rises over the chat with
    /// the card's row on screen. `HelpPlaceTests` cover every place through the hook.
    func testAPlaceCardOpensItsPlace() throws {
        let app = launch("team")
        XCTAssertTrue(open(app), "Plain Team opens")
        ask("where do I keep my cards", in: app)
        let answer = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "That's AutoFill.")).firstMatch
        XCTAssertTrue(answer.waitFor(timeout: 8), "the AI's answer")
        let cards = app.descendants(matching: .any).matching(identifier: "team.place").matching(NSPredicate(format: "label BEGINSWITH 'AutoFill'"))
        let card = cards.element(boundBy: cards.count - 1)
        tapOnceStill(card, in: app)
        let row = app.descendants(matching: .any)["settings.autoFill"].firstMatch
        XCTAssertTrue(row.waitFor(timeout: 10), "Settings with its AutoFill row")
        XCTAssertTrue(row.isHittable, "the row is on screen")
        shot("team-place-opened")
    }

    /// Send to the Team: the card's button, then "Sent" once taken, and the assistant says so.
    func testSendToTeam() throws {
        let app = launch("team")
        XCTAssertTrue(open(app), "Plain Team opens")
        let send = app.buttons["team.report.send"].firstMatch
        XCTAssertTrue(send.waitFor(timeout: 5), "the ready card")
        send.tap()
        let line = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Done, I've shared it with the team")).element(boundBy: 1)
        // In a narrow pane (the Duo's side pane) the new line lands below the fold: scroll to it.
        let messages = app.descendants(matching: .any)["chat.messages"].firstMatch
        var came = line.waitFor(timeout: 3)
        for _ in 0..<4 where !came {
            messages.swipeUp()
            came = line.waitFor(timeout: 2)
        }
        // The picture first: it shows the state after the tap whether or not the line came.
        shot("team-sent")
        XCTAssertTrue(came, "the second Sent line")
    }

    /// Plain Team asks for the device details (docs/research/team-assistant-next.md §2): the card
    /// shows the fixed ask and every row that would go; Share folds it to "Shared" and the answer
    /// follows. An earlier ask answered Not Now shows as "Not shared".
    func testTheDeviceCardSharesWhatItShowsAndFolds() throws {
        let app = launch("team-device")
        XCTAssertTrue(open(app), "Plain Team opens")
        let state = app.descendants(matching: .any).matching(identifier: "team.device.state")
        XCTAssertTrue(reveal(state.matching(NSPredicate(format: "label == 'Not shared'")).firstMatch, in: app, timeout: 5), "the earlier Not Now")
        ask("can I save my card on this version", in: app)
        let share = app.buttons["team.device.share"].firstMatch
        XCTAssertTrue(share.waitFor(timeout: 5), "the device card")
        XCTAssertTrue(app.buttons["team.device.notNow"].firstMatch.exists, "Not Now beside Share")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Can I see these?")).firstMatch.exists,
                      "the fixed ask")
        let rows = app.descendants(matching: .any).matching(identifier: "team.device.row")
        XCTAssertTrue(rows.matching(NSPredicate(format: "label BEGINSWITH 'Plain '")).firstMatch.exists, "the version row")
        XCTAssertTrue(rows.matching(NSPredicate(format: "label BEGINSWITH 'iOS '")).firstMatch.exists, "the iOS row")
        XCTAssertTrue(rows.matching(NSPredicate(format: "label == 'iPhone 17 Pro'")).firstMatch.exists, "the exact model")
        XCTAssertTrue(rows.matching(NSPredicate(format: "label == 'English'")).firstMatch.exists, "the language")
        let note = app.descendants(matching: .any).matching(identifier: "team.device.note").firstMatch
        XCTAssertEqual(note.label, "Goes to Plain's AI for today's answers.", "where the details go (A8)")
        XCTAssertTrue(rows.firstMatch.frame.minY < note.frame.minY && note.frame.maxY <= share.frame.minY + 1, "under the details, above the buttons")
        shot("team-device-card")
        tapOnceStill(share, in: app)
        XCTAssertTrue(state.matching(NSPredicate(format: "label == 'Shared'")).firstMatch.waitFor(timeout: 5), "it folds to Shared")
        XCTAssertFalse(app.buttons["team.device.share"].firstMatch.isHittable, "no second Share")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "That's AutoFill.")).firstMatch.waitFor(timeout: 5),
                      "the answer follows")
        shot("team-device-shared")
    }

    /// Plain Team's key is not the shipped one: its labels, the changed-key notice, and Send to Abe
    /// sends nothing.
    func testAnUntrustedPlainTeamShowsPlainText() throws {
        let app = launch("team-untrusted")
        XCTAssertTrue(open(app), "Plain Team opens")
        // Labels never depend on trust (lead, 2026-12-16); the chat carries the changed-key notice.
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "team.byline").matching(NSPredicate(format: "label == 'Automatic'"))
            .firstMatch.waitFor(timeout: 3), "an automatic line keeps its label")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Plain Team's key changed.")).firstMatch.exists,
                      "the changed-key notice")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "team.byline").matching(NSPredicate(format: "label == 'Not verified'"))
            .firstMatch.exists, "the welcome says it is not verified")
        // Nothing that cannot work is offered: no Send to Abe card, the line that says why.
        ask("tell Abe the share sheet is slow", in: app)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "reach Plain Team safely")).firstMatch.waitFor(timeout: 3),
                      "it says so")
        XCTAssertFalse(app.buttons["team.report.send"].firstMatch.exists, "no Send to Abe")
        shot("team-untrusted")
    }

    /// The help chat's gallery has one kind, Links (lead, 2026-12-15): its heading over the links
    /// it has, and nothing at all while it has none; never a one-segment switcher.
    func testInfoShowsLinksAlone() throws {
        // No links: no switcher, no heading, no empty line (design lead, 2026-12-15).
        let app = launch("team")
        XCTAssertTrue(open(app), "Plain Team opens")
        let title = app.descendants(matching: .any).matching(identifier: "chat.title").firstMatch
        XCTAssertTrue(title.waitFor(timeout: 5), "the title")
        title.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat.info.list"].firstMatch.waitFor(timeout: 10), "Info shows")
        XCTAssertFalse(app.segmentedControls["chat.gallery.tabs"].firstMatch.exists, "no switcher")
        XCTAssertFalse(app.descendants(matching: .any)["chat.gallery.heading"].firstMatch.exists, "no heading")
        XCTAssertFalse(app.staticTexts["No links"].exists, "no empty line")
        app.terminate()
        // A link: the Links heading, still no switcher.
        let linked = launch("team", extra: ["-PlainFixtureTeamLink"])
        XCTAssertTrue(open(linked), "Plain Team opens")
        let linkedTitle = linked.descendants(matching: .any).matching(identifier: "chat.title").firstMatch
        XCTAssertTrue(linkedTitle.waitFor(timeout: 5), "the title")
        linkedTitle.tap()
        let heading = linked.descendants(matching: .any)["chat.gallery.heading"].firstMatch
        XCTAssertTrue(heading.waitFor(timeout: 10), "the Links heading")
        XCTAssertEqual(heading.label, "Links")
        XCTAssertFalse(linked.segmentedControls["chat.gallery.tabs"].firstMatch.exists, "no switcher")
    }

    // MARK: The AI card (team-ai-consent, 2026-12-20)

    /// An account that never answered: the first question shows the card and waits on it. Nothing
    /// is answered until a choice; VoiceOver reads the card top to bottom.
    func testTheFirstQuestionShowsTheAICardAndWaits() throws {
        let app = launch("team-ai")
        XCTAssertTrue(open(app), "Plain Team opens")
        ask("where do I keep my cards", in: app)
        let title = element("team.ai.title", in: app)
        XCTAssertTrue(title.waitFor(timeout: 8), "the card")
        XCTAssertEqual(title.label, "Answer with Plain's AI?")
        let body = element("team.ai.body", in: app), privacy = element("team.ai.privacy", in: app)
        let notNow = app.buttons["team.ai.notNow"].firstMatch, allow = app.buttons["team.ai.allow"].firstMatch
        XCTAssertTrue(body.exists && privacy.exists && notNow.exists && allow.exists, "the card's parts")
        XCTAssertTrue(title.frame.minY < body.frame.minY && body.frame.minY < privacy.frame.minY && privacy.frame.minY < notNow.frame.minY,
                      "title, body, link, then the buttons")
        // Side by side: Not Now, then Allow. Stacked where they don't fit (a narrow pane, large
        // text): Allow on top, the system's order for a stacked pair.
        let sideBySide = abs(notNow.frame.midY - allow.frame.midY) < 4
        XCTAssertTrue(sideBySide ? notNow.frame.minX < allow.frame.minX : allow.frame.minY < notNow.frame.minY, "the buttons' order")
        XCTAssertFalse(answer(app).waitFor(timeout: 2), "nothing answered before a choice")
        XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Plain Team, Automatic answers'")).firstMatch.exists,
                       "no line under the name before a choice")
        shot("team-ai-card")
    }

    /// Allow: the card folds to its line and the question goes to Plain's AI.
    func testAllowSendsTheQuestionToPlainsAI() throws {
        let app = launch("team-ai")
        XCTAssertTrue(open(app), "Plain Team opens")
        ask("where do I keep my cards", in: app)
        let allow = app.buttons["team.ai.allow"].firstMatch
        XCTAssertTrue(allow.waitFor(timeout: 8), "the card")
        tapOnceStill(allow, in: app)
        XCTAssertTrue(reveal(answer(app), in: app, timeout: 8), "the AI's answer")
        let line = element("team.ai.state", in: app)
        XCTAssertTrue(reveal(line, in: app), "the folded line")
        XCTAssertEqual(line.label, "Answers from Plain's AI")
        XCTAssertFalse(app.buttons["team.ai.allow"].firstMatch.exists, "the card folded")
        // The card is not shown again.
        ask("and where is my history", in: app)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Type in Search")).firstMatch
            .waitFor(timeout: 8), "the second answer")
        XCTAssertFalse(element("team.ai.title", in: app).exists, "no second card")
        shot("team-ai-allowed")
    }

    /// Not Now: the card folds to "Automatic answers", and the question gets the automatic answer.
    func testNotNowGivesTheAutomaticAnswers() throws {
        let app = launch("team-ai")
        XCTAssertTrue(open(app), "Plain Team opens")
        ask("where do I keep my cards", in: app)
        let notNow = app.buttons["team.ai.notNow"].firstMatch
        XCTAssertTrue(notNow.waitFor(timeout: 8), "the card")
        tapOnceStill(notNow, in: app)
        let line = element("team.ai.state", in: app)
        XCTAssertTrue(reveal(line, in: app), "the folded line")
        XCTAssertEqual(line.label, "Automatic answers")
        let bylines = app.descendants(matching: .any).matching(identifier: "team.byline")
        XCTAssertTrue(bylines.matching(NSPredicate(format: "label == 'Automatic'")).firstMatch.waitFor(timeout: 5), "an automatic answer")
        XCTAssertFalse(answer(app).exists, "nothing from Plain's AI")
        shot("team-ai-not-now")
    }

    /// Allowed, then turned off (owner, 2026-12-27): a tap on "Answers from Plain's AI" opens the
    /// same card; Not Now there, and the next question gets an automatic answer.
    func testTheAllowedLineTurnsItOff() throws {
        let app = launch("team-ai")
        XCTAssertTrue(open(app), "Plain Team opens")
        ask("where do I keep my cards", in: app)
        let allow = app.buttons["team.ai.allow"].firstMatch
        XCTAssertTrue(allow.waitFor(timeout: 8), "the card")
        tapOnceStill(allow, in: app)
        XCTAssertTrue(reveal(answer(app), in: app, timeout: 8), "the AI's answer")
        let line = app.buttons["team.ai.state"].firstMatch
        XCTAssertTrue(reveal(line, in: app), "the folded line, a button")
        tapOnceStill(line, in: app)
        let notNow = app.buttons["team.ai.notNow"].firstMatch
        XCTAssertTrue(notNow.waitFor(timeout: 8), "the card again")
        assertTheCardShows(in: app)
        shot("team-ai-on-reopened")
        tapOnceStill(notNow, in: app)
        XCTAssertTrue(reveal(line, in: app), "the folded line")
        XCTAssertEqual(line.label, "Automatic answers")
        ask("and where is my history", in: app)
        let bylines = app.descendants(matching: .any).matching(identifier: "team.byline")
        XCTAssertTrue(bylines.matching(NSPredicate(format: "label == 'Automatic'")).firstMatch.waitFor(timeout: 8), "an automatic answer")
        shot("team-ai-turned-off")
    }

    /// Declined, then allow later (owner, 2026-12-20): a tap on "Automatic answers" opens the same
    /// card; Allow there, and the next question goes to Plain's AI.
    func testDeclinedThenAllowLater() throws {
        let app = launch("team-ai")
        XCTAssertTrue(open(app), "Plain Team opens")
        ask("how do I zoom", in: app)
        let notNow = app.buttons["team.ai.notNow"].firstMatch
        XCTAssertTrue(notNow.waitFor(timeout: 8), "the card")
        tapOnceStill(notNow, in: app)
        let line = element("team.ai.state", in: app)
        XCTAssertTrue(reveal(line, in: app), "the folded line")
        tapOnceStill(line, in: app)
        let allow = app.buttons["team.ai.allow"].firstMatch
        XCTAssertTrue(allow.waitFor(timeout: 3), "the card again")
        assertTheCardShows(in: app)
        shot("team-ai-reopened")
        tapOnceStill(allow, in: app)
        let allowed = app.descendants(matching: .any).matching(identifier: "team.ai.state").matching(NSPredicate(format: "label == %@", "Answers from Plain's AI")).firstMatch
        XCTAssertTrue(reveal(allowed, in: app), "allowed")
        ask("where do I keep my cards", in: app)
        XCTAssertTrue(answer(app).waitFor(timeout: 8), "the AI's answer")
        XCTAssertFalse(element("team.ai.title", in: app).exists, "no card")
    }

    /// The account answered on another device (or before a reinstall): no card.
    func testAnAccountThatAllowedSeesNoCard() throws {
        let app = launch("team-ai", extra: ["-PlainFixtureTeamAccountChoice", "yes"])
        XCTAssertTrue(open(app), "Plain Team opens")
        ask("where do I keep my cards", in: app)
        XCTAssertTrue(answer(app).waitFor(timeout: 8), "the AI's answer")
        XCTAssertFalse(element("team.ai.title", in: app).exists, "no card")
    }

    /// On a short chat (the Duo's side pane with the keyboard up) the line may sit above what
    /// shows: the chat scrolls back to it.
    /// On the simulator the keyboard typing hid comes back up as the card folds, and the chat can
    /// stop following the newest: Jump to Latest brings it, as a person would tap it.
    private func reveal(_ element: XCUIElement, in app: XCUIApplication, timeout: TimeInterval = 3) -> Bool {
        if element.waitFor(timeout: timeout) { return true }
        let jump = app.descendants(matching: .any)["chat.jump"].firstMatch
        if jump.exists, jump.isHittable {
            jump.tap()
            if element.waitFor(timeout: 3) { return true }
        }
        let chat = app.descendants(matching: .any)["chat.conversation"].firstMatch
        // Slowly: at the largest text a fast swipe throws the history past a one-line row.
        for _ in 0..<8 where !element.exists {
            chat.swipeDown(velocity: .slow)
            pause(0.5)
        }
        return element.exists
    }

    /// The card its folded line opened, at rest: whole where the chat has the room, else its top just
    /// below the header, so what it asks is always read first (owner, 2026-12-27).
    private func assertTheCardShows(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let title = element("team.ai.title", in: app)
        XCTAssertTrue(title.waitFor(timeout: 3), "the card's title", file: file, line: line)
        // The keyboard may leave with it (`teamAICardMayNeedTheRoom`).
        let chat = app.descendants(matching: .any)["chat.messages"].firstMatch
        XCTAssertTrue(chat.waitForStableFrame(), "the chat at rest", file: file, line: line)
        XCTAssertTrue(title.waitForStableFrame(), "the card at rest", file: file, line: line)
        let room = chat.frame.insetBy(dx: -1, dy: -1)
        let buttons = app.buttons["team.ai.notNow"].firstMatch.frame.union(app.buttons["team.ai.allow"].firstMatch.frame)
        let card = title.frame.union(buttons)
        let seen = "title \(title.frame), buttons \(buttons), chat \(chat.frame)"
        XCTAssertTrue(room.contains(title.frame), "the title is in sight: \(seen)", file: file, line: line)
        // The card's own margins and the line above it, over the title and under the buttons.
        let margins: CGFloat = 64
        if card.height + margins <= room.height {
            XCTAssertTrue(room.contains(card), "the whole card: \(seen)", file: file, line: line)
        } else if !room.contains(card) {
            XCTAssertLessThan(title.frame.minY - room.minY, margins, "its top just below the header: \(seen)", file: file, line: line)
        }
    }

    private func element(_ id: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func answer(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "That's AutoFill.")).firstMatch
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
