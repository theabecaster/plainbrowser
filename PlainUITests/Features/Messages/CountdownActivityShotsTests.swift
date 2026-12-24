#if DEBUG
import XCTest

/// Design proof for the countdown Live Activity (countdown-activity-v2): every presentation the
/// system shows (Lock Screen, compact, minimal, expanded) in light and dark, from cards the probe
/// starts with real-looking records (`-PlainActivityProbe show`). Screenshots only; the lead reads
/// them. On the iPhone Duo's outer screen the island is narrow (`isDynamicIslandLimitedInWidth`).
@MainActor
final class CountdownActivityShotsTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = true
        // Nine looks, three shots each (about 20 s a look): past the plan's default allowance,
        // never a hang.
        executionTimeAllowance = 900
    }

    func testEveryPresentationLight() throws { try presentations(in: [.light]) }

    func testEveryPresentationDark() throws { try presentations(in: [.dark]) }

    // The card in each app icon's colors (countdown-card-colors): one test per icon and
    // appearance, three looks each (In chosen, unanswered, Now), so each stays far under the
    // test's time allowance. "two" puts a second card up, so the island shows the minimal form.
    func testDawnLight() throws { try icon("Dawn", .light) }
    func testDawnDark() throws { try icon("Dawn", .dark) }
    func testNightLight() throws { try icon("Night", .light) }
    func testNightDark() throws { try icon("Night", .dark) }
    func testCoralLight() throws { try icon("Coral", .light) }
    func testCoralDark() throws { try icon("Coral", .dark) }
    func testPaperLight() throws { try icon("Paper", .light) }
    func testPaperDark() throws { try icon("Paper", .dark) }

    private func icon(_ name: String, _ appearance: XCUIDevice.Appearance) throws {
        try presentations(in: [appearance], styles: ["answer", "open", "now", "two"].map { "\($0)@\(name)" })
    }

    private func presentations(in appearances: [XCUIDevice.Appearance], styles fixed: [String]? = nil) throws {
        // A design capture (minutes of screenshots): on request only, as the other captures.
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        // `PLAIN_SHOTS_STYLES` narrows the looks (a device run takes "two" alone); "<look>@<icon>"
        // draws it in that app icon's colors ("answer@Coral").
        let styles = fixed ?? ProcessInfo.processInfo.environment["PLAIN_SHOTS_STYLES"]?.split(separator: ",").map(String.init)
            ?? ["answer", "nophoto", "long", "group", "alone", "mine", "now", "hidden", "two"]
        answerTheFirstCardQuestion()
        let twice = ProcessInfo.processInfo.environment["PLAIN_SHOTS_TWICE"] == "1"
        for appearance in appearances {
            XCUIDevice.shared.appearance = appearance
            let mode = appearance == .dark ? "dark" : "light"
            for style in styles {
                let app = show(style)
                let name = style.replacingOccurrences(of: "@", with: "-")
                // Away from Plain (its own card hides in the island while it is in front).
                let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
                springboard.activate()
                // The island takes the card a moment after Plain leaves.
                settle(4)
                shot("\(name)-\(mode)-island")
                // `PLAIN_SHOTS_TWICE`: the same view again seconds later, to see what moves.
                if twice {
                    settle(5)
                    shot("\(name)-\(mode)-island-later")
                }
                // The expanded island: a long press on it, near the top centre.
                // On a wide, short screen (the Duo's outer one) the island stands upright at the
                // top right; elsewhere it lies at the top centre.
                let frame = springboard.frame
                let upright = frame.width / max(frame.height, 1) > 0.6
                let island = upright ? CGVector(dx: 0.9, dy: 0.12) : CGVector(dx: 0.5, dy: 0.03)
                springboard.coordinate(withNormalizedOffset: island).press(forDuration: 1.2)
                settle(1.5)
                // A shot without the card (a press that opened Control Center, a card not up yet)
                // fails the test: the card is waited for first, then photographed.
                XCTAssertTrue(cardShows(in: springboard), "no card in \(name)-\(mode)-expanded")
                shot("\(name)-\(mode)-expanded")
                XCUIDevice.shared.press(.home)
                settle(1)
                // The Lock Screen's card, seen in the cover sheet pulled down from the top: the
                // same view, without locking the phone (a locked test phone ends the run).
                let top = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.002))
                top.press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.7)))
                // The cover sheet draws its cards a moment after it lands (longer on a device).
                settle(5)
                // The system's first-card question sits under the card until answered.
                // Answering it plays the system's own highlight on the card: let it settle.
                var answered = false
                for title in ["Always Allow", "Allow"] where springboard.buttons[title].firstMatch.exists {
                    springboard.buttons[title].firstMatch.tap()
                    settle(4)
                    answered = true
                }
                // The highlight outlasts the wait: close the cover sheet and pull it down again.
                if answered {
                    let bottom = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.995))
                    bottom.press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)))
                    settle(1.5)
                    top.press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.7)))
                    settle(5)
                }
                XCTAssertTrue(cardShows(in: springboard), "no card in \(name)-\(mode)-lock")
                shot("\(name)-\(mode)-lock")
                if twice {
                    settle(5)
                    shot("\(name)-\(mode)-lock-later")
                }
                let bottom = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.995))
                bottom.press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)))
                settle(1.5)
                app.terminate()
            }
        }
        XCUIDevice.shared.appearance = .light
        _ = phase("end")
    }

    /// The island's time ticks in its gradient (owner, 2026-12-16; b84 to b88 froze it): the
    /// compact island, narrow on the iPhone Duo's outer screen, shot twice ten seconds apart;
    /// the times read off the two shots must differ (checked on the contact sheet).
    func testTheIslandTimeTicks() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        answerTheFirstCardQuestion()
        // `PLAIN_TICKS_ONLY` ("tenmin,hundredmin"): only those boundary cards, no icon round.
        let only = ProcessInfo.processInfo.environment["PLAIN_TICKS_ONLY"]?.split(separator: ",").map(String.init)
        for icon in only == nil ? ["Dawn", "Night", "Coral", "Paper"] : [] {
            let app = show("alone@\(icon)")
            XCUIApplication(bundleIdentifier: "com.apple.springboard").activate()
            settle(4)
            shot("ticks-\(icon)-a")
            settle(10)
            shot("ticks-\(icon)-b")
            app.terminate()
        }
        // Across a digit boundary: drawn at 10:0x, 1:00:0x and (narrow) 100:0x, shot again after
        // 9:59, 59:59 and 99:59.
        for style in only ?? ["tenmin", "hour", "hundredmin"] {
            let app = show("\(style)@Dawn")
            XCUIApplication(bundleIdentifier: "com.apple.springboard").activate()
            settle(2)
            shot("ticks-\(style)-a")
            settle(12)
            shot("ticks-\(style)-b")
            app.terminate()
        }
        _ = phase("end")
    }

    /// The longest countdown (4:15:00) shows its whole time in the expanded island: the system's
    /// text for the island holds the full "4:14:5x", never an ellipsis.
    func testLongestTimeIsWholeInTheExpandedIsland() throws {
        let app = show("max")
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        springboard.activate()
        settle(4)
        let frame = springboard.frame
        let upright = frame.width / max(frame.height, 1) > 0.6
        let island = upright ? CGVector(dx: 0.9, dy: 0.12) : CGVector(dx: 0.5, dy: 0.03)
        springboard.coordinate(withNormalizedOffset: island).press(forDuration: 1.2)
        settle(1.5)
        shot("max-expanded")
        let whole = NSPredicate(format: "label MATCHES %@", "^(4:1[0-4]:[0-5][0-9]|4 hours?,? 1[0-4] minutes?.*)$")
        let times = springboard.staticTexts.matching(whole)
        XCTAssertTrue(times.firstMatch.waitFor(timeout: 5), "the expanded island shows the whole time (see max-expanded)")
        // Queried, not listed: the ticking time replaces its element every second.
        let cut = NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@", "4:", "…")
        XCTAssertEqual(springboard.staticTexts.matching(cut).count, 0, "a cut time in the expanded island")
        XCUIDevice.shared.press(.home)
        app.terminate()
        _ = phase("end")
    }

    // MARK: Helpers

    /// On a freshly reset simulator the first card waits for the system's question ("Allow Live
    /// Activities?"): until it is answered the island does not expand (on the Duo's outer screen
    /// the press opens Control Center instead), and answering it paints the card yellow for longer
    /// than a shot waits. So one card goes up first, the question is answered on the Lock Screen,
    /// and the looks are photographed after that. No-op once answered.
    private func answerTheFirstCardQuestion() {
        let app = show("open")
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        springboard.activate()
        settle(3)
        let top = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.002))
        top.press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.7)))
        settle(4)
        var answered = false
        for title in ["Always Allow", "Allow"] where springboard.buttons[title].firstMatch.exists {
            springboard.buttons[title].firstMatch.tap()
            answered = true
        }
        // The system's highlight after the answer: let it run out before any look.
        if answered { settle(15) }
        let bottom = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.995))
        bottom.press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)))
        settle(1.5)
        app.terminate()
    }

    /// Whether the probe's card is on screen: its one combined element, whose label starts with the
    /// card's headline (the probe's made-up senders, "You" as a word, never "YouTube", or
    /// "Countdown" without the words). The compact and minimal island expose no text to the test; their shots are read on
    /// the sheet.
    private func cardShows(in springboard: XCUIApplication) -> Bool {
        let headline = NSPredicate(
            format: "label BEGINSWITH 'Ana' OR label BEGINSWITH 'Leo' OR label BEGINSWITH 'Marta' OR label == 'You' OR label BEGINSWITH 'You,' OR label BEGINSWITH 'You ' OR label BEGINSWITH 'Countdown' OR label BEGINSWITH 'Your countdown'"
        )
        return springboard.descendants(matching: .any).matching(headline).firstMatch.waitFor(timeout: 5)
    }

    private func show(_ style: String) -> XCUIApplication {
        let app = phase("show", extra: ["-PlainActivityProbeStyle", style])
        let text = app.staticTexts["activity.probe"].firstMatch.label
        let cards = style.hasPrefix("two") ? 2 : 1
        XCTAssertTrue(text.contains("style=\(style) started=\(cards) live=\(cards) done"), "probe show \(style): \(text)")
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

    /// Lets the system draw the card (no event to wait for outside the app's process).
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
