import XCTest

/// One tap on a real countdown card on the test iPhone (never a simulator, never the owner's Duo):
/// the card a real sender's countdown put up, tapped where `PLAIN_CARD_TAP` says ("lock:I'm in",
/// "island:Late", "lock:card"). A script around it sends the countdown and checks on the sender's
/// side that the answer arrived (build/fix-activity-buttons-proof/device-tap.sh). Shots before and
/// after the tap are kept; the test alone proves only the tap, the sender's side proves delivery. Not DEBUG-only: it drives the system alone, so it also runs against a
/// Release Plain Dev (`-configuration Release`), the build TestFlight ships.
@MainActor
final class CountdownCardDeviceTapTests: XCTestCase {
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
        XCUIDevice.shared.press(.home)
        settle(2)
        if place == "island" {
            let island = CGVector(dx: 0.5, dy: 37 / max(springboard.frame.height, 1))
            springboard.coordinate(withNormalizedOffset: island).press(forDuration: 1.2)
            settle(1.5)
        } else {
            let top = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.002))
            top.press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.7)))
            settle(3)
        }
        shot("\(place)-before")
        let target: XCUIElement = title == "card"
            ? springboard.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Phone'")).firstMatch
            : springboard.buttons[title].firstMatch
        XCTAssertTrue(target.waitForExistence(timeout: 10), "no \(title) on the \(place) card")
        target.tap()
        settle(3)
        shot("\(place)-after")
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
