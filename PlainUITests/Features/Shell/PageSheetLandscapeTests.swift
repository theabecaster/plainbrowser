import XCTest

/// The page sheet on a phone on its side (fix-page-sheet-landscape, 2026-12-11): a bottom sheet
/// sized to its content as upright, never the whole window. UIKit draws a sheet full screen in
/// compact height unless it prefers the edge; More then covered the window with paper, the bar
/// under it, and a tap outside landed on the sheet. Here: the sheet leaves the window's top clear,
/// and a tap there closes it, on Start and on a page; the bar takes taps again after.
/// Phones only, compact in both directions: the Duo, the iPad and a Pro Max on its side (regular
/// width: the popover) skip.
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
        // Compact in both: a phone on its side. A Pro Max on its side is regular in width and
        // shows the page sheet as the popover under More, which this does not change.
        try XCTSkipUnless(
            window.verticalSizeClass == .compact && window.horizontalSizeClass == .compact,
            "only a phone on its side with a compact width shows the bottom sheet there"
        )
        return app
    }

    /// The sheet is up, rests on the bottom edge below the window's top (at most
    /// `FixedChoices.compactHeightSheetFraction` of the room, its rows scrolling inside), and a tap
    /// above it closes it.
    private func assertTheSheetLeavesTheTopAndClosesOutside(
        _ app: XCUIApplication, capture: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        let window = app.windows.firstMatch.frame
        let more = app.buttons["more"].firstMatch
        XCTAssertTrue(more.waitFor(timeout: 3), file: file, line: line)
        more.tap()
        let sheet = app.otherElements["pageSheet"]
        XCTAssertTrue(sheet.waitFor(timeout: 3), "the page sheet opens", file: file, line: line)
        XCTAssertTrue(sheet.waitForStableFrame(), file: file, line: line)
        // The sheet as it rests, for the matrix's before and after (kept before the checks).
        attachEveryScreen(capture)
        let frame = sheet.frame
        // The outside tap's place (`tapOutsideOverlay`: a tenth of the way down) stays clear.
        XCTAssertGreaterThan(frame.minY, window.minY + window.height * 0.15, "not over the window's top: \(frame) in \(window)", file: file, line: line)
        // On the bottom edge: UIKit floats an edge-attached sheet in compact height a few points
        // above it (8 pt on the iPhone 17 and the SE on their sides), its own form, so the check
        // allows that and no more.
        XCTAssertLessThanOrEqual(frame.maxY, window.maxY + 1, "inside the window: \(frame) in \(window)", file: file, line: line)
        XCTAssertGreaterThanOrEqual(frame.maxY, window.maxY - 10, "on the bottom edge: \(frame) in \(window)", file: file, line: line)
        app.tapOutsideOverlay()
        XCTAssertTrue(sheet.waitForAbsence(timeout: 3), "a tap outside closes it", file: file, line: line)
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
}
