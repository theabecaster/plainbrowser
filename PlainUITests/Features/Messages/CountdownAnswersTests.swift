#if DEBUG
import XCTest

/// The countdown's answer buttons (countdown-answers-clear, owner 2026-12-16): "👍 I'm in",
/// "⏳ Late", "👎 Can't" under someone else's running countdown, VoiceOver's group and words, and
/// the one-time moment over the first countdown a person can answer ("Ana started a countdown. Tap
/// one to answer."), gone at the first answer or when the chat closes. On the made-up data
/// (`-PlainMessagesDesign countdown`, Game night holds Ana's running countdown); the moment shows
/// only with `-PlainCountdownIntro` (the made-up account has had it otherwise). Debug builds.
///
/// With `PLAIN_CAPTURE=1` the frame strip of the moment runs too.
@MainActor
final class CountdownAnswersTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    /// The buttons say their whole answer to VoiceOver, the emoji silent, as one group named for
    /// whose countdown it is; a tap answers and they go.
    func testButtonsSayTheirAnswer() throws {
        let app = launch()
        XCTAssertTrue(open("Game night", in: app), "Game night opens")
        let going = app.buttons["chat.countdown.answer.in"].firstMatch
        XCTAssertTrue(going.waitFor(timeout: 10), "Ana's countdown offers I'm in as a button")
        XCTAssertEqual(going.label, "I'm in", "the word alone, no emoji")
        XCTAssertEqual(app.buttons["chat.countdown.answer.late"].firstMatch.label, "Late")
        XCTAssertEqual(app.buttons["chat.countdown.answer.out"].firstMatch.label, "Can't")
        let group = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Answer to Ana's countdown")).firstMatch
        XCTAssertTrue(group.exists, "the three are one group, named for Ana's countdown")
        XCTAssertFalse(line(in: app).exists, "no first-time line for an account that has had it")
        pause(1)
        shot("countdown-answers-buttons")
        app.buttons["chat.countdown.answer.late"].firstMatch.tap()
        XCTAssertTrue(going.waitForAbsence(timeout: 5), "the buttons go once answered")
        pause(1.5)
        shot("countdown-answers-answered")
    }

    /// An answer the server takes a moment to show (countdown-answer-pending, owner 2026-12-19):
    /// the tapped button waits at once (selected, its emoji breathing, the others stepped back),
    /// another tap meanwhile changes nothing, and the buttons go once the answer is shown.
    func testATappedAnswerWaitsThenShows() throws {
        let app = launch(["-PlainCountdownAnswerDelay", "4"])
        XCTAssertTrue(open("Game night", in: app), "Game night opens")
        let late = app.buttons["chat.countdown.answer.late"].firstMatch
        XCTAssertTrue(late.waitFor(timeout: 10))
        pause(1)
        shot("countdown-wait-0-before")
        late.tap()
        XCTAssertTrue(late.isSelected, "the tapped answer waits at once")
        // Four shots about a third of a breath apart: the emoji's ink is seen changing.
        for index in 1...4 {
            shot("countdown-wait-1-waiting-\(index)")
            pause(0.2)
        }
        // A second answer while it waits does nothing.
        app.buttons["chat.countdown.answer.in"].firstMatch.tap()
        XCTAssertTrue(late.isSelected, "still Late waiting")
        XCTAssertFalse(app.buttons["chat.countdown.answer.in"].firstMatch.isSelected)
        XCTAssertTrue(late.waitForAbsence(timeout: 8), "the buttons go once the answer shows")
        pause(1.5)
        shot("countdown-wait-3-shown")
    }

    /// An answer that never shows: after the wait's limit the buttons come back, none selected.
    func testAnAnswerNeverShownComesBack() throws {
        let app = launch(["-PlainCountdownAnswerRefuse"])
        XCTAssertTrue(open("Game night", in: app), "Game night opens")
        let out = app.buttons["chat.countdown.answer.out"].firstMatch
        XCTAssertTrue(out.waitFor(timeout: 10))
        out.tap()
        XCTAssertTrue(out.isSelected, "waiting")
        let back = NSPredicate { _, _ in !out.isSelected }
        let came = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: back, object: nil)], timeout: 12)
        XCTAssertEqual(came, .completed, "the answer goes back after the limit")
        shot("countdown-wait-refused")
        XCTAssertTrue(app.buttons["chat.countdown.answer.in"].firstMatch.exists, "the buttons are all there again")
    }

    /// The first time: the line over the buttons, read first in the group; the first answer
    /// ends it, and it does not come back in this chat.
    func testFirstTimeMomentEndsWithTheFirstAnswer() throws {
        let app = launch(["-PlainCountdownIntro"])
        XCTAssertTrue(open("Game night", in: app), "Game night opens")
        XCTAssertTrue(line(in: app).waitFor(timeout: 10), "the first-time line shows over Ana's buttons")
        XCTAssertTrue(app.buttons["chat.countdown.answer.in"].firstMatch.exists)
        pause(2)
        shot("countdown-answers-first-time")
        app.buttons["chat.countdown.answer.in"].firstMatch.tap()
        XCTAssertTrue(line(in: app).waitForAbsence(timeout: 5), "the first answer ends the line")
        pause(1.5)
        shot("countdown-answers-first-time-answered")
    }

    /// Leaving the chat after the line showed ends the moment too: opened again, the buttons stand
    /// alone.
    func testFirstTimeMomentEndsWhenTheChatCloses() throws {
        let app = launch(["-PlainCountdownIntro"])
        XCTAssertTrue(open("Game night", in: app), "Game night opens")
        XCTAssertTrue(line(in: app).waitFor(timeout: 10), "the first-time line shows")
        app.buttons["chat.back"].firstMatch.tap()
        XCTAssertTrue(open("Game night", in: app), "Game night opens again")
        XCTAssertTrue(app.buttons["chat.countdown.answer.in"].firstMatch.waitFor(timeout: 10), "the buttons are still there")
        pause(1)
        XCTAssertFalse(line(in: app).exists, "the line never shows a second time")
    }

    /// The moment's frame strip: the line, then the one sweep of light across the buttons.
    /// In the appearance the run gives (the matrix's rows set it: 17-dark is the dark strip); the
    /// shots never claim an appearance of their own.
    func testCaptureFirstTimeStrip() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        // At the real speed: under `-PlainAnimationSpeed` the window's slowed animations never
        // report done to XCUITest on the Duo's inner screen, and each step there waited its full
        // 60 s for idle (duo-inner run, 2026-12-16; at the real speed the same steps idle at once).
        // The sweep is 0.9 s after 0.5 s: the shots (about ten a second) cover it.
        let app = launch(["-PlainCountdownIntro"])
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        XCTAssertTrue(list.waitFor(timeout: 30))
        XCTAssertTrue(open("Game night", in: app), "Game night opens")
        let start = Date()
        var index = 0
        while Date().timeIntervalSince(start) < 3 {
            shot(String(format: "countdown-intro-%02d", index))
            index += 1
        }
    }

    // MARK: Helpers

    private func line(in app: XCUIApplication) -> XCUIElement {
        app.staticTexts["Ana started a countdown. Tap one to answer."].firstMatch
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
}
#endif
