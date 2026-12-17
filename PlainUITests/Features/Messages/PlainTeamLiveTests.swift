#if DEBUG
import XCTest

/// Plain Team end to end against the DEV server and its real bot (build/plain-team-e2e/plan.md):
/// a fresh account, the welcome without a push, the phone's answer, the consent card, an AI
/// answer, a place, Send to Abe and his reply, AI Answers off, delete and after, block, Spanish,
/// no network, a wrong anchor, the share sheet, and a Messages list already open when the thread
/// comes. Fixtures never: the app's real engine, the dev server, the bot.
///
/// Runs only when the run gives it what it needs, through the runner's environment
/// (`TEST_RUNNER_…`, never a file): `PLAIN_TEAM_ANCHOR` (`dev:<account id>:<account key>` of the
/// dev Plain Team account), `PLAIN_DEV_AUTH_SECRET` (the dev sign-in), `PLAIN_TEAM_RUN` (a short
/// unique tag for the run's accounts). Each step prints one `TEAME2E <step> …` line and attaches
/// its pictures. Steps that need the bot's side (Abe's reply, the thread for an existing account)
/// print what the host step needs and wait for it. Every account is isolated (in memory or the run's
/// own store): the phone's Plain Dev account is never touched.
@MainActor
final class PlainTeamLiveTests: XCTestCase {
    private var env: [String: String] { ProcessInfo.processInfo.environment }

    override func setUp() async throws {
        try XCTSkipUnless(
            (env["PLAIN_TEAM_ANCHOR"] ?? "").hasPrefix("dev:") && !(env["PLAIN_DEV_AUTH_SECRET"] ?? "").isEmpty
                && !(env["PLAIN_TEAM_RUN"] ?? "").isEmpty,
            "the Plain Team run needs PLAIN_TEAM_ANCHOR, PLAIN_DEV_AUTH_SECRET and PLAIN_TEAM_RUN (build/plain-team-e2e/plan.md)"
        )
        continueAfterFailure = false
    }

    // MARK: The run

    /// Steps 1 to 10, 12 and 14 on one fresh account.
    func testOneAccountFromSignUpToBlock() throws {
        let handle = account("a")
        let app = launch(handle)
        signUp(app, handle: handle)

        // 2. The welcome, without a push: a Plain Team row with its unread dot, seconds after sign-up,
        // in the list already open (the thread comes after the list, without a restart: the case of
        // every account that had the app open before Plain Team).
        let row = plainTeamRow(app)
        let started = Date()
        XCTAssertTrue(row.waitFor(timeout: 60), "the Plain Team thread arrives")
        note("welcome", "after=\(Int(Date().timeIntervalSince(started)))s row=\(row.label)")
        shot("02-list-with-welcome")
        XCTAssertTrue(open(app), "Plain Team opens")
        let welcome = text(containing: "I made Plain", in: app)
        XCTAssertTrue(welcome.waitFor(timeout: 10), "the welcome")
        // Abe's welcome carries no label, from the first frame (the trust is known before it).
        shot("02-welcome-first-moment")
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "team.byline").matching(NSPredicate(format: "label == 'Not verified'"))
            .firstMatch.exists, "trusted: nothing says not verified")
        shot("02-welcome")

        // 3-4. The first question once AI answers are offered: the consent card holds it before
        // anything is sent, whatever the phone could answer (design §10.5; dry pass 2 found the
        // run's old order wrong, not the app).
        ask("why does a site look different in reader view than on my laptop", in: app)
        let yes = app.buttons["team.consent.yes"].firstMatch
        XCTAssertTrue(yes.waitFor(timeout: 10), "the consent card (cloud answers offered by the dev server)")
        shot("04-consent-card")
        tapStill(yes, in: app)

        // 5. The AI's answer, within the wait; or the phone's, if the bot is late.
        let aiByline = app.descendants(matching: .any).matching(identifier: "team.byline").matching(NSPredicate(format: "label == 'AI'")).firstMatch
        let tapped = Date()
        let cameFromAI = aiByline.waitFor(timeout: 12)
        note("ai-answer", "ai=\(cameFromAI) after=\(String(format: "%.1f", Date().timeIntervalSince(tapped)))s")
        shot("05-ai-answer")
        XCTAssertTrue(cameFromAI, "an AI answer within the 9 s wait")

        // 7. Send to Abe, and his reply with no byline (his name in the bot's mark).
        let subject = "E2E \(run) report"
        ask("tell Abe the \(subject) needs a reply", in: app)
        let send = app.buttons["team.report.send"].firstMatch
        XCTAssertTrue(send.waitFor(timeout: 10), "the report card")
        tapStill(send, in: app)
        let sent = app.descendants(matching: .any)["team.report.state"].firstMatch
        XCTAssertTrue(sent.waitFor(timeout: 30), "the report shows Sent (the server took it)")
        note("report", "subject=\(subject) state=\(sent.label) handle=\(handle)")
        // On a line of its own, for the lead who replies as Abe (`plain-team feedback reply`), with
        // the run's tag in the words.
        print("PLAINTEAM-REPORT \(subject) handle=\(handle) reply-with=\(run)")
        shot("07-report-sent")
        // Abe's reply: a message from Plain Team with the run's tag, never the report card (its
        // quote carries the tag too) nor the person's own words (Codex, 2026-12-16).
        let reply = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == 'chat.bubble.theirs' AND label CONTAINS %@ AND NOT (label CONTAINS[c] 'tell Abe')", run
        )).firstMatch
        XCTAssertTrue(reply.waitFor(timeout: 180), "Abe's reply comes back (the lead replies, words with \(run))")
        shot("07-abe-reply")

        // 8 and 3. AI Answers off: the next question is the phone's, at once, with its place; no
        // dots, no consent card.
        openInfo(app)
        let aiSwitch = app.switches["chat.info.aiAnswers"].firstMatch
        XCTAssertTrue(aiSwitch.waitFor(timeout: 5), "AI Answers in Info")
        // The switch itself: a tap on the row's words does not flip a toggle in a list (as in
        // Settings), and the live run tapped the row's middle.
        if (aiSwitch.value as? String) == "1" { aiSwitch.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap() }
        XCTAssertTrue(waitUntil(timeout: 3) { (aiSwitch.value as? String) == "0" }, "AI Answers is off")
        shot("08-ai-answers-off")
        closeInfo(app)
        ask("how do I change my search engine", in: app)
        let searchCard = place("Search Engine", in: app)
        XCTAssertTrue(searchCard.waitFor(timeout: 3), "answered on the phone at once, with the Search Engine card")
        XCTAssertFalse(app.buttons["team.consent.yes"].firstMatch.exists, "no consent card")
        note("phone-answer", "card=\(searchCard.label)")
        shot("03-phone-answer")

        // 6. A place card opens its place (Settings › Search Engine), and Done comes back here.
        tapStill(searchCard, in: app)
        let searchRow = app.descendants(matching: .any)["settings.searchEngine"].firstMatch
        XCTAssertTrue(searchRow.waitFor(timeout: 10), "Settings with its Search Engine row")
        shot("06-place-opened")
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 10), "back in the chat")

        // 12. No network: a question still gets the phone's answer at once; a report waits, then goes.
        offline(true, in: app)
        ask("how do I clear my history", in: app)
        XCTAssertTrue(place("Clear History", in: app).waitFor(timeout: 5), "answered on the phone with no network")
        ask("tell Abe the offline report from \(run)", in: app)
        let offlineSend = app.buttons["team.report.send"].firstMatch
        XCTAssertTrue(offlineSend.waitFor(timeout: 10))
        tapStill(offlineSend, in: app)
        shot("12-offline")
        // On its way the card says nothing and offers nothing (the chat's line says there is no
        // network): no Send to Abe, and not Sent.
        let sentLabel = app.descendants(matching: .any).matching(identifier: "team.report.state").matching(NSPredicate(format: "label == 'Sent'"))
        let sentBefore = sentLabel.count
        XCTAssertTrue(waitUntil(timeout: 5) { !offlineSend.exists }, "the report waits: no Send to Abe")
        XCTAssertEqual(sentLabel.count, sentBefore, "not Sent while offline")
        offline(false, in: app)
        XCTAssertTrue(waitUntil(timeout: 60) { sentLabel.count == sentBefore + 1 }, "back online, it goes: Sent")
        shot("12-back-online")

        // 14. The share sheet never lists Plain Team: not checked in this run (Handoff's targets
        // and their tests cover it); nothing here claims it.

        // 9. Delete the chat; the way back is `plain.team` in New Message, empty.
        // Delete is in Info's More menu (the header's ellipsis), not a row.
        openInfo(app)
        let moreForDelete = app.buttons["chat.info.more"].firstMatch
        XCTAssertTrue(moreForDelete.waitFor(timeout: 5), "Info's More")
        moreForDelete.tap()
        // A menu's item keeps its label, not its identifier.
        let delete = app.buttons["Delete Conversation"].firstMatch
        XCTAssertTrue(delete.waitFor(timeout: 5), "Delete Conversation")
        delete.tap()
        let confirm = app.alerts.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Delete'")).firstMatch
        if confirm.waitFor(timeout: 5) { confirm.tap() } else {
            app.sheets.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Delete'")).firstMatch.tap()
        }
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 10), "back on the list")
        XCTAssertTrue(plainTeamRow(app).waitForAbsence(timeout: 10), "the chat is gone")
        shot("09-deleted")
        app.buttons["messages.new"].firstMatch.tap()
        let search = app.descendants(matching: .any)["messages.people.search"].firstMatch
        XCTAssertTrue(search.waitFor(timeout: 10), "New Message's search")
        search.tap()
        search.typeText("plain.team")
        let found = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Plain Team'")).firstMatch
        XCTAssertTrue(found.waitFor(timeout: 15), "Plain Team in New Message")
        found.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 10), "the chat again")
        XCTAssertFalse(text(containing: "I made Plain", in: app).exists, "empty: the welcome does not come back")
        XCTAssertFalse(app.descendants(matching: .any)["chat.typing"].firstMatch.waitFor(timeout: 3), "no welcome dots: its welcome came once")
        shot("09-back-empty")

        // 10. Block: sends stop; the phone still answers.
        openInfo(app)
        let more = app.buttons["chat.info.more"].firstMatch
        if more.waitFor(timeout: 3) { more.tap() }
        let block = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Block'")).firstMatch
        XCTAssertTrue(block.waitFor(timeout: 5), "Block")
        block.tap()
        let confirmBlock = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Block'")).firstMatch
        if confirmBlock.waitFor(timeout: 3) { confirmBlock.tap() }
        shot("10-blocked")
        // Blocked: the chat's menu now offers Unblock.
        if more.waitFor(timeout: 3) { more.tap() }
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Unblock'")).firstMatch.waitFor(timeout: 5), "blocked: Unblock offered")
        // The menu closes with a tap in the sheet's empty lower part (its title lies under the
        // menu's Report item).
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)).tap()
        closeInfo(app)
        ask("how do I change my search engine", in: app)
        XCTAssertTrue(place("Search Engine", in: app).waitFor(timeout: 3), "the phone still answers while blocked")
        shot("10-answer-while-blocked")
    }

    /// Step 11: Spanish, once, on its own account.
    func testSpanish() throws {
        let handle = account("es")
        let app = launch(handle, extra: ["-AppleLanguages", "(es)", "-AppleLocale", "es_ES"])
        signUp(app, handle: handle)
        XCTAssertTrue(plainTeamRow(app).waitFor(timeout: 60), "the Plain Team thread arrives")
        // The welcome in the app's language, in the row and in the chat (owner, 2026-12-16).
        XCTAssertTrue(waitUntil(timeout: 10) { plainTeamRow(app).label.contains("Hola, soy Abe") }, "the row's welcome in Spanish: \(plainTeamRow(app).label)")
        XCTAssertTrue(open(app), "Plain Team opens")
        XCTAssertTrue(text(containing: "Hola, soy Abe", in: app).waitFor(timeout: 10), "the welcome in Spanish")
        XCTAssertFalse(text(containing: "I made Plain", in: app).exists, "not the English")
        shot("11-es-welcome")
        ask("¿cómo cambio el buscador?", in: app)
        // The first question meets the consent card (§10.5); No Thanks answers it on the phone.
        let no = app.buttons["team.consent.no"].firstMatch
        XCTAssertTrue(no.waitFor(timeout: 10), "the consent card")
        shot("11-es-consent")
        tapStill(no, in: app)
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "team.place").firstMatch.waitFor(timeout: 5), "an answer with its card")
        shot("11-es-answer")
        note("spanish", "done")
    }

    /// Step 13: a wrong anchor key fails closed: plain text, no card or byline, nothing sent.
    func testAWrongAnchorFailsClosed() throws {
        let handle = account("key")
        let parts = (env["PLAIN_TEAM_ANCHOR"] ?? "").split(separator: ":").map(String.init)
        let wrong = "dev:\(parts.count > 1 ? parts[1] : ""):AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
        let app = launch(handle, anchor: wrong)
        signUp(app, handle: handle)
        XCTAssertTrue(plainTeamRow(app).waitFor(timeout: 60), "the thread arrives")
        XCTAssertTrue(open(app), "Plain Team opens")
        // Not trusted (lead, 2026-12-16): the changed-key notice, "Not verified" under what would read
        // as Abe's, no cards, and no Send to Abe offered.
        XCTAssertTrue(text(containing: "Plain Team's key changed.", in: app).waitFor(timeout: 5), "the changed-key notice")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "team.byline").matching(NSPredicate(format: "label == 'Not verified'"))
            .firstMatch.exists, "the welcome says it is not verified")
        // The changed-key notice says it already: the answer to the question must be a new line.
        let safely = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "reach Plain Team safely"))
        let before = safely.count
        ask("tell Abe the wrong key run \(run)", in: app)
        XCTAssertTrue(waitUntil(timeout: 5) { safely.count > before }, "it says so again, for the question; nothing offered, nothing sent")
        XCTAssertFalse(app.buttons["team.report.send"].firstMatch.exists, "no Send to Abe")
        shot("13-fails-closed")
    }

    /// The extra step: an account whose Messages list is open before Plain Team's thread exists
    /// (every TestFlight user today) gets the thread in the open list, without a restart. The host
    /// step makes the thread for the account the test prints (`plain-server team backfill
    /// --account`), with the run's sign-up friendship off.
    func testAnOpenListGetsTheThreadWithoutARestart() throws {
        let handle = account("open")
        let app = launch(handle)
        signUp(app, handle: handle)
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        XCTAssertTrue(list.waitFor(timeout: 30), "the list is open")
        XCTAssertFalse(plainTeamRow(app).exists, "no thread yet: the run's account has none before the host step")
        note("open-list", "handle=\(handle) — host step: make the thread for this account now")
        shot("open-list-before")
        let row = plainTeamRow(app)
        XCTAssertTrue(row.waitFor(timeout: 900), "the thread appears in the open list, no restart")
        note("open-list", "appeared row=\(row.label)")
        shot("open-list-after")
    }

    // MARK: Helpers

    private var run: String { env["PLAIN_TEAM_RUN"] ?? "run" }

    private func account(_ role: String) -> String { "e2e\(run)\(role)".lowercased().filter { $0.isLetter || $0.isNumber || $0 == "_" } }

    private func launch(_ handle: String, anchor: String? = nil, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainDevAccount", handle, "-PlainTeamAnchor", anchor ?? (env["PLAIN_TEAM_ANCHOR"] ?? ""), "-PlainOfflineSwitch", "-PlainTouchLog"] + extra
        app.launchEnvironment["PLAIN_DEV_AUTH_SECRET"] = env["PLAIN_DEV_AUTH_SECRET"]
        app.launch()
        return app
    }

    /// Signed out: Messages opens the Passport's sign-in; Test Sign-In, then the name and handle.
    private func signUp(_ app: XCUIApplication, handle: String) {
        let field = app.textFields["searchField"]
        if field.waitFor(timeout: 15), field.hasKeyboardFocus { app.closeSearchSheet() }
        let messages = app.buttons["bar.messages"].firstMatch
        XCTAssertTrue(messages.waitFor(timeout: 5), "Messages in the bar")
        messages.tap()
        let testSignIn = app.buttons["passportTestSignIn"].firstMatch
        for _ in 0..<6 where !testSignIn.waitFor(timeout: 2) { app.descendants(matching: .any)["passport"].firstMatch.swipeUp() }
        XCTAssertTrue(testSignIn.exists, "Test Sign-In")
        testSignIn.tap()
        let handleField = app.textFields["passportHandleField"].firstMatch
        XCTAssertTrue(handleField.waitFor(timeout: 30), "the profile step")
        let nameField = app.textFields["passportNameField"].firstMatch
        if nameField.exists {
            nameField.tap()
            if waitUntil(timeout: 2, { nameField.hasKeyboardFocus }) { nameField.typeText("E2E Tester") }
        }
        for _ in 0..<5 where !handleField.hasKeyboardFocus {
            handleField.tap()
            _ = waitUntil(timeout: 2) { handleField.hasKeyboardFocus }
        }
        if let typed = handleField.value as? String, !typed.isEmpty, typed != "username" {
            handleField.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: typed.count + 2))
        }
        handleField.typeText(handle)
        let next = app.buttons["passportHandleContinue"].firstMatch
        XCTAssertTrue(waitUntil(timeout: 20) { next.isEnabled }, "the handle is free")
        for _ in 0..<4 where handleField.exists {
            if next.exists, next.isHittable { next.tap() } else { handleField.typeText("\n") }
            _ = handleField.waitForAbsence(timeout: 8)
        }
        XCTAssertFalse(handleField.exists, "signed up")
        note("signed-up", "handle=\(handle)")
        shot("01-signed-up")
    }

    private func plainTeamRow(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier IN %@", ["messages.pinned", "messages.row"]))
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Plain Team")).firstMatch
    }

    private func open(_ app: XCUIApplication) -> Bool {
        let row = plainTeamRow(app)
        guard row.waitFor(timeout: 30) else { return false }
        // Messages says when taps reach it (`settled`); while it still slides in, a tap is let
        // go by design (lead, 2026-12-16), so the test waits for the app's signal, never a time.
        let surface = app.descendants(matching: .any)["messages"].firstMatch
        XCTAssertTrue(waitUntil(timeout: 5) { (surface.value as? String) == "settled" }, "Messages settled: \(String(describing: surface.value))")
        row.tap()
        let chat = app.descendants(matching: .any)["chat.conversation"].firstMatch
        if chat.waitFor(timeout: 5) { return true }
        // A tap after Messages settled must open it: a lost one fails the run (the second tap
        // only shows whether the chat opens at all).
        XCTFail("the first tap on Plain Team's row opened nothing, after Messages settled")
        note("open-retap", "first tap opened nothing")
        if row.exists { row.tap() }
        if chat.waitFor(timeout: 5) { return true }
        // Not open: what covers the row, for the run's report.
        shot("open-failed")
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = "team-e2e-open-failed-tree"
        tree.lifetime = .keepAlways
        add(tree)
        note("open-failed", "hittable=\(row.isHittable) frame=\(row.frame)")
        return false
    }

    private func ask(_ text: String, in app: XCUIApplication) {
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 5), "the field")
        field.tap()
        field.typeText(text)
        app.buttons["chat.composer.send"].firstMatch.tap()
    }

    private func place(_ title: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "team.place").matching(NSPredicate(format: "label BEGINSWITH %@", title)).element(boundBy: 0)
    }

    private func text(containing words: String, in app: XCUIApplication, excludingOwn: Bool = false) -> XCUIElement {
        let match = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", words))
        return excludingOwn ? match.matching(NSPredicate(format: "NOT (identifier BEGINSWITH 'chat.bubble.own')")).firstMatch : match.firstMatch
    }

    private func openInfo(_ app: XCUIApplication) {
        let title = app.descendants(matching: .any).matching(identifier: "chat.title").firstMatch
        XCTAssertTrue(title.waitFor(timeout: 5), "the title")
        title.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat.info.list"].firstMatch.waitFor(timeout: 10), "Info")
    }

    private func closeInfo(_ app: XCUIApplication) {
        let done = app.buttons["Done"].firstMatch
        if done.waitFor(timeout: 3) { done.tap() } else { app.navigationBars.buttons.firstMatch.tap() }
    }

    /// The app's offline switch (`-PlainOfflineSwitch`, the `debug.offline` button).
    private func offline(_ on: Bool, in app: XCUIApplication) {
        let button = app.buttons["debug.offline"].firstMatch
        XCTAssertTrue(button.waitFor(timeout: 5), "the offline switch")
        if (button.value as? String) != (on ? "offline" : "online") { button.tap() }
        XCTAssertTrue(waitUntil(timeout: 3) { (button.value as? String) == (on ? "offline" : "online") }, "the switch flipped")
        note("network", on ? "offline" : "online")
    }

    private func tapStill(_ element: XCUIElement, in app: XCUIApplication) {
        _ = app.keyboards.firstMatch.waitFor(timeout: 2)
        XCTAssertTrue(element.waitForStableFrame(), "it comes to rest")
        element.tap()
    }

    private func note(_ step: String, _ facts: String) { print("TEAME2E \(step) \(facts)") }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "team-e2e-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
#endif
