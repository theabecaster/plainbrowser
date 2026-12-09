#if DEBUG
import PerfSignposts
import XCTest

/// Opening Notices stays smooth (mod-notices-app, 2026-12-09): the Passport's row to the list
/// with its entries acknowledged and drawn (`notices.open`), on the full made-up list. Measures
/// the hitch ratio and the open's interval. Not in the perf gate's plan (no budget): run it by
/// name; the hitch metric reports nothing on a simulator, so its device numbers come at the
/// device pass.
@MainActor
final class NoticesPerfTests: XCTestCase {
    func testOpenNotices() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", "home", "-PlainNotices", "many"]
        app.launch()
        let row = app.buttons["passportNotices"]
        XCTAssertTrue(row.waitFor(timeout: 20), "the Notices row")
        let options = XCTMeasureOptions()
        options.iterationCount = 5
        options.invocationOptions = [.manuallyStop]
        let metrics: [any XCTMetric] = [
            XCTHitchMetric(application: app),
            XCTOSSignpostMetric(subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.noticesOpen)),
        ]
        measure(metrics: metrics, options: options) {
            row.tap()
            let entry = app.descendants(matching: .any)["notice.0193a000-0000-7000-8000-000000000003"].firstMatch
            XCTAssertTrue(entry.waitFor(timeout: 10), "the waiting appeal comes first")
            app.swipeUp()
            stopMeasuring()
            app.buttons["BackButton"].firstMatch.tap()
            _ = row.waitFor(timeout: 5)
        }
    }
}
#endif
