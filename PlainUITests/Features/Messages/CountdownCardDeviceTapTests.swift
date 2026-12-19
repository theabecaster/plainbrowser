import XCTest

/// One tap on a real countdown card on a real phone (never a simulator; the owner's Duo only when he
/// says it is free, with Plain Dev):
/// the card a real sender's countdown put up, tapped where `PLAIN_CARD_TAP` says ("lock:I'm in",
/// "island:Late", "lock:card"). A script around it sends the countdown and checks on the sender's
/// side that the answer arrived (build/fix-activity-buttons-proof/device-tap.sh). Shots before and
/// after the tap are kept; the test alone proves only the tap, the sender's side proves delivery. Not DEBUG-only: it drives the system alone, so it also runs against a
/// Release Plain Dev (`-configuration Release`), the build TestFlight ships.
@MainActor
final class CountdownCardDeviceTapTests: XCTestCase {
    override func setUp() {
        super.setUp()
        // A target that is missing or cannot be hit stops the run: no tap lands anywhere else.
        continueAfterFailure = false
    }

    func testTapTheRealCard() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("a real card on the test iPhone only")
        #else
        let request = ProcessInfo.processInfo.environment["PLAIN_CARD_TAP"] ?? ""
        try XCTSkipIf(request.isEmpty, "PLAIN_CARD_TAP names the tap")
        let parts = request.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, ["lock", "island"].contains(parts[0]), !parts[1].isEmpty else {
            XCTFail("PLAIN_CARD_TAP is <lock|island>:<button title|card>, not \(request)")
            return
        }
        let place = parts[0], title = parts[1]
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        // PLAIN_CARD_LOCKED=<s>: the phone is locked (side button) and stays locked that long, so
        // a passcode phone's protected data is gone; then the screen wakes on the Lock Screen,
        // still locked, and the card is tapped there (fix-activity-locked: the owner's In did
        // nothing on his locked phone).
        let lockedSeconds = TimeInterval(ProcessInfo.processInfo.environment["PLAIN_CARD_LOCKED"] ?? "") ?? 0
        if lockedSeconds > 0 {
            guard place == "lock" else {
                XCTFail("PLAIN_CARD_LOCKED is for a Lock Screen tap")
                return
            }
            let lockButton = NSSelectorFromString("pressLockButton")
            try XCTSkipUnless(XCUIDevice.shared.responds(to: lockButton), "no lock button to press")
            XCUIDevice.shared.press(.home)
            settle(2)
            _ = XCUIDevice.shared.perform(lockButton)
            settle(lockedSeconds)
            _ = XCUIDevice.shared.perform(lockButton)
            settle(3)
        } else {
            // A phone left on its Lock Screen (no passcode: the test iPhone) is opened first, so
            // the island and Notification Center are reached from the Home Screen. On the Home
            // Screen the swipe up does nothing; a passcode phone only shows its keypad (nothing is
            // typed), and the hittable checks below then stop the run.
            XCUIDevice.shared.press(.home)
            settle(1)
            springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.995))
                .press(forDuration: 0.05, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)))
            settle(1.5)
            XCUIDevice.shared.press(.home)
            settle(2)
        }
        if lockedSeconds > 0 {
            // Woken on the Lock Screen: the card is already there.
        } else if place == "island" {
            let island = CGVector(dx: 0.5, dy: 37 / max(springboard.frame.height, 1))
            springboard.coordinate(withNormalizedOffset: island).press(forDuration: 1.2)
            settle(1.5)
        } else {
            let top = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.002))
            top.press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.7)))
            settle(3)
        }
        shot("\(place)-before")
        // Locked: each test run needs the phone unlocked to start, so one run taps every answer
        // it names ("I'm in|Late|Can't"), a few seconds apart, before the Lock Screen dims.
        let titles = lockedSeconds > 0 ? title.split(separator: "|").map(String.init) : [title]
        for (n, title) in titles.enumerated() {
            let target: XCUIElement = title == "card"
                ? springboard.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Phone'")).firstMatch
                : springboard.buttons[title].firstMatch
            if n > 0, !target.waitForExistence(timeout: 3) {
                // The screen went dark after the last tap: the side button wakes it, still locked.
                _ = XCUIDevice.shared.perform(NSSelectorFromString("pressLockButton"))
                settle(3)
            }
            if title == "card" {
                // The card's body (its name row), found from its first answer: a label search
                // also matches the sender's notification below it.
                let first = springboard.buttons["I'm in"].firstMatch
                XCTAssertTrue(first.waitForExistence(timeout: 10), "no card on the \(place)")
                XCTAssertTrue(first.isHittable, "the card on the \(place) is not hittable")
                let f = first.frame, screen = springboard.frame
                springboard.coordinate(withNormalizedOffset: .zero)
                    .withOffset(CGVector(dx: f.midX - screen.minX, dy: f.minY - 70 - screen.minY)).tap()
                // The card's link opens Plain Dev; a tap that missed the card leaves it closed.
                let plain = XCUIApplication.isolated() // the app under test; only its state is read, it is not launched
                XCTAssertTrue(plain.wait(for: .runningForeground, timeout: 10), "the card tap did not open Plain Dev")
                settle(3)
                shot("\(place)-after")
                continue
            }
            XCTAssertTrue(target.waitForExistence(timeout: 10), "no \(title) on the \(place) card")
            // A dimmed Lock Screen keeps the card in the tree but not hittable: a tap there lands
            // nowhere ({-1, -1}) and must fail, not pass.
            XCTAssertTrue(target.isHittable, "\(title) on the \(place) card is not hittable")
            target.tap()
            // PLAIN_CARD_STRIP=1: a frame every half second for the first 3 s after the tap, so a
            // strip shows how soon the card draws the answer (fix-liveactivity-chosen).
            if ProcessInfo.processInfo.environment["PLAIN_CARD_STRIP"] == "1" {
                for k in 1...6 {
                    settle(0.5)
                    shot("\(place)-\(n + 1)-t\(k * 5)")
                }
            }
            settle(lockedSeconds > 0 ? 5 : 3)
            shot(titles.count > 1 ? "\(place)-after-\(n + 1)" : "\(place)-after")
        }
        if title == "card" {
            // Plain Dev with its real account is never driven from here (test isolation): the
            // shot shows the chat it opened, the sender's read receipt proves it.
            settle(3)
            shot("\(place)-opened")
        }
        #endif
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
