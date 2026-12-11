import PerfSignposts
import XCTest

/// The swipe up from the bar into the switcher, traced frame by frame in the app
/// (`-PlainGalleryTrace`, docs/research/tab-gallery-feel.md): scripted fingers at several speeds,
/// each run's table attached to the result as `trace-<name>`, and the hitch metric for the
/// gesture on a device. Measurement only: it skips unless `PLAIN_FEEL=1`.
@MainActor
final class GalleryFeelCaptureTests: XCTestCase {
    private func launch() throws -> XCUIApplication {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_FEEL"] == "1", "measurement runs on request only")
        continueAfterFailure = true
        executionTimeAllowance = 300
        let server = try startTestServer()
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainGalleryTrace", "-PlainSoundtrack", "off"]
        app.launch()
        // Four tabs, opened by hand: a Release build (the device) has no `-PlainOpen`.
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 10))
        field.typeText(server.address("/tab1") + "\n")
        let pill = app.buttons["addressPill"]
        XCTAssertTrue(pill.waitFor(timeout: 15))
        for page in 2...4 {
            pause(1)
            app.buttons["tabs"].firstMatch.press(forDuration: 1)
            let newTab = app.buttons["menu.newTab"]
            XCTAssertTrue(newTab.waitFor(timeout: 3))
            newTab.tap()
            XCTAssertTrue(field.waitFor(timeout: 3))
            field.typeText(server.address("/tab\(page)") + "\n")
            XCTAssertTrue(pill.waitFor(timeout: 15))
        }
        pause(2)
        return app
    }

    /// The last run's table, once a run newer than `after` has ended.
    private func trace(_ app: XCUIApplication, after: String?) -> String? {
        let mark = app.otherElements["plainGalleryTrace"]
        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline {
            if mark.exists, let value = mark.value as? String, value.split(separator: "\n").first.map(String.init) != after {
                return value
            }
            pause(0.2)
        }
        return nil
    }

    private var last: String?

    private func attach(_ app: XCUIApplication, _ name: String) {
        guard let table = trace(app, after: last) else { return XCTFail("\(name): no trace") }
        last = table.split(separator: "\n").first.map(String.init)
        let attachment = XCTAttachment(string: table)
        attachment.name = "trace-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Back on the page, whatever the last gesture left.
    private func backToPage(_ app: XCUIApplication) {
        let done = app.buttons["galleryDone"]
        if done.waitFor(timeout: 1.5) {
            done.tap()
            _ = app.scrollViews["tabGallery"].waitForNonExistence(timeout: 3)
            pause(0.8)
            // Done's own zoom is a run too.
            last = trace(app, after: last)?.split(separator: "\n").first.map(String.init) ?? last
        }
    }

    private func dragUp(_ app: XCUIApplication, by distance: CGFloat, speed: CGFloat, hold: TimeInterval, sideways: CGFloat = 0) {
        let start = app.buttons["addressPill"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let end = start.withOffset(CGVector(dx: sideways, dy: -distance))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: XCUIGestureVelocity(speed), thenHoldForDuration: hold)
    }

    func testTraceTheSwipeUp() throws {
        let app = try launch()
        let scripts: [(String, CGFloat, CGFloat, TimeInterval, CGFloat)] = [
            ("slow", 330, 150, 0, 30), ("medium", 300, 500, 0, 40), ("flick", 200, 1800, 0, 0),
            ("hold", 175, 500, 0.5, 0), ("long", 520, 600, 0.3, 60), ("short-back", 60, 300, 0.3, 0),
        ]
        for round in 1...2 {
            for (name, distance, speed, hold, sideways) in scripts {
                // For a screen recording running beside the test: when this swipe starts.
                print("FEELMARK \(name)-\(round) \(Date().timeIntervalSince1970)")
                dragUp(app, by: distance, speed: speed, hold: hold, sideways: sideways)
                pause(1.2)
                attach(app, "\(name)-\(round)")
                backToPage(app)
            }
        }
        // A button and a tap drive the same zoom with no finger: the choreography alone.
        app.buttons["tabs"].firstMatch.tap()
        pause(1.2)
        attach(app, "button-open")
        let card = app.scrollViews["tabGallery"].descendants(matching: .any).matching(identifier: "tabCard").firstMatch
        if card.waitFor(timeout: 2) {
            card.tap()
            pause(1.2)
            attach(app, "card-tap")
        }
    }

    /// The hitch metric, and the run's own intervals: `gallery.show` (the pan beginning to the
    /// page at rest on its card, the finger's travel included) and `gallery.showFirstFrame` (the
    /// pan beginning to the first frame the page moved in: the set-up a finger waits for).
    private func metrics(_ app: XCUIApplication) -> [any XCTMetric] {
        [
            XCTHitchMetric(application: app),
            XCTOSSignpostMetric(subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.galleryShow)),
            XCTOSSignpostMetric(subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(Signposts.galleryShowFirstFrame)),
        ]
    }

    /// The hitch time ratio over the swipe up and its settle (a device reports it; a simulator
    /// reports nothing).
    func testSwipeUpHitches() throws {
        let app = try launch()
        let options = XCTMeasureOptions()
        options.iterationCount = 5
        options.invocationOptions = [.manuallyStop]
        measure(metrics: metrics(app), options: options) {
            dragUp(app, by: 300, speed: 500, hold: 0, sideways: 30)
            pause(0.8)
            stopMeasuring()
            backToPage(app)
        }
    }

    /// The same for a slow drag, where every frame of the finger shows.
    func testSlowSwipeUpHitches() throws {
        let app = try launch()
        let options = XCTMeasureOptions()
        options.iterationCount = 5
        options.invocationOptions = [.manuallyStop]
        measure(metrics: metrics(app), options: options) {
            dragUp(app, by: 330, speed: 150, hold: 0, sideways: 30)
            pause(0.8)
            stopMeasuring()
            backToPage(app)
        }
    }
}
