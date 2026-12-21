import XCTest

/// Every view Plain Team's chat can show, for the design read of its look (team-chat-ui, owner
/// 2026-12-18): the list row, the chat with each answer state and the welcome, the report sheet,
/// the other lines (a place that can't open here, a report on its way and one that did not go, the
/// day's limit), the chat opened before its welcome came and after the wait, the AI writing, the
/// device card and its fold, no network, a changed key, and Info. Two shots apart where something
/// moves. Debug builds; skips itself unless `PLAIN_CAPTURE=1`. Run it with
/// `scripts/matrix.sh --rows 17,17-dark,duo-outer,duo-outer-dark -only-testing:PlainUITests/PlainTeamViewsCaptureTests`.
@MainActor
final class PlainTeamViewsCaptureTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        server = try startTestServer()
    }

    func testViews0ListRow() throws {
        let app = launch("team")
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30), "the list shows")
        pause(1.5)
        shot("tv-list")
        app.terminate()
    }

    /// The chat at its newest, its top (the welcome), and the report sheet.
    func testViews1Chat() throws {
        let app = launch("team")
        openPlainTeam(app)
        pause(1.5)
        shot("tv-chat")
        let messages = app.descendants(matching: .any)["chat.messages"].firstMatch
        messages.swipeDown(velocity: .fast)
        pause(1)
        shot("tv-chat-top")
        messages.swipeUp(velocity: .fast)
        pause(1)
        let edit = app.buttons["team.report.edit"].firstMatch
        if edit.waitFor(timeout: 5), edit.isHittable {
            edit.tap()
            pause(1.5)
            shot("tv-report-sheet")
        }
        app.terminate()
    }

    /// A place that can't open here, a report on its way, one that did not go, the day's limit.
    func testViews2Lines() throws {
        let app = launch("team", extra: ["-PlainFixtureTeamLines"])
        openPlainTeam(app)
        pause(1.5)
        shot("tv-lines")
        app.descendants(matching: .any)["chat.messages"].firstMatch.swipeDown(velocity: .fast)
        pause(1)
        shot("tv-lines-top")
        app.terminate()
    }

    /// Opened before the welcome came: at once and half a second later (the wait's motion), then
    /// past the wait, with nothing come.
    func testViews3Empty() throws {
        let app = launch("team", extra: ["-PlainFixtureTeamEmpty"])
        openPlainTeam(app)
        shot("tv-empty-0")
        pause(0.5)
        shot("tv-empty-1")
        pause(16)
        shot("tv-empty-after")
        app.terminate()
    }

    /// A question while the AI writes (two shots apart), then its answer.
    func testViews4Writing() throws {
        let app = launch("team-ai", extra: ["-PlainTeamAnswerDelay", "4", "-PlainFixtureTeamAccountChoice", "yes"])
        openPlainTeam(app)
        ask("where do I keep my cards", in: app)
        pause(0.6)
        shot("tv-writing-0")
        pause(0.5)
        shot("tv-writing-1")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "That's AutoFill.")).firstMatch
            .waitFor(timeout: 10), "the AI's answer")
        pause(1)
        shot("tv-answer")
        app.terminate()
    }

    /// The device card, then folded to Shared.
    func testViews5Device() throws {
        let app = launch("team-device")
        openPlainTeam(app)
        ask("can I save my card on this version", in: app)
        let share = app.buttons["team.device.share"].firstMatch
        XCTAssertTrue(share.waitFor(timeout: 5), "the device card")
        pause(1)
        shot("tv-device")
        share.tap()
        pause(2.5)
        shot("tv-device-shared")
        app.terminate()
    }

    /// No network: the unavailable line with Send to the Team.
    func testViews6Offline() throws {
        let app = launch("team-offline")
        openPlainTeam(app)
        ask("can I save my card so I don't type it every time", in: app)
        XCTAssertTrue(app.buttons["team.report.send"].firstMatch.waitFor(timeout: 5), "Send to the Team")
        pause(1)
        shot("tv-offline")
        app.terminate()
    }

    /// Plain Team's key changed: its labels and the notice.
    func testViews7Untrusted() throws {
        let app = launch("team-untrusted")
        openPlainTeam(app)
        pause(1.5)
        shot("tv-untrusted")
        app.terminate()
    }

    /// Info on the chat.
    func testViews8Info() throws {
        let app = launch("team")
        openPlainTeam(app)
        let title = app.descendants(matching: .any).matching(identifier: "chat.title").firstMatch
        XCTAssertTrue(title.waitFor(timeout: 5), "the chat's title")
        title.tap()
        pause(1.5)
        shot("tv-info")
        app.terminate()
    }

    // MARK: Helpers

    private func ask(_ text: String, in app: XCUIApplication) {
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 5), "the field")
        field.tap()
        field.typeText(text)
        pause(0.5)
        app.buttons["chat.composer.send"].firstMatch.tap()
    }

    private func launch(_ scenario: String, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        // A page open at launch, so a launch never dives into search.
        app.launchArguments += ["-PlainMessagesDesign", scenario, "-PlainMessagesOpen", "list", "-PlainOpen", "http://" + server.address("/article")] + extra
        app.launch()
        let cancel = app.buttons["search.cancel"].firstMatch
        if cancel.waitFor(timeout: 5), cancel.isHittable { cancel.tap(); pause(1) }
        return app
    }

    private func openPlainTeam(_ app: XCUIApplication) {
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        XCTAssertTrue(list.waitFor(timeout: 30), "the list shows")
        pause(1)
        for _ in 0..<2 where app.keyboards.firstMatch.exists || app.buttons["search.cancel"].exists || app.buttons["search.close"].exists {
            app.closeSearchSheet()
            pause(1)
        }
        let rows = app.descendants(matching: .any)
            .matching(NSPredicate(format: "(identifier == 'messages.pinned' OR identifier == 'messages.row') AND label BEGINSWITH 'Plain Team'"))
        for _ in 0..<6 where !rows.firstMatch.exists { list.swipeUp() }
        XCTAssertTrue(rows.firstMatch.waitFor(timeout: 5), "Plain Team is in the list")
        let conversation = app.descendants(matching: .any)["chat.conversation"].firstMatch
        for _ in 0..<3 where !conversation.exists {
            let cancel = app.buttons["search.cancel"].firstMatch
            if cancel.exists, cancel.isHittable { cancel.tap(); pause(1) }
            for _ in 0..<10 {
                if let row = rows.allElementsBoundByIndex.first(where: { $0.isHittable }) {
                    row.tap()
                    break
                }
                list.swipeUp()
                pause(0.5)
            }
            _ = conversation.waitFor(timeout: 5)
        }
        XCTAssertTrue(conversation.waitFor(timeout: 10), "the chat opens")
    }

    private func shot(_ name: String) { attachEveryScreen(name) }
}
