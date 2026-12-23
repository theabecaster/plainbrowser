import XCTest

/// The bar's Messages button turning on and off, wherever it stays on screen while Messages shows
/// (the Duo's vertical bar, the top bars): the circle grows out of the glyph from the finger, and
/// the button, its neighbours and their places stay as they are (docs/ui-motion.md, "On is a
/// circle"). For shots and recordings: `scripts/matrix.sh --record --rows
/// duo-outer,duo-outer-dark,duo-outer-ax3,duo-inner,17,ipad-mini
/// -only-testing:PlainUITests/MessagesOnCaptureTests`.
@MainActor
final class MessagesOnCaptureTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        continueAfterFailure = true
        server = try TestServer()
        try server.start()
    }

    override func tearDown() async throws { server?.stop() }

    func testOnAndOff() throws { try turn("page", []) }

    func testOnAndOffInAPrivateTab() throws { try turn("private", ["-PlainPrivate"]) }

    /// Nothing unread, then the dot: it goes with the outline and comes back with it.
    func testTheUnreadDot() throws { try turn("unread", [], scenario: "standard") }

    /// Felt once each way, with the circle, and never when Messages goes by another control.
    func testEachTurnIsFeltOnce() throws {
        let app = launch("empty", [XCUIApplication.hapticLogArgument])
        app.go(to: server.address("/a"), heading: "Page A")
        let button = app.buttons["bar.messages"].firstMatch
        XCTAssertTrue(button.waitFor(timeout: 20))
        pause(1)
        let stays = staysInSight(button, in: app)
        button.tap()
        pause(1.5)
        // A phone's full-screen Messages covers the button: nothing is seen to turn, or felt.
        guard stays else { return XCTAssertEqual(app.haptics().recent.last, nil) }
        XCTAssertEqual(app.haptics().recent.last, "tap")
        XCTAssertTrue(button.exists && button.isHittable)
        app.expectHaptics(["selection"]) { button.tap() }
        app.expectHaptics(["tap"]) { button.tap() }
        let done = app.buttons["messages.done"].firstMatch
        if done.exists, done.isHittable { app.expectHaptics([]) { done.tap() } }
    }

    /// The Duo's vertical bar: the target is 44 pt, past the 38 pt the system gives a button's view.
    func testItsWholeTargetTakesATap() throws {
        let app = launch("empty", [])
        app.go(to: server.address("/a"), heading: "Page A")
        let button = app.buttons["bar.messages"].firstMatch
        XCTAssertTrue(button.waitFor(timeout: 20))
        let tabs = app.buttons["tabs"].firstMatch
        try XCTSkipUnless(tabs.exists && abs(tabs.frame.midX - button.frame.midX) < 10, "the vertical bar only")
        // The slot of a system button is 52 pt with its gap: the capsule and its places are the system's.
        let more = app.buttons["more"].firstMatch, back = app.buttons["back"].firstMatch
        XCTAssertEqual(more.frame.midY - back.frame.midY, 5 * 52, accuracy: 0.5)
        pause(1)
        for (dx, dy) in [(0.0, 20.0), (0, -20), (-20, 0), (20, 0)] {
            let wasOn = button.isSelected
            button.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).withOffset(CGVector(dx: dx, dy: dy)).tap()
            pause(1.5)
            XCTAssertNotEqual(button.isSelected, wasOn, "a tap \(dx), \(dy) from its middle")
        }
    }

    /// The keyboard shortens the Duo's vertical bar: Messages, the way back, stays in it.
    func testWithTheKeyboardUp() throws {
        // The launch's own search field would hold the keyboard, and the list behind it.
        let app = launch("standard", ["-PlainNoLaunchSearch"])
        let button = app.buttons["bar.messages"].firstMatch
        XCTAssertTrue(button.waitFor(timeout: 20))
        let stays = staysInSight(button, in: app)
        button.tap()
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30))
        pause(1)
        // Any conversation: a pinned one or a row, whichever this width shows first.
        let chats = app.descendants(matching: .any).matching(NSPredicate(format: "identifier IN {'messages.pinned', 'messages.row'}"))
        guard let chat = chats.allElementsBoundByIndex.first(where: \.isHittable) else { return XCTFail("no conversation in the list") }
        chat.tap()
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 10))
        field.tap()
        pause(1.5)
        shot("keyboard")
        // A phone's full-screen Messages takes the bar with it.
        guard stays else { return }
        XCTAssertTrue(button.isHittable, "the way back stays in the bar")
        XCTAssertTrue(button.isSelected)
    }

    private func turn(_ name: String, _ arguments: [String], scenario: String = "empty") throws {
        let app = launch(scenario, arguments)
        app.go(to: server.address("/a"), heading: "Page A")
        let button = app.buttons["bar.messages"].firstMatch
        XCTAssertTrue(button.waitFor(timeout: 20))
        pause(1.5)
        let others = ["back", "tabs", "more"].map { app.buttons[$0].firstMatch }.filter(\.exists)
        let places = [button.frame] + others.map(\.frame)
        shot("\(name)-off")
        XCTAssertFalse(button.isSelected)
        let stays = staysInSight(button, in: app)
        // Beside the glyph's middle, so the circle is seen to come from the finger.
        button.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.65)).tap()
        pause(1.5)
        shot("\(name)-on")
        // A phone's full-screen Messages takes the bar with it.
        guard stays else { return }
        XCTAssertTrue(button.exists && button.isHittable, "it stays under the finger")
        XCTAssertTrue(button.isSelected, "VoiceOver hears it is on")
        // A side pane beside the page takes the top bar's end with it.
        if app.frame.width < 600 { XCTAssertEqual(button.frame, places[0], "on, it keeps its place") }
        button.tap()
        pause(1.5)
        shot("\(name)-off-again")
        XCTAssertFalse(button.isSelected)
        XCTAssertEqual([button.frame] + others.map(\.frame), places, "every button is where it was")
    }

    /// Every bar but a phone's bottom one stays beside Messages: the vertical bar has More in its
    /// own column, a top bar is in the upper half.
    private func staysInSight(_ button: XCUIElement, in app: XCUIApplication) -> Bool {
        let more = app.buttons["more"].firstMatch
        let isColumn = more.exists && abs(more.frame.midX - button.frame.midX) < 10
        return isColumn || button.frame.midY < app.frame.midY
    }

    private func launch(_ scenario: String, _ extra: [String]) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", scenario] + extra
        app.launch()
        return app
    }

    private func shot(_ name: String) { attachShowingScreen("messages-on-\(name)") }
}
