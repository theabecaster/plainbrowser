import XCTest

/// The Downloads sheet: a finished file's long press offers Open, Show in Files and Share, and
/// Share opens the system share sheet with the file (a button that emits `share.open`, not
/// SwiftUI's ShareLink, which has no hook for the signpost).
@MainActor
final class DownloadsTests: XCTestCase {
    private var server: TestServer!

    private func launch() throws -> XCUIApplication {
        continueAfterFailure = false
        server = try TestServer()
        try server.start()
        addTeardownBlock { [server] in server?.stop() }
        let app = XCUIApplication.isolated()
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        return app
    }

    func testShareFromADownloadsRowOpensTheShareSheet() throws {
        let app = try launch()
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].firstMatch.tap()
            XCTAssertTrue(field.waitForExistence(timeout: 2))
        }
        field.typeText(server.address("/files") + "\n")
        let link = app.webViews.links["Download notes"]
        XCTAssertTrue(link.waitForExistence(timeout: 10))
        link.tap()
        XCTAssertTrue(app.buttons["toastButton"].waitForExistence(timeout: 5), "the downloaded toast")

        let more = app.buttons["more"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 2))
        more.tap()
        let downloads = app.buttons["menu.downloads"]
        XCTAssertTrue(downloads.waitForExistence(timeout: 3), "Downloads is in the page menu")
        downloads.tap()
        let sheet = app.otherElements["downloadsSheet"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 3))
        let row = sheet.buttons.matching(NSPredicate(format: "label CONTAINS 'plain-notes'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 3), "the finished file's row")
        row.press(forDuration: 1.0)
        let share = app.buttons["Share"]
        XCTAssertTrue(share.waitForExistence(timeout: 3), "the row's menu offers Share")
        share.tap()
        // The system share sheet with the file: Save to Files is one of its actions.
        let files = app.cells.matching(NSPredicate(format: "label CONTAINS 'Save to Files'")).firstMatch
        XCTAssertTrue(files.waitForExistence(timeout: 10), "the share sheet offers the file")
    }
}
