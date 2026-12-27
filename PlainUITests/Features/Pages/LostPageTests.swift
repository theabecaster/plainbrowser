import XCTest

/// The lost page on an error page (docs/decisions.md, "The lost page"): a page that could not be
/// reached has a paper plane to fly while waiting. Only Play Instead starts, Reload always works,
/// and the sentence is back when the round is over. Shots for the device matrix: `lost-page-1-start`,
/// `-2-take-off`, `-3-flying`, `-4-over`.
@MainActor
final class LostPageTests: XCTestCase {
    /// `gaps`: how many the plane flies through by itself (`-PlainLostPagePilot`), then nobody taps.
    private func launch(gaps: Int, _ extra: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainNetworkPath", "offline", "-PlainLostPagePilot", String(gaps)] + extra
        app.launch()
        let field = app.textFields["searchField"]
        // A private tab opens on its start screen, the field at rest.
        if extra.contains("-PlainPrivate") {
            let pill = app.buttons["addressPill"]
            XCTAssertTrue(pill.waitFor(timeout: 15))
            pill.waitForStableFrame()
            pill.tap()
        }
        XCTAssertTrue(field.waitFor(timeout: 5))
        // A reserved name: it is never found, and offline is why.
        field.typeText("http://lost-page.invalid/\n")
        XCTAssertTrue(app.staticTexts[L("You're offline.")].waitFor(timeout: 20))
        XCTAssertTrue(reload(app).isHittable)
        XCTAssertTrue(play(app).waitFor(timeout: 5))
        // An unoptimised build draws the world for a second.
        XCTAssertTrue(app.otherElements["lostPage.world"].waitFor(timeout: 10))
        return app
    }

    private func reload(_ app: XCUIApplication) -> XCUIElement { app.buttons["pageState.button"] }
    private func play(_ app: XCUIApplication) -> XCUIElement { app.buttons["pageState.play"] }
    private func plane(_ app: XCUIApplication) -> XCUIElement { app.buttons["lostPage.plane"] }

    /// Gaps passed so far in the run under way; none once it is over and the plane is no button.
    private func passed(_ app: XCUIApplication) -> Int {
        let plane = try? plane(app).snapshot()
        return (plane?.value as? String).flatMap(Int.init) ?? -1
    }

    private func wait(_ what: String, _ timeout: TimeInterval, until condition: @escaping () -> Bool) {
        let met = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [met], timeout: timeout), .completed, "no \(what)")
    }

    /// In the window, not the app: on the Duo's inner screen a point of the app's frame is off the
    /// screen (`tapOutsideOverlay`).
    private func point(_ app: XCUIApplication, _ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
    }

    func testCaptureLostPage() {
        let app = launch(gaps: 3)
        shot("lost-page-1-start")
        play(app).tap()
        shot("lost-page-2-take-off")
        wait("a passed gap", 30) { self.passed(app) >= 1 }
        shot("lost-page-3-flying")
        wait("Reload after the round", 30) { self.reload(app).exists && self.reload(app).isHittable }
        wait("Play Again", 5) { self.play(app).label == L("Play Again") }
        shot("lost-page-4-over")
        // Another failed load is another lost page. Just after the loss a tap is still the lost
        // round's (`FixedChoices.lostPageRestDelay`): it is made again.
        wait("a new error page", 15) {
            if self.play(app).exists, self.play(app).label == L("Play Instead") { return true }
            if self.reload(app).exists, self.reload(app).isHittable { self.reload(app).tap() }
            return false
        }
        XCTAssertTrue(app.staticTexts[L("You're offline.")].exists)
    }

    /// One whole run for a film (`matrix.sh --record`): a few gaps, a loss, the words back, and a
    /// second run that begins anew.
    func testFilmLostPage() {
        let app = launch(gaps: 4)
        play(app).tap()
        wait("the third gap", 40) { self.passed(app) >= 3 }
        wait("Reload after the round", 30) { self.reload(app).exists && self.reload(app).isHittable }
        // Just after the loss a tap is still the lost round's (`FixedChoices.lostPageRestDelay`).
        wait("a second run", 10) {
            if self.play(app).exists, self.play(app).isHittable { self.play(app).tap() }
            return self.reload(app).waitForNonExistence(timeout: 1)
        }
        wait("a passed gap of the second run", 30) { self.passed(app) >= 1 }
    }

    /// Private's black paper, plane and all.
    func testCapturePrivateLostPage() {
        let app = launch(gaps: 3, ["-PlainPrivate"])
        shot("lost-page-private-1-start")
        play(app).tap()
        wait("a passed gap", 30) { self.passed(app) >= 1 }
        shot("lost-page-private-2-flying")
        wait("Reload after the round", 30) { self.reload(app).exists && self.reload(app).isHittable }
        wait("Play Again", 5) { self.play(app).label == L("Play Again") }
        shot("lost-page-private-3-over")
    }

    /// A tap, a swipe and a long press beside the buttons leave the page as it is; Play Instead flies,
    /// and nobody tapping any more brings the buttons back.
    func testOnlyPlayInsteadStartsAndReloadComesBack() {
        let app = launch(gaps: 0)
        let from = point(app, 0.5, 0.3)
        from.tap()
        from.press(forDuration: 0.05, thenDragTo: point(app, 0.5, 0.55))
        from.press(forDuration: 1)
        XCTAssertTrue(reload(app).isHittable, "a touch on the page started a run")
        play(app).tap()
        XCTAssertTrue(reload(app).waitForNonExistence(timeout: 2), "Play Instead did not start a run")
        wait("Reload after the round", 15) { self.reload(app).exists && self.reload(app).isHittable }
        XCTAssertEqual(play(app).label, L("Play Again"))
    }

    /// Every screen, named `<name>-<width>x<height>` when there is more than one (the Duo). On a
    /// real Duo only the screen in use can be captured (the other is off), so a device run takes
    /// the main screen alone; simulators keep both.
    private func shot(_ name: String) {
        #if targetEnvironment(simulator)
        let screens = XCUIScreen.screens
        #else
        let screens = [XCUIScreen.main]
        #endif
        for screen in screens {
            let image = screen.screenshot()
            let size = image.image.size
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = screens.count > 1 ? "\(name)-\(Int(size.width))x\(Int(size.height))" : name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
