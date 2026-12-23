import XCTest

/// The options at the search field's trailing end, through every change they have, for recordings
/// (`scripts/matrix.sh --record`) and shots: resting, armed, listening, words landing, stopped with
/// words, cleared. Both options keep their places while dictation listens
/// (docs/state-rules.md, "The search field's options").
@MainActor
final class FieldOptionsCaptureTests: XCTestCase {
    func testTheOptionsThroughEveryChange() throws { try run([]) }
    func testTheOptionsInAPrivateTab() throws { try run(["-PlainPrivate"]) }
    func testTheOptionsAtALargeTextSize() throws {
        try run(["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
    }

    /// Nothing is heard, so only the button moves: each option on and off in the empty field.
    func testEachOptionOnAndOff() throws { try turn("", []) }
    func testEachOptionOnAndOffAtALargeTextSize() throws {
        try turn("large-", ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
    }

    private func turn(_ name: String, _ arguments: [String]) throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainInMemoryStore", "-PlainTestDictation", "-PlainTestDictationSilent", "-PlainTestSummaries",
        ] + arguments
        app.launch()
        let mic = app.buttons["field.mic"].firstMatch, browse = app.buttons["field.browse"].firstMatch
        XCTAssertTrue(mic.waitFor(timeout: 15))
        XCTAssertTrue(browse.waitFor(timeout: 5))
        let places = [mic.frame, browse.frame]
        pause(1.5); shot(name + "off")
        // Beside the glyph's middle, so the circle is seen to come from the finger.
        mic.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.65)).tap()
        pause(1.2); shot(name + "mic-on")
        XCTAssertEqual(mic.label, "Stop Dictation")
        XCTAssertEqual([mic.frame, browse.frame], places)
        mic.tap(); pause(1.2); shot(name + "mic-off")
        XCTAssertEqual(mic.label, "Dictate")
        browse.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.65)).tap()
        pause(1.2); shot(name + "browse-on")
        XCTAssertEqual(browse.value as? String, "On")
        browse.tap(); pause(1.2); shot(name + "browse-off")
        XCTAssertEqual([mic.frame, browse.frame], places)
    }

    private func run(_ arguments: [String]) throws {
        executionTimeAllowance = 240
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainInMemoryStore", "-PlainTestDictation", "-PlainTestDictationKeepsListening", "-PlainTestSummaries",
        ] + arguments
        app.launch()
        let field = app.textFields["searchField"].firstMatch
        // A private tab opens on its start screen, the field at rest.
        if arguments.contains("-PlainPrivate") {
            let pill = app.buttons["addressPill"]
            XCTAssertTrue(pill.waitFor(timeout: 15))
            pill.waitForStableFrame()
            pill.tap()
        }
        XCTAssertTrue(field.waitFor(timeout: 15))
        let mic = app.buttons["field.mic"].firstMatch
        let browse = app.buttons["field.browse"].firstMatch
        XCTAssertTrue(mic.waitFor(timeout: 5))
        XCTAssertTrue(browse.exists)
        let places = [mic.frame, browse.frame]
        pause(1)
        shot("resting")
        browse.tap(); pause(0.8); shot("armed")
        browse.tap(); pause(0.8)
        mic.tap(); pause(0.4); shot("listening")
        let heard = NSPredicate { _, _ in (field.value as? String) == "plain browser" }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: heard, object: nil)], timeout: 5), .completed)
        XCTAssertEqual(mic.label, "Stop Dictation")
        XCTAssertEqual([mic.frame, browse.frame], places, "both keep their places while it listens")
        shot("heard")
        browse.tap(); pause(0.8)
        XCTAssertEqual(browse.value as? String, "On")
        XCTAssertEqual(mic.label, "Stop Dictation", "arming leaves dictation on")
        shot("heard-armed")
        browse.tap(); pause(0.8)
        XCTAssertEqual(mic.label, "Stop Dictation", "disarming leaves dictation on")
        mic.tap()
        let clear = app.buttons["field.clear"].firstMatch
        XCTAssertTrue(clear.waitFor(timeout: 3), "stopped with words: Clear")
        XCTAssertFalse(browse.exists)
        pause(0.8); shot("typed")
        clear.tap()
        XCTAssertTrue(mic.waitFor(timeout: 3), "cleared: the options are back")
        XCTAssertEqual([mic.frame, browse.frame], places)
        pause(0.8)
        field.typeText("p"); pause(0.8)
        field.typeText(XCUIKeyboardKey.delete.rawValue); pause(0.8)
        browse.tap(); pause(0.6)
        field.typeText("p"); pause(0.8); shot("typed-armed")
    }

    private func shot(_ name: String) { attachShowingScreen("options-\(name)") }
}
