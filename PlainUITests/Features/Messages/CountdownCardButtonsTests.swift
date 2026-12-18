#if DEBUG
import XCTest

/// The countdown card's buttons reach Plain (owner, 2026-12-18: "the In and options buttons on
/// the Live Activity don't work at all now"). A probe card that can be answered goes up; each
/// answer is tapped on the Lock Screen card and in the expanded island, and Plain must have
/// received each one (`CountdownActivityProbe.noteAnswer`, through `CountdownAnswerIntent` and
/// `CountdownActivityActions`). A tap on the card itself brings Plain to the front.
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
            let button = springboard.buttons[title].firstMatch
            XCTAssertTrue(button.waitFor(timeout: 10), "no \(title) on the Lock Screen card")
            button.tap()
            settle(2)
        }
        shot("lock-after-taps")
        XCTAssertEqual(answers(app), "in,late,out", "the Lock Screen card's answers did not all reach Plain")
    }

    func testAnAnswerInTheExpandedIslandReachesPlain() throws {
        let app = show("open")
        springboard.activate()
        settle(4)
        let frame = springboard.frame
        let island = CGVector(dx: 0.5, dy: 37 / max(frame.height, 1))
        springboard.coordinate(withNormalizedOffset: island).press(forDuration: 1.2)
        settle(1.5)
        let button = springboard.buttons["Late"].firstMatch
        XCTAssertTrue(button.waitFor(timeout: 10), "no Late in the expanded island")
        shot("island-expanded")
        button.tap()
        settle(2)
        XCTAssertEqual(answers(app), "late", "the expanded island's answer did not reach Plain")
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

    private func show(_ style: String) -> XCUIApplication {
        let app = phase("show", extra: ["-PlainActivityProbeStyle", style])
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
