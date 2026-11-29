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
        for round in 0..<rounds {
            let app = XCUIApplication.introSeen()
            if round % 2 == 1 { app.launchArguments += other }
            app.launch()
            let field = app.textFields["searchField"]
            XCTAssertTrue(field.waitForExistence(timeout: 5))
            field.typeText(server.address("/a") + "\n")
            XCTAssertTrue(app.webViews.staticTexts["Page A"].waitForExistence(timeout: 30))
            let more = app.buttons["more"]
            XCTAssertTrue(more.waitForExistence(timeout: 3))
            let address = app.buttons["pageSheet.address"]
            pause(1.5)
            for _ in 0..<5 {
                mark("open \(round)")
                more.tap()
                XCTAssertTrue(address.waitForExistence(timeout: 3), "the page sheet opens from More")
                pause(1.2)
                mark("close \(round)")
                app.tapOutsideOverlay()
                pause(1.2)
                XCTAssertFalse(address.exists, "a tap outside closes the page sheet")
            }
            // A tap outside as early as the test can make one: the popover leaves from where it is.
            mark("interrupt \(round)")
            more.tap()
            app.tapOutsideOverlay()
            pause(1.2)
            XCTAssertFalse(address.exists, "a tap outside right after More closes the page sheet")
            app.terminate()
        }
    }

    private func mark(_ name: String) {
        print("SHEETMARK \(name) \(Date().timeIntervalSince1970)")
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
