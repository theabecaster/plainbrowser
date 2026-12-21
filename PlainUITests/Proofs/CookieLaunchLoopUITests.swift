import XCTest

/// The launch crash in WebKit's cookie fetch (docs/decisions.md, "The launch cookie check asks for
/// every cookie"): a cookie request that carries a URL, made before WebKit has read the app's
/// app-bound domains, kept only a reference to that URL while WebKit waited, and read it after it
/// was freed. It crashed a UI test launch on 2026-12-16, 12-19 and 12-21. Freed memory usually
/// still holds the URL, so the crash is rare; `MallocScribble` fills freed memory with junk, so a
/// read of it crashes at once.
///
/// Opt-in: it launches Plain many times and runs only when `PLAIN_COOKIE_LOOP` holds the number
/// of launches per test, at most 25 (`TEST_RUNNER_PLAIN_COOKIE_LOOP=25` through xcodebuild).
/// Everywhere else it skips.
@MainActor
final class CookieLaunchLoopUITests: XCTestCase {
    // Four tests of up to 25 launches each: a test may run at most 300 s (scripts/test.sh).
    func testLaunches1() throws { try launchLoop() }
    func testLaunches2() throws { try launchLoop() }
    func testLaunches3() throws { try launchLoop() }
    func testLaunches4() throws { try launchLoop() }

    private func launchLoop() throws {
        let launches = min(Int(ProcessInfo.processInfo.environment["PLAIN_COOKIE_LOOP"] ?? "") ?? 0, 25)
        try XCTSkipUnless(launches > 0, "opt-in: set PLAIN_COOKIE_LOOP to the number of launches (at most 25 a test)")
        executionTimeAllowance = 300
        continueAfterFailure = true
        var crashed: [Int] = []
        for launch in 1...launches {
            let app = XCUIApplication.introSeen()
            app.launchEnvironment["MallocScribble"] = "1"
            app.launch()
            // The crashes came 3.9 to 4.9 s after launch; the check starts within the first.
            Thread.sleep(forTimeInterval: 6)
            if app.state != .runningForeground {
                crashed.append(launch)
            }
            app.terminate()
        }
        let summary = "\(crashed.count) of \(launches) launches crashed" + (crashed.isEmpty ? "" : ": \(crashed)")
        print("cookie-launch-loop: " + summary)
        XCTAssertTrue(crashed.isEmpty, summary)
    }
}
