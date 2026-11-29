import XCTest

/// Opens and closes the page sheet's popover from More on a wide screen (the Duo's inner screen,
/// an iPad) while a screen recording runs beside the test (`simctl io recordVideo`), for frame
/// strips of its motion (`PagePopoverMotion`). Each touch prints a `SHEETMARK` line with the
/// wall-clock time just before it. The `pageSheet.show` interval and the `pageSheet.firstFrame`
/// event of each open are in the simulator's log (`log show --signpost`).
///
/// Runs on request only: `PLAIN_SHEET_MOTION=1` (`TEST_RUNNER_PLAIN_SHEET_MOTION=1` for
/// xcodebuild). `PLAIN_SHEET_MOTION_ROUNDS` (default 1) relaunches that many times, with
/// `PLAIN_SHEET_MOTION_ARGS` added on every second launch (to compare two paths in turn).
/// `PLAIN_SHEET_MOTION_SLOW=<share>` runs the app's animations at that share of their speed
/// (`-PlainAnimationSpeed`, Debug builds) with one open and close per round, and
/// `PLAIN_SHEET_MOTION_MARKS=<host folder>` gets a file `recording` while each move runs, so a
/// script beside the test can take screenshots of just those (`simctl io screenshot`).
/// XCUITest waits for the app's animations to finish before each touch, so its taps never land
/// mid-motion. `PLAIN_SHEET_MOTION_CLOSE_AFTER=<s>` adds a launch whose sheet closes itself that
/// long after it was asked for (`-PlainPageSheetCloseAfter`, Debug builds): a close mid-open.
@MainActor
final class PageSheetMotionCaptureTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_SHEET_MOTION"] == "1", "capture runs on request only")
        continueAfterFailure = true
    }

    func testOpenAndClose() throws {
        server = try TestServer()
        try server.start()
        defer { server.stop() }
        let environment = ProcessInfo.processInfo.environment
        let rounds = max(1, Int(environment["PLAIN_SHEET_MOTION_ROUNDS"] ?? "") ?? 1)
        let other = (environment["PLAIN_SHEET_MOTION_ARGS"] ?? "").split(separator: " ").map(String.init)
        let speed = Double(environment["PLAIN_SHEET_MOTION_SLOW"] ?? "").flatMap { $0 > 0 && $0 < 1 ? $0 : nil }
        let stretch = 1 / (speed ?? 1)
        marks = environment["PLAIN_SHEET_MOTION_MARKS"].map { URL(fileURLWithPath: $0) }
        for round in 0..<rounds {
            let app = XCUIApplication.introSeen()
            if round % 2 == 1 { app.launchArguments += other }
            if let speed { app.launchArguments += ["-PlainAnimationSpeed", String(speed)] }
            app.launch()
            let field = app.textFields["searchField"]
            XCTAssertTrue(field.waitForExistence(timeout: 5))
            field.typeText(server.address("/a") + "\n")
            XCTAssertTrue(app.webViews.staticTexts["Page A"].waitForExistence(timeout: 30))
            let more = app.buttons["more"]
            XCTAssertTrue(more.waitForExistence(timeout: 3))
            let address = app.buttons["pageSheet.address"]
            pause(1.5)
            for _ in 0..<(speed == nil ? 5 : 1) {
                mark("open \(round)", recording: true)
                more.tap()
                XCTAssertTrue(address.waitForExistence(timeout: 3 * stretch), "the page sheet opens from More")
                pause(0.8 * stretch)
                mark("close \(round)", recording: true)
                tapOutside(app)
                pause(0.8 * stretch)
                mark("closed \(round)", recording: false)
                pause(0.4)
                XCTAssertFalse(address.exists, "a tap outside closes the page sheet")
                if address.exists { more.tap(); pause(stretch) }
            }
            // A tap outside as early as the test can make one: the popover leaves from where it is.
            mark("interrupt \(round)", recording: true)
            more.tap()
            tapOutside(app)
            pause(1.2 * stretch)
            mark("interrupted \(round)", recording: false)
            XCTAssertFalse(address.exists, "a tap outside right after More closes the page sheet")
            if address.exists { more.tap(); pause(stretch) }
            // A tap on the sheet as early as the test can make one: the address goes to the field.
            mark("settle-tap \(round)", recording: false)
            more.tap()
            address.tap()
            let focused = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: field)
            XCTAssertEqual(XCTWaiter().wait(for: [focused], timeout: 3 * stretch), .completed, "a tap on the address while the sheet grows edits it")
            pause(0.5 * stretch)
            XCTAssertFalse(address.exists, "the sheet went as the address went to the field")
            mark("settle-tapped \(round)", recording: false)
            app.terminate()
        }
        guard let after = environment["PLAIN_SHEET_MOTION_CLOSE_AFTER"], Double(after) != nil else { return }
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPageSheetCloseAfter", after]
        if let speed { app.launchArguments += ["-PlainAnimationSpeed", String(speed)] }
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText(server.address("/a") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitForExistence(timeout: 30))
        pause(1.5)
        mark("midopen", recording: true)
        app.buttons["more"].tap()
        pause(1.2 * stretch)
        mark("midopened", recording: false)
        XCTAssertFalse(app.buttons["pageSheet.address"].exists, "the sheet closed itself mid-open")
        app.terminate()
    }

    private var marks: URL?

    /// `tapOutsideOverlay`, logging where it lands on the screen.
    private func tapOutside(_ app: XCUIApplication) {
        let window = app.windows.firstMatch
        print("SHEETMARK tap-outside app \(app.frame) window \(window.frame)")
        app.tapOutsideOverlay()
    }

    private func mark(_ name: String, recording: Bool) {
        print("SHEETMARK \(name) \(Date().timeIntervalSince1970)")
        guard let marks else { return }
        let file = marks.appendingPathComponent("recording")
        if recording {
            try? Data(name.utf8).write(to: file)
        } else {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
