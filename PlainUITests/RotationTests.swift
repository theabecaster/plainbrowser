import XCTest

/// A turn of the phone keeps the reader's place: on its side and back upright, the page is at the
/// same scroll position to the point, and WebKit only ever lays it out at the widths the screen
/// has (no width from one orientation's insets on the other's frame mid-turn, which reflowed the
/// page and lost its place). The page (`TestServer`'s `/turn`) reports both.
///
/// An iPhone turns through XCUIDevice. The Duo turns only with Device Hub: with
/// `TEST_RUNNER_PLAIN_TURN_EXTERNAL=1` the test prints `TURNMARK` and waits while the job turns
/// the simulator (`scripts/duo-fold.sh <name> "Rotate Right"`, four times, ending upright).
@MainActor
final class RotationTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ arguments: [String] = []) throws -> XCUIApplication {
        continueAfterFailure = false
        server = try startTestServer()
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore"] + arguments
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        return app
    }

    /// The page's report: its scroll position and width once it rests.
    private func rest(_ app: XCUIApplication) -> (scroll: Double, width: Int)? {
        let text = app.webViews.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Turn scroll'")).firstMatch
        guard text.waitFor(timeout: 5) else { return nil }
        let parts = text.label.split(separator: " ")
        guard parts.count == 5, let scroll = Double(parts[2]), let width = Int(parts[4]) else { return nil }
        return (scroll, width)
    }

    /// The widths the page stayed at for 100 ms or more (`widths`), or every width a resize
    /// brought however briefly (`every`), in order.
    private func widths(_ app: XCUIApplication, _ kind: String = "Widths") -> [Int] {
        let text = app.webViews.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", kind)).firstMatch
        guard text.waitFor(timeout: 5) else { return [] }
        return text.label.split(separator: " ").dropFirst().compactMap { Int($0) }
    }

    func testATurnKeepsTheReadersPlace() throws {
        let external = ProcessInfo.processInfo.environment["PLAIN_TURN_EXTERNAL"] == "1"
        try XCTSkipIf(XCUIScreen.screens.count > 1 && !external, "the Duo turns with Device Hub (TEST_RUNNER_PLAIN_TURN_EXTERNAL=1)")
        let app = try launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        field.typeText(server.address("/turn") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Turn"].waitFor(timeout: 10))
        let page = app.webViews.firstMatch
        for _ in 0..<3 { page.swipeUp(velocity: .slow) }
        // The scroll's momentum ends; the page's report (read next) only updates at rest.
        pause(2)
        let before = try XCTUnwrap(rest(app), "the page never reported where it is")
        XCTAssertGreaterThan(before.scroll, 300, "read well into the page first")
        attach("turn-1-before")
        // Only widths after this point count as the turn's.
        let earlier = widths(app, "Every").count

        if external {
            print("TURNMARK now")
            // The job turns the simulator four times, a quarter each, ending upright.
            pause(40)
        } else {
            XCUIDevice.shared.orientation = .landscapeLeft
            // The turn's animation and the page's relayout; the page reports its rest only after.
            pause(2.5)
            attach("turn-2-side")
            XCUIDevice.shared.orientation = .portrait
            // The turn back, the same.
            pause(2.5)
        }
        attach("turn-3-back")
        let after = try XCTUnwrap(rest(app))
        let seen = widths(app)
        print("TURNRESULT before \(before) after \(after) widths \(seen) every \(widths(app, "Every"))")
        // The turn really happened: the page was laid out for the other side.
        XCTAssertTrue(widths(app, "Every").dropFirst(earlier).contains { $0 != before.width }, "the page never turned")
        XCTAssertEqual(after.width, before.width, "back upright at the width it had")
        XCTAssertEqual(after.scroll, before.scroll, "the reader's place is kept to the point")
        // Upright and on its side: it rests at two widths, never at a third from one orientation's
        // insets on the other's frame (that one lasted the whole turn). WebKit hears of a web
        // view's new frame and of its new insets in two messages, so a width between them can
        // pass for a moment; public API has no way to hand it both at once.
        // On the Duo the job turns it all the way round, through both sides, whose safe areas
        // differ (the vertical bar's side): two landscape widths there, so only the end is checked.
        if !external {
            XCTAssertLessThanOrEqual(Set(seen).count, 2, "the page rested at widths no screen has: \(seen)")
        }
    }

    /// On its side, either way round, the page is laid out between the safe area's sides with the
    /// page's own background beside it (docs/decisions.md, "A phone on its side"): the content box
    /// keeps the same margin left and right, and the page's width plus those insets is the window.
    func testOnItsSideThePageSitsBetweenTheSafeAreasSides() throws {
        try XCTSkipIf(XCUIScreen.screens.count > 1, "the Duo turns with Device Hub")
        // The pane probe says the window's safe area sides, as UIKit has them.
        let app = try launch(["-PlainPaneProbe"])
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        field.typeText(server.address("/turn") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Turn"].waitFor(timeout: 10))
        defer { XCUIDevice.shared.orientation = .portrait }
        for (orientation, name) in [(UIDeviceOrientation.landscapeLeft, "left"), (.landscapeRight, "right")] {
            XCUIDevice.shared.orientation = orientation
            // The turn's animation and the page's relayout; the page reports its rest only after.
            pause(2.5)
            attach("side-\(name)")
            let band = app.webViews.images["Turn band"]
            XCTAssertTrue(band.waitFor(timeout: 5))
            let window = app.windows.firstMatch.frame
            let page = try XCTUnwrap(rest(app))
            // The body's own margin is 20 pt; the rest of each side is the page's inset.
            let leading = band.frame.minX - window.minX - 20
            let trailing = window.maxX - band.frame.maxX - 20
            print("SIDERESULT \(name) window \(window) band \(band.frame) width \(page.width) insets \(leading)/\(trailing)")
            XCTAssertGreaterThan(window.width, window.height, "\(name): the app turned")
            let probe = app.descendants(matching: .any)["duo.paneProbe"].value as? String ?? ""
            let safe = probe.split(separator: ";").first { $0.hasPrefix("safe:") } ?? ""
            let sides = safe.dropFirst(5).split(separator: ",").compactMap { Double($0.split(separator: "=").last ?? "") }
            XCTAssertEqual(sides.count, 2, "the probe says the safe area: \(probe)")
            // Each side keeps exactly the safe area's side clear, the page's own background there.
            if sides.count == 2 {
                XCTAssertEqual(Double(leading), sides[0], accuracy: 1, "\(name): the leading inset is the safe area's")
                XCTAssertEqual(Double(trailing), sides[1], accuracy: 1, "\(name): the trailing inset is the safe area's")
            }
            XCTAssertEqual(leading, trailing, accuracy: 1, "\(name): the page sits in the middle")
            XCTAssertEqual(CGFloat(page.width) + leading + trailing, window.width, accuracy: 1,
                           "\(name): the page and its insets fill the window")
        }
    }

    private func attach(_ name: String) {
        for screen in XCUIScreen.screens {
            let shot = screen.screenshot()
            let size = shot.image.size
            let attachment = XCTAttachment(screenshot: shot)
            attachment.name = "\(name)-\(Int(size.width))x\(Int(size.height))"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
