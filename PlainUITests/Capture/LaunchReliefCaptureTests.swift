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

    /// The logo's fold in its three drawings, slowed down: the renderer's, Core Animation's (a fresh
    /// install's) on both kinds of start, and the mark the intro writes where no splash came before it.
    func testCaptureFolds() throws {
        try start()
        let slow = ["-PlainSplashSlow", "6"], without = ["-PlainSplashPath", "iris"]
        film("renderer", .introSeen(), slow, rests: 1)
        film("animation", .introSeen(), slow + without, rests: 1)
        film("first-renderer", .isolated(), ["-PlainShowIntro"] + slow, rests: 2)
        film("first-animation", .isolated(), ["-PlainShowIntro"] + slow + without, rests: 2)
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainShowIntro"]
        log.append(String(format: "written at=%.3f", Date().timeIntervalSince1970))
        app.launch()
        RunLoop.current.run(until: Date().addingTimeInterval(5))
        app.terminate()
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
}
