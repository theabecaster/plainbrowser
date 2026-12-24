import PerfSignposts
import XCTest

/// The tab strip under a top bar (the Duo's inner screen, iPad-size windows; Tab Layout Above, two
/// or more tabs) collapses with the address field while reading and comes back with it
/// (docs/research/strip-collapse.md). Skips where there is no top bar with a strip (phones, the
/// Duo's outer screen, a compact iPad window).
@MainActor
final class StripCollapseTests: XCTestCase {
    private var server: TestServer!
    /// Where the page's heading sits with the page at its top (read at launch).
    private var headingAtTop: CGFloat = 0

    private func launch(_ extra: [String] = [], paths: [String] = ["/a", "/b", "/long"]) throws -> XCUIApplication {
        try skipUnlessAWideWindowIsPossible()
        continueAfterFailure = false
        server = try startTestServer()
        let app = XCUIApplication.isolated()
        let pages = paths.map { "http://" + server.address($0) }.joined(separator: ",")
        app.launchArguments += ["-PlainIntroSeen", "YES", "-PlainTabLayout", "above", "-PlainOpen", pages] + extra
        if let corner = ProcessInfo.processInfo.environment["PLAIN_STATUS_CORNER"] {
            app.launchArguments += ["-PlainStatusCorner", corner]
        }
        if ProcessInfo.processInfo.environment["PLAIN_MATRIX_ORIENTATION"] == "landscape" {
            XCUIDevice.shared.orientation = .landscapeLeft
        }
        app.launch()
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 20), "the long page did not load")
        let strip = app.otherElements["tabStrip"]
        try XCTSkipUnless(strip.waitFor(timeout: 5), "no tab strip here (no top bar, or Tab Layout is not Above)")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitForStableFrame(), "the page settled at its top")
        headingAtTop = app.webViews.staticTexts["Long Read"].frame.minY
        return app
    }

    /// Scrolls back to the page's top and stops there: flicks while it is far, then a slow drag
    /// for the rest. Never a pull at the top (that would reload the page, and a reloaded page can
    /// come back scrolled).
    private func backToTop(_ app: XCUIApplication) {
        let heading = app.webViews.staticTexts["Long Read"]
        let page = app.webViews.firstMatch
        for _ in 0..<12 {
            let short = heading.exists ? headingAtTop - heading.frame.minY : .greatestFiniteMagnitude
            if short < 1 { break }
            if short > 250 {
                page.swipeDown(velocity: .fast)
            } else {
                // A little over (the drag's slop takes about 10 pt): the page stops at its top.
                let start = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
                start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: short + 14)),
                            withVelocity: .slow, thenHoldForDuration: 0.3)
            }
            // The scroll decelerates; the heading may be off screen, so there is no frame to watch.
            pause(0.8)
        }
    }

    private func drag(_ app: XCUIApplication, from: CGFloat, to: CGFloat, velocity: XCUIGestureVelocity = .slow, hold: TimeInterval = 0.3) {
        let page = app.webViews.firstMatch
        let start = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: from))
        let end = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: to))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: velocity, thenHoldForDuration: hold)
    }

    /// The strip's tab buttons that are on screen and hittable.
    private func visibleStripTabs(_ app: XCUIApplication) -> Int {
        app.otherElements["tabStrip"].descendants(matching: .any).matching(identifier: "stripTab")
            .allElementsBoundByIndex.filter { $0.exists && $0.isHittable }.count
    }

    /// The first paragraph whose top is on screen below the chrome: where the page shows from.
    private func topOfReadablePage(_ app: XCUIApplication) -> CGFloat? {
        app.webViews.firstMatch.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Paragraph'"))
            .allElementsBoundByIndex.prefix(40).map(\.frame.minY).filter { $0 > 0 }.min()
    }

    /// Waits until the bar is collapsed (`true`: the pill shrunk to the slim band's host size) or
    /// expanded (the pill at its 44 pt row height).
    private func waitForBar(_ app: XCUIApplication, collapsed: Bool, _ message: String,
                            file: StaticString = #filePath, line: UInt = #line) {
        let pill = app.buttons["addressPill"].firstMatch
        let state = NSPredicate { _, _ in
            guard pill.exists else { return collapsed }
            return collapsed ? pill.frame.height < 40 : pill.frame.height > 42
        }
        let result = fastWait(for: [XCTNSPredicateExpectation(predicate: state, object: nil)], timeout: 4)
        XCTAssertEqual(result, .completed, message, file: file, line: line)
        // At rest: the checks after this read frames.
        pill.waitForStableFrame()
    }

    /// Reading collapses the strip with the field; a move up mid-page brings the bar back with the
    /// strip, as Safari's tab bar comes back with its toolbar (owner, 2026-12-18); reading on
    /// takes both away again; the page's top keeps them out.
    func testStripCollapsesWithTheFieldAndComesBackOnAMoveUp() throws {
        let app = try launch()
        XCTAssertGreaterThan(visibleStripTabs(app), 0, "the strip shows at the page's top")
        drag(app, from: 0.7, to: 0.35)
        drag(app, from: 0.7, to: 0.35)
        waitForBar(app, collapsed: true, "reading: the field collapsed into the band")
        XCTAssertEqual(visibleStripTabs(app), 0, "reading: the strip collapsed with it")
        drag(app, from: 0.4, to: 0.6)
        waitForBar(app, collapsed: false, "a move up brings the bar back")
        XCTAssertTrue(waitUntil(timeout: 2) { visibleStripTabs(app) > 0 }, "mid-page the strip comes back with the bar")
        drag(app, from: 0.7, to: 0.4)
        waitForBar(app, collapsed: true, "reading on collapses the bar again")
        XCTAssertTrue(waitUntil(timeout: 2) { visibleStripTabs(app) == 0 }, "and the strip with it")
        backToTop(app)
        XCTAssertTrue(waitUntil(timeout: 3) { visibleStripTabs(app) > 0 }, "the page's top brings the strip back")
    }

    /// A finger's jitter up the page (under the join's 8 pt after the drag's slop) moves the
    /// address a hair and lets it fall back: the tabs never come out over the page.
    func testAJitterUpKeepsTheStripTucked() throws {
        let app = try launch()
        drag(app, from: 0.7, to: 0.35)
        drag(app, from: 0.7, to: 0.35)
        waitForBar(app, collapsed: true, "reading")
        let page = app.webViews.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        // XCUITest's drag spends about 10 pt on the scroll view's slop: 14 pt scrolls about 4. At
        // 80 pt/s it stays a slow move even when a busy host bunches the synthesized touches, so
        // neither the row's quick-reveal speed nor the strip's flick release is reached.
        page.press(forDuration: 0.05, thenDragTo: page.withOffset(CGVector(dx: 0, dy: 14)), withVelocity: XCUIGestureVelocity(80), thenHoldForDuration: 0.3)
        pause(0.8)
        waitForBar(app, collapsed: true, "a jitter leaves the bar collapsed")
        XCTAssertEqual(visibleStripTabs(app), 0, "a jitter never brings the tabs out")
    }

    /// At the page's end the bar is out; a move up from there keeps the strip coming with it. A
    /// page too short to scroll never collapses: the strip stays through drags both ways.
    func testPageEndAndShortPageKeepTheStripInReach() throws {
        let app = try launch()
        let page = app.webViews.firstMatch
        // Flicks until the last paragraph shows and the page rests at its end.
        let last = page.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Paragraph 80.'")).firstMatch
        for _ in 0..<16 {
            if last.exists, last.frame.maxY > 0, last.frame.maxY <= app.frame.maxY { break }
            page.swipeUp(velocity: .fast)
            pause(0.6)
        }
        page.swipeUp(velocity: .fast)
        pause(2)
        waitForBar(app, collapsed: false, "the page's end brings the bar back")
        drag(app, from: 0.4, to: 0.65)
        waitForBar(app, collapsed: false, "a move up from the end keeps the bar")
        XCTAssertTrue(waitUntil(timeout: 2) { visibleStripTabs(app) > 0 }, "and brings the strip with it")
        // The short page (B): nothing collapses.
        app.typeKey("2", modifierFlags: .command)
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 5))
        drag(app, from: 0.7, to: 0.3)
        pause(0.8)
        waitForBar(app, collapsed: false, "a short page keeps its bar")
        XCTAssertGreaterThan(visibleStripTabs(app), 0, "and its strip")
        drag(app, from: 0.3, to: 0.7)
        pause(0.8)
        XCTAssertGreaterThan(visibleStripTabs(app), 0, "a pull on a short page keeps the strip")
    }

    /// Find on Page (the side pane's Find, its keyboard up) mid-page: a move up on the page brings
    /// the strip back with the bar, and the Find field keeps the keyboard.
    func testAMoveUpWithFindAndTheKeyboardBringsTheStripBack() throws {
        let app = try launch()
        drag(app, from: 0.7, to: 0.35)
        drag(app, from: 0.7, to: 0.35)
        waitForBar(app, collapsed: true, "reading")
        app.typeKey("f", modifierFlags: .command)
        let field = app.descendants(matching: .any)["sidePane.findField"]
        guard field.waitFor(timeout: 4) else {
            throw XCTSkip("Find on Page opens no side pane here")
        }
        field.tap()
        field.typeText("Paragraph")
        // Find brings the bar back; the strip follows the reader's move up.
        let page = app.webViews.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.35))
        page.press(forDuration: 0.05, thenDragTo: page.withOffset(CGVector(dx: 0, dy: 140)), withVelocity: .slow, thenHoldForDuration: 0.3)
        waitForBar(app, collapsed: false, "the bar is out with Find")
        XCTAssertTrue(waitUntil(timeout: 2) { visibleStripTabs(app) > 0 }, "a move up brings the strip back with Find open")
        XCTAssertTrue(field.exists, "Find stays open")
    }

    /// A tap on the collapsed band brings the bar and the strip back, mid-page too.
    func testBandTapBringsTheStripBack() throws {
        let app = try launch()
        drag(app, from: 0.7, to: 0.35)
        let band = app.buttons["topBand"]
        waitForBar(app, collapsed: true, "reading")
        XCTAssertTrue(band.waitFor(timeout: 3))
        band.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).tap()
        waitForBar(app, collapsed: false, "the band's tap brings the bar back")
        XCTAssertGreaterThan(visibleStripTabs(app), 0, "and the strip with it, mid-page")
    }

    /// Stills and a recording's frames (`simctl io recordVideo` alongside): at rest, a slow
    /// scroll, a flick, a move up mid-page, a flick back to the top. `PLAIN_CAPTURE=1` only.
    func testCaptureStripCollapse() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        // Capture: the pauses pace the shots and the recording.
        let app = try launch()
        attachEveryScreen("1-rest")
        // Slow: 1:1 with the finger, held at the end.
        drag(app, from: 0.75, to: 0.55, hold: 1.0)
        pause(2)
        attachEveryScreen("2-slow")
        drag(app, from: 0.7, to: 0.4)
        pause(2)
        attachEveryScreen("3-read")
        // A flick down the page.
        app.webViews.firstMatch.swipeUp(velocity: .fast)
        pause(2.5)
        attachEveryScreen("4-flick")
        // A move up mid-page.
        drag(app, from: 0.4, to: 0.6)
        pause(2)
        attachEveryScreen("5-up")
        drag(app, from: 0.7, to: 0.4)
        pause(2)
        attachEveryScreen("6-read-again")
        backToTop(app)
        pause(2.5)
        attachEveryScreen("7-top")
        if let line = topOfReadablePage(app) { print("strip-collapse: first paragraph at \(line)") }
    }

    /// The paragraphs on screen as (label, top), for following lines through a regrow.
    private func paragraphTops(_ app: XCUIApplication) -> [String: CGFloat] {
        var tops: [String: CGFloat] = [:]
        for element in app.webViews.firstMatch.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Paragraph'"))
            .allElementsBoundByIndex.prefix(40) {
            let frame = element.frame
            guard frame.minY > 0 else { continue }
            tops[String(element.label.prefix(14))] = frame.minY
        }
        return tops
    }

    /// The bar's bottom as drawn: the pill's, plus the band's gap under it.
    private func barBottom(_ app: XCUIApplication) -> CGFloat {
        app.buttons["addressPill"].firstMatch.frame.maxY
    }

    /// The bar comes back mid-page, the strip with it: the lines that showed under the slim band
    /// still show under the grown band and strip. None of them goes under it, and none jumps up.
    func testRegrowMidPageKeepsTheFirstVisibleLine() throws {
        let app = try launch()
        drag(app, from: 0.7, to: 0.35)
        drag(app, from: 0.7, to: 0.35)
        waitForBar(app, collapsed: true, "reading")
        // The collapsed host's capsule ends just above the slim band's bottom.
        let collapsedBottom = barBottom(app)
        let before = paragraphTops(app)
        // The first line under the slim band: where the reader is.
        guard let first = before.filter({ $0.value >= collapsedBottom - 1 }).min(by: { $0.value < $1.value }) else {
            return XCTFail("no paragraph under the band")
        }
        // A short move up: the bar comes back in its spring once the finger lifts. The shortest
        // move that brings it back leaves the most of the band's growth to its spring.
        let pill = app.buttons["addressPill"].firstMatch
        let page = app.webViews.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        for move in [30.0, 45, 60, 90] {
            page.press(forDuration: 0.05, thenDragTo: page.withOffset(CGVector(dx: 0, dy: move)), withVelocity: .slow, thenHoldForDuration: 0)
            if waitUntil(timeout: 1.2, { pill.frame.height > 42 }) { break }
        }
        waitForBar(app, collapsed: false, "a move up brings the bar back")
        // The bar's spring ends; the strip came back with it (owner, 2026-12-18), and the lines
        // are read at rest.
        pause(1)
        XCTAssertGreaterThan(visibleStripTabs(app), 0, "mid-page the strip comes back with the bar")
        let after = paragraphTops(app)
        let bottom = max(barBottom(app), app.otherElements["tabStrip"].frame.maxY)
        print("regrow: \(first.key) \(first.value) -> \(after[first.key] ?? -1), band \(collapsedBottom) -> bar \(bottom)")
        let top = try XCTUnwrap(after[first.key], "the first line is still on screen")
        XCTAssertGreaterThanOrEqual(top, first.value - 1, "the first line never moves up as the bar comes back")
        XCTAssertGreaterThanOrEqual(top, bottom, "the first line is not under the bar")
    }

    /// Frames of the bar coming back mid-page: a slow drag up, a short flick up, a move up with a
    /// tab switch during the bar's spring, then flicks to the page's top. `PLAIN_CAPTURE=1` only.
    func testCaptureRegrowMidPage() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        // Capture: the pauses pace the shots and the recording.
        let app = try launch(paths: ["/long", "/b", "/long"])
        func readDeeper() {
            drag(app, from: 0.7, to: 0.35)
            drag(app, from: 0.7, to: 0.35)
            pause(1.5)
        }
        func log(_ step: String) {
            let tops = paragraphTops(app).sorted { $0.value < $1.value }.prefix(2)
            print("regrow-cap \(step) t=\(Date().timeIntervalSince1970) bar=\(barBottom(app)) \(tops.map { "\($0.key)@\($0.value)" })")
        }
        readDeeper()
        log("1-read")
        attachEveryScreen("g1-read")
        print("regrow-cap mark slow t=\(Date().timeIntervalSince1970)")
        drag(app, from: 0.45, to: 0.6, velocity: 60, hold: 1)
        pause(1.5)
        log("2-slow")
        attachEveryScreen("g2-slow")
        readDeeper()
        print("regrow-cap mark short t=\(Date().timeIntervalSince1970)")
        drag(app, from: 0.45, to: 0.5, hold: 0)
        pause(1.5)
        log("3-short")
        attachEveryScreen("g3-short")
        readDeeper()
        print("regrow-cap mark flick t=\(Date().timeIntervalSince1970)")
        drag(app, from: 0.4, to: 0.55, velocity: .fast, hold: 0)
        pause(2)
        log("4-flick")
        attachEveryScreen("g4-flick")
        readDeeper()
        print("regrow-cap mark switch t=\(Date().timeIntervalSince1970)")
        drag(app, from: 0.45, to: 0.5, hold: 0)
        app.typeKey("3", modifierFlags: .command)
        pause(2)
        log("5-switch")
        attachEveryScreen("g5-switch")
        print("regrow-cap mark top t=\(Date().timeIntervalSince1970)")
        backToTop(app)
        pause(2)
        log("6-top")
        attachEveryScreen("g6-top")
    }

    /// The address handed from the pill to the slim band's host, slowly (about 40 pt/s, so the
    /// 56 pt collapse spans some 40 frames at 30 fps): for a recording's frames. `PLAIN_CAPTURE=1` only.
    func testCaptureAddressHandoff() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        // Capture: the pauses pace the shots and the recording.
        let app = try launch()
        pause(1)
        let start = app.webViews.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -100)), withVelocity: 40, thenHoldForDuration: 1)
        pause(1.5)
        attachEveryScreen("h1-collapsed")
        drag(app, from: 0.4, to: 0.6, velocity: 40, hold: 1)
        pause(1.5)
        attachEveryScreen("h2-back")
    }

    /// A strip part way under the band (the page's top part way in view, the bar out) and another
    /// tab shown (⌘1): the strip comes the rest of the way out in a spring, never in one frame.
    /// For a recording's frames; `PLAIN_CAPTURE=1` only.
    func testCaptureStripReleaseOnTabSwitch() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        // Capture: the pauses pace the shots and the recording.
        let app = try launch()
        drag(app, from: 0.7, to: 0.35)
        pause(1.5)
        drag(app, from: 0.4, to: 0.6)
        pause(1.5)
        // The page's top part way in view: the strip, latched under, comes out with it 1:1.
        let heading = app.webViews.staticTexts["Long Read"]
        let page = app.webViews.firstMatch
        var short = CGFloat.greatestFiniteMagnitude
        for _ in 0..<10 {
            short = heading.exists ? headingAtTop - heading.frame.minY : .greatestFiniteMagnitude
            if (10...26).contains(short) { break }
            if short > 250 {
                page.swipeDown(velocity: .fast)
            } else {
                // The drag's slop takes about 10 pt; a page already too near its top goes down a little.
                let move = short > 26 ? short - 18 + 10 : -(28 - short)
                let start = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
                start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: move)),
                            withVelocity: .slow, thenHoldForDuration: 0.3)
            }
            pause(1)
        }
        print("gc: page \(short) pt from its top before the switch")
        attachEveryScreen("r1-part")
        pause(1)
        app.typeKey("1", modifierFlags: .command)
        pause(2)
        attachEveryScreen("r2-switched")
    }

    /// A page's own smooth scroll back to its top (a "back to top" button): it eases into the
    /// page's rest under the bar, with no step at the end. For a recording's frames;
    /// `PLAIN_CAPTURE=1` only.
    func testCaptureSmoothScrollToTop() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        // Capture: the pauses pace the shots and the recording.
        let app = try launch(paths: ["/a", "/b", "/smooth-top"])
        drag(app, from: 0.7, to: 0.4)
        pause(1)
        drag(app, from: 0.4, to: 0.6)
        pause(1.5)
        attachEveryScreen("s1-mid")
        app.webViews.buttons["Back to top"].tap()
        pause(2.5)
        attachEveryScreen("s2-top")
        if let line = topOfReadablePage(app) { print("smooth-top: first paragraph at \(line)") }
        print("smooth-top: heading at \(app.webViews.staticTexts["Long Read"].frame.minY), rest \(headingAtTop)")
    }

    /// Another tab shown with the strip latched under an expanded bar (its release spring), then
    /// at once a drag that collapses the bar: the strip goes from where it is drawn, no jump. For
    /// a recording's frames; `PLAIN_CAPTURE=1` only.
    func testCaptureReleaseThenDrag() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        // Capture: the pauses pace the shots and the recording.
        let app = try launch(paths: ["/long-count", "/b", "/long"])
        drag(app, from: 0.7, to: 0.35)
        pause(1.5)
        drag(app, from: 0.4, to: 0.6)
        pause(1.5)
        attachEveryScreen("d1-latched")
        app.typeKey("1", modifierFlags: .command)
        drag(app, from: 0.7, to: 0.45, velocity: 300, hold: 0.5)
        pause(1.5)
        attachEveryScreen("d2-dragged")
    }

    /// The collapse's cost (`PLAIN_PERF=1` only, for an A/B on one host): a slow drag that
    /// collapses the field and the strip, a move up mid-page that brings the bar back, and flicks
    /// back to the top, with the hitch ratio, the scroll's frame stats and the `toolbar.scrollStep`
    /// and `toolbar.snap` signposts.
    func testCollapsePerf() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_PERF"] == "1", "perf runs on request only")
        let app = try launch()
        let page = app.webViews.firstMatch
        let signposts = [Signposts.scrollStep, Signposts.toolbarSnap].map {
            XCTOSSignpostMetric(subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name($0))
        }
        let metrics: [any XCTMetric] = [XCTHitchMetric(application: app), XCTOSSignpostMetric.scrollingAndDecelerationMetric] + signposts
        let options = XCTMeasureOptions()
        options.iterationCount = 5
        measure(metrics: metrics, options: options) {
            drag(app, from: 0.75, to: 0.4)
            drag(app, from: 0.7, to: 0.35)
            drag(app, from: 0.4, to: 0.6)
            for _ in 0..<4 { page.swipeDown(velocity: .fast) }
            // Each measured round starts from rest at the top.
            pause(1)
        }
    }

}
