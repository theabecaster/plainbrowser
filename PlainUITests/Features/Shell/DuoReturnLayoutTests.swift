import XCTest

/// The Duo's outer screen shows one layout after every turn and return: the system's vertical bar
/// with the bottom pill in the page's width beside it, never the pill laid out for another moment
/// (owner, 2026-12-17 10:57, b98/b99: the vertical bar and a bottom pill too wide, running under
/// the bar, until the app left and came back).
///
/// The Duo turns and folds only with Device Hub: with `TEST_RUNNER_PLAIN_DUO_STEPS=1` the test
/// prints `DUOSTEP <n> <steps>` (R: Rotate Right, O: Open, C: Closed) and waits while the job
/// presses them (`scripts/duo-fold.sh`); elsewhere it skips.
@MainActor
final class DuoReturnLayoutTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        continueAfterFailure = true
        server = try startTestServer()
    }

    private var external: Bool { ProcessInfo.processInfo.environment["PLAIN_DUO_STEPS"] == "1" }

    func testOneLayoutAfterTurnsAndReturns() throws {
        try XCTSkipUnless(isDuoDevice && external, "the Duo, turned by the job through Device Hub")
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainTestStore", "-PlainResetStore", "-PlainPaneProbe"]
        app.launch()
        app.go(to: server.address("/long"), heading: "Long Read")
        pause(1)
        check(app, "start")

        // Turned while Plain is on screen: upside down, then upright again.
        step(app, 1, "R,R")
        step(app, 2, "R,R")
        // Turned while Plain is away, back upright before it returns.
        away(app, 3, "R,R,R,R")
        // Upside down while away, upright after the return.
        away(app, 4, "R,R")
        step(app, 5, "R,R")
        // On its side while away, upright after the return.
        away(app, 6, "R")
        step(app, 7, "R,R,R")
        // Opened and closed while away.
        away(app, 8, "O,C")
    }

    // MARK: Steps

    private func step(_ app: XCUIApplication, _ n: Int, _ steps: String) {
        print("DUOSTEP \(n) \(steps)")
        pause(Double(steps.split(separator: ",").count) * 8 + 4)
        check(app, "step \(n) (\(steps))")
    }

    private func away(_ app: XCUIApplication, _ n: Int, _ steps: String) {
        guard leaveApp(app) else { return }
        print("DUOSTEP \(n) \(steps)")
        pause(Double(steps.split(separator: ",").count) * 8 + 4)
        app.activate()
        XCTAssertTrue(waitUntil(timeout: 15) { app.state == .runningForeground }, "back in front after step \(n)")
        pause(2)
        check(app, "away \(n) (\(steps))")
    }

    /// One layout: with the vertical bar, the pill in the page's width beside it and the lane the
    /// layout asks for now.
    private func check(_ app: XCUIApplication, _ when: String) {
        let probe = app.otherElements["duo.paneProbe"].firstMatch
        XCTAssertTrue(probe.waitFor(timeout: 5), "the probe \(when)")
        let value = probe.value as? String ?? ""
        print("DUOPROBE \(when): orientation \(XCUIDevice.shared.orientation.rawValue) \(value)")
        attach(app, when)
        let fields = Self.fields(value)
        guard let width = fields["bar:width"].flatMap(Int.init), let left = fields["safe:left"].flatMap(Int.init),
              let right = fields["right"].flatMap(Int.init), let pill = fields["pill"] else {
            XCTFail("unreadable probe \(when): \(value)")
            return
        }
        let ends = pill.components(separatedBy: "...").compactMap(Int.init)
        XCTAssertEqual(fields["lane"], fields["wants"], "the bar's lane is the one the layout asks for now \(when)")
        XCTAssertEqual(fields["vbar"] == "true", fields["edge"] != "none", "the vertical bar follows the system's edge \(when)")
        XCTAssertNotEqual(fields["vbar"], fields["glassBar"], "one bar, never both or none \(when)")
        XCTAssertEqual(fields["resizing"], "false", "no resize left running \(when)")
        XCTAssertEqual(ends.count, 2, "the pill's ends \(when): \(pill)")
        if ends.count == 2 {
            XCTAssertGreaterThanOrEqual(ends[0], left, "the pill starts in the page's width \(when)")
            XCTAssertLessThanOrEqual(ends[1], width - right, "the pill ends in the page's width, not under the bar \(when)")
        }
    }

    /// `name=value` pairs of the probe, split at `;` and `,`.
    private static func fields(_ value: String) -> [String: String] {
        var out: [String: String] = [:]
        for part in value.split(whereSeparator: { $0 == ";" || $0 == "," }) {
            let pair = part.split(separator: "=", maxSplits: 1)
            if pair.count == 2 { out[String(pair[0])] = String(pair[1]) }
        }
        return out
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
