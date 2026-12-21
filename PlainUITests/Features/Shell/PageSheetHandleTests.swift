import XCTest

/// The page sheet's handle at the largest text size (sheet-handle-room, 2026-12-21). The sheet
/// filled the screen there, so on a small phone its handle sat in the strip at the screen's top
/// where iOS starts its own pull-down: a drag from the handle brought Notification Center down
/// over a sheet that never moved. An iPhone SE shows it (the matrix's `se` rows); on a phone with a
/// Dynamic Island the drag worked before the fix too. Phones only: a regular width shows the popover, with
/// no handle.
@MainActor
final class PageSheetHandleTests: XCTestCase {
    private var server: TestServer!

    private func openSheetAtTheLargestText() throws -> (XCUIApplication, XCUIElement) {
        continueAfterFailure = false
        server = try startTestServer()
        let app = XCUIApplication.isolated()
        app.launchArguments += [
            "-PlainInMemoryStore", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        let window = app.windows.firstMatch
        try XCTSkipUnless(
            window.horizontalSizeClass == .compact && window.verticalSizeClass == .regular,
            "only an upright phone shows the bottom sheet at its full height"
        )
        app.submit(server.address("/article"))
        app.waitForPage("The Quiet Page")
        let sheet = app.otherElements["pageSheet"]
        app.buttons["more"].firstMatch.tap()
        XCTAssertTrue(sheet.waitFor(timeout: 3), "the page sheet opens")
        XCTAssertTrue(sheet.waitForStableFrame())
        return (app, sheet)
    }

    /// A drag that starts on the handle and goes most of the way down closes the sheet.
    func testADragFromTheHandleClosesTheSheet() throws {
        let (app, sheet) = try openSheetAtTheLargestText()
        attachEveryScreen("page-sheet-handle")
        let window = app.windowFrame, frame = sheet.frame
        // The handle's middle: UIKit draws it 5 pt under the sheet's top, 5 pt tall.
        let handle = app.windowPoint(.zero).withOffset(CGVector(dx: window.width / 2, dy: frame.minY - window.minY + 7))
        handle.press(forDuration: 0.05, thenDragTo: handle.withOffset(CGVector(dx: 0, dy: window.height * 0.65)))
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 3), "a drag from the handle closes the sheet: \(frame) in \(window)")
    }
}
