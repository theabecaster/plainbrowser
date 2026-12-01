import PerfSignposts
import UIKit
import XCTest

/// The switcher with split cards, measured (docs/research/tab-model-2026-11-30.md, lane 8): 20
/// tabs with 3 splits, the switcher's open (`gallery.show`) and a card's tap (`gallery.openTab`).
/// A simulator A/B against dev, not a budget: it runs only with `PLAIN_SPLIT_PERF=1` in the test
/// runner's environment (`TEST_RUNNER_PLAIN_SPLIT_PERF=1` to xcodebuild), on a window a split fits.
@MainActor
final class SplitPerfTests: XCTestCase {
    private static let iterations = 5
    /// The switcher's zoom with a margin for a loaded simulator (as PerfTests).
    private static let zoomWait: TimeInterval = 1.5

    private var server: TestServer!

    /// 20 tabs (`/tab1` … `/tab20`), then three splits made by the walk (Tab 3 | Tab 2,
    /// Tab 8 | Tab 7, Tab 13 | Tab 12), and Tab 1 on screen.
    private func launch() throws -> XCUIApplication {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_SPLIT_PERF"] == "1", "a measurement run only")
        continueAfterFailure = false
        server = try TestServer()
        try server.start()
        addTeardownBlock { [server] in server?.stop() }
        if UIDevice.current.userInterfaceIdiom == .pad {
            XCUIDevice.shared.orientation = .landscapeLeft
            addTeardownBlock { XCUIDevice.shared.orientation = .portrait }
        }
        let app = XCUIApplication.isolated()
        let pages = (1...20).map { "http://" + server.address("/tab\($0)") }.joined(separator: ",")
        let walk = "wait,wait,wait,wait,wait,wait,show:1,split,show:5,split,show:9,split,show:0"
        app.launchArguments += ["-PlainTabLayout", "above", "-PlainOpen", pages, "-PlainTopWalk", walk, "-PlainTopWalkStep", "2.5"]
        app.launch()
        XCTAssertTrue(app.buttons["addressPill"].waitForExistence(timeout: 10))
        try XCTSkipUnless(app.windows.firstMatch.frame.width >= 900, "needs a window a split fits in")
        // The walk ends 8 s + 13 steps of 2.5 s after launch; then the page settles.
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "setup")], timeout: 45)
        XCTAssertTrue(app.webViews.staticTexts["Tab 1"].waitForExistence(timeout: 10), "Tab 1 is on screen")
        return app
    }

    private func signpost(_ name: StaticString) -> XCTOSSignpostMetric {
        XCTOSSignpostMetric(subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(name))
    }

    private var options: XCTMeasureOptions {
        let options = XCTMeasureOptions()
        options.iterationCount = Self.iterations
        return options
    }

    func testSwitcherOpenWithSplits() throws {
        let app = try launch()
        let gallery = app.scrollViews["tabGallery"]
        let done = app.buttons["galleryDone"]
        measure(metrics: [signpost(Signposts.galleryShow)], options: options) {
            app.buttons["tabs"].tap()
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "gallery settles")], timeout: Self.zoomWait)
            XCTAssertTrue(done.waitForExistence(timeout: 3), "the gallery did not open")
            done.tap()
            XCTAssertTrue(gallery.waitForNonExistence(timeout: 3))
        }
    }

    /// A tap on a split's card half (Tab 3, the split shows) and on a tab's card (Tab 1), in turn.
    func testCardTapWithSplits() throws {
        let app = try launch()
        let gallery = app.scrollViews["tabGallery"]
        var target = (card: "Tab 3,", heading: "Tab 3")
        measure(metrics: [signpost(Signposts.galleryOpenTab)], options: options) {
            app.buttons["tabs"].tap()
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "gallery settles")], timeout: Self.zoomWait)
            XCTAssertTrue(app.buttons["galleryDone"].waitForExistence(timeout: 3), "the gallery did not open")
            let card = gallery.descendants(matching: .any).matching(identifier: "tabCard")
                .matching(NSPredicate(format: "label BEGINSWITH %@", target.card)).firstMatch
            XCTAssertTrue(card.waitForExistence(timeout: 3), "no card \(target.card)")
            card.tap()
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "page settles")], timeout: Self.zoomWait)
            XCTAssertTrue(app.webViews.staticTexts[target.heading].waitForExistence(timeout: 3), "the card did not open its tab")
            target = target.card == "Tab 3," ? ("Tab 1,", "Tab 1") : ("Tab 3,", "Tab 3")
        }
    }
}
