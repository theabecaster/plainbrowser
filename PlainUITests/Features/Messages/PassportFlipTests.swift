import XCTest

/// The Passport card's turn (docs/decisions.md, "Passport: the card turns as paper"): a tap turns
/// it to the code and back, a sideways drag turns it either way, and VoiceOver's value follows the
/// face that is up. With `-PlainFlipProbe` (Debug) each turn's main-thread cost is printed as
/// `FLIPPROBE` lines for the lane's before-and-after table. Scene: `-PlainPassport home`.
@MainActor
final class PassportFlipTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    private func launch(_ extra: [String] = []) -> (XCUIApplication, XCUIElement) {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", "home"] + extra
        app.launch()
        let card = app.descendants(matching: .any)["passportCard"].firstMatch
        XCTAssertTrue(card.waitFor(timeout: 15), "no card in the home scene")
        // The Passport's opening, and the code drawn, before the first turn.
        pause(2)
        return (app, card)
    }

    private func waitForFace(_ card: XCUIElement, _ face: String, _ why: String) {
        XCTAssertTrue(waitUntil(timeout: 5) { (card.value as? String) == face }, why)
    }

    /// A sideways drag across most of the card, slow enough not to be a flick.
    private func drag(_ card: XCUIElement, rightward: Bool) {
        let from = card.coordinate(withNormalizedOffset: CGVector(dx: rightward ? 0.15 : 0.85, dy: 0.5))
        let to = card.coordinate(withNormalizedOffset: CGVector(dx: rightward ? 0.9 : 0.1, dy: 0.5))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: 300, thenHoldForDuration: 0.1)
    }

    func testTapAndDragTurnTheCard() {
        let (app, card) = launch(["-PlainFlipProbe"])
        attachMainScreen("flip-front")
        card.tap()
        waitForFace(card, "Code", "a tap did not turn the card to the code")
        pause(1)
        attachMainScreen("flip-back")
        card.tap()
        waitForFace(card, "Front", "a tap did not turn the card back")
        pause(1)
        drag(card, rightward: true)
        waitForFace(card, "Code", "a drag to the right did not turn the card")
        pause(1)
        drag(card, rightward: false)
        waitForFace(card, "Front", "a drag to the left did not turn the card back")
        pause(1.5)
        let probe = app.descendants(matching: .any)["flipProbe"].firstMatch
        if probe.exists {
            for line in probe.label.split(separator: "\n") { print("FLIPPROBE \(line)") }
        }
    }
}
