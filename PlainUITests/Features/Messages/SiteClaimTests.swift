#if DEBUG
import XCTest

/// Site claims (docs/research/site-claim-design.md) on scripted data: the claim screen's states
/// (`-PlainTestComments claim-…`), the owner's tools on the thread, the hidden list, and the
/// Passport's Sites (`-PlainPassport sites`). Captures on every matrix row (`attachEveryScreen`).
@MainActor
final class SiteClaimTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        continueAfterFailure = false
        server = try TestServer()
        try server.start()
    }

    override func tearDown() async throws { server?.stop() }

    private func launch(_ state: String) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainTestComments", state, "-PlainTestCommentsHost", "nytimes.com", "-PlainTestCommentsOpen"]
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 20))
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(any(app, "siteCommentsSheet").waitFor(timeout: 40), "\(state): the sheet opens")
        return app
    }

    private func any(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    /// Closes the scripted app before the next state.
    private func capture(_ states: [String], _ shown: String, _ name: String) {
        for state in states {
            let app = launch(state)
            XCTAssertTrue(any(app, shown).waitFor(timeout: 15), "\(state): \(shown)")
            if name == "list" { XCTAssertTrue(app.staticTexts[String(format: L("Hidden by %@"), "nytimes.com")].waitFor(timeout: 15), state) }
            _ = any(app, shown).waitForStableFrame(timeout: 5)
            attachEveryScreen("\(name)-\(state)")
            app.terminate()
        }
    }

    /// This Is My Site makes the claim and shows its record; Copy answers; the claim is put away
    /// after one question.
    func testClaimingASite() {
        let app = launch("loaded")
        let menu = app.buttons["siteComments.menu"].firstMatch
        XCTAssertTrue(menu.waitFor(timeout: 10))
        menu.tap()
        app.buttons[L("This Is My Site")].firstMatch.tap()
        XCTAssertTrue(app.staticTexts[String(format: L("Add this record where you manage %@'s domain."), "nytimes.com")].waitFor(timeout: 15))
        XCTAssertTrue(app.staticTexts[L("Waiting for the record.")].exists)
        XCTAssertTrue(app.staticTexts["_plain"].exists)
        let copy = app.buttons["siteClaim.copy.value"].firstMatch
        XCTAssertEqual(copy.label, "\(L("Copy")), \(L("Value"))")
        copy.tap()
        attachEveryScreen("claim-copied")
        let send = app.buttons["siteClaim.send"].firstMatch
        XCTAssertTrue(send.isHittable, "Send to Someone shows without scrolling")
        let remove = app.buttons["siteClaim.stop"].firstMatch
        if !remove.isHittable { any(app, "siteClaim").swipeUp() }
        remove.tap()
        let confirm = app.buttons.matching(NSPredicate(format: "label == %@", L("Remove Site")))
        XCTAssertTrue(waitUntil(timeout: 5) { confirm.count > 1 }, "one question first")
        _ = confirm.element(boundBy: confirm.count - 1).waitForStableFrame(timeout: 5)
        attachEveryScreen("claim-remove")
        confirm.element(boundBy: confirm.count - 1).tap()
        XCTAssertTrue(any(app, "siteClaim").waitForNonExistence(timeout: 10), "put away, the screen closes")
        menu.tap()
        XCTAssertTrue(app.buttons[L("This Is My Site")].firstMatch.waitFor(timeout: 5))
    }

    /// The record is found while the screen is open.
    func testTheRecordIsFound() {
        let app = launch("claim-found")
        XCTAssertTrue(app.staticTexts[String(format: L("%@ is yours to manage."), "nytimes.com")].waitFor(timeout: 20), "Plain looked, with the screen open")
        // Under the record, so below the screen's end at the largest text sizes.
        let stop = app.buttons[L("Stop Managing")].firstMatch
        if !stop.waitFor(timeout: 5) { scrollUntilHittable(app, stop) }
        XCTAssertTrue(stop.exists)
        XCTAssertFalse(app.buttons["siteClaim.send"].exists, "nothing left to send")
    }

    /// Hide takes a comment out and counts it; the hidden list shows it, and Unhide brings it back.
    func testHidingAndUnhiding() {
        let app = launch("owner")
        let hidden = app.buttons["siteComments.hidden"].firstMatch
        XCTAssertTrue(hidden.waitFor(timeout: 10))
        XCTAssertEqual(hidden.label, String(format: L("%lld comments hidden by %@"), 3, "nytimes.com"))
        _ = hidden.waitForStableFrame(timeout: 5)
        attachEveryScreen("owner-thread")
        app.buttons.matching(identifier: "siteComment.more").element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["Hide"].firstMatch.waitFor(timeout: 5))
        XCTAssertTrue(app.buttons["Unpin"].firstMatch.exists)
        attachEveryScreen("owner-comment-menu")
        app.buttons["Hide"].firstMatch.tap()
        XCTAssertTrue(waitUntil(timeout: 5) { hidden.label == String(format: L("%lld comments hidden by %@"), 4, "nytimes.com") }, hidden.label)
        hidden.tap()
        XCTAssertTrue(app.staticTexts[String(format: L("Hidden by %@"), "nytimes.com")].waitFor(timeout: 10))
        let list = app.scrollViews.matching(identifier: "siteComments.list")
        // The thread under it may still be in the tree: the list is the last one.
        let first = list.element(boundBy: list.count - 1).buttons.matching(identifier: "siteComment.more").element(boundBy: 0)
        XCTAssertTrue(first.waitFor(timeout: 10), "the list, over the thread")
        first.tap()
        XCTAssertTrue(app.buttons["Unhide"].firstMatch.waitFor(timeout: 5))
        attachEveryScreen("owner-hidden-menu")
        app.buttons["Unhide"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Unhide"].firstMatch.waitForNonExistence(timeout: 5))
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(waitUntil(timeout: 10) { hidden.exists && hidden.label == String(format: L("%lld comments hidden by %@"), 3, "nytimes.com") }, "back in the thread")
    }

    /// Turn Off asks once; the owner can turn comments on again from the same place.
    func testTurningCommentsOffAndOn() {
        let app = launch("owner")
        let menu = app.buttons["siteComments.menu"].firstMatch
        XCTAssertTrue(menu.waitFor(timeout: 10))
        menu.tap()
        XCTAssertTrue(app.buttons[L("Your Site")].firstMatch.waitFor(timeout: 5))
        attachEveryScreen("owner-menu")
        app.buttons[L("Turn Off Comments")].firstMatch.tap()
        XCTAssertTrue(app.staticTexts[String(format: L("Turn Off Comments for %@"), "nytimes.com")].waitFor(timeout: 5))
        attachEveryScreen("owner-off-question")
        let off = app.buttons.matching(NSPredicate(format: "label == %@", L("Turn Off Comments")))
        off.element(boundBy: off.count - 1).tap()
        let on = app.buttons[L("Turn On Comments")].firstMatch
        XCTAssertTrue(on.waitFor(timeout: 10))
        on.tap()
        XCTAssertTrue(any(app, "siteComments.list").waitFor(timeout: 10))
    }

    /// The Passport's Sites: each site and where it stands; a row opens its claim, with Back.
    func testThePassportsSites() {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", "sites"]
        app.launch()
        let entry = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Sites")).firstMatch
        // On a short screen the row is not in the list until it is scrolled to.
        if !entry.waitFor(timeout: 5) || !entry.isHittable { scrollUntilHittable(app, entry) }
        XCTAssertTrue(entry.exists)
        attachEveryScreen("passport-sites")
        entry.tap()
        let rows = app.descendants(matching: .any).matching(identifier: "sites.row")
        XCTAssertTrue(waitUntil(timeout: 10) { rows.count == 4 })
        attachEveryScreen("sites-list")
        rows.element(boundBy: 0).tap()
        XCTAssertTrue(app.staticTexts[L("Waiting for the record.")].waitFor(timeout: 10))
        attachEveryScreen("sites-claim")
        app.buttons["BackButton"].firstMatch.tap()
        XCTAssertTrue(waitUntil(timeout: 10) { rows.count == 4 && rows.element(boundBy: 0).isHittable })
        // One that ended is not begun again by looking at it.
        rows.element(boundBy: 3).tap()
        XCTAssertTrue(any(app, "siteClaim.startAgain").waitFor(timeout: 10))
        _ = any(app, "siteClaim.startAgain").waitForStableFrame(timeout: 5)
        attachEveryScreen("sites-ended")
    }

    /// Every state of the claim screen and the managed thread, for the design review.
    func testCaptureClaimStates() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        executionTimeAllowance = 900
        capture(["claim-new", "claim-still", "claim-wrong", "claim-taken", "claim-missing", "claim-active", "claim-ended", "claim-refused"],
                "siteClaim", "claim")
        capture(["claimed", "owner-off"], "siteCommentsSheet", "thread")
        capture(["hidden", "owner-hidden"], "siteComments.list", "list")
    }
}
#endif
