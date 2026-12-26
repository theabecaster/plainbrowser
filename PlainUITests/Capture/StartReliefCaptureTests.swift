import XCTest

/// The start screen going into the paper and coming out of it, on a regular tab and then on a
/// private one, the same steps for both, while `scripts/matrix.sh --record` films the screen. Prints
/// each step's time, to cut the film. Skips itself unless `PLAIN_CAPTURE=1` reaches the runner.
@MainActor
final class StartReliefCaptureTests: XCTestCase {
    func testCaptureStartRelief() throws {
        executionTimeAllowance = 600
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = false
        let server = try startTestServer()
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainInMemoryStore"]
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 20))
        var log: [String] = []
        func step(_ name: String) { log.append(String(format: "%@ at=%.3f", name, Date().timeIntervalSince1970)) }
        /// Lets a motion end, and a still moment stand in the film between two of them.
        func rest(_ seconds: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
        func close(_ name: String) {
            step(name)
            let grabber = app.buttons["search.close"], cancel = app.buttons["search.cancel"]
            (grabber.exists && grabber.isHittable ? grabber : cancel).tap()
            rest(2)
        }
        func page() {
            if !(field.exists && field.hasKeyboardFocus) {
                app.buttons["addressPill"].tap()
                XCTAssertTrue(field.waitFor(timeout: 3))
            }
            field.typeText(server.address("/a") + "\n")
            XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 15))
        }

        page()
        for kind in ["regular", "private"] {
            // A page of this kind first, so that the new tab is of the kind on screen.
            if kind == "private" {
                app.tapNewTabOfOtherKind(toPrivate: true)
                XCTAssertTrue(field.waitFor(timeout: 5))
                page()
            }
            // Past the rest between two makings (FixedChoices.startMakingRest).
            rest(11)
            step("\(kind)-newtab")
            app.tapNewTab()
            XCTAssertTrue(field.waitFor(timeout: 5))
            rest(2.5)
            close("\(kind)-newtab-close")
            for turn in 1...2 {
                step("\(kind)-search\(turn)")
                app.buttons["addressPill"].tap()
                rest(2)
                close("\(kind)-search\(turn)-close")
            }
            app.buttons["addressPill"].tap()
            rest(2)
            // Let go in a swipe: nothing of the paper is seen.
            step("\(kind)-swipe-close")
            // By the screen's top edge (a phone on its side) the drag would be the system's: from the field.
            let grabber = app.buttons["search.close"]
            let handle = (grabber.frame.midY < 40 ? field : grabber).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            handle.press(forDuration: 0.05, thenDragTo: handle.withOffset(CGVector(dx: 0, dy: app.frame.height * 0.5)), withVelocity: 1500, thenHoldForDuration: 0)
            rest(2)
            XCTAssertFalse(field.exists && field.hasKeyboardFocus, "\(kind): the swipe closed search")
            page()
        }
        print("[start-relief]\n\(log.joined(separator: "\n"))\n[start-relief end]")
    }
}
