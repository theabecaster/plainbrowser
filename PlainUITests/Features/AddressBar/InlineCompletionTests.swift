import XCTest

/// The address field's inline completion (docs/decisions.md, "Inline completion"): typing the
/// start of a visited address draws the rest after the caret without typing it; Return goes there,
/// one Backspace takes it away, Right Arrow makes it text.
@MainActor
final class InlineCompletionTests: XCTestCase {
    private var server: TestServer!

    /// Plain on the article, then on Page B, with both in history (written in batches,
    /// `FixedChoices.historyFlushInterval`, 2 s).
    private func launchWithHistory() throws -> XCUIApplication {
        continueAfterFailure = false
        server = try startTestServer()
        let app = XCUIApplication.introSeen()
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 10))
        app.go(to: server.address("/article"), heading: "The Quiet Page", timeout: 15)
        app.go(to: server.address("/b"), heading: "Page B", timeout: 15)
        pause(2.5)
        return app
    }

    /// The field focused over the page (its address selected) with `text` typed over it, one
    /// character at a time as a person types, and the completion of it, `rest`, drawn after it.
    /// The completion comes with the last keystroke's rows, off the main thread: a key pressed
    /// before they arrive finds none (a fixed 0.5 s was too short on a loaded test Mac,
    /// 2026-12-10), so the test waits for the completion itself (isolated runs show it to
    /// XCUITest, `addressCompletion`). 30 s is a guard against a hang, never a measurement.
    private func type(_ text: String, completing rest: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons["addressPill"].tap()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 2))
        field.typeText(text)
        let completion = app.descendants(matching: .any)["addressCompletion"]
        let drawn = waitUntil(timeout: 30) { completion.exists && completion.label == rest }
        XCTAssertTrue(drawn, "the completion \"\(rest)\" is drawn (field \((field.value as? String) ?? "nil"), drawn \(completion.exists ? completion.label : "nothing"))")
        return field
    }

    /// "/a" never visited, "/article" was: Return opens the article. The field's own text stays
    /// what was typed; the rest is only drawn.
    func testTypingCompletesAndReturnGoesThere() throws {
        let app = try launchWithHistory()
        let typed = server.address("/a")
        let field = type(typed, completing: "rticle", in: app)
        XCTAssertEqual(field.value as? String, typed, "the completion is drawn, not typed")
        // The row nearest the field is the completed page.
        let top = app.buttons["suggestion.page.0"]
        XCTAssertTrue(top.waitFor(timeout: 2))
        XCTAssertTrue(top.label.contains("The Quiet Page"), "the top row: \(top.label)")
        attachMainScreen("inline-completion")
        field.typeText("\n")
        app.waitForPage("The Quiet Page", timeout: 15)
    }

    /// One Backspace takes the completion away and leaves the typed text: Return then goes to
    /// what was typed (Page A).
    func testBackspaceTakesTheCompletionAway() throws {
        let app = try launchWithHistory()
        let typed = server.address("/a")
        let field = type(typed, completing: "rticle", in: app)
        field.typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertTrue(app.descendants(matching: .any)["addressCompletion"].waitForAbsence(timeout: 30), "Backspace took the completion")
        XCTAssertEqual(field.value as? String, typed, "Backspace took only the completion")
        field.typeText("\n")
        app.waitForPage("Page A", timeout: 15)
    }

    /// A hardware keyboard's Right Arrow makes the completion text, the caret at its end.
    func testRightArrowAcceptsTheCompletion() throws {
        let app = try launchWithHistory()
        let field = type(server.address("/a"), completing: "rticle", in: app)
        // Skips when the simulator delivered no key; one that arrives and does nothing still fails.
        try app.typeKeyReachingPlain(XCUIKeyboardKey.rightArrow.rawValue, modifierFlags: [])
        XCTAssertEqual(field.value as? String, server.address("/article"), "the completion became the text")
        // Return opens the page the completion came from. (XCUITest's typeKey Return did not
        // submit the field in the simulator runs; the keyboard's Return stands in for it.)
        field.typeText("\n")
        app.waitForPage("The Quiet Page", timeout: 15)
    }

    /// While the page is read aloud the pill carries the Listen glyph at its leading end; editing
    /// takes it away (`ControlRules.pillListen`), and the completion still follows the typed text.
    /// The shot is for the matrix check (docs/device-matrix.md).
    func testCompletionWhileListening() throws {
        let app = try launchWithHistory()
        app.go(to: server.address("/article"), heading: "The Quiet Page", timeout: 15)
        let more = app.buttons["more"]
        if more.waitFor(timeout: 2), more.isHittable { more.tap() } else { app.buttons["addressPill"].press(forDuration: 0.8) }
        let listen = app.buttons["menu.listen"]
        XCTAssertTrue(listen.waitFor(timeout: 3), "an article has Listen to Page")
        listen.tap()
        XCTAssertTrue(app.buttons["pill.listen"].waitFor(timeout: 3), "the glyph shows while it reads")
        attachMainScreen("inline-listen-0-glyph")
        let typed = server.address("/a")
        let field = type(typed, completing: "rticle", in: app)
        attachMainScreen("inline-listen-1-completion")
        XCTAssertEqual(field.value as? String, typed, "the completion is drawn, not typed")
        field.typeText("\n")
        app.waitForPage("The Quiet Page", timeout: 15)
    }
}
