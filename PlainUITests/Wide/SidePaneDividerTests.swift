import XCTest

/// The side pane's divider on a wide screen (the Duo's inner screen, an iPad window): drag to
/// resize, the rests, the pane taking the whole width and giving it back, dragging the pane thin
/// to close it, rotation, the haptics on the way, the menu, VoiceOver's adjust and a relaunch
/// (docs/research/resizable-pane.md). Elsewhere (a phone, the outer screen) they skip.
@MainActor
final class SidePaneDividerTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ arguments: [String] = []) throws -> XCUIApplication {
        try skipUnlessAWideWindowIsPossible()
        continueAfterFailure = false
        if server == nil {
            server = try startTestServer()
        }
        let app = XCUIApplication.isolated()
        app.launchArguments += [XCUIApplication.hapticLogArgument] + arguments
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        let width = app.windows.firstMatch.frame.width
        try XCTSkipUnless(width >= 600, "needs a wide screen (window is \(Int(width)) pt wide)")
        return app
    }

    private func more(_ app: XCUIApplication, pick item: String, file: StaticString = #filePath, line: UInt = #line) {
        app.buttons["more"].firstMatch.tap()
        let action = app.buttons[item]
        XCTAssertTrue(action.waitFor(timeout: 3), "\"\(item)\" is not in More", file: file, line: line)
        action.tap()
    }

    private func wait(_ condition: @escaping () -> Bool, timeout: TimeInterval = 5, _ message: @autoclosure () -> String,
                      file: StaticString = #filePath, line: UInt = #line) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(fastWait(for: [expectation], timeout: timeout), .completed, message(), file: file, line: line)
    }

    /// The page on a long article with the pane open beside it, at rest.
    private func openPane(_ app: XCUIApplication) -> (pane: XCUIElement, divider: XCUIElement) {
        app.go(to: server.address("/long"), heading: "Long Read")
        more(app, pick: "menu.sidePane")
        let pane = app.otherElements["sidePane"]
        XCTAssertTrue(pane.waitFor(timeout: 3))
        let divider = app.descendants(matching: .any)["sidePane.divider"]
        XCTAssertTrue(divider.waitFor(timeout: 3), "the divider's handle shows on the seam")
        divider.waitForStableFrame()
        return (pane, divider)
    }

    /// The pages' span: the window less a rail (Tab Layout Above by default: none).
    private func span(_ app: XCUIApplication) -> CGRect { app.windows.firstMatch.frame }

    /// Drags the handle sideways by `dx` at `speed` pt/s, holding `hold` s before lifting.
    private func drag(_ divider: XCUIElement, by dx: CGFloat, speed: CGFloat = 600, hold: TimeInterval = 0.25) {
        let start = divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: dx, dy: 0)),
                    withVelocity: XCUIGestureVelocity(speed), thenHoldForDuration: hold)
    }

    private func isWidth(_ pane: XCUIElement, _ share: CGFloat, of window: CGRect, minimum: CGFloat = 250,
                         rightToLeft: Bool = false) -> Bool {
        let expected = max(minimum, (window.width * share).rounded())
        let atEdge = rightToLeft ? abs(pane.frame.minX - window.minX) <= 1 : abs(pane.frame.maxX - window.maxX) <= 1
        return abs(pane.frame.width - expected) <= 2 && atEdge
    }

    /// The header follows the column: after the pane widens the picker has grown with it, and
    /// expand and close sit at the pane's trailing edge at every width.
    func testHeaderFollowsThePaneThroughAMove() throws {
        try headerFollowsThePaneThroughAMove(rightToLeft: false)
    }

    /// The same in a right-to-left layout, where the pane mirrors as a whole: its column at the
    /// left edge, the divider on its right, the header mirrored inside it (close and expand at the
    /// left, the picker from the seam), at every width the divider leaves it.
    func testHeaderFollowsThePaneThroughAMoveRightToLeft() throws {
        try headerFollowsThePaneThroughAMove(rightToLeft: true)
    }

    /// The launch arguments that turn the app's layout right-to-left in English.
    static let rightToLeft = ["-AppleTextDirection", "YES", "-NSForceRightToLeftWritingDirection", "YES"]

    private func headerFollowsThePaneThroughAMove(rightToLeft: Bool) throws {
        let app = try launch(rightToLeft ? Self.rightToLeft : [])
        let (pane, divider) = openPane(app)
        let window = span(app)
        try XCTSkipUnless(window.width >= 900, "needs room for Half (window is \(Int(window.width)) pt wide)")
        let picker = app.descendants(matching: .any)["sidePane.picker"].firstMatch
        let close = app.buttons["sidePane.close"]
        let expand = app.buttons["sidePane.expand"]
        func checkHeader(_ what: String, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertGreaterThanOrEqual(close.frame.minX, pane.frame.minX - 0.5, "\(what): close is inside the pane", file: file, line: line)
            XCTAssertLessThanOrEqual(close.frame.maxX, pane.frame.maxX + 0.5, "\(what): close is inside the pane", file: file, line: line)
            XCTAssertLessThan(abs(close.frame.midX - expand.frame.midX), 44, "\(what): expand and close sit as one group", file: file, line: line)
            if rightToLeft {
                XCTAssertLessThan(close.frame.minX, pane.frame.minX + 8, "\(what): close sits at the trailing edge", file: file, line: line)
                XCTAssertGreaterThan(expand.frame.midX, close.frame.midX, "\(what): expand before close", file: file, line: line)
                XCTAssertLessThan(picker.frame.maxX, pane.frame.maxX - 8, "\(what): the picker starts on the pane's margin", file: file, line: line)
                XCTAssertLessThan(picker.frame.minX - expand.frame.maxX, 8, "\(what): no wide gap after the picker", file: file, line: line)
            } else {
                // At the trailing edge, or on the status line just before the status items
                // where they sit over the pane (the Duo's inner screen; owner, 2026-12-09).
                let besideStatusItems = close.frame.minY < pane.frame.minY + 82 && close.frame.maxX > pane.frame.maxX - 160
                XCTAssertTrue(close.frame.maxX > pane.frame.maxX - 8 || besideStatusItems,
                              "\(what): close sits at the trailing edge or just before the status items (\(close.frame))", file: file, line: line)
                XCTAssertLessThan(expand.frame.midX, close.frame.midX, "\(what): expand before close", file: file, line: line)
                XCTAssertGreaterThan(picker.frame.minX, pane.frame.minX + 8, "\(what): the picker starts on the pane's margin", file: file, line: line)
                XCTAssertLessThan(expand.frame.minX - picker.frame.maxX, 8, "\(what): no wide gap after the picker", file: file, line: line)
            }
        }
        // Toward the page widens the pane: left, or right in right-to-left.
        let wider: CGFloat = rightToLeft ? 1 : -1
        XCTAssertTrue(isWidth(pane, 0.3, of: window, rightToLeft: rightToLeft), "opens Narrow at its edge (\(pane.frame))")
        checkHeader("Narrow")
        let narrowPicker = picker.frame.width
        // Where the status items sit over the pane (the Duo's inner screen) the header moves up
        // to their row at Half and ends before them: its picker then has less than the column's
        // growth, so the growth is checked only where the header keeps its row.
        let narrowPickerTop = picker.frame.minY
        drag(divider, by: wider * (window.width * 0.5 - pane.frame.width))
        wait({ self.isWidth(pane, 0.5, of: window, rightToLeft: rightToLeft) }, "the pane rests at Half (\(pane.frame))")
        checkHeader("Half")
        if abs(picker.frame.minY - narrowPickerTop) < 1 {
            XCTAssertGreaterThan(picker.frame.width, narrowPicker + 50, "the picker grew with the pane")
        }
        // At Half the header is on the address bar's row, beside the status items where they sit
        // over the pane (owner, 2026-12-09: "it should be on the same line as the address bar").
        let pill = app.buttons["addressPill"].firstMatch
        if pill.exists {
            XCTAssertEqual(picker.frame.midY, pill.frame.midY, accuracy: 2, "the picker is on the address bar's row (\(picker.frame), \(pill.frame))")
            XCTAssertEqual(close.frame.midY, pill.frame.midY, accuracy: 2, "close is on the address bar's row")
        }
        drag(divider, by: -wider * (window.width * 0.5 - max(250, (window.width * 0.3).rounded())))
        wait({ self.isWidth(pane, 0.3, of: window, rightToLeft: rightToLeft) }, "the pane rests at Narrow again (\(pane.frame))")
        checkHeader("Narrow again")
        XCTAssertEqual(picker.frame.width, narrowPicker, accuracy: 1, "the picker is back at its Narrow width")
    }

    /// Holds the divider mid-drag, wider then narrower, for screenshots taken from outside
    /// (`simctl io screenshot`): the header while the column moves. On request only
    /// (`TEST_RUNNER_PLAIN_CAPTURE=1`).
    func testCaptureHeaderWhileTheDividerMoves() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        // `PLAIN_RTL=1`: a right-to-left layout.
        let app = try launch(ProcessInfo.processInfo.environment["PLAIN_RTL"] == "1" ? Self.rightToLeft : [])
        let (pane, divider) = openPane(app)
        pause(3)  // capture: at rest, Narrow
        let wider: CGFloat = ProcessInfo.processInfo.environment["PLAIN_RTL"] == "1" ? 1 : -1
        // Wider, held between Narrow and Half; it settles on the nearer rest when the finger lifts.
        drag(divider, by: wider * 110, speed: 300, hold: 4)
        pause(2)  // capture: it settles on the nearer rest
        // Narrower, held short of the close line.
        let rest = app.descendants(matching: .any)["sidePane.divider"]
        drag(rest, by: -wider * 60, speed: 300, hold: 4)
        pause(2)  // capture: it springs back
        XCTAssertTrue(pane.exists)
    }

    func testDragRestsAtHalfThenBackAtNarrowAndThePageFollows() throws {
        let app = try launch()
        let (pane, divider) = openPane(app)
        let window = span(app)
        XCTAssertTrue(isWidth(pane, 0.3, of: window), "opens Narrow (\(pane.frame))")
        // Half fits only where it leaves the page 375 pt (the inner landscape, iPads).
        try XCTSkipUnless(window.width * 0.5 >= 375, "no Half on this width")
        let half = window.width * 0.5
        drag(divider, by: -(half - pane.frame.width))
        wait({ self.isWidth(pane, 0.5, of: window) }, "rests at Half (\(pane.frame))")
        let heading = app.webViews.staticTexts["Long Read"]
        wait({ heading.frame.maxX <= pane.frame.minX + 1 }, "the page is beside the pane at its new width")
        XCTAssertEqual(divider.value as? String, "Half, 50 percent")
        // A short drag springs back to the rest it left.
        drag(divider, by: 40)
        wait({ self.isWidth(pane, 0.5, of: window) }, "a short drag springs back to Half")
        drag(divider, by: half - window.width * 0.3)
        wait({ self.isWidth(pane, 0.3, of: window) }, "back to Narrow (\(pane.frame))")
    }

    func testDragPastThePagesMinimumTakesTheWholeWidthAndTheButtonGivesItBack() throws {
        let app = try launch()
        let (pane, divider) = openPane(app)
        let window = span(app)
        // Past Half (a tick, where Half fits), then the line (the threshold); the release is silent.
        let passesHalf = window.width * 0.5 >= 375
        app.expectHaptics(passesHalf ? ["selection", "threshold"] : ["threshold"]) {
            drag(divider, by: -(window.width - pane.frame.width - 120), speed: 900, hold: 0.4)
        }
        wait({ abs(pane.frame.minX - window.minX) <= 1 && abs(pane.frame.width - window.width) <= 1 },
             "the pane has the whole width (\(pane.frame))")
        XCTAssertFalse(app.webViews.staticTexts["Long Read"].isHittable, "the page is out of sight")
        XCTAssertTrue(app.buttons["addressPill"].firstMatch.exists, "the top bar stays, spanning the pane")
        let expand = app.buttons["sidePane.expand"]
        XCTAssertEqual(expand.label, "Show Page")
        expand.tap()
        wait({ self.isWidth(pane, 0.3, of: window) }, "the page comes back at the window's width")
        wait({ app.webViews.staticTexts["Long Read"].isHittable }, "and shows again")
        XCTAssertEqual(app.buttons["sidePane.expand"].label, "Full Width")
        // The button hands it the whole width too, and a drag from the leading edge gives it back.
        app.buttons["sidePane.expand"].tap()
        wait({ abs(pane.frame.width - window.width) <= 1 }, "Full Width takes the whole width")
        divider.waitForStableFrame()
        drag(divider, by: window.width * 0.62)
        wait({ !self.isWidth(pane, 1, of: window, minimum: 0) && pane.frame.minX > window.minX + 100 },
             "a drag from the leading edge gives the page back (\(pane.frame))")
    }

    func testDraggingThePaneThinClosesIt() throws {
        let app = try launch()
        let (pane, divider) = openPane(app)
        app.expectHaptics(["threshold"]) {
            drag(divider, by: pane.frame.width - 60, speed: 700, hold: 0.4)
        }
        wait({ !pane.exists || !pane.isHittable || pane.frame.width < 1 }, "the pane closed")
        app.buttons["more"].firstMatch.tap()
        let item = app.buttons["menu.sidePane"]
        XCTAssertTrue(item.waitFor(timeout: 3))
        XCTAssertEqual(item.label, "Show Side Pane", "More offers it again")
        item.tap()
        XCTAssertTrue(pane.waitFor(timeout: 3))
        let window = span(app)
        wait({ self.isWidth(pane, 0.3, of: window) }, "it opens beside the page again (\(pane.frame))")
    }

    func testAFlickTowardTheEdgeClosesWithOneTap() throws {
        let app = try launch()
        let (pane, divider) = openPane(app)
        app.expectHaptics(["tap"]) {
            drag(divider, by: 110, speed: 3000, hold: 0)
        }
        wait({ !pane.exists || !pane.isHittable || pane.frame.width < 1 }, "a flick past Narrow closes it")
    }

    func testPassingHalfTicksOnce() throws {
        let app = try launch()
        let (pane, divider) = openPane(app)
        let window = span(app)
        try XCTSkipUnless(window.width * 0.5 >= 375, "no Half on this width")
        app.expectHaptics(["selection"]) {
            drag(divider, by: -(window.width * 0.5 - pane.frame.width + 30), speed: 500, hold: 0.3)
        }
        wait({ self.isWidth(pane, 0.5, of: window) }, "rests at Half")
    }

    func testTheWidthStaysWhenTheSectionChangesAndTheMenuSetsIt() throws {
        let app = try launch()
        let (pane, divider) = openPane(app)
        let window = span(app)
        try XCTSkipUnless(window.width * 0.5 >= 375, "no Half on this width")
        divider.press(forDuration: 1.0)
        let half = app.buttons["menu.sidePaneWidth.half"]
        XCTAssertTrue(half.waitFor(timeout: 3), "the handle's menu lists the widths")
        XCTAssertTrue(app.buttons["menu.sidePaneWidth.full"].exists)
        half.tap()
        wait({ self.isWidth(pane, 0.5, of: window) }, "the menu's Half")
        let picker = app.descendants(matching: .any)["sidePane.picker"].firstMatch
        picker.buttons.element(boundBy: 1).tap()
        XCTAssertTrue(app.descendants(matching: .any)["sidePane.findField"].waitFor(timeout: 2))
        XCTAssertTrue(isWidth(pane, 0.5, of: window), "Find keeps the width")
        picker.buttons.element(boundBy: 2).tap()
        pane.waitForStableFrame()
        XCTAssertTrue(isWidth(pane, 0.5, of: window), "History keeps the width")
        // A double tap on the handle goes back to the opening width.
        divider.doubleTap()
        wait({ self.isWidth(pane, 0.3, of: window) }, "double tap: back to Narrow")
    }

    func testFindKeepsItsKeyboardWhileTheDividerMoves() throws {
        let app = try launch()
        let (pane, divider) = openPane(app)
        app.descendants(matching: .any)["sidePane.picker"].firstMatch.buttons.element(boundBy: 1).tap()
        let field = app.descendants(matching: .any)["sidePane.findField"]
        XCTAssertTrue(field.waitFor(timeout: 2))
        field.tap()
        field.typeText("paragraph")
        wait({ field.hasKeyboardFocus }, "Find has the keyboard")
        let window = span(app)
        try XCTSkipUnless(window.width * 0.5 >= 375, "no Half on this width")
        drag(divider, by: -(window.width * 0.5 - pane.frame.width))
        wait({ self.isWidth(pane, 0.5, of: window) }, "rests at Half with the keyboard up")
        XCTAssertTrue(field.hasKeyboardFocus, "the field keeps the keyboard")
        XCTAssertTrue(app.cells["sidePane.match.0"].waitFor(timeout: 3), "the matches are still listed")
    }

    /// VoiceOver finds the handle as an adjustable element that names the width (its increment and
    /// decrement are the model's steps, `SidePaneDividerTests.stepsGoThroughTheRestsThenTheWholeWidth`).
    func testTheHandleIsAdjustableAndSaysTheWidth() throws {
        let app = try launch()
        let (_, divider) = openPane(app)
        XCTAssertEqual(divider.label, "Side Pane Width")
        XCTAssertEqual(divider.value as? String, "Narrow, 30 percent")
    }

    func testTheWidthComesBackAfterARelaunch() throws {
        var app = try launch(["-PlainTestStore", "-PlainResetStore"])
        let (pane, divider) = openPane(app)
        let window = span(app)
        try XCTSkipUnless(window.width * 0.5 >= 375, "no Half on this width")
        drag(divider, by: -(window.width * 0.5 - pane.frame.width))
        wait({ self.isWidth(pane, 0.5, of: window) }, "rests at Half")
        // The app saves the width after the drag ends; nothing shows that it has.
        pause(1)
        app.terminate()
        app = try launch(["-PlainTestStore"])
        let back = app.otherElements["sidePane"]
        XCTAssertTrue(back.waitFor(timeout: 8), "the pane comes back open with the window")
        wait({ self.isWidth(back, 0.5, of: window) }, "at Half (\(back.frame))")
    }

    func testRotationKeepsTheWidthItCanAndBringsHalfBack() throws {
        try skipIfDuoRotation()
        let app = try launch()
        let (pane, divider) = openPane(app)
        let window = span(app)
        try XCTSkipUnless(window.width > window.height && window.width * 0.5 >= 375, "starts in a wide landscape")
        drag(divider, by: -(window.width * 0.5 - pane.frame.width))
        wait({ self.isWidth(pane, 0.5, of: window) }, "rests at Half")
        XCUIDevice.shared.orientation = .portrait
        let rotated = NSPredicate { _, _ in app.windows.firstMatch.frame.width < app.windows.firstMatch.frame.height }
        guard fastWait(for: [XCTNSPredicateExpectation(predicate: rotated, object: nil)], timeout: 5) == .completed else {
            XCUIDevice.shared.orientation = .landscapeLeft
            throw XCTSkip("the window did not rotate here")
        }
        let tall = app.windows.firstMatch.frame
        // Half would leave a portrait page under 375 pt on the inner screen: Narrow shows.
        let expected = tall.width * 0.5 >= 375 ? 0.5 : 0.3
        wait({ self.isWidth(pane, expected, of: tall) }, "portrait shows the widest rest that fits (\(pane.frame))")
        XCUIDevice.shared.orientation = .landscapeLeft
        let wide = app.windows.firstMatch.frame
        wait({ app.windows.firstMatch.frame.width > app.windows.firstMatch.frame.height && self.isWidth(pane, 0.5, of: app.windows.firstMatch.frame) },
             "landscape again: Half comes back (\(pane.frame), \(wide))")
    }

    /// Walks the drag for screen recordings from outside (frame strips): rest, a slow drag to Half,
    /// on to the whole width, back, and closed. Runs on request only (`TEST_RUNNER_PLAIN_CAPTURE=1`).
    func testCaptureDividerDrag() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        // `PLAIN_DIVIDER_LIVE=1`: the page's web view resizes every frame instead (the measurement's baseline).
        let live = ProcessInfo.processInfo.environment["PLAIN_DIVIDER_LIVE"] == "1"
        let app = try launch(["-PlainMeasureDivider"] + (live ? ["-PlainDividerLive"] : []))
        let (pane, divider) = openPane(app)
        let window = span(app)
        pause(2)  // capture: at rest, Narrow
        drag(divider, by: -(window.width * 0.5 - pane.frame.width), speed: 300, hold: 0.6)
        pause(2)  // capture: Half
        drag(divider, by: -(window.width * 0.5 - 100), speed: 400, hold: 0.8)
        pause(2)  // capture: the whole width
        drag(divider, by: window.width * 0.5, speed: 500, hold: 0.3)
        pause(2)  // capture: back beside the page
        drag(divider, by: 120, speed: 2000, hold: 0)
        pause(2)  // capture: a flick closes it
    }
}
