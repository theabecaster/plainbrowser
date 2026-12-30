import XCTest

/// docs/decisions.md, "Inline completion".
@MainActor
final class InlineCompletionTests: XCTestCase {
    private var server: TestServer!

    /// On Page B; history is written in batches (`FixedChoices.historyFlushInterval`, 2 s).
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

    /// `text` is typed over the selected address one character at a time, as a person types. The
    /// completion, `rest`, comes with the last keystroke's rows, off the main thread: a key pressed
    /// before they arrive finds none, so the test waits for the completion itself (isolated runs
    /// show it to XCUITest, `addressCompletion`). 30 s is a guard against a hang.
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

    /// "/a" was never visited, "/article" was. The field's own text stays what was typed; the rest
    /// is only drawn.
    func testTypingCompletesAndReturnGoesThere() throws {
        let app = try launchWithHistory()
        let typed = server.address("/a")
        let field = type(typed, completing: "rticle", in: app)
        XCTAssertEqual(field.value as? String, typed, "the completion is drawn, not typed")
        let top = app.buttons["suggestion.page.0"]
        XCTAssertTrue(top.waitFor(timeout: 2))
        XCTAssertTrue(top.label.contains("The Quiet Page"), "the top row: \(top.label)")
        attachMainScreen("inline-completion")
        field.typeText("\n")
        app.waitForPage("The Quiet Page", timeout: 15)
    }

    /// Return then goes to what was typed (Page A).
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

    /// The caret goes to its end.
    func testRightArrowAcceptsTheCompletion() throws {
        let app = try launchWithHistory()
        let field = type(server.address("/a"), completing: "rticle", in: app)
        // Skips when the simulator delivered no key; one that arrives and does nothing still fails.
        try app.typeKeyReachingPlain(XCUIKeyboardKey.rightArrow.rawValue, modifierFlags: [])
        XCTAssertEqual(field.value as? String, server.address("/article"), "the completion became the text")
        // XCUITest's typeKey Return does not submit the field in the simulator; the keyboard's
        // Return stands in for it.
        field.typeText("\n")
        app.waitForPage("The Quiet Page", timeout: 15)
    }

    /// The pill carries the Listen glyph at its leading end; editing takes it away
    /// (`ControlRules.pillListen`), and the completion still follows the typed text. The shot is
    /// for the matrix check (docs/device-matrix.md).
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
