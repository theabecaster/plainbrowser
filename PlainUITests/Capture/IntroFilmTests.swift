import XCTest

/// First starts for `scripts/matrix.sh --record`: the launch screen, the splash and the intro's first
/// page. Prints each launch's time, to cut the film. Skips itself unless `PLAIN_CAPTURE=1` reaches
/// the runner.
@MainActor
final class IntroFilmTests: XCTestCase {
    private var log: [String] = []

    private func film(_ name: String, _ arguments: [String] = [], rests seconds: TimeInterval = 4) {
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainShowIntro", "-PlainSplash", "-PlainTestStore"] + arguments
        log.append(String(format: "%@ at=%.3f", name, Date().timeIntervalSince1970))
        app.launch()
        let report = app.descendants(matching: .any).matching(identifier: "plainLaunchSplash").firstMatch
        if !report.waitForExistence(timeout: 12) { log.append("\(name): no report") }
        log.append("\(name) report=\(report.exists ? report.value as? String ?? "" : "-")")
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
        app.terminate()
        RunLoop.current.run(until: Date().addingTimeInterval(1))
    }

    /// The first launch is the install's first: nothing kept, the shaders not compiled.
    func testFirstStarts() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        executionTimeAllowance = 600
        film("fresh")
        film("second")
        film("third")
        print("[intro-film]\n\(log.joined(separator: "\n"))\n[intro-film end]")
    }

    /// The first run's hand-over in every icon's colors.
    func testFirstRunIcons() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        executionTimeAllowance = 600
        film("first start")
        for icon in ["Dawn", "Paper", "Night", "Coral"] { film(icon, ["-PlainSplashIcon", icon]) }
        film("Reduce Motion", ["-PlainReduceMotion"])
        print("[intro-film]\n\(log.joined(separator: "\n"))\n[intro-film end]")
    }
}
