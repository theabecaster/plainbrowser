import XCTest

/// First starts for `scripts/matrix.sh --record`: the launch screen, the splash and the intro's first
/// page. Prints each launch's time, to cut the film. Skips itself unless `PLAIN_CAPTURE=1` reaches
/// the runner.
@MainActor
final class IntroFilmTests: XCTestCase {
    private var log: [String] = []

    private func film(_ name: String, _ arguments: [String] = [], intro: Bool = true, rests seconds: TimeInterval = 4,
                      during act: ((XCUIApplication) -> Void)? = nil) {
        let app = intro ? XCUIApplication.isolated() : XCUIApplication.introSeen()
        app.launchArguments += (intro ? ["-PlainShowIntro"] : []) + ["-PlainSplash", "-PlainTestStore"] + arguments
        log.append(String(format: "%@ at=%.3f", name, Date().timeIntervalSince1970))
        app.launch()
        act?(app)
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

    /// The main thread is blocked where the renderer takes over from Core Animation: for the fold, for
    /// the dive alone, and for the fold of a first run; or the renderer's own thread is. Then the same starts with nothing in the way.
    func testStalledStarts() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        executionTimeAllowance = 900
        for start in 1...8 { film("warm \(start)", intro: false, rests: 1) }
        for (name, path, intro) in [("fold", [], false), ("dive", ["-PlainSplashPath", "dive"], false), ("first run", [], true)] as [(String, [String], Bool)] {
            for (place, time) in [("busy", "400"), ("busy", "1500"), ("after", "400"), ("before", "400"), ("renderer", "1500")] {
                film("\(name) \(place) \(time)", path + ["-PlainSplashStall", time, "-PlainSplashStallAt", place], intro: intro, rests: 1.5)
            }
            film("\(name) no stall", path, intro: intro, rests: 1.5)
        }
        film("Reduce Motion", ["-PlainReduceMotion"], intro: false, rests: 1.5)
        print("[intro-film]\n\(log.joined(separator: "\n"))\n[intro-film end]")
    }

    /// The screen turns, or is touched, at several moments round the opening; and an update intro, which
    /// comes after an ordinary dive and has no mark.
    func testFirstRunDisturbed() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        executionTimeAllowance = 900
        // The rise starts 1 s after the first frame; the paper opens about 2.3 s after that.
        for wait in [0.6, 0.9, 1.2, 1.5] {
            film("turned \(wait)", ["-PlainSplashHold", "1"], during: { _ in
                RunLoop.current.run(until: Date().addingTimeInterval(wait))
                XCUIDevice.shared.orientation = .landscapeLeft
            })
            XCUIDevice.shared.orientation = .portrait
            RunLoop.current.run(until: Date().addingTimeInterval(1))
        }
        for wait in [0.4, 1.0, 1.5, 1.7] {
            film("touched \(wait)", ["-PlainSplashHold", "1"], during: { app in
                RunLoop.current.run(until: Date().addingTimeInterval(wait))
                app.tapInWindow(CGVector(dx: 0.5, dy: 0.9))
            })
        }
        film("what's new", ["-PlainUpdateIntroDue", "scripted"], intro: false)
        print("[intro-film]\n\(log.joined(separator: "\n"))\n[intro-film end]")
    }
}
