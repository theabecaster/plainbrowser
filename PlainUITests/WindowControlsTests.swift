import XCTest

/// The page's start where there are no window controls to clear (docs/decisions.md, "iPad: the
/// Duo's inner screen", `WindowControls`): an iPad window's controls move the page down in the
/// phone's layout, but the Duo's outer screen keeps its page at row 0 under its vertical bar.
@MainActor
final class WindowControlsTests: XCTestCase {
    /// The Duo's outer screen (466 x 678 pt): a page's first heading sits where it did before the
    /// iPad work, 47 pt from the top (`/long`'s heading; 64 pt with the corner-adaptive top added
    /// by mistake, captured 2026-11-28).
    func testDuoOuterPageStartsAtTheTop() throws {
        continueAfterFailure = false
        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let app = XCUIApplication.introSeen()
        app.launch()
        let window = app.windows.firstMatch.frame
        try XCTSkipUnless(window.width < 500 && window.height < 700, "the Duo's outer screen only (window \(window.size))")
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.typeText(server.address("/long") + "\n")
        let heading = app.webViews.staticTexts["Long Read"]
        XCTAssertTrue(heading.waitForExistence(timeout: 15))
        Thread.sleep(forTimeInterval: 1.5)
        let top = heading.frame.minY - window.minY
        XCTAssertLessThan(top, 56, "the page's first heading starts \(top) pt down; it starts at 47 pt with the page at row 0")
    }
}
