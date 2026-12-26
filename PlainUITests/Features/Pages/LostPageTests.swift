import XCTest

/// The lost page on an error page (docs/decisions.md, "The lost page"): a page that could not be
/// reached has a paper plane to fly while waiting. Only a clean tap starts, Try Again always works,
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
        XCTAssertTrue(tryAgain(app).isHittable)
        XCTAssertTrue(plane(app).waitFor(timeout: 5))
        return app
    }

    private func tryAgain(_ app: XCUIApplication) -> XCUIElement { app.buttons["pageState.button"] }
    private func plane(_ app: XCUIApplication) -> XCUIElement { app.buttons["lostPage.plane"] }

    private func wait(_ what: String, _ timeout: TimeInterval, until condition: @escaping () -> Bool) {
        let met = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [met], timeout: timeout), .completed, "no \(what)")
    }

    private func tapPage(_ app: XCUIApplication) {
        point(app, 0.8, 0.3).tap()
    }

    /// In the window, not the app: on the Duo's inner screen a point of the app's frame is off the
    /// screen (`tapOutsideOverlay`).
    private func point(_ app: XCUIApplication, _ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
    }

    func testCaptureLostPage() {
        let app = launch(gaps: 2)
        shot("lost-page-1-start")
        tapPage(app)
        shot("lost-page-2-take-off")
        wait("a passed gap", 30) { self.plane(app).value as? String == "1" }
        shot("lost-page-3-flying")
        wait("Try Again after the round", 30) { self.tryAgain(app).exists && self.tryAgain(app).isHittable }
        shot("lost-page-4-over")
        XCTAssertEqual(plane(app).value as? String, "2")
        tryAgain(app).tap()
        // Another failed load is another lost page, with no score yet.
        wait("a new error page", 10) { self.plane(app).exists && self.plane(app).value as? String != "2" }
        XCTAssertTrue(app.staticTexts[L("You're offline.")].exists)
    }

    /// One whole run for a film (`matrix.sh --record`): a few gaps, a loss, the words back, and a
    /// second run that begins anew.
    func testFilmLostPage() {
        let app = launch(gaps: 4)
        tapPage(app)
        wait("the fourth gap", 40) { self.plane(app).value as? String == "4" }
        wait("Try Again after the round", 30) { self.tryAgain(app).exists && self.tryAgain(app).isHittable }
        // Just after the loss a tap is still the lost round's (`FixedChoices.lostPageRestDelay`).
        wait("a second run", 10) {
            self.tapPage(app)
            return self.tryAgain(app).waitForNonExistence(timeout: 1)
        }
        wait("a passed gap of the second run", 30) { self.plane(app).value as? String == "1" }
    }

    /// Private's black paper, plane and all.
    func testCapturePrivateLostPage() {
        let app = launch(gaps: 1, ["-PlainPrivate"])
        shot("lost-page-private-1-start")
        tapPage(app)
        wait("a passed gap", 30) { self.plane(app).value as? String == "1" }
        shot("lost-page-private-2-flying")
        wait("Try Again after the round", 30) { self.tryAgain(app).exists && self.tryAgain(app).isHittable }
        shot("lost-page-private-3-over")
    }

    /// A swipe and a long press leave the page as it is; a tap flies, and nobody tapping any more
    /// brings Try Again back.
    func testOnlyATapStartsAndTryAgainComesBack() {
        let app = launch(gaps: 0)
        let from = point(app, 0.5, 0.3)
        from.press(forDuration: 0.05, thenDragTo: point(app, 0.5, 0.55))
        XCTAssertTrue(tryAgain(app).isHittable, "a swipe started a run")
        from.press(forDuration: 1)
        XCTAssertTrue(tryAgain(app).isHittable, "a long press started a run")
        tapPage(app)
        XCTAssertTrue(tryAgain(app).waitForNonExistence(timeout: 2), "a tap did not start a run")
        wait("Try Again after the round", 15) { self.tryAgain(app).exists && self.tryAgain(app).isHittable }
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
