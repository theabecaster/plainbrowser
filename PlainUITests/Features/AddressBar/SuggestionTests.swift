import XCTest

@MainActor
final class SuggestionTests: XCTestCase {
    /// The right row is there to tap at the end.
    func testRowsStayHittableWhileTypingFast() throws {
        continueAfterFailure = false
        let server = try TestServer()
        try server.start()
        addTeardownBlock { server.stop() }
        let app = XCUIApplication.isolated()
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))

        for (path, heading) in [("/a", "Page A"), ("/b", "Page B"), ("/c", "Page C")] {
            if !(field.exists && field.hasKeyboardFocus) { app.buttons["addressPill"].tap() }
            field.typeText(server.address(path) + "\n")
            XCTAssertTrue(app.webViews.staticTexts[heading].waitFor(timeout: 10))
        }
        // History is written in batches (FixedChoices.historyFlushInterval, 2 s).
        pause(2.5)

        app.buttons["addressPill"].tap()
        XCTAssertTrue(field.waitFor(timeout: 2))
        for letter in "Plain Test" {
            field.typeText(String(letter))
            // One snapshot per keystroke: the live engine's rows arrive from the network whenever
            // it answers and change the count, so a row could leave between two queries.
            try assertRowsHittable(in: app, after: letter)
        }
        let row = app.buttons["Plain Test A"]
        XCTAssertTrue(row.waitFor(timeout: 5), "history suggestion for page A did not show")
        XCTAssertTrue(row.isHittable)
        row.tap()
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 10))
    }

    /// In one snapshot: no mid-crossfade pile-up, and the rows visible above the keyboard stay on
    /// the window and reachable. Rows below the keyboard scroll into view on drag.
    private func assertRowsHittable(in app: XCUIApplication, after letter: Character) throws {
        let root = try app.snapshot()
        var rows: [XCUIElementSnapshot] = []
        var keyboard: CGRect?
        var stack = [root]
        while let node = stack.popLast() {
            if node.elementType == .keyboard { keyboard = node.frame }
            if node.elementType == .button, node.identifier.hasPrefix("suggestion."), !node.frame.isEmpty {
                rows.append(node)
            }
            stack.append(contentsOf: node.children)
        }
        let window = root.frame
        let visibleBottom = keyboard?.minY ?? window.maxY
        if let first = rows.min(by: { $0.frame.minY < $1.frame.minY }) {
            let center = CGPoint(x: first.frame.midX, y: first.frame.midY)
            XCTAssertTrue(window.contains(center), "first row \(first.identifier) is off screen after typing \"\(letter)\"")
            if let keyboard {
                XCTAssertFalse(keyboard.contains(center), "first row \(first.identifier) is under the keyboard after typing \"\(letter)\"")
            }
        }
        for row in rows {
            let center = CGPoint(x: row.frame.midX, y: row.frame.midY)
            if row.frame.maxY <= visibleBottom + 0.5 {
                XCTAssertTrue(window.contains(center), "row \(row.identifier) is off screen after typing \"\(letter)\"")
                if let keyboard {
                    XCTAssertFalse(keyboard.contains(center), "row \(row.identifier) is under the keyboard after typing \"\(letter)\"")
                }
            }
            let covering = rows.filter { $0.identifier != row.identifier && $0.frame.contains(center) }
            XCTAssertTrue(covering.isEmpty, "row \(row.identifier) overlaps \(covering.map(\.identifier)) after typing \"\(letter)\"")
        }
    }

    /// The favorites are back under the empty rows, and a tap on one opens it rather than closing
    /// the sheet. It needs no page to finish: the pill names the seeded favorite at once.
    func testFavoriteOpensAfterTypingAndClearing() throws {
        continueAfterFailure = false
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainSeedFavorites"]
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        let tile = app.buttons["favorite.0"]
        XCTAssertTrue(tile.waitFor(timeout: 3))

        field.typeText("wi")
        field.typeText(XCUIKeyboardKey.delete.rawValue + XCUIKeyboardKey.delete.rawValue)
        XCTAssertTrue(tile.waitFor(timeout: 3))
        XCTAssertTrue(waitUntil(timeout: 1) { tile.isHittable })
        tile.tap()
        let pill = app.buttons["addressPill"]
        let opened = NSPredicate { _, _ in (pill.value as? String)?.contains("wikipedia.org") == true }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: opened, object: nil)], timeout: 10), .completed)
    }

    /// With pauses, for a screen recording of the list (`xcrun simctl io <udid> recordVideo`). Not
    /// a test of behavior: it needs the network and runs only when `PLAIN_CAPTURE=1` reaches the
    /// runner (`TEST_RUNNER_PLAIN_CAPTURE=1`).
    func testCaptureTypingGithub() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        // Capture only: the pauses pace the recording.
        let app = XCUIApplication.isolated()
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        for address in ["github.com", "github.com/features", "docs.github.com"] {
            if !(field.exists && field.hasKeyboardFocus) { app.buttons["addressPill"].tap() }
            field.typeText(address + "\n")
            pause(4)
        }
        pause(2.5)

        // Once cold, once with the engine's answers cached.
        for _ in 0..<2 {
            app.buttons["addressPill"].tap()
            XCTAssertTrue(field.waitFor(timeout: 2))
            pause(1.5)
            for letter in "github" {
                field.typeText(String(letter))
                pause(0.15)
            }
            pause(2)
            field.buttons.firstMatch.tap()
            pause(0.5)
            app.closeSearchSheet()
            pause(1)
        }
    }
}
