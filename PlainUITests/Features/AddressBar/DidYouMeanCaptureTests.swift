import XCTest

/// A typed address whose site can't be found is never a dead end (docs/decisions.md, "An address
/// that can't be found: correct, suggest or search"): a mistyped ending goes straight to the site
/// with a note, a likely site is offered on the "Did you mean" page, anything else searches, and
/// offline keeps the offline page. These look names up for real (the test Mac's network):
/// `developer.apple.clm` and `developer.apple.co` don't exist, `developer.apple.com` does.
/// Shots for the device matrix: `did-you-mean-corrected`, `did-you-mean-page`,
/// `did-you-mean-search`, `did-you-mean-offline`.
@MainActor
final class DidYouMeanCaptureTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    func testCaptureCorrectedEnding() {
        let app = launch()
        app.submit("developer.apple.clm")
        let note = app.staticTexts[LF("Went to %@ instead", "developer.apple.com")]
        XCTAssertTrue(note.waitFor(timeout: 15))
        XCTAssertFalse(app.staticTexts[L("Plain can't find this site.")].exists)
        pause(0.6)
        attachEveryScreen("did-you-mean-corrected")
    }

    func testCaptureDidYouMeanPage() {
        let app = launch()
        app.submit("developer.apple.co")
        let page = app.otherElements["didYouMean"]
        XCTAssertTrue(page.waitFor(timeout: 15))
        XCTAssertTrue(app.staticTexts[LF("Plain can't find \u{201C}%@\u{201D}.", "developer.apple.co")].exists)
        XCTAssertEqual(app.buttons["didYouMean.suggestion.0"].label, "developer.apple.com")
        XCTAssertTrue(app.buttons["didYouMean.search"].label.contains("developer.apple.co"))
        XCTAssertEqual(app.buttons["didYouMean.reload"].label, L("Reload"))
        XCTAssertFalse(app.buttons["pageState.button"].exists)
        pause(0.6)
        attachEveryScreen("did-you-mean-page")

        // The row opens the site: the page goes.
        app.buttons["didYouMean.suggestion.0"].tap()
        XCTAssertTrue(page.waitForAbsence(timeout: 5))
    }

    func testCaptureSearchFallback() {
        let app = launch()
        app.submit("plaintest-zqxv.com")
        let note = app.staticTexts[LF("Can't find %@. Searched instead.", "plaintest-zqxv.com")]
        XCTAssertTrue(note.waitFor(timeout: 15))
        XCTAssertFalse(app.otherElements["didYouMean"].exists)
        pause(0.6)
        attachEveryScreen("did-you-mean-search")
    }

    func testCaptureOffline() {
        // The network path reports offline: a name that can't be found says so, never a guess.
        let app = launch(["-PlainNetworkPath", "offline"])
        app.submit("developer.apple.clm")
        XCTAssertTrue(app.staticTexts[L("You're offline.")].waitFor(timeout: 15))
        XCTAssertFalse(app.otherElements["didYouMean"].exists)
        XCTAssertEqual(app.buttons["pageState.button"].label, L("Reload"))
        pause(0.4)
        attachEveryScreen("did-you-mean-offline")
    }

    private func launch(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.isolated()
        app.launchArguments += arguments
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 10))
        return app
    }
}
