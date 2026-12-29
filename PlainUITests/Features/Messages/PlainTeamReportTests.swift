#if DEBUG
import XCTest

/// Reporting Plain Team's answers (App Review 1.2, team-report), through the app's own model on the
/// engine's preview (`-PlainMessagesFixtures -PlainTeamPreview fresh`, Debug builds only): its chat
/// after Start Fresh, with no hello in it. After Not Now on the AI card the phone's own answer is
/// all a person sees: it offers Report…, and so does the chat.
@MainActor
final class PlainTeamReportTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    func testAnAnswerAndTheChatOfferReport() throws {
        let app = launch("fresh")
        openPlainTeam(app)
        ask("where is my history", in: app)
        let notNow = app.buttons["team.ai.notNow"].firstMatch
        XCTAssertTrue(notNow.waitFor(timeout: 20), "the AI card")
        notNow.tap()
        let answers = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'chat.bubble' AND label CONTAINS 'Plain Team'"))
        XCTAssertTrue(answers.firstMatch.waitFor(timeout: 10), "the phone's answer")
        if app.keyboards.firstMatch.exists {
            app.descendants(matching: .any)["chat.messages"].firstMatch.swipeDown()
            _ = app.keyboards.firstMatch.waitForAbsence(timeout: 3)
        }

        // The person's question: Copy alone.
        let mine = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'chat.bubble' AND label CONTAINS 'where is my history'")).firstMatch
        mine.press(forDuration: 1)
        XCTAssertTrue(app.buttons["Copy"].firstMatch.waitFor(timeout: 5), "the question's menu")
        XCTAssertFalse(app.buttons["menu.report"].exists, "never on the person's own words")
        app.buttons["Copy"].firstMatch.tap()

        let answer = answers.element(boundBy: answers.count - 1)
        answer.press(forDuration: 1)
        let report = app.buttons["menu.report"].firstMatch
        XCTAssertTrue(report.waitFor(timeout: 5), "the answer's menu has Report…")
        shot("team-report-menu")
        report.tap()
        let listed = app.descendants(matching: .any).matching(identifier: "report.message")
        XCTAssertTrue(listed.firstMatch.waitFor(timeout: 10), "the sheet lists the answer")
        XCTAssertFalse(listed.matching(NSPredicate(format: "label CONTAINS 'where is my history'")).firstMatch.exists, "never the question")
        shot("team-report-sheet")
        cancel(app)

        // The chat's own Report… (Info's •••): the same answers, though the chat holds no message.
        app.descendants(matching: .any).matching(identifier: "chat.title").firstMatch.tap()
        let more = app.buttons["chat.info.more"].firstMatch
        XCTAssertTrue(more.waitFor(timeout: 10), "Info's More")
        more.tap()
        let chat = app.buttons["chat.info.menu.report"].firstMatch
        XCTAssertTrue(chat.waitFor(timeout: 5), "the chat's Report…")
        chat.tap()
        XCTAssertTrue(listed.firstMatch.waitFor(timeout: 10), "the chat's report lists the answer")
        XCTAssertFalse(app.staticTexts["No messages to report."].exists)
        app.descendants(matching: .any)["report.category.5"].firstMatch.tap()
        let send = app.buttons["report.send"].firstMatch
        XCTAssertTrue(send.isEnabled, "it can go")
        shot("team-report-chat")
        send.tap()
        XCTAssertTrue(app.descendants(matching: .any)["report.done"].firstMatch.waitFor(timeout: 10), "it went")
    }

    /// After Start Fresh the list has Plain Team's row, with no words, and it opens the chat.
    func testAfterStartFreshPlainTeamHasItsRow() throws {
        let app = launch("fresh")
        let row = teamRow(app)
        XCTAssertTrue(row.waitFor(timeout: 10), "Plain Team's row")
        XCTAssertEqual(teamRows(app).count, 1)
        shot("team-row-fresh")
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 10), "its chat")
        let title = app.descendants(matching: .any).matching(identifier: "chat.title").firstMatch
        XCTAssertTrue(title.waitFor(timeout: 5) && title.label.contains("Plain Team"), "titled as on the first device: \(title.label)")
        shot("team-chat-fresh")
    }

    /// A new account: no row until its hello, then one, with the hello's words; never an empty one.
    func testANewAccountsRowComesWithItsHello() throws {
        let app = launch("new")
        if !teamRow(app).exists { shot("team-row-new-before") }
        let end = Date() + 25
        var seen = false
        while Date() < end {
            let rows = teamRows(app).allElementsBoundByIndex.filter(\.exists)
            XCTAssertLessThanOrEqual(rows.count, 1, "one row")
            if let row = rows.first {
                XCTAssertTrue(row.label.contains("Ask anything about Plain"), "never empty: \(row.label)")
                if !seen { shot("team-row-new-after") }
                seen = true
            }
            _ = app.wait(for: .notRunning, timeout: 0.5)
        }
        XCTAssertTrue(seen, "the hello's row")
    }

    // MARK: Pieces

    private func teamRows(_ app: XCUIApplication) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(identifier: "messages.row").matching(NSPredicate(format: "label BEGINSWITH 'Plain Team'"))
    }

    private func teamRow(_ app: XCUIApplication) -> XCUIElement { teamRows(app).firstMatch }

    private func launch(_ preview: String) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesFixtures", "-PlainTeamPreview", preview, "-PlainMessagesOpen", "list", "-PlainNoLaunchSearch"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["messages.new"].firstMatch.waitFor(timeout: 30), "Messages' list")
        return app
    }

    /// From New Message, as a person finds it whatever the list shows.
    private func openPlainTeam(_ app: XCUIApplication) {
        app.buttons["messages.new"].firstMatch.tap()
        let search = app.descendants(matching: .any)["messages.people.search"].firstMatch
        XCTAssertTrue(search.waitFor(timeout: 10), "New Message's search")
        search.tap()
        search.typeText("plain.team")
        let person = app.buttons.matching(identifier: "messages.people.row").matching(NSPredicate(format: "label CONTAINS 'Plain Team'")).firstMatch
        XCTAssertTrue(person.waitFor(timeout: 10), "Plain Team, to message")
        person.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 10), "its chat")
    }

    private func ask(_ text: String, in app: XCUIApplication) {
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 10), "the field")
        field.tap()
        field.typeText(text)
        app.buttons["chat.composer.send"].firstMatch.tap()
    }

    private func cancel(_ app: XCUIApplication) {
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["reportSheet"].firstMatch.waitForAbsence(timeout: 5), "Cancel closes the report")
    }

    private func shot(_ name: String) { attachEveryScreen(name) }
}
#endif
