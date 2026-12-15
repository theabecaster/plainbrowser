#if DEBUG
import XCTest

/// Countdowns on messages (docs/research/chat-timer-plan.md §4.1; docs/state-rules.md, "Messages:
/// countdowns") on the made-up data (`-PlainMessagesDesign countdown`): the ring and the time, the
/// capsules folding into a face, the hold on Send, + › Countdown, +5 Min and Cancel, Nudge, the
/// flip to "Now". Debug builds.
///
/// With `PLAIN_CAPTURE=1` the frame-strip walks run too: a capsule folding into its face, and
/// Leo's countdown reaching zero, at a quarter speed.
@MainActor
final class CountdownTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    /// Game night: the user's own countdown shows its faces and Ana's shows the three capsules;
    /// In answers, and the capsules give way to the faces with the user's among them.
    func testAnswerFromTheBubble() throws {
        let app = launch()
        XCTAssertTrue(open("Game night", in: app), "Game night opens")
        let capsule = app.descendants(matching: .any)["chat.countdown.answer.in"].firstMatch
        XCTAssertTrue(capsule.waitFor(timeout: 10), "Ana's countdown offers In")
        XCTAssertTrue(bubble(saying: "Squads in 10", and: "minutes left", in: app).exists, "Ana's countdown counts")
        XCTAssertTrue(bubble(saying: "I'm on", and: "Ana Reyes and Leo Park in", in: app).exists, "the user's countdown names who is in")
        pause(1)
        shot("countdown-group")
        capsule.tap()
        XCTAssertTrue(capsule.waitForNonExistence(timeout: 5), "the capsules go once answered")
        XCTAssertTrue(bubble(saying: "Squads in 10", and: "Your answer: I'm In", in: app).waitFor(timeout: 5), "the answer shows")
        pause(1)
        shot("countdown-answered")
    }

    /// Hold Send: the presets; a pick sends the message with that countdown.
    func testHoldSendSendsWithACountdown() throws {
        let app = launch()
        XCTAssertTrue(open("Game night", in: app), "Game night opens")
        let field = app.textViews["chat.composer.field"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        field.tap()
        field.typeText("Online now")
        let send = app.buttons["chat.composer.send"]
        XCTAssertTrue(send.waitFor(timeout: 5))
        send.press(forDuration: 1.0)
        let ten = app.buttons["chat.countdown.preset.600"].firstMatch
        XCTAssertTrue(ten.waitFor(timeout: 5), "the hold offers the presets")
        pause(0.5)
        shot("countdown-hold-menu")
        ten.tap()
        XCTAssertTrue(bubble(saying: "Online now", and: "Countdown", in: app).waitFor(timeout: 5), "the message went with its countdown")
        pause(1)
        shot("countdown-sent")
    }

    /// + › Countdown: the chip, then Send with nothing typed sends "On in 20 min".
    func testPlusMenuCountdownWithNoWords() throws {
        let app = launch()
        XCTAssertTrue(open("Game night", in: app), "Game night opens")
        let plus = app.buttons["chat.composer.attach"]
        XCTAssertTrue(plus.waitFor(timeout: 5))
        plus.tap()
        let countdown = app.buttons["Countdown"].firstMatch
        XCTAssertTrue(countdown.waitFor(timeout: 5), "+ offers Countdown")
        countdown.tap()
        let twenty = app.buttons["chat.countdown.preset.1200"].firstMatch
        XCTAssertTrue(twenty.waitFor(timeout: 5))
        twenty.tap()
        XCTAssertTrue(app.staticTexts["chat.countdown.chip"].waitFor(timeout: 5), "the chip sits above the field")
        pause(0.5)
        shot("countdown-chip")
        app.buttons["chat.composer.send"].tap()
        XCTAssertTrue(bubble(saying: "On in 20 min", and: "Countdown", in: app).waitFor(timeout: 5), "an empty message says it")
    }

    /// The sender's menu: +5 Min, then Cancel Countdown; the record says Cancelled.
    func testSenderAddsFiveThenCancels() throws {
        let app = launch()
        XCTAssertTrue(open("Game night", in: app), "Game night opens")
        let own = bubble(saying: "I'm on", and: "Countdown", in: app)
        XCTAssertTrue(own.waitFor(timeout: 10))
        own.press(forDuration: 1.0)
        let extend = app.buttons["chat.menu.countdown.extend"].firstMatch
        XCTAssertTrue(extend.waitFor(timeout: 5), "the sender can add 5 minutes")
        shot("countdown-sender-menu")
        extend.tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "added 5 min")).firstMatch.waitFor(timeout: 5), "the change's line")
        own.press(forDuration: 1.0)
        let cancel = app.buttons["chat.menu.countdown.cancel"].firstMatch
        XCTAssertTrue(cancel.waitFor(timeout: 5))
        cancel.tap()
        XCTAssertTrue(bubble(saying: "I'm on", and: "Countdown cancelled", in: app).waitFor(timeout: 5), "cancelled")
    }

    /// Nudge from zero: the mentions of who said Late or nothing go into the composer.
    func testNudgeFillsTheComposer() throws {
        let app = launch()
        XCTAssertTrue(open("Game night", in: app), "Game night opens")
        let now = bubble(saying: "Round two?", and: "Countdown, now", in: app)
        XCTAssertTrue(now.waitFor(timeout: 10), "the countdown says Now")
        now.press(forDuration: 1.0)
        let nudge = app.buttons["chat.menu.countdown.nudge"].firstMatch
        XCTAssertTrue(nudge.waitFor(timeout: 5), "Nudge is offered")
        nudge.tap()
        let field = app.textViews["chat.composer.field"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        XCTAssertEqual(field.value as? String, "@leo @mia @sam ", "Late and no answer: the mentions are in the field, nothing sent")
        shot("countdown-nudge")
    }

    /// Leo's countdown reaches zero on screen: the time turns to "Now".
    func testZeroFlipsToNow() throws {
        let app = launch()
        XCTAssertTrue(open("Leo Park", in: app), "Leo's chat opens")
        let leo = bubble(saying: "On in 1 min", and: "Countdown", in: app)
        XCTAssertTrue(leo.waitFor(timeout: 10))
        XCTAssertTrue(bubble(saying: "On in 1 min", and: "Countdown, now", in: app).waitFor(timeout: 30), "zero says Now")
        pause(1)
        shot("countdown-now")
    }

    /// The matrix capture of the countdown states: running, ended and Now, the answer menu,
    /// answered, cancelled, and the composer's start menu.
    func testCaptureCountdownStates() throws {
        let app = launch()
        XCTAssertTrue(open("Game night", in: app), "Game night opens")
        let history = app.descendants(matching: .any).matching(identifier: "chat.messages").allElementsBoundByIndex
            .first { $0.isHittable } ?? app.descendants(matching: .any)["chat.messages"].firstMatch
        let capsule = app.descendants(matching: .any)["chat.countdown.answer.in"].firstMatch
        XCTAssertTrue(capsule.waitFor(timeout: 10), "Ana's countdown offers In")
        XCTAssertTrue(bubble(saying: "Squads in 10", and: "minutes left", in: app).waitFor(timeout: 5), "Ana's running countdown is in view")
        pause(1)
        shot("countdown-1-running")

        // Scroll up to the ended record and the Now bubble, then return to the bottom.
        let ended = bubble(saying: "Rocket League at 9", and: "Countdown ended", in: app)
        for _ in 0..<6 where !(ended.exists && ended.isHittable) {
            history.swipeDown()
            pause(0.5)
        }
        XCTAssertTrue(ended.waitFor(timeout: 5), "the ended countdown record is in view")
        XCTAssertTrue(bubble(saying: "Round two?", and: "Countdown, now", in: app).waitFor(timeout: 5), "the Now countdown is in view")
        pause(1)
        shot("countdown-2-ended-and-now")

        let jump = app.descendants(matching: .any)["chat.jump"].firstMatch
        if jump.exists, jump.isHittable {
            jump.tap()
            pause(0.5)
        }
        for _ in 0..<6 where !(capsule.exists && capsule.isHittable) {
            history.swipeUp()
            pause(0.5)
        }
        XCTAssertTrue(capsule.waitFor(timeout: 5), "back at the bottom with Ana's countdown")

        // Long-press Ana's countdown bubble to show its answer menu, then dismiss it.
        let ana = bubble(saying: "Squads in 10", and: "Countdown", in: app)
        XCTAssertTrue(ana.waitFor(timeout: 5), "Ana's countdown bubble is ready")
        ana.press(forDuration: 1.0)
        let answerMenu = app.buttons["chat.menu.countdown.in"].firstMatch
        XCTAssertTrue(answerMenu.waitFor(timeout: 5), "Ana's countdown menu offers answers")
        pause(1)
        shot("countdown-3-answer-menu")
        dismissMenu(answerMenu, in: app)
        XCTAssertTrue(answerMenu.waitForNonExistence(timeout: 3), "the answer menu closes")

        // Answer via the In capsule.
        XCTAssertTrue(capsule.waitFor(timeout: 5), "Ana's In capsule is ready")
        capsule.tap()
        XCTAssertTrue(capsule.waitForNonExistence(timeout: 5), "the capsules go once answered")
        XCTAssertTrue(bubble(saying: "Squads in 10", and: "Your answer: I'm In", in: app).waitFor(timeout: 5), "the user's answer shows")
        let reacted = app.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@ AND (label CONTAINS %@ OR label CONTAINS %@ OR label CONTAINS %@ OR label CONTAINS %@ OR label CONTAINS %@ OR label CONTAINS %@)",
            "Squads in 10", "❤️", "👍", "👎", "😆", "😮", "😢"
        )).firstMatch
        XCTAssertFalse(reacted.exists, "the answer adds no reaction")
        pause(1)
        shot("countdown-4-answered")

        // Long-press the user's own running countdown and cancel it.
        let own = bubble(saying: "I'm on", and: "Countdown", in: app)
        for _ in 0..<4 where !(own.exists && own.isHittable) {
            history.swipeDown()
            pause(0.5)
        }
        XCTAssertTrue(own.waitFor(timeout: 5), "the user's running countdown is in view")
        own.press(forDuration: 1.0)
        let cancel = app.buttons["chat.menu.countdown.cancel"].firstMatch
        XCTAssertTrue(cancel.waitFor(timeout: 5), "Cancel Countdown is in the sender's menu")
        cancel.tap()
        let confirm = app.alerts.buttons["Cancel Countdown"].firstMatch
        if confirm.waitFor(timeout: 1) { confirm.tap() }
        XCTAssertTrue(bubble(saying: "I'm on", and: "Countdown cancelled", in: app).waitFor(timeout: 5), "the countdown shows Cancelled")
        pause(1)
        shot("countdown-5-cancelled")

        // Hold Send with text in the composer to show the presets menu, then dismiss without sending.
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 5), "the composer field is ready")
        field.tap()
        field.typeText("Ready")
        let send = app.buttons["chat.composer.send"].firstMatch
        XCTAssertTrue(send.waitFor(timeout: 5), "the Send button is ready")
        send.press(forDuration: 1.0)
        let ten = app.buttons["chat.countdown.preset.600"].firstMatch
        XCTAssertTrue(ten.waitFor(timeout: 5), "holding Send offers the countdown presets")
        pause(1)
        shot("countdown-6-start-menu")
        dismissMenu(ten, in: app)
        XCTAssertTrue(ten.waitForNonExistence(timeout: 3), "the start menu closes without sending")
    }

    /// The frame strips: a capsule folding into its face, and zero's flip, at a quarter speed.
    func testCaptureStrips() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = launch(["-PlainAnimationSpeed", "0.25"])
        XCTAssertTrue(open("Game night", in: app), "Game night opens")
        let capsule = app.descendants(matching: .any)["chat.countdown.answer.late"].firstMatch
        XCTAssertTrue(capsule.waitFor(timeout: 10))
        pause(1)
        shot("countdown-fold-00")
        capsule.tap()
        let start = Date()
        var index = 1
        while Date().timeIntervalSince(start) < 3 {
            shot(String(format: "countdown-fold-%02d", index))
            index += 1
        }
        app.terminate()
        let again = launch(["-PlainAnimationSpeed", "0.25"])
        XCTAssertTrue(open("Leo Park", in: again), "Leo's chat opens")
        let flipStart = Date()
        index = 0
        while Date().timeIntervalSince(flipStart) < 35 {
            shot(String(format: "countdown-zero-%02d", index))
            index += 1
        }
    }

    // MARK: Helpers

    private func launch(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "countdown", "-PlainMessagesOpen", "list"] + extra
        app.launch()
        return app
    }

    private func open(_ title: String, in app: XCUIApplication) -> Bool {
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        guard list.waitFor(timeout: 30) else { return false }
        pause(1)
        if app.keyboards.firstMatch.exists {
            app.closeSearchSheet()
            pause(1)
        }
        let match = NSPredicate(format: "label BEGINSWITH %@", title)
        let pinned = app.descendants(matching: .any).matching(identifier: "messages.pinned").matching(match).firstMatch
        let row = app.descendants(matching: .any).matching(identifier: "messages.row").matching(match).firstMatch
        for _ in 0..<4 where !(pinned.exists && pinned.isHittable) && !(row.exists && row.isHittable) {
            list.swipeUp()
            pause(0.5)
        }
        if pinned.exists, pinned.isHittable { pinned.tap() } else if row.exists { row.tap() } else { return false }
        return app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 10)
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

    /// Dismisses a long-press menu by tapping the navigation bar's title area (never inside the
    /// menu or its reaction row), falling back to the top 3% of the window when no bar is present.
    private func dismissMenu(_ item: XCUIElement, in app: XCUIApplication) {
        let navBar = app.navigationBars.firstMatch
        let target: XCUICoordinate = navBar.exists
            ? navBar.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            : app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.03))
        for _ in 0..<3 where item.exists {
            target.tap()
            _ = item.waitForNonExistence(timeout: 3)
        }
    }

    /// The message whose spoken label has `text` and, after it, `more`.
    private func bubble(saying text: String, and more: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", text, more)).firstMatch
    }
}
#endif
