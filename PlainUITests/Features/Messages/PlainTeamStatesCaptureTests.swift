#if DEBUG
import XCTest

/// Plain Team's chat between states, for the lead's eye (lead, 2026-12-16), on the made-up data:
/// the first frame as the chat opens (nothing pops in after), a Plain Team whose key is not the
/// shipped one (its labels, the changed-key notice), no network (the unavailable line with Send to
/// the Team, at once, no dots), a question asked before the trust is known (dots, then the AI's
/// answer), and a Spanish question's answer. Runs in the matrix's rows.
@MainActor
final class PlainTeamStatesCaptureTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    func testCaptureTheFirstFrame() throws {
        let app = launch("team")
        XCTAssertTrue(openPlainTeam(app), "Plain Team opens")
        // At once, then a second later: the two must look the same.
        shot("team-first-frame-0")
        pause(1)
        shot("team-first-frame-1")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "team.byline").firstMatch.exists, "labels at the first frame")
    }

    func testCaptureUntrusted() throws {
        let app = launch("team-untrusted")
        XCTAssertTrue(openPlainTeam(app), "Plain Team opens")
        let notice = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Plain Team's key changed.")).firstMatch
        XCTAssertTrue(notice.waitFor(timeout: 5), "the changed-key notice")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "team.byline").matching(NSPredicate(format: "label == 'Automatic'"))
            .firstMatch.exists, "an automatic line keeps its label")
        XCTAssertFalse(app.buttons["chat.keyChange.quietCheck"].exists, "no Check Code")
        shot("team-untrusted-open")
    }

    func testCaptureOffline() throws {
        let app = launch("team-offline")
        XCTAssertTrue(openPlainTeam(app), "Plain Team opens")
        ask("can I save my card so I don't type it every time", in: app)
        let line = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Can't answer right now, sorry.")).firstMatch
        XCTAssertTrue(line.waitFor(timeout: 3), "the unavailable line at once")
        XCTAssertTrue(app.buttons["team.report.send"].firstMatch.waitFor(timeout: 3), "with Send to the Team")
        shot("team-offline")
    }

    func testCaptureAQuestionBeforeTheTrustIsKnown() throws {
        let app = launch("team-unknown", extra: ["-PlainFixtureTeamAccountChoice", "yes"])
        XCTAssertTrue(openPlainTeam(app), "Plain Team opens")
        ask("why does a site look different in reader view than on my laptop", in: app)
        shot("team-unknown-waiting")
        let answer = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "That's AutoFill.")).firstMatch
        XCTAssertTrue(answer.waitFor(timeout: 10), "then the AI's answer")
        shot("team-unknown-answer")
    }

    func testCaptureASpanishQuestionGoesToTheAI() throws {
        let app = launch("team-ai")
        XCTAssertTrue(openPlainTeam(app), "Plain Team opens")
        ask("¿por qué una web se ve distinta en el lector que en mi portátil?", in: app)
        // The AI card speaks the question's language (team-ai-consent, 2026-12-20).
        let title = app.descendants(matching: .any).matching(identifier: "team.ai.title").firstMatch
        XCTAssertTrue(title.waitFor(timeout: 8), "the AI card")
        XCTAssertEqual(title.label, "¿Responder con la IA de Plain?")
        shot("team-spanish-card")
        app.buttons["team.ai.allow"].firstMatch.tap()
        let answer = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "That's AutoFill.")).firstMatch
        XCTAssertTrue(answer.waitFor(timeout: 10), "the AI's answer")
        shot("team-spanish-answer")
    }

    /// App Review's phone, 2026-12-21: after Not Now, a first question gets its article at once,
    /// with one card, never "Did you mean" and the same card twice; "What can Plain do?" gets the
    /// tour with its list.
    func testCaptureTheFirstQuestionAfterNotNow() throws {
        let app = launch("team-ai")
        XCTAssertTrue(openPlainTeam(app), "Plain Team opens")
        ask("How do I open a private tab?", in: app)
        let notNow = app.buttons["team.ai.notNow"].firstMatch
        XCTAssertTrue(notNow.waitFor(timeout: 8), "the AI card")
        _ = app.keyboards.firstMatch.waitFor(timeout: 2)
        XCTAssertTrue(notNow.waitForStableFrame(), "it comes to rest")
        notNow.tap()
        let answer = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "then New Private Tab")).firstMatch
        XCTAssertTrue(answer.waitFor(timeout: 8), "the Private tabs article")
        XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Did you mean")).firstMatch.exists)
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "team.place").matching(NSPredicate(format: "label BEGINSWITH 'Private'")).count, 1)
        pause(1)
        shot("team-first-question")
        ask("What can Plain do?", in: app)
        let tour = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "ads and trackers are blocked by default")).firstMatch
        XCTAssertTrue(tour.waitFor(timeout: 8), "the tour with its list")
        pause(1)
        shot("team-tour")
    }

    // MARK: Helpers

    private func launch(_ scenario: String, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", scenario, "-PlainMessagesOpen", "list"] + extra
        app.launch()
        return app
    }

    private func openPlainTeam(_ app: XCUIApplication) -> Bool {
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        guard list.waitFor(timeout: 30) else { return false }
        if app.keyboards.firstMatch.waitFor(timeout: 1) { app.closeSearchSheet() }
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "identifier IN %@", ["messages.pinned", "messages.row"]))
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Plain Team")).firstMatch
        for _ in 0..<4 where !(row.exists && row.isHittable) { list.swipeUp() }
        guard row.exists else { return false }
        row.tap()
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
