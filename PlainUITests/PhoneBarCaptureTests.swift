import XCTest

/// Screenshots of today's phone bar beside the prototypes behind `-PlainBarVariant A|B|C`
/// (docs/research/phone-bar.md), for the owner to pick from: a page at rest (light, dark,
/// private), with somewhere forward, collapsed while reading, the page sheet that holds the moved
/// items, the tabs menu, the search field with the keyboard up, and the start screen. Not a test
/// of behavior: it skips unless `PLAIN_CAPTURE=1` reaches the runner. `PLAIN_CAPTURE_VARIANTS`
/// (e.g. "0 A") limits the variants; "0" is today's bar.
@MainActor
final class PhoneBarCaptureTests: XCTestCase {
    private static let first = "https://en.m.wikipedia.org/wiki/Paper"

    func testCapturePhoneBar() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let variants = (environment["PLAIN_CAPTURE_VARIANTS"] ?? "0 A B C").split(separator: " ").map(String.init)
        defer { XCUIDevice.shared.appearance = .light }
        for variant in variants {
            XCUIDevice.shared.appearance = .light
            regular(variant)
            privatePage(variant)
        }
    }

    private func launch(_ variant: String, _ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        if variant != "0" { app.launchArguments += ["-PlainBarVariant", variant] }
        app.launchArguments += arguments
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen(timeout: 10))
        return app
    }

    private func regular(_ variant: String) {
        let app = launch(variant, ["-PlainOpen", Self.first])
        let pill = app.buttons["addressPill"]
        XCTAssertTrue(pill.waitForExistence(timeout: 15))
        pause(6)
        // A second page in the same tab, so Back is live: the first article link of the page.
        let link = app.webViews.links.matching(NSPredicate(format: "label ==[c] 'papyrus'")).firstMatch
        if link.waitForExistence(timeout: 3), link.isHittable {
            link.tap()
        } else {
            app.webViews.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)).tap()
        }
        pause(5)
        shot(variant, "1-rest")

        // Collapsed while reading: a slow drag of 150 pt (past the 56 pt collapse, short of hiding).
        let web = app.webViews.firstMatch
        let start = web.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -150)), withVelocity: 120, thenHoldForDuration: 0.3)
        pause(1.5)
        shot(variant, "2-collapsed")
        // Back to the whole bar: a tap on the collapsed pill.
        pill.tap()
        pause(1.2)

        // The page sheet: where the moved items live.
        let more = app.buttons["more"].firstMatch
        if more.isHittable {
            more.tap()
            pause(1.5)
            shot(variant, "3-sheet")
            app.tapOutsideOverlay()
            pause(1)
        }

        // The tabs menu (the long press on Tabs, or on More where the bar has no Tabs).
        let tabs = app.buttons["tabs"].firstMatch
        let holder = tabs.exists && tabs.isHittable ? tabs : more
        holder.press(forDuration: 1)
        pause(1)
        shot(variant, "4-tabs-menu")
        app.tapOutsideOverlay()
        pause(1)

        // Somewhere forward: Back, then the bar as it shows Forward.
        let back = app.buttons["back"].firstMatch
        if back.isHittable {
            back.tap()
            pause(4)
            shot(variant, "5-forward")
        }

        // The search field, keyboard up.
        pill.tap()
        pause(1.5)
        shot(variant, "6-keyboard")
        closeSheet(app)
        pause(1)

        // Dark.
        XCUIDevice.shared.appearance = .dark
        pause(2)
        shot(variant, "7-dark")
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -150)), withVelocity: 120, thenHoldForDuration: 0.3)
        pause(1.5)
        shot(variant, "8-dark-collapsed")
        XCUIDevice.shared.appearance = .light
        pause(1)
        app.terminate()

        // The start screen (an empty tab, the field closed): the bar beside the pill.
        let fresh = launch(variant, [])
        closeSheet(fresh)
        pause(1.5)
        shot(variant, "9-start")
        fresh.terminate()
    }

    private func privatePage(_ variant: String) {
        let app = launch(variant, ["-PlainOpenPrivate", Self.first])
        XCTAssertTrue(app.buttons["addressPill"].waitForExistence(timeout: 15))
        pause(7)
        shot(variant, "10-private")
        app.terminate()
    }

    /// Closes the search sheet by its grabber (or Cancel under a top bar), if it is open.
    private func closeSheet(_ app: XCUIApplication) {
        let grabber = app.buttons["search.close"]
        let cancel = app.buttons["search.cancel"]
        let ready = NSPredicate { _, _ in grabber.isHittable || cancel.isHittable }
        guard XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: ready, object: nil)], timeout: 3) == .completed else { return }
        (grabber.isHittable ? grabber : cancel).tap()
    }

    private func pause(_ seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }

    private func shot(_ variant: String, _ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "pb-\(variant)-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
