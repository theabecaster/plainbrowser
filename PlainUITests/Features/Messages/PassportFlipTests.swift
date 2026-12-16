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

    /// Asked only after the turn has landed: a query reads the app's accessibility tree on its main
    /// thread, which would land in the probe's numbers.
    private func waitForFace(_ card: XCUIElement, _ face: String, _ why: String) {
        pause(1.2)
        XCTAssertTrue(waitUntil(timeout: 5) { (card.value as? String) == face }, why)
    }

    private func printProbe(_ app: XCUIApplication) {
        let probe = app.descendants(matching: .any)["flipProbe"].firstMatch
        guard probe.waitFor(timeout: 3) else { return }
        for line in probe.label.split(separator: "\n") { print("FLIPPROBE \(line)") }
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
        drag(card, rightward: true)
        waitForFace(card, "Code", "a drag to the right did not turn the card")
        drag(card, rightward: false)
        waitForFace(card, "Front", "a drag to the left did not turn the card back")
        printProbe(app)
    }

    /// The Passport opening, then the phone turning in the hand, then lying still
    /// (`-PlainTiltReplay`'s recorded-style samples): the probe's three windows, and a strip of the
    /// sheen moving.
    func testTheCardWhileTiltingAndLyingStill() {
        let app = XCUIApplication.introSeen()
        // Opened 4 s after launch, on a settled app, as a person opens it.
        app.launchArguments += ["-PlainPassport", "home", "-PlainFlipProbe", "-PlainTiltReplay", "-PlainPassportOpenAfter", "4"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["passportCard"].firstMatch.waitFor(timeout: 20), "no card")
        pause(1.5)
        for i in 0..<8 {
            attachMainScreen("tilt-\(i)")
            pause(0.35)
        }
        pause(6)
        printProbe(app)
    }

    /// The print in the intro's Messages step: its stamp and lines arriving (`passport.print`).
    func testThePrint() {
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainShowIntro", "-PlainIntroMessages", "-PlainIntroStart", "messages", "-PlainIntroPassport", "print", "-PlainFlipProbe"]
        app.launch()
        pause(8)
        printProbe(app)
    }

    /// For the lead's eye: the drawn card held at 30, 60, 90, 120 and 150 degrees
    /// (`-PlainCardAngles`, Debug), one shot each.
    func testCaptureHeldAngles() {
        let (_, card) = launch(["-PlainCardAngles", "30,60,90,120,150"])
        _ = card
        // The pictures come in 0.6 s after the opening, the angles 1.5 s after that, 1 s apart.
        pause(0.6)
        for angle in [30, 60, 90, 120, 150] {
            attachMainScreen("angle-\(angle)")
            pause(1)
        }
    }

    /// For the difference image: the live card, then the drawn one, at rest, still and tilted
    /// (`-PlainCardLive`, `-PlainTiltFixed`, Debug).
    func testCaptureLiveBesideDrawn() {
        for tilt in ["0,0", "0.45,-0.3"] {
            for live in [true, false] {
                let (app, _) = launch(["-PlainTiltFixed", tilt] + (live ? ["-PlainCardLive"] : []))
                pause(1.5)
                attachMainScreen("rest-\(live ? "live" : "drawn")-tilt-\(tilt)")
                app.terminate()
            }
        }
    }
}
