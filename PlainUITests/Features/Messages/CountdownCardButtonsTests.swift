#if DEBUG
import XCTest

/// The countdown card's buttons reach Plain (owner, 2026-12-18: "the In and options buttons on
/// the Live Activity don't work at all now"). A probe card that can be answered goes up; each
/// answer is tapped on the Lock Screen card, and Plain must have received each one
/// (`CountdownActivityProbe.takeAnswer`, through `CountdownAnswerIntent` and
/// `CountdownActivityActions`). A tap on the card itself brings Plain to the front. The expanded
/// island is not tapped here: a synthesized tap there never reaches the card's button on the
/// simulator (2026-12-18), while it does on the test iPhone (`CountdownCardDeviceTapTests`).
@MainActor
final class CountdownCardButtonsTests: XCTestCase {
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    override func setUp() async throws {
        continueAfterFailure = false
    }

    override func tearDown() async throws {
        _ = phase("end")
    }

    func testEachAnswerOnTheLockScreenCardReachesPlain() throws {
        let app = show("open")
        springboard.activate()
        settle(3)
        openLockScreen()
        allowLiveActivitiesIfAsked()
        for title in ["I'm in", "Late", "Can't"] {
            let button = answer(title)
            XCTAssertTrue(button.waitFor(timeout: 10), "no \(title) on the Lock Screen card")
            button.tap()
            // Past the wait: a tap on a card still drawn waiting answers nothing.
            settle(3)
        }
        shot("lock-after-taps")
        XCTAssertEqual(answers(app), "in,late,out", "the Lock Screen card's answers did not all reach Plain")
    }

    /// An answer the probe takes 6 s to take (countdown-answer-pending, owner 2026-12-19): the card
    /// shows Late held from the tap; once Plain has the tap, Late's bar fills and I'm in and Can't
    /// step back alike; a tap on I'm in then changes nothing and is never taken; Late is chosen
    /// once taken. Shots: before, then about every 0.6 s (the seconds since the tap in the log)
    /// (XCUITest does not report a card's toggle state, so the shots show the wait and the probe's
    /// record shows what Plain took).
    func testAnAnswerWaitsOnTheCardThenShows() throws {
        let app = show("open", answer: "6:taken")
        springboard.activate()
        settle(3)
        openLockScreen()
        allowLiveActivitiesIfAsked()
        let late = answer("Late")
        XCTAssertTrue(late.waitFor(timeout: 10), "no Late on the Lock Screen card")
        shot("card-wait-00-before")
        late.tap()
        let tapped = Date()
        series("card-wait", from: tapped, until: 4.5)
        answer("I'm in").tap()
        shot("card-wait-20-second-tap")
        series("card-wait", from: tapped, until: 7.5, first: 21)
        settle(6)
        shot("card-wait-40-chosen")
        XCTAssertEqual(answers(app), "late", "the tap during the wait never reached Plain")
    }

    /// An answer the probe refuses after 3 s: the card waits, shows the refused answer in Coral
    /// with its ! for a moment, then goes back. Shots about every 0.6 s (the seconds since the tap
    /// in the log), then the card back.
    func testARefusedAnswerGoesBackOnTheCard() throws {
        let app = show("open", answer: "3:refused")
        springboard.activate()
        settle(3)
        openLockScreen()
        allowLiveActivitiesIfAsked()
        let out = answer("Can't")
        XCTAssertTrue(out.waitFor(timeout: 10), "no Can't on the Lock Screen card")
        out.tap()
        series("card-refused", from: Date(), until: 9)
        settle(4)
        shot("card-refused-40-back")
        XCTAssertEqual(answers(app), "out")
    }

    func testATapOnTheCardOpensPlain() throws {
        let app = show("open")
        springboard.activate()
        settle(3)
        openLockScreen()
        allowLiveActivitiesIfAsked()
        let headline = springboard.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Ana'")).firstMatch
        XCTAssertTrue(headline.waitFor(timeout: 10), "no card on the Lock Screen")
        headline.tap()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), "a tap on the card did not open Plain")
    }

    // MARK: Helpers

    /// Shots about every 0.6 s until `until` seconds after `start`, named "<prefix>-<nn>" so each
    /// row's sheet pairs them; the seconds since `start` of each go to the test's log.
    private func series(_ prefix: String, from start: Date, until: TimeInterval, first: Int = 1) {
        var index = first
        while Date().timeIntervalSince(start) < until {
            let name = String(format: "%@-%02d", prefix, index)
            print(String(format: "shot %@ at %.1f s", name, Date().timeIntervalSince(start)))
            shot(name)
            index += 1
            settle(0.4)
        }
    }

    /// A card answer: a button to VoiceOver, which XCUITest may still list as a switch (the card
    /// draws answers as toggles, countdown-answer-pending).
    private func answer(_ title: String) -> XCUIElement {
        let button = springboard.buttons[title].firstMatch
        return button.exists ? button : springboard.switches[title].firstMatch.exists ? springboard.switches[title].firstMatch : button
    }

    /// Notification Center over the Home Screen: the Lock Screen's cards, live and tappable.
    private func openLockScreen() {
        let top = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.002))
        top.press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.7)))
        settle(3)
    }

    /// A freshly reset simulator asks once whether Plain may show Live Activities.
    private func allowLiveActivitiesIfAsked() {
        var answered = false
        for title in ["Always Allow", "Allow"] where springboard.buttons[title].firstMatch.exists {
            springboard.buttons[title].firstMatch.tap()
            answered = true
        }
        if answered { settle(3) }
    }

    /// The answers Plain received, in order, read by a fresh launch's probe.
    private func answers(_ app: XCUIApplication) -> String {
        app.terminate()
        let probe = phase("answers")
        let text = probe.staticTexts["activity.probe"].firstMatch.label
        let got = text.components(separatedBy: "got=").last?.components(separatedBy: " ").first ?? ""
        return got
    }

    private func show(_ style: String, answer: String? = nil) -> XCUIApplication {
        let app = phase("show", extra: ["-PlainActivityProbeStyle", style] + (answer.map { ["-PlainActivityProbeAnswer", $0] } ?? []))
        let text = app.staticTexts["activity.probe"].firstMatch.label
        XCTAssertTrue(text.contains("style=\(style) started=1 live=1 done"), "probe show \(style): \(text)")
        return app
    }

    @discardableResult
    private func phase(_ phase: String, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainActivityProbe", phase] + extra
        app.launch()
        let label = app.staticTexts["activity.probe"].firstMatch
        XCTAssertTrue(label.waitFor(timeout: 30), "probe label for \(phase)")
        let done = NSPredicate { _, _ in label.exists && label.label.hasSuffix(" done") }
        let finished = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: done, object: nil)], timeout: 30)
        XCTAssertEqual(finished, .completed, "probe \(phase) did not finish")
        return app
    }

    private func settle(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
#endif
