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
        XCTAssertTrue(bubble(saying: "Squads in 10", and: testLanguage == "es" ? "minutos" : "minutes left", in: app).exists, "Ana's countdown counts")
        XCTAssertTrue(bubble(saying: "I'm on", and: "Ana Reyes: In, Leo Park: In", in: app).exists, "the user's countdown names who is in")
        pause(1)
        shot("countdown-group")
        capsule.tap()
        XCTAssertTrue(capsule.waitForNonExistence(timeout: 5), "the capsules go once answered")
        XCTAssertTrue(bubble(saying: "Squads in 10", and: LF("Your answer: %@", L("I'm in")), in: app).waitFor(timeout: 5), "the answer shows")
        pause(1)
        shot("countdown-answered")
    }

    /// Hold Send: the presets; a pick sends the message with that countdown.
    func testHoldSendSendsWithACountdown() throws {
        let app = launch()
        // Run club: no countdown runs there (Game night has Ana's, so its presets are dimmed).
        XCTAssertTrue(open("Run club", in: app), "Run club opens")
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
        XCTAssertTrue(bubble(saying: "Online now", and: L("Countdown"), in: app).waitFor(timeout: 5), "the message went with its countdown")
        pause(1)
        shot("countdown-sent")
    }

    /// + › Countdown: the chip, then Send with nothing typed sends "On in 20 min".
    func testPlusMenuCountdownWithNoWords() throws {
        let app = launch()
        XCTAssertTrue(open("Run club", in: app), "Run club opens")
        let plus = app.buttons["chat.composer.attach"]
        XCTAssertTrue(plus.waitFor(timeout: 5))
        plus.tap()
        let countdown = app.buttons[L("Countdown")].firstMatch
        XCTAssertTrue(countdown.waitFor(timeout: 5), "+ offers Countdown")
        countdown.tap()
        let twenty = app.buttons["chat.countdown.preset.1200"].firstMatch
        XCTAssertTrue(twenty.waitFor(timeout: 5))
        twenty.tap()
        XCTAssertTrue(app.staticTexts["chat.countdown.chip"].waitFor(timeout: 5), "the chip sits above the field")
        pause(0.5)
        shot("countdown-chip")
        app.buttons["chat.composer.send"].tap()
        XCTAssertTrue(bubble(saying: LF("On in %@", "20 min"), and: L("Countdown"), in: app).waitFor(timeout: 5), "an empty message says it")
    }

    /// Owner, 2026-12-15: while someone else's countdown runs in a chat (Ana's in Game night),
    /// Countdown stays, dimmed, saying whose and the time left: holding Send shows the presets
    /// dimmed under that line, and + has a dimmed Countdown row with it. Send still sends the words.
    func testCountdownDimmedWhileSomeoneElsesRuns() throws {
        let app = launch()
        XCTAssertTrue(open("Game night", in: app), "Game night opens")
        let field = app.textViews["chat.composer.field"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        field.tap()
        field.typeText("Me too")
        let send = app.buttons["chat.composer.send"]
        XCTAssertTrue(send.waitFor(timeout: 5))
        // Typed keys put the simulator's own keyboard away, and the next touch brings it back: over the menu, if
        // that touch is the hold. A person's keyboard is up all along.
        field.tap()
        if app.keyboards.firstMatch.waitFor(timeout: 2) { app.keyboards.firstMatch.waitForStableFrame() }
        send.press(forDuration: 1.0)
        let ten = app.buttons["chat.countdown.preset.600"].firstMatch
        XCTAssertTrue(ten.waitFor(timeout: 5), "the hold shows the presets while Ana's runs")
        XCTAssertFalse(ten.isEnabled, "the presets are dimmed while Ana's runs")
        let line = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@ AND label ENDSWITH %@", "Ana · ", " left")).firstMatch
        XCTAssertTrue(line.waitFor(timeout: 5), "the hold says whose countdown runs and its time left")
        XCTAssertTrue(line.isHittable, "nothing covers it")
        pause(0.5)
        shot("countdown-hold-blocked")
        // Dismiss the menu with a tap beside it: it can cover the field.
        let window = app.windows.firstMatch.frame
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: (window.minX + ten.frame.minX) / 2, dy: ten.frame.midY)).tap()
        XCTAssertTrue(ten.waitForNonExistence(timeout: 5), "the hold menu closes")
        pause(0.5)
        let plus = app.buttons["chat.composer.attach"]
        XCTAssertTrue(plus.waitFor(timeout: 5))
        plus.tap()
        let countdown = app.buttons["chat.attach.countdown"].firstMatch
        XCTAssertTrue(countdown.waitFor(timeout: 5), "+ keeps Countdown while Ana's runs")
        XCTAssertFalse(countdown.isEnabled, "+ › Countdown is dimmed while Ana's runs")
        let plusLine = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "Ana · ", " left")).firstMatch
        XCTAssertTrue(plusLine.waitFor(timeout: 5), "+ › Countdown says whose countdown runs and its time left")
        pause(0.5)
        shot("countdown-plus-blocked")
    }

    /// The list (owner, 2026-12-14: "show the countdowns in the thread list"): Leo's chat, whose
    /// countdown runs, shows its ring and time in place of the row's time.
    func testListRowShowsTheRunningCountdown() throws {
        let app = launch()
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        XCTAssertTrue(list.waitFor(timeout: 30))
        if app.keyboards.firstMatch.exists { app.closeSearchSheet() }
        // The row is one accessibility element; its label says the countdown in place of the time.
        let row = app.descendants(matching: .any).matching(identifier: "messages.row")
            .matching(NSPredicate(format: "label CONTAINS %@", "Countdown,")).firstMatch
        XCTAssertTrue(row.waitFor(timeout: 10), "a row shows its countdown")
        shot("countdown-list-row")
    }

    /// The sender's menu: +5 Min, then Cancel Countdown; the record says Cancelled.
    func testSenderAddsFiveThenCancels() throws {
        let app = launch()
        XCTAssertTrue(open("Game night", in: app), "Game night opens")
        let own = bubble(saying: "I'm on", and: L("Countdown"), in: app)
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
        XCTAssertTrue(bubble(saying: "I'm on", and: L("Countdown cancelled"), in: app).waitFor(timeout: 5), "cancelled")
    }

    /// Nudge from zero: the mentions of who said Late or nothing go into the composer.
    func testNudgeFillsTheComposer() throws {
        let app = launch()
        XCTAssertTrue(open("Game night", in: app), "Game night opens")
        let now = bubble(saying: "Round two?", and: L("Countdown, now"), in: app)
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
        let leo = bubble(saying: "On in 1 min", and: L("Countdown"), in: app)
        XCTAssertTrue(leo.waitFor(timeout: 10))
        XCTAssertTrue(bubble(saying: "On in 1 min", and: L("Countdown, now"), in: app).waitFor(timeout: 30), "zero says Now")
        pause(1)
        shot("countdown-now")
    }

    /// Tapping a countdown Live Activity opens its chat link: Messages opens on that conversation
    /// with the countdown message visible, both on a cold launch and while Plain is running.
    func testCountdownLinkOpensChatAtTheMessage() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "countdown"]
        // Game night (`id(113)`) and Ana's running countdown ("Squads in 10, bring snacks", `id(9005)`).
        open(
            app,
            chatLink(
                conversation: "00000000-0000-4000-8000-000000000113",
                message: "00000000-0000-4000-8000-000000009005"
            ),
            cold: true
        )
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 15), "the chat link opens the conversation")
        XCTAssertTrue(bubble(saying: "Squads in 10", and: testLanguage == "es" ? "minutos" : "minutes left", in: app).waitFor(timeout: 10), "the countdown message is visible")

        // While running, another countdown link switches to Leo Park (`id(103)`) at "On in 1 min" (`id(9006)`).
        open(
            app,
            chatLink(
                conversation: "00000000-0000-4000-8000-000000000103",
                message: "00000000-0000-4000-8000-000000009006"
            )
        )
        XCTAssertTrue(bubble(saying: "On in 1 min", and: L("Countdown"), in: app).waitFor(timeout: 10), "the second countdown message is visible")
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
        XCTAssertTrue(bubble(saying: "Squads in 10", and: testLanguage == "es" ? "minutos" : "minutes left", in: app).waitFor(timeout: 5), "Ana's running countdown is in view")
        pause(1)
        shot("countdown-1-running")

        // Scroll up to the ended record and the Now bubble, then return to the bottom.
        let ended = bubble(saying: "Rocket League at 9", and: L("Countdown ended"), in: app)
        for _ in 0..<6 where !(ended.exists && ended.isHittable) {
            history.swipeDown()
            pause(0.5)
        }
        XCTAssertTrue(ended.waitFor(timeout: 5), "the ended countdown record is in view")
        XCTAssertTrue(bubble(saying: "Round two?", and: L("Countdown, now"), in: app).waitFor(timeout: 5), "the Now countdown is in view")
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

        // Long-press Ana's countdown bubble to show its answer menu, then answer through the menu.
        let ana = bubble(saying: "Squads in 10", and: L("Countdown"), in: app)
        XCTAssertTrue(ana.waitFor(timeout: 5), "Ana's countdown bubble is ready")
        ana.press(forDuration: 1.0)
        let answerMenu = app.buttons["chat.menu.countdown.in"].firstMatch
        XCTAssertTrue(answerMenu.waitFor(timeout: 5), "Ana's countdown menu offers answers")
        pause(1)
        shot("countdown-3-answer-menu")
        answerMenu.tap()

        // The answer through the menu dismisses the capsules and adds no reaction.
        XCTAssertTrue(capsule.waitForNonExistence(timeout: 5), "the capsules go once answered")
        XCTAssertTrue(bubble(saying: "Squads in 10", and: LF("Your answer: %@", L("I'm in")), in: app).waitFor(timeout: 5), "the user's answer shows")
        let reacted = app.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@ AND (label CONTAINS %@ OR label CONTAINS %@ OR label CONTAINS %@ OR label CONTAINS %@ OR label CONTAINS %@ OR label CONTAINS %@)",
            "Squads in 10", "❤️", "👍", "👎", "😆", "😮", "😢"
        )).firstMatch
        XCTAssertFalse(reacted.exists, "the answer adds no reaction")
        pause(1)
        shot("countdown-4-answered")

        // Long-press the user's own running countdown and cancel it.
        let own = bubble(saying: "I'm on", and: L("Countdown"), in: app)
        for _ in 0..<4 where !(own.exists && own.isHittable) {
            history.swipeDown()
            pause(0.5)
        }
        XCTAssertTrue(own.waitFor(timeout: 5), "the user's running countdown is in view")
        own.press(forDuration: 1.0)
        let cancel = app.buttons["chat.menu.countdown.cancel"].firstMatch
        XCTAssertTrue(cancel.waitFor(timeout: 5), "Cancel Countdown is in the sender's menu")
        cancel.tap()
        let confirm = app.alerts.buttons[L("Cancel Countdown")].firstMatch
        if confirm.waitFor(timeout: 1) { confirm.tap() }
        XCTAssertTrue(bubble(saying: "I'm on", and: L("Countdown cancelled"), in: app).waitFor(timeout: 5), "the countdown shows Cancelled")
        pause(1)
        shot("countdown-5-cancelled")

        // Hold Send with text in the composer to show the presets menu: in Run club, where no
        // countdown runs (Ana's still runs in Game night, so they are dimmed there).
        app.terminate()
        let again = launch()
        XCTAssertTrue(open("Run club", in: again), "Run club opens")
        let field = again.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 5), "the composer field is ready")
        field.tap()
        field.typeText("Ready")
        let send = again.buttons["chat.composer.send"].firstMatch
        XCTAssertTrue(send.waitFor(timeout: 5), "the Send button is ready")
        send.press(forDuration: 1.0)
        let ten = again.buttons["chat.countdown.preset.600"].firstMatch
        XCTAssertTrue(ten.waitFor(timeout: 5), "holding Send offers the countdown presets")
        pause(1)
        shot("countdown-6-start-menu")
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

    /// The app under test's scheme from this bundle's Info.plist, matching `SystemTests`.
    private static let scheme: String = {
        guard let scheme = Bundle(for: CountdownTests.self).object(forInfoDictionaryKey: "PlainLinkScheme") as? String,
              scheme.hasPrefix("plainbrowser") else { preconditionFailure("PlainUITests/Info.plist has no PlainLinkScheme") }
        return scheme
    }()

    private func chatLink(conversation: String, message: String? = nil) -> URL {
        var components = URLComponents(string: "\(Self.scheme)://chat")!
        var items = [URLQueryItem(name: "c", value: conversation)]
        if let message { items.append(URLQueryItem(name: "m", value: message)) }
        components.queryItems = items
        return components.url!
    }

    private func open(_ app: XCUIApplication, _ url: URL, cold: Bool = false) {
        if cold { app.open(url) } else { XCUIDevice.shared.system.open(url) }
        let confirm = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"]
        if confirm.waitFor(timeout: 3) { confirm.tap() }
    }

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

    /// The message whose spoken label has `text` and, after it, `more`.
    private func bubble(saying text: String, and more: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", text, more)).firstMatch
    }
}
#endif
