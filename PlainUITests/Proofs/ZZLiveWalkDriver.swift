import XCTest

/// A remote hand for live walks against the dev server: taps and types in Plain, from one-line
/// commands a script writes to a folder, so a person or an agent can walk a flow by screenshots.
///
/// Skipped unless `PLAIN_LIVE_WALK_DIR` names that folder (`TEST_RUNNER_PLAIN_LIVE_WALK_DIR` on
/// the xcodebuild line). `TEST_RUNNER_PLAIN_DEV_AUTH_SECRET` passes the dev sign-in's secret on
/// to the app it launches; it is never written anywhere. It touches nothing but the app.
///
/// Commands, one per write of `<dir>/cmd.txt` (the answer lands in `<dir>/res.txt`):
/// `launch [arguments]` (a fresh isolated app each time), `terminate`, `activate`, `home`,
/// `tap x y`, `long x y`,
/// `swipe x1 y1 x2 y2` (points from the top left), `type text` (`\n` for return),
/// `id identifier` (taps the first element with it), `quit`.
final class ZZLiveWalkDriver: XCTestCase {
    @MainActor
    func testDrive() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let dir = environment["PLAIN_LIVE_WALK_DIR"], !dir.isEmpty else {
            throw XCTSkip("A live walk's driver: set PLAIN_LIVE_WALK_DIR to walk")
        }
        // Isolated, as every UI test: the walk's account and pages live in the run's memory.
        var app = XCUIApplication.isolated()
        let cmd = dir + "/cmd.txt", res = dir + "/res.txt"
        continueAfterFailure = true
        let end = Date().addingTimeInterval(4 * 3600)
        func point(_ x: Double, _ y: Double) -> XCUICoordinate {
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y))
        }
        while Date() < end {
            guard let line = try? String(contentsOfFile: cmd, encoding: .utf8) else {
                Thread.sleep(forTimeInterval: 0.2)
                continue
            }
            try? FileManager.default.removeItem(atPath: cmd)
            let parts = line.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ", maxSplits: 1).map(String.init)
            let rest = parts.count > 1 ? parts[1] : ""
            let numbers = rest.split(separator: " ").compactMap { Double($0) }
            var answer = "ok"
            switch parts.first {
            case "tap" where numbers.count == 2: point(numbers[0], numbers[1]).tap()
            case "long" where numbers.count == 2: point(numbers[0], numbers[1]).press(forDuration: 1.0)
            case "swipe" where numbers.count == 4:
                point(numbers[0], numbers[1]).press(forDuration: 0.05, thenDragTo: point(numbers[2], numbers[3]))
            case "type": app.typeText(rest.replacingOccurrences(of: "\\n", with: "\n"))
            case "id":
                let element = app.descendants(matching: .any)[rest].firstMatch
                if element.waitForExistence(timeout: 5) { element.tap() } else { answer = "missing" }
            case "launch":
                app = XCUIApplication.isolated()
                app.launchArguments += rest.split(separator: " ").map(String.init)
                if let secret = environment["PLAIN_DEV_AUTH_SECRET"], !secret.isEmpty {
                    app.launchEnvironment["PLAIN_DEV_AUTH_SECRET"] = secret
                } else { answer = "no secret" }
                app.launch()
            case "terminate": app.terminate()
            case "home": XCUIDevice.shared.press(.home)
            case "activate": app.activate()
            case "quit":
                try? "bye".write(toFile: res, atomically: true, encoding: .utf8)
                return
            default: answer = "unknown"
            }
            try? answer.write(toFile: res, atomically: true, encoding: .utf8)
        }
    }
}
