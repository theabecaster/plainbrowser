#if DEBUG
import XCTest

/// The phone check before every TestFlight cut (`scripts/phone-check.sh`, docs/testing.md "The
/// phone check"): what a simulator cannot prove, on the test iPhone. Each test proves that the
/// hardware answered, from the app's own counts (`-PlainHardwareProbe`, the `hardwareProbe`
/// label), and prints one `PHONECHECK` line with them. The Passport's live motion is
/// `PassportFlipTests/testOnAPhoneWithItsOwnMotion`. On a simulator these skip: it has none of it.
@MainActor
final class PhoneCheckTests: XCTestCase {
    override func setUp() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("the phone check runs on the test iPhone")
        #endif
        continueAfterFailure = false
    }

    /// A held message lifts (the system plays the hold's own haptic), its Copy plays Plain's haptic,
    /// and the haptic engine starts.
    func testAHeldMessagePlaysItsHaptic() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainHardwareProbe", "-PlainMessagesDesign", "seen", "-PlainMessagesOpen", "list", "-PlainNoLaunchSearch"]
        app.launch()
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        XCTAssertTrue(list.waitFor(timeout: 30), "the Messages list")
        let match = NSPredicate(format: "label BEGINSWITH %@", "Run club")
        let chat = app.descendants(matching: .any).matching(NSPredicate(format: "identifier IN %@", ["messages.pinned", "messages.row"]))
            .matching(match).firstMatch
        XCTAssertTrue(chat.waitFor(timeout: 10), "Run club in the list")
        chat.tap()
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "See you at the bridge")).firstMatch
        XCTAssertTrue(row.waitFor(timeout: 25), "Ivy's message")
        XCTAssertTrue(row.waitForStableFrame(timeout: 5))
        let before = probe(app)["hapticFires"] ?? 0
        let menu = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'chat.menu.' OR identifier BEGINSWITH 'chat.react.'")).firstMatch
        // On the message's text, past the face: its first line (a read message's row is taller), then
        // lower and higher on the bubble, as the hold tests do on every screen.
        let height = row.frame.height
        let first = row.label.contains("Seen by") || height > 60 ? min(40, height / 2) : min(20, height / 2)
        for dy in [first, height * 0.35, height * 0.5, 16] where !menu.exists {
            row.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 16 + 28 + 6 + 24, dy: dy)).press(forDuration: 0.9)
            _ = menu.waitFor(timeout: 3)
        }
        XCTAssertTrue(menu.exists, "the message's menu opens")
        // Copy: Plain's own haptic (`Haptic.success`).
        let copy = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Copy")).firstMatch
        XCTAssertTrue(copy.waitFor(timeout: 3), "the menu's Copy")
        copy.tap()
        XCTAssertTrue(waitUntil(timeout: 5) { (self.probe(app)["hapticEngine"] ?? 0) > 0 }, "the haptic engine did not start: \(probe(app))")
        XCTAssertTrue(waitUntil(timeout: 3) { (self.probe(app)["hapticFires"] ?? 0) > before }, "Copy asked for no haptic: \(probe(app))")
        let counts = probe(app)
        print("PHONECHECK hold \(counts)")
        XCTAssertGreaterThan(counts["hapticFires"] ?? 0, before, "Copy asked for no haptic")
        XCTAssertEqual(app.state, .runningForeground)
    }

    /// A countdown's Live Activity starts on the phone (its id), takes its first update, and ends.
    func testACountdownLiveActivityStartsAndEnds() throws {
        // Whatever happens below, no probe activity is left for the next cut.
        addTeardownBlock { @MainActor in _ = self.phase("end") }
        let started = phase("start")
        print("PHONECHECK activity \(started)")
        XCTAssertTrue(started.contains("verified=true") && started.contains("live=1"), "the activity did not start and verify: \(started)")
        let id = started.split(separator: " ").first { $0.hasPrefix("id=") }.map { String($0.dropFirst(3)) } ?? ""
        XCTAssertTrue(id.count > 8 && id != "done", "the activity has no id: \(started)")
        let ended = phase("end")
        print("PHONECHECK activity-end \(ended)")
        XCTAssertTrue(ended.contains("live=0"), "the activity did not end: \(ended)")
    }

    /// The Passport's scanner runs the camera: frames arrive.
    func testTheScannerGetsCameraFrames() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainHardwareProbe", "-PlainPassport", "scanner"]
        // The camera's permission, asked once on a phone (kept after): allowed.
        addUIInterruptionMonitor(withDescription: "camera") { alert in
            for name in ["Allow", "OK"] where alert.buttons[name].firstMatch.exists {
                alert.buttons[name].firstMatch.tap()
                return true
            }
            return false
        }
        app.launch()
        let scanner = app.descendants(matching: .any)["scanner"].firstMatch
        XCTAssertTrue(scanner.waitFor(timeout: 15), "the scanner")
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for name in ["Allow", "OK"] where springboard.buttons[name].firstMatch.waitFor(timeout: 2) { springboard.buttons[name].firstMatch.tap() }
        XCTAssertTrue(waitUntil(timeout: 10) { (self.probe(app)["cameraFrames"] ?? 0) > 30 }, "the camera delivered no frames: \(probe(app))")
        print("PHONECHECK camera \(probe(app))")
        XCTAssertEqual(app.state, .runningForeground)
    }

    // MARK: Helpers

    /// The app's hardware counts (`HardwareProbe.line`).
    private func probe(_ app: XCUIApplication) -> [String: Int] {
        let label = app.descendants(matching: .any)["hardwareProbe"].firstMatch
        guard label.waitFor(timeout: 5) else { return [:] }
        var counts: [String: Int] = [:]
        for pair in label.label.split(separator: " ") {
            let parts = pair.split(separator: "=")
            if parts.count == 2, let value = Int(parts[1]) { counts[String(parts[0])] = value }
        }
        return counts
    }

    /// One phase of the countdown activity probe (`-PlainActivityProbe`, the app's own
    /// `SystemActivityKit` with no account or server): its line once it says `done`.
    private func phase(_ name: String) -> String {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainActivityProbe", name]
        app.launch()
        let label = app.staticTexts["activity.probe"].firstMatch
        XCTAssertTrue(label.waitFor(timeout: 30), "the activity probe for \(name)")
        XCTAssertTrue(waitUntil(timeout: 30) { label.exists && label.label.hasSuffix(" done") }, "the activity probe did not finish \(name)")
        return label.exists ? label.label : ""
    }
}
#endif
