import UIKit
import XCTest

/// "Add to Apple Wallet" on a page (owner, TestFlight, 2026-12-07: "it just downloaded the file
/// and didn't add it to my wallet"), against the test server's `/wallet` page. PassKit reads only
/// passes signed through Apple, so the app reads the test passes with a stand-in
/// (`-PlainTestWalletPasses`) and shows a stand-in sheet where the system's Add sheet would be;
/// what is real is everything around it: the pass is no download, the page stays, a tab opened
/// only for the pass goes, and a pass Wallet can't read is saved with a toast that says so.
@MainActor
final class WalletPassTests: XCTestCase {
    private var server: TestServer!

    private func launch() throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil { server = try startTestServer() }
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainTestWalletPasses", "-PlainUITestNoMenuDrag"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        app.go(to: server.address("/wallet"), heading: "Wallet")
        return app
    }

    private func tapLink(_ app: XCUIApplication, _ label: String, file: StaticString = #filePath, line: UInt = #line) {
        let link = app.webViews.links[label]
        XCTAssertTrue(link.waitFor(timeout: 5), "link \"\(label)\"", file: file, line: line)
        XCTAssertTrue(waitUntil(timeout: 5) { link.isHittable }, "link \"\(label)\" is clear to tap", file: file, line: line)
        link.tap()
    }

    /// The Add sheet came up for `passes`; Add closes it.
    private func addFromSheet(_ app: XCUIApplication, passes: String, capture: String? = nil,
                              file: StaticString = #filePath, line: UInt = #line) {
        let title = app.staticTexts["wallet.standIn.title"]
        XCTAssertTrue(title.waitFor(timeout: 15), "the Add to Wallet sheet", file: file, line: line)
        XCTAssertTrue(title.label.contains(passes), "\(title.label) names \(passes)", file: file, line: line)
        if let capture { attachMainScreen(capture) }
        app.buttons["wallet.standIn.add"].tap()
        XCTAssertTrue(title.waitForNonExistence(timeout: 5), "the sheet closes after Add", file: file, line: line)
    }

    private func toast(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "toast").firstMatch
    }

    /// A pass and a bundle each bring up the Add sheet; neither becomes a download, and the page
    /// stays on screen.
    func testPassesGoToTheAddSheetNotToDownloads() throws {
        let app = try launch()
        tapLink(app, "Add to Apple Wallet")
        addFromSheet(app, passes: "1 pass", capture: "wallet-add-sheet")
        XCTAssertFalse(toast(app).waitFor(timeout: 2), "no download toast for a pass")
        XCTAssertTrue(app.webViews.staticTexts["Wallet"].exists, "the page stays")

        tapLink(app, "Add both passes")
        addFromSheet(app, passes: "2 passes")
        XCTAssertFalse(toast(app).waitFor(timeout: 2), "no download toast for a bundle")

        // Nothing landed in Downloads: the page sheet lists no Downloads row.
        app.buttons["more"].firstMatch.tap()
        XCTAssertFalse(app.buttons["menu.downloads"].waitFor(timeout: 3), "no Downloads row")
        app.tapOutsideOverlay()
    }

    /// A link that opens a new tab only for the pass: after the sheet, that blank tab is gone and
    /// the page with the link shows again.
    func testATabOpenedForThePassCloses() throws {
        let app = try launch()
        tapLink(app, "Pass in a new tab")
        addFromSheet(app, passes: "1 pass")
        XCTAssertTrue(app.webViews.staticTexts["Wallet"].waitFor(timeout: 5), "back on the page with the link")
        attachMainScreen("wallet-after-new-tab")
    }

    /// A pass Wallet can't read is saved as a download, and the toast says why.
    func testAPassWalletCannotReadIsSavedWithAClearToast() throws {
        let app = try launch()
        tapLink(app, "Broken pass")
        let toast = self.toast(app)
        // As DownloadsTests reads a toast: its label, or a text inside it.
        let message = "Wallet couldn't read broken.pkpass"
        let said = NSPredicate { _, _ in
            toast.exists && (toast.label.contains(message)
                || toast.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", message)).count > 0)
        }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: said, object: nil)], timeout: 20), .completed,
                       "the toast says Wallet couldn't read the pass")
        attachMainScreen("wallet-unreadable-toast")
        XCTAssertFalse(app.staticTexts["wallet.standIn.title"].exists, "no sheet for a pass Wallet can't read")
        app.buttons["more"].firstMatch.tap()
        XCTAssertTrue(app.buttons["menu.downloads"].waitFor(timeout: 5), "the pass is in Downloads")
    }
}
