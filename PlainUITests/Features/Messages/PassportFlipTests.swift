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

    @discardableResult
    private func printProbe(_ app: XCUIApplication) -> [String] {
        let probe = app.descendants(matching: .any)["flipProbe"].firstMatch
        guard probe.waitFor(timeout: 3) else { return [] }
        let lines = probe.label.split(separator: "\n").map(String.init)
        for line in lines { print("FLIPPROBE \(line)") }
        return lines
    }

    /// The new card, not dev's: the renderer drew every turn the probe measured (`cardFrames`
    /// above 0) and the card is drawn by it now (`STATE card=drawn`).
    private func assertTheRendererDrew(_ app: XCUIApplication, turns: Int = 1, file: StaticString = #filePath, line: UInt = #line) {
        let lines = printProbe(app)
        XCTAssertTrue(lines.contains("STATE card=drawn"), "the card is not drawn by its renderer: \(lines.last ?? "no probe")", file: file, line: line)
        let measured = lines.filter { $0.contains("kind=tap") || $0.contains("kind=drag") }
        XCTAssertGreaterThanOrEqual(measured.count, turns, "turns measured", file: file, line: line)
        for turn in measured {
            let frames = turn.components(separatedBy: "cardFrames=").last.flatMap { Int($0.prefix { $0.isNumber }) } ?? 0
            XCTAssertGreaterThan(frames, 0, "a turn the renderer did not draw (the fallback): \(turn)", file: file, line: line)
        }
    }

    /// A sideways drag across most of the card, slow enough not to be a flick.
    private func drag(_ card: XCUIElement, rightward: Bool) {
        let from = card.coordinate(withNormalizedOffset: CGVector(dx: rightward ? 0.15 : 0.85, dy: 0.5))
        let to = card.coordinate(withNormalizedOffset: CGVector(dx: rightward ? 0.9 : 0.1, dy: 0.5))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: 300, thenHoldForDuration: 0.1)
    }

    func testTapAndDragTurnTheCard() {
        let (app, card) = launch(["-PlainFlipProbe"])
        attachMainScreen("renderer-flip-front")
        card.tap()
        // The turn on its way, as fast as shots come.
        for i in 0..<3 { attachMainScreen("renderer-flip-turning-\(i)") }
        waitForFace(card, "Code", "a tap did not turn the card to the code")
        pause(1)
        attachMainScreen("renderer-flip-back")
        card.tap()
        waitForFace(card, "Front", "a tap did not turn the card back")
        drag(card, rightward: true)
        waitForFace(card, "Code", "a drag to the right did not turn the card")
        drag(card, rightward: false)
        waitForFace(card, "Front", "a drag to the left did not turn the card back")
        assertTheRendererDrew(app, turns: 4)
    }

    /// The fallback, on purpose: with the renderer off (`-PlainCardLive`) dev's live card turns, and
    /// the probe says no turn was the renderer's.
    func testTheLiveCardTurnsWhenTheRendererIsOff() {
        let (app, card) = launch(["-PlainFlipProbe", "-PlainCardLive"])
        pause(1)
        card.tap()
        waitForFace(card, "Code", "the live card did not turn to the code")
        card.tap()
        waitForFace(card, "Front", "the live card did not turn back")
        let turns = printProbe(app).filter { $0.contains("kind=tap") }
        XCTAssertEqual(turns.count, 2)
        for turn in turns { XCTAssertTrue(turn.contains("cardFrames=0"), "the renderer drew a live turn: \(turn)") }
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

    /// The opening's cost with the card and with its place empty (`-PlainProbeNoCard`), on a
    /// settled app: the difference is the card's.
    func testTheOpeningWithAndWithoutTheCard() {
        for empty in [false, true, false, true] {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainPassport", "home", "-PlainFlipProbe", "-PlainPassportOpenAfter", "4"]
                + (empty ? ["-PlainProbeNoCard"] : [])
            app.launch()
            pause(7)
            let probe = app.descendants(matching: .any)["flipProbe"].firstMatch
            if probe.waitFor(timeout: 5) {
                for line in probe.label.split(separator: "\n") { print("FLIPPROBE \(empty ? "nocard" : "card") \(line)") }
            }
            app.terminate()
        }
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
        let (app, card) = launch(["-PlainFlipProbe", "-PlainCardAngles", "30,60,90,120,150"])
        // The angles start 5 s after the pictures are in, 1 s apart; first the card turns to its
        // back and returns, so its code is issued and on the back.
        let state = app.descendants(matching: .any)["flipProbe"].firstMatch
        XCTAssertTrue(waitUntil(timeout: 10) { state.label.contains("STATE card=drawn") }, "the card is not drawn by its renderer")
        let drawn = Date()
        card.tap()
        pause(1.2)
        card.tap()
        pause(max(0, 5.5 - Date().timeIntervalSince(drawn)))
        for angle in [30, 60, 90, 120, 150] {
            attachMainScreen("renderer-angle-\(angle)")
            pause(1)
        }
    }

    /// For the difference image: the live card, then the drawn one, at rest, still and tilted
    /// (`-PlainCardLive`, `-PlainTiltFixed`, Debug).
    func testCaptureLiveBesideDrawn() {
        for (icon, tilt) in [("dawn", "0,0"), ("dawn", "0.45,-0.3"), ("night", "0.45,-0.3"), ("coral", "0.45,-0.3")] {
            for live in [true, false] {
                let (app, _) = launch(["-PlainFlipProbe", "-PlainTiltFixed", tilt, "-PlainCardIcon", icon] + (live ? ["-PlainCardLive"] : []))
                let state = app.descendants(matching: .any)["flipProbe"].firstMatch
                let want = live ? "STATE card=live" : "STATE card=drawn"
                XCTAssertTrue(waitUntil(timeout: 10) { state.label.contains(want) }, "not the \(live ? "live" : "renderer") path: \(state.label)")
                pause(1)
                attachMainScreen("rest-\(icon)-\(live ? "live" : "renderer")-tilt-\(tilt.replacingOccurrences(of: ".", with: "p"))")
                app.terminate()
            }
        }
    }

    // MARK: Crash safety (the card's renderer: its display link, drawables and thread)

    /// Leaving the app in the middle of a turn and of a tilt, and coming back: the card is whole
    /// and still turns. (Locking the phone takes the same path: the app leaves the foreground.)
    func testLeavingTheAppMidTurnAndMidTilt() {
        let (app, card) = launch(["-PlainTiltReplay"])
        pause(1)
        card.tap()
        XCUIDevice.shared.press(.home)
        pause(2)
        app.activate()
        XCTAssertTrue(card.waitFor(timeout: 10), "no card after coming back mid-turn")
        let face = card.value as? String ?? ""
        card.tap()
        waitForFace(card, face == "Code" ? "Front" : "Code", "the card did not turn after coming back")
        // The replay sways from 2 s after the motion starts again.
        pause(2.5)
        XCUIDevice.shared.press(.home)
        pause(2)
        app.activate()
        XCTAssertTrue(card.waitFor(timeout: 10), "no card after coming back mid-tilt")
        XCTAssertEqual(app.state, .runningForeground)
    }

    /// The phone's own motion, no replay or fixed tilt (b91 ended on the first motion sample on every
    /// real phone; a simulator has none, so this matters on the test iPhone): open, 20 s of samples,
    /// a turn there and back, the Passport closed and opened 5 times, the app sent away and back.
    func testOnAPhoneWithItsOwnMotion() {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", "installed", "-PlainFlipProbe"]
        app.launch()
        let card = app.descendants(matching: .any)["passportCard"].firstMatch
        let passport = app.descendants(matching: .any)["passport"].firstMatch
        func open(_ i: Int) {
            let row = app.buttons["settings.passport"].firstMatch
            if !row.exists {
                let field = app.textFields["searchField"]
                if field.waitFor(timeout: 3), field.hasKeyboardFocus { app.closeSearchSheet() }
                XCTAssertTrue(app.buttons["more"].waitFor(timeout: 10))
                app.buttons["more"].tap()
                XCTAssertTrue(app.buttons["menu.settings"].waitFor(timeout: 3))
                app.buttons["menu.settings"].tap()
            }
            XCTAssertTrue(row.waitFor(timeout: 10), "Settings' Passport row (\(i))")
            row.tap()
            XCTAssertTrue(card.waitFor(timeout: 10), "no card (\(i))")
        }
        open(0)
        // Samples arrive at 30 a second while the front shows: 20 s of them.
        pause(20)
        XCTAssertEqual(app.state, .runningForeground, "the app ended while the card took motion samples")
        card.tap()
        waitForFace(card, "Code", "the card did not turn to its back")
        card.tap()
        waitForFace(card, "Front", "the card did not turn to its front")
        // The sensor delivered: the turns' lines carry the samples received (Debug).
        let turns = printProbe(app).filter { $0.contains("kind=tap") }
        let samples = turns.last.flatMap { $0.components(separatedBy: "motion=").last }.flatMap { Int($0.prefix { $0.isNumber }) } ?? 0
        print("PHONEMOTION samples=\(samples)")
        #if !targetEnvironment(simulator)
        XCTAssertGreaterThan(samples, 300, "the phone's sensor delivered no motion samples")
        #endif
        for i in 1...5 {
            app.buttons["Done"].firstMatch.tap()
            XCTAssertTrue(passport.waitForNonExistence(timeout: 5), "the Passport did not close (\(i))")
            open(i)
            pause(2)
            XCTAssertEqual(app.state, .runningForeground, "the app ended after opening again (\(i))")
        }
        XCUIDevice.shared.press(.home)
        pause(2)
        app.activate()
        XCTAssertTrue(card.waitFor(timeout: 10), "no card after coming back")
        pause(3)
        XCTAssertEqual(app.state, .runningForeground, "the app ended after coming back")
    }

    /// Closing the Passport in the middle of a turn, and opening and closing it ten times quickly,
    /// some before its pictures are made.
    func testClosingMidTurnAndOpeningTenTimes() {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", "installed"]
        app.launch()
        for i in 0..<10 {
            let row = app.buttons["settings.passport"].firstMatch
            if !row.exists {
                let field = app.textFields["searchField"]
                if field.waitFor(timeout: 3), field.hasKeyboardFocus { app.closeSearchSheet() }
                XCTAssertTrue(app.buttons["more"].waitFor(timeout: 10))
                app.buttons["more"].tap()
                XCTAssertTrue(app.buttons["menu.settings"].waitFor(timeout: 3))
                app.buttons["menu.settings"].tap()
            }
            XCTAssertTrue(row.waitFor(timeout: 10), "Settings' Passport row (\(i))")
            row.tap()
            let card = app.descendants(matching: .any)["passportCard"].firstMatch
            XCTAssertTrue(card.waitFor(timeout: 10), "no card (\(i))")
            if i % 2 == 0 { pause(1) }
            card.tap()
            let passport = app.descendants(matching: .any)["passport"].firstMatch
            app.buttons["Done"].firstMatch.tap()
            XCTAssertTrue(passport.waitForNonExistence(timeout: 5), "the Passport did not close (\(i))")
        }
        XCTAssertEqual(app.state, .runningForeground)
    }

    /// A memory warning in the middle of a turn, Low Power Mode (no motion), and the screen turning
    /// while the card turns.
    func testMemoryWarningLowPowerAndRotationMidTurn() {
        let (app, card) = launch(["-PlainCardMemoryWarningInTurn", "-PlainLowPower"])
        pause(1)
        card.tap()
        waitForFace(card, "Code", "a turn with a memory warning in it did not land")
        card.tap()
        XCUIDevice.shared.orientation = .landscapeLeft
        pause(1)
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(card.waitFor(timeout: 5))
        waitForFace(card, "Front", "a turn with the screen turning did not land")
        card.tap()
        waitForFace(card, "Code", "the card did not turn after a memory warning")
        XCTAssertEqual(app.state, .runningForeground)
    }

    /// The first tap of an opening waits for the back's code just short of edge-on: how long, over
    /// ten turns to the back with a new code each (`codeHeldMs` in the probe's lines).
    func testTheFirstTapsWaitForTheCode() {
        // One opening, a new code each time the back comes up (`-PlainCodeEachTime`), so each turn
        // to the back is a first one.
        let (app, card) = launch(["-PlainFlipProbe", "-PlainCodeEachTime"])
        pause(1)
        for _ in 0..<10 {
            card.tap()
            pause(0.9)
            card.tap()
            pause(0.9)
        }
        waitForFace(card, "Front", "the card did not land on its front")
        assertTheRendererDrew(app, turns: 20)
    }

    /// The code late (a slow phone, or issuing it fails for a while): the turn waits 0.4 s, then
    /// shows the back as dev does without its code, and the code comes in when it is there.
    func testALateCodeComesInAfterTheTurn() {
        // A new code issued by the tap (`-PlainCodeEachTime`), drawn 1.5 s late.
        let (app, card) = launch(["-PlainFlipProbe", "-PlainCodeEachTime", "-PlainCardCodeDelay", "1.5"])
        // The opening's own code is over two seconds old, so the tap issues a new one.
        let state = app.descendants(matching: .any)["flipProbe"].firstMatch
        XCTAssertTrue(waitUntil(timeout: 15) { state.label.contains("STATE card=drawn") }, "the card is not drawn by its renderer")
        pause(2.5)
        card.tap()
        pause(0.8)
        let empty = XCUIScreen.main.screenshot()
        attachMainScreen("late-code-before")
        XCTAssertFalse(Self.hasCode(empty, in: card.frame), "a code on the back before it was issued")
        pause(1.5)
        let shown = XCUIScreen.main.screenshot()
        attachMainScreen("late-code-after")
        XCTAssertTrue(Self.hasCode(shown, in: card.frame), "the code did not come in")
        waitForFace(card, "Code", "the card is not on its back")
        assertTheRendererDrew(app)
    }

    /// Whether the middle of the card holds the code's dark modules.
    private static func hasCode(_ shot: XCUIScreenshot, in frame: CGRect) -> Bool {
        guard let image = shot.image.cgImage else { return false }
        let scale = CGFloat(image.width) / shot.image.size.width
        let box = CGRect(x: frame.midX - 30, y: frame.midY - 30, width: 60, height: 60)
        let px = box.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
        guard let crop = image.cropping(to: px), let data = crop.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return false }
        let stride = crop.bytesPerRow, bpp = crop.bitsPerPixel / 8
        var dark = 0
        for y in 0..<crop.height {
            for x in 0..<crop.width {
                let p = bytes + y * stride + x * bpp
                if Int(p[0]) + Int(p[1]) + Int(p[2]) < 200 { dark += 1 }
            }
        }
        return dark > crop.width * crop.height / 10
    }

    /// The first turn of a launch, to the back: as smooth as every other (owner's first touch).
    /// `-PlainProfileMe` lets a profiler find the app; the shots show the turn.
    func testTheFirstTurnOfALaunch() {
        let (app, card) = launch(["-PlainFlipProbe", "-PlainProfileMe"])
        let state = app.descendants(matching: .any)["flipProbe"].firstMatch
        XCTAssertTrue(waitUntil(timeout: 15) { state.label.contains("STATE card=drawn") }, "the card is not drawn by its renderer")
        pause(1)
        card.tap()
        for i in 0..<4 { attachMainScreen("first-turn-\(i)") }
        waitForFace(card, "Code", "the first tap did not turn the card")
        assertTheRendererDrew(app)
        // As light as every other turn. Measured in instructions, not wall time: the main thread
        // never waits for the renderer in a turn, so a frame's milliseconds over its instructions
        // are the test Mac's load (the same 75 M instructions took 6 ms on a quiet Mac and 18 to
        // 48 ms on one at load 58 to 125, 2026-12-16). Every turn's frames do at most about 75 M;
        // the stall this guards against was 564 M.
        let turn = printProbe(app).first { $0.contains("kind=tap") } ?? ""
        let fields = turn.components(separatedBy: "mainMI p50=").dropFirst().first ?? ""
        let most = fields.components(separatedBy: "max=").dropFirst().first.flatMap { Double($0.prefix { $0 == "." || $0.isNumber }) } ?? 999
        XCTAssertLessThanOrEqual(most, 150, "a main-thread frame over 150 M instructions in the first turn: \(turn)")
    }

    /// The way before 2026-12-16 (`-PlainCardWaitingFirstFrame`): the first frame of the first turn
    /// drawn on the main thread, with its waits timed (`waitLinkMs`, `waitLockMs`,
    /// `drawableEncodeMs`, `waitScheduledMs` in the probe's line). A measure, no budget.
    func testTheFirstFrameWaits() {
        let (app, card) = launch(["-PlainFlipProbe", "-PlainCardWaitingFirstFrame"])
        let state = app.descendants(matching: .any)["flipProbe"].firstMatch
        XCTAssertTrue(waitUntil(timeout: 15) { state.label.contains("STATE card=drawn") }, "the card is not drawn by its renderer")
        pause(1)
        card.tap()
        waitForFace(card, "Code", "the first tap did not turn the card")
        assertTheRendererDrew(app)
    }

    /// A renderer late to a turn by 1, 3 and 10 refreshes (`-PlainCardLateFrames`): the card stays
    /// on screen as it was until the first frame, then turns from there; never no card.
    func testALateRendererKeepsTheCard() {
        for late in [1, 3, 10] {
            let (app, card) = launch(["-PlainFlipProbe", "-PlainCardLateFrames", "\(late)"])
            let state = app.descendants(matching: .any)["flipProbe"].firstMatch
            XCTAssertTrue(waitUntil(timeout: 15) { state.label.contains("STATE card=drawn") }, "the card is not drawn by its renderer")
            pause(1)
            let frame = card.frame
            card.tap()
            for i in 0..<3 {
                let shot = XCUIScreen.main.screenshot()
                attachMainScreen("late-\(late)-\(i)")
                XCTAssertTrue(Self.showsACard(shot, in: frame), "no card on screen \(i) shots after the tap, renderer \(late) frames late")
            }
            waitForFace(card, "Code", "the tap did not turn the card, renderer \(late) frames late")
            assertTheRendererDrew(app)
        }
    }

    /// Something other than the page in the card's place (the card, or its edge when it is
    /// edge-on): the page there is one colour, sampled just above the card.
    private static func showsACard(_ shot: XCUIScreenshot, in frame: CGRect) -> Bool {
        guard let image = shot.image.cgImage else { return false }
        let scale = CGFloat(image.width) / shot.image.size.width
        let px = frame.insetBy(dx: 4, dy: 4).applying(CGAffineTransform(scaleX: scale, y: scale)).integral
        let pagePoint = CGRect(x: frame.midX, y: frame.minY - 10, width: 1, height: 1).applying(CGAffineTransform(scaleX: scale, y: scale)).integral
        guard let crop = image.cropping(to: px), let data = crop.dataProvider?.data, let bytes = CFDataGetBytePtr(data),
              let pageCrop = image.cropping(to: pagePoint), let pageData = pageCrop.dataProvider?.data,
              let page = CFDataGetBytePtr(pageData) else { return false }
        let stride = crop.bytesPerRow, bpp = crop.bitsPerPixel / 8
        var other = 0
        for y in Swift.stride(from: 0, to: crop.height, by: 2) {
            for x in Swift.stride(from: 0, to: crop.width, by: 2) {
                let p = bytes + y * stride + x * bpp
                if abs(Int(p[0]) - Int(page[0])) + abs(Int(p[1]) - Int(page[1])) + abs(Int(p[2]) - Int(page[2])) > 24 { other += 1 }
            }
        }
        return other > (crop.width / 2) * (crop.height / 2) / 1000
    }
}
