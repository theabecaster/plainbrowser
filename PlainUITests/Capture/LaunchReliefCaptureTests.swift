import XCTest

/// Cold launches for `scripts/matrix.sh --record`: a normal start, the first start and a start with an
/// update intro, then every app icon's opening. Prints each launch's time, to cut the film. Skips
/// itself unless `PLAIN_CAPTURE=1` reaches the runner.
@MainActor
final class LaunchReliefCaptureTests: XCTestCase {
    private var log: [String] = []

    private func film(_ name: String, _ app: XCUIApplication, _ arguments: [String], rests seconds: TimeInterval) {
        app.launchArguments += ["-PlainSplash", "-PlainTestStore"] + arguments
        log.append(String(format: "%@ at=%.3f", name, Date().timeIntervalSince1970))
        app.launch()
        let report = app.descendants(matching: .any).matching(identifier: "plainLaunchSplash").firstMatch
        XCTAssertTrue(report.waitFor(timeout: 15), "\(name): the splash did not end")
        log.append("\(name) report=\(report.value as? String ?? "")")
        // The film goes on into what the dive opens onto.
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
        app.terminate()
        RunLoop.current.run(until: Date().addingTimeInterval(1))
    }

    private func start() throws {
        executionTimeAllowance = 600
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        // The first launch of a fresh install compiles the splash's shaders; the film is of the ones after it.
        film("warm-up", .introSeen(), [], rests: 3)
    }

    func testCaptureStarts() throws {
        try start()
        for turn in 1...2 {
            film("normal\(turn)", .introSeen(), [], rests: 2)
            film("onboarding\(turn)", .isolated(), ["-PlainShowIntro"], rests: 3)
            film("update\(turn)", .introSeen(), ["-PlainShowUpdateIntro"], rests: 3)
        }
        print("[launch-relief]\n\(log.joined(separator: "\n"))\n[launch-relief end]")
    }

    /// The first, second and third start after an install (its store and kept pictures gone), and the
    /// first ones with another icon: what is made, what is read back, and when the first frame came.
    func testStartTimes() throws {
        executionTimeAllowance = 600
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        for round in 1...3 {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainTestStore", "-PlainResetStore"]
            app.launch()
            XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 10))
            app.terminate()
            for turn in 1...3 { film("round\(round)-start\(turn)", .introSeen(), [], rests: 1.5) }
            for turn in 1...2 { film("round\(round)-onboarding\(turn)", .isolated(), ["-PlainShowIntro"], rests: 1.5) }
        }
        print("[launch-relief]\n\(log.joined(separator: "\n"))\n[launch-relief end]")
    }

    func testCaptureIcons() throws {
        try start()
        for icon in ["Dawn", "Night", "Coral", "Paper"] {
            // Kept from here on, as from the moment a person picks the icon.
            film("warm-\(icon)", .introSeen(), ["-PlainSplashIcon", icon], rests: 1)
            film("icon-\(icon)", .introSeen(), ["-PlainSplashIcon", icon], rests: 1)
            film("slow-\(icon)", .introSeen(), ["-PlainSplashIcon", icon, "-PlainSplashSlow", "6"], rests: 1)
        }
        print("[launch-relief]\n\(log.joined(separator: "\n"))\n[launch-relief end]")
    }

    // MARK: From the icon

    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    /// As a person starts it: a tap on the Home Screen's icon, no arguments, the app's own store. The first
    /// start is a fresh install's, onto onboarding; then Dawn, then Night. A phone's simulator only.
    func testCaptureIconTaps() throws {
        executionTimeAllowance = 600
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        #if !targetEnvironment(simulator)
        throw XCTSkip("never on a device")
        #endif
        try XCTSkipIf(isDuoDevice, "the Duo simulator's Home press does not reach the Home Screen")
        continueAfterFailure = false
        let app = XCUIApplication()
        try tapIcon("tap-onboarding", rests: 6)
        let skip = app.buttons["introSkip"]
        XCTAssertTrue(skip.waitFor(timeout: 10), "no onboarding on a fresh install")
        skip.tap()
        XCTAssertTrue(app.buttons["more"].waitFor(timeout: 15) || app.textFields["searchField"].exists)
        for turn in 1...3 {
            app.terminate()
            try tapIcon("tap-dawn\(turn)", rests: 4)
        }
        pick("Night", in: app)
        for turn in 1...3 {
            app.terminate()
            try tapIcon("tap-night\(turn)", rests: 4)
        }
        print("[launch-relief]\n\(log.joined(separator: "\n"))\n[launch-relief end]")
    }

    private func pause(_ seconds: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }

    private func tapIcon(_ name: String, rests seconds: TimeInterval) throws {
        XCUIDevice.shared.press(.home)
        pause(1.5)
        let icon = springboard.icons["Plain"]
        for _ in 0..<4 where !(icon.exists && icon.isHittable) {
            springboard.swipeLeft()
            pause(0.8)
        }
        try XCTSkipUnless(icon.exists && icon.isHittable, "Plain is not on the Home Screen")
        pause(0.5)
        let place = icon.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
        log.append(String(format: "%@ at=%.3f", name, Date().timeIntervalSince1970))
        place.tap()
        pause(seconds)
    }

    private func pick(_ choice: String, in app: XCUIApplication) {
        let field = app.textFields["searchField"]
        if field.exists && field.hasKeyboardFocus { app.closeSearchSheet() }
        XCTAssertTrue(app.buttons["more"].waitFor(timeout: 5))
        app.buttons["more"].tap()
        XCTAssertTrue(app.buttons["menu.settings"].waitFor(timeout: 5))
        app.buttons["menu.settings"].tap()
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "App Icon")).firstMatch
        XCTAssertTrue(row.waitFor(timeout: 5))
        row.tap()
        pause(1.2)
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "\(choice):")).firstMatch.tap()
        for source in [app, springboard] {
            let ok = source.alerts.firstMatch.buttons.firstMatch
            if ok.waitFor(timeout: 3) { ok.tap(); break }
        }
        pause(2)
    }
}
