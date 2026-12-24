import XCTest

/// The page sheet on a phone on its side (fix-page-sheet-landscape, 2026-12-11): a bottom sheet
/// sized to its content as upright, never the whole window. UIKit draws a sheet full screen in
/// compact height unless it prefers the edge; More then covered the window with paper, the bar
/// under it, and a tap outside landed on the sheet. Here: the sheet leaves the window's top clear,
/// and a tap there or a drag on its handle closes it, on Start and on a page; the bar takes taps
/// again after. A phone turned while the sheet is open keeps a sheet that closes.
/// Every phone on its side (compact height), the Pro Max too: its regular width gave it the
/// popover, which UIKit drew over the whole window with no way out (page-menu-max-land,
/// 2026-12-21). The Duo and the iPad skip.
@MainActor
final class PageSheetLandscapeTests: XCTestCase {
    private var server: TestServer!

    override func tearDown() {
        XCUIDevice.shared.orientation = .portrait
        super.tearDown()
    }

    private func launchOnItsSide() throws -> XCUIApplication {
        try skipIfDuoRotation()
        continueAfterFailure = false
        server = try startTestServer()
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        XCUIDevice.shared.orientation = .landscapeLeft
        let window = app.windows.firstMatch
        // A window held at a size (an iPad's narrow windows) or a screen XCUIDevice does not turn
        // (the Duo) stays upright: skipped below, never failed.
        let turned = waitUntil(timeout: 5) { window.frame.width > window.frame.height }
        try XCTSkipUnless(turned, "the window did not turn")
        // Compact height alone, whatever the width: a phone on its side. Regular height (an iPad)
        // shows the page sheet as the popover under More.
        try XCTSkipUnless(window.verticalSizeClass == .compact, "only a phone on its side shows the bottom sheet there")
        return app
    }

    /// Opens the page sheet from More and waits until it rests.
    private func openTheSheet(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let more = app.buttons["more"].firstMatch
        XCTAssertTrue(more.waitFor(timeout: 3), file: file, line: line)
        more.tap()
        let sheet = app.otherElements["pageSheet"]
        XCTAssertTrue(sheet.waitFor(timeout: 3), "the page sheet opens", file: file, line: line)
        XCTAssertTrue(sheet.waitForStableFrame(), file: file, line: line)
        return sheet
    }

    /// The sheet rests on the bottom edge below the window's top (at most
    /// `FixedChoices.compactHeightSheetFraction` of the room, its rows scrolling inside).
    private func assertTheSheetLeavesTheTop(
        _ sheet: XCUIElement, in app: XCUIApplication, capture: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        // The sheet as it rests, for the matrix's before and after (kept before the checks).
        attachEveryScreen(capture)
        let window = app.windows.firstMatch.frame
        let frame = sheet.frame
        // The outside tap's place (`tapOutsideOverlay`: a tenth of the way down) stays clear.
        XCTAssertGreaterThan(frame.minY, window.minY + window.height * 0.15, "not over the window's top: \(frame) in \(window)", file: file, line: line)
        // On the bottom edge: UIKit floats an edge-attached sheet in compact height a few points
        // above it (8 pt on the iPhone 17 and the SE on their sides), its own form, so the check
        // allows that and no more.
        XCTAssertLessThanOrEqual(frame.maxY, window.maxY + 1, "inside the window: \(frame) in \(window)", file: file, line: line)
        XCTAssertGreaterThanOrEqual(frame.maxY, window.maxY - 10, "on the bottom edge: \(frame) in \(window)", file: file, line: line)
    }

    private func assertATapOutsideCloses(_ sheet: XCUIElement, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        app.tapOutsideOverlay()
        XCTAssertTrue(sheet.waitForAbsence(timeout: 3), "a tap outside closes it", file: file, line: line)
    }

    private func assertTheSheetLeavesTheTopAndClosesOutside(
        _ app: XCUIApplication, capture: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        let sheet = openTheSheet(app, file: file, line: line)
        assertTheSheetLeavesTheTop(sheet, in: app, capture: capture, file: file, line: line)
        assertATapOutsideCloses(sheet, in: app, file: file, line: line)
    }

    /// Turns the phone and waits for the window to follow.
    private func turn(_ app: XCUIApplication, to orientation: UIDeviceOrientation, file: StaticString = #filePath, line: UInt = #line) {
        XCUIDevice.shared.orientation = orientation
        let window = app.windows.firstMatch
        let turned = waitUntil(timeout: 5) { orientation.isLandscape == (window.frame.width > window.frame.height) }
        XCTAssertTrue(turned, "the window turns", file: file, line: line)
    }

    func testThePageSheetOnStartLeavesTheTopClear() throws {
        let app = try launchOnItsSide()
        app.buttons["search.close"].waitForStableFrame()  // still turning, XCTest finds no tap point
        app.closeSearchSheet()
        assertTheSheetLeavesTheTopAndClosesOutside(app, capture: "page-sheet-side-start")
        // The bar under it takes taps again: the pill opens the field.
        app.buttons["addressPill"].tap()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 3), "the pill opens the field")
    }

    func testThePageSheetOnAPageLeavesTheTopClear() throws {
        let app = try launchOnItsSide()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        assertTheSheetLeavesTheTopAndClosesOutside(app, capture: "page-sheet-side-page")
        app.buttons["addressPill"].tap()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 3), "the pill opens the field")
    }

    func testADragOnTheHandleClosesThePageSheet() throws {
        let app = try launchOnItsSide()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        let sheet = openTheSheet(app)
        assertTheSheetLeavesTheTop(sheet, in: app, capture: "page-sheet-side-handle")
        // From the handle, in the sheet's top few points, to the window's foot.
        let handle = sheet.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)).withOffset(CGVector(dx: 0, dy: 8))
        let foot = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.98))
        handle.press(forDuration: 0.05, thenDragTo: foot)
        XCTAssertTrue(sheet.waitForAbsence(timeout: 3), "a drag down on the handle closes it")
    }

    func testAPageSheetOpenedUprightClosesOnItsSide() throws {
        let app = try launchOnItsSide()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        turn(app, to: .portrait)
        let sheet = openTheSheet(app)
        turn(app, to: .landscapeLeft)
        XCTAssertTrue(sheet.waitForStableFrame(), "the sheet stays")
        assertTheSheetLeavesTheTop(sheet, in: app, capture: "page-sheet-turned-to-side")
        assertATapOutsideCloses(sheet, in: app)
    }

    func testAPageSheetOpenedOnItsSideClosesUpright() throws {
        let app = try launchOnItsSide()
        app.submit(server.address("/a"))
        app.waitForPage("Page A")
        let sheet = openTheSheet(app)
        turn(app, to: .portrait)
        XCTAssertTrue(sheet.waitForStableFrame(), "the sheet stays")
        assertTheSheetLeavesTheTop(sheet, in: app, capture: "page-sheet-turned-upright")
        assertATapOutsideCloses(sheet, in: app)
    }
}
