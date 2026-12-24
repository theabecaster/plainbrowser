#if DEBUG
import XCTest

/// Captures of Notices for design review and the matrix (`-PlainNotices <scenario>`): the list
/// with every kind of entry, the toast, the appeal's field and its states, the banned Passport,
/// a report's outcome; and, with `PLAIN_STRIP=1`, frame strips of the toast arriving, an
/// appeal being sent, Notices opening from the Passport and closing, and the banned Passport as
/// its entry arrives, at a quarter speed
/// (`-PlainAnimationSpeed 0.25`). Skips itself unless `PLAIN_CAPTURE=1` reaches the runner.
/// Run it through
/// `scripts/matrix.sh --rows se,17,max,duo-outer -only-testing:PlainUITests/NoticesCaptureTests`.
@MainActor
final class NoticesCaptureTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
    }

    /// The list: a removal just told, a hold, a waiting appeal, an answer, a reversal and a
    /// report's outcome; then scrolled to its end; then a text opened whole.
    func testCapture1List() throws {
        let app = passport("home", notices: "notices")
        open(app)
        pause(1.5)
        attachEveryScreen("notices-list")
        // Swipe the list itself and check it moved: a swipe on the window left the Duo inner
        // screen's list where it was, and the capture passed with the top shown twice.
        let list = app.descendants(matching: .any)["notices"].firstMatch
        // The top entry, the waiting appeal on blog.example, by its own id: a bare
        // "notice.title" would find the next row once this one scrolls away.
        let first = noticeEntry("0193a000-0000-7000-8000-000000000003", in: app)
        let top = first.frame.minY
        list.swipeUp()
        pause(1)
        XCTAssertTrue(!first.exists || first.frame.minY < top - 40, "the list scrolled")
        attachEveryScreen("notices-list-end")
        app.terminate()

        let reports = passport("home", notices: "report")
        open(reports)
        pause(1.5)
        attachEveryScreen("notices-report")
    }

    /// The toast at the open, over the start screen.
    func testCapture2Toast() throws {
        let app = shell("removed")
        let toast = app.buttons["toastButton"]
        _ = toast.waitFor(timeout: 15)
        pause(0.6)
        attachEveryScreen("notices-toast")
    }

    /// The appeal: the field with words, sending, failed, limited, sent.
    func testCapture3Appeal() throws {
        let app = passport("home", notices: "slow")
        open(app)
        let entry = noticeEntry("0193a000-0000-7000-8000-000000000001", in: app)
        typeAppeal("It was my own shop's link, not spam. I sell these headphones.", entry: entry, app: app)
        pause(0.8)
        attachEveryScreen("notices-appeal-field")
        let arrow = entry.buttons["notice.send"]
        let failed = entry.descendants(matching: .any)["notice.failure"].firstMatch
        XCTAssertTrue(arrow.tapWhenSettled(label: L("Send Appeal"), failure: failed, keyboard: app.keyboards.firstMatch) { sending(in: entry).exists },
                      "the send was seen sending: the next shot shows it")
        pause(0.8)
        attachEveryScreen("notices-appeal-sending")
        XCTAssertTrue(entry.descendants(matching: .any)["notice.waiting"].waitFor(timeout: 15), "Appeal sent")
        pause(1)
        attachEveryScreen("notices-appeal-sent")
        app.terminate()

        for (scenario, name) in [("fails", "notices-appeal-failed"), ("limited", "notices-appeal-limited")] {
            let app = passport("home", notices: scenario)
            open(app)
            let entry = noticeEntry("0193a000-0000-7000-8000-000000000001", in: app)
            typeAppeal("It was my own shop's link, not spam.", entry: entry, app: app)
            let failure = entry.descendants(matching: .any)["notice.failure"]
            entry.buttons["notice.send"].tapWhenSettled(label: L("Send Appeal"), failure: failure, keyboard: app.keyboards.firstMatch) { failure.exists }
            XCTAssertTrue(failure.waitFor(timeout: 10), "the \(scenario) line")
            pause(0.8)
            attachEveryScreen(name)
            // At the accessibility text sizes Cancel is under the fold: it scrolls into reach
            // (the 17-ax3 and se-ax3 matrix rows prove it; elsewhere it is in reach at once).
            let list = app.descendants(matching: .any)["notices"].firstMatch
            XCTAssertTrue(scrollsIntoReach(entry.buttons["notice.cancel"], in: list), "Cancel scrolls into reach")
            app.terminate()
        }
    }

    /// The banned Passport: the notice with its appeal, the field, sent; an answer.
    func testCapture4Banned() throws {
        let app = passport("banned", notices: "banned")
        _ = app.buttons["notice.appeal"].waitFor(timeout: 10)
        pause(1)
        attachEveryScreen("notices-banned")
        app.buttons["notice.appeal"].tap()
        let field = app.descendants(matching: .any)["notice.field"].firstMatch
        _ = field.waitFor(timeout: 5)
        if !app.keyboards.firstMatch.waitFor(timeout: 2) { field.tap() }
        app.typeText("I never sent those messages to anyone.")
        // The keyboard settles first (an iPad's comes late and moves the sheet under the tap).
        _ = app.keyboards.firstMatch.waitFor(timeout: 5)
        pause(0.8)
        attachEveryScreen("notices-banned-field")
        let waiting = app.descendants(matching: .any)["notice.waiting"]
        let failed = app.descendants(matching: .any)["notice.failure"].firstMatch
        app.buttons["notice.send"].tapWhenSettled(label: L("Send Appeal"), failure: failed, keyboard: app.keyboards.firstMatch) { waiting.exists }
        XCTAssertTrue(waiting.waitFor(timeout: 10), "Appeal sent")
        pause(1)
        attachEveryScreen("notices-banned-sent")
        assertLeavingScrollsIntoReach(app)
        app.terminate()

        let answered = passport("banned", notices: "banned-answered")
        _ = answered.descendants(matching: .any)["notice.answered"].waitFor(timeout: 10)
        pause(1)
        attachEveryScreen("notices-banned-answered")
        assertLeavingScrollsIntoReach(answered)
    }

    /// Frame strips (`PLAIN_STRIP=1`): the toast arriving, an appeal sent (field to "Appeal
    /// sent"), and Notices opening and closing, at a quarter speed, a shot as fast as the runner
    /// takes them.
    func testCapture9Strips() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_STRIP"] == "1", "strips run on request only")
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesFixtures", "-PlainNotices", "removed-slow", "-PlainAnimationSpeed", "0.25"]
        app.launch()
        strip("strip-toast", seconds: 9)
        app.terminate()

        // A slow server (3 s): the sending state, then the field giving way to "Appeal sent".
        let appeal = passport("home", notices: "slow", extra: ["-PlainAnimationSpeed", "0.25"])
        open(appeal)
        let entry = noticeEntry("0193a000-0000-7000-8000-000000000001", in: appeal)
        typeAppeal("It was my own shop's link, not spam.", entry: entry, app: appeal)
        // The keyboard goes first, then the field gives way to "Appeal sent". The strip starts
        // once the arrow shows it is sending, so a tap a late keyboard moved is made again.
        let arrow = entry.buttons["notice.send"]
        let failed = entry.descendants(matching: .any)["notice.failure"].firstMatch
        // On a loaded simulator the 3 s send can finish between two polls: "Appeal sent" counts
        // as taken too, and that strip then shows only the end (read the strip, not the pass).
        let waiting = entry.descendants(matching: .any)["notice.waiting"].firstMatch
        XCTAssertTrue(arrow.tapWhenSettled(label: L("Send Appeal"), failure: failed, keyboard: appeal.keyboards.firstMatch) { sending(in: entry).exists || waiting.exists }, "the send took")
        strip("strip-appeal", seconds: 12)
        appeal.terminate()

        // Notices opening from the Passport and closing. The app moves on its own (scene
        // `notices-motion`): a tap here would wait until the push was over before the first frame.
        let home = passport("notices-motion", notices: "notices", extra: ["-PlainAnimationSpeed", "0.25"])
        _ = home.buttons["passportNotices"].waitFor(timeout: 15)
        // The scene pushes 7 s after launch and pops 4 s later; 14 s covers both from any start
        // up to 6.5 s.
        strip("strip-open", seconds: 14)
        home.terminate()

        // The banned Passport as the ban's entry arrives: the reason gains where the rule was
        // broken, and the appeal takes the support link's held place.
        let banned = passport("banned", notices: "banned-slow", extra: ["-PlainAnimationSpeed", "0.25"])
        _ = banned.descendants(matching: .any)["bannedNotice"].waitFor(timeout: 15)
        strip("strip-banned", seconds: 8)
    }

    // MARK: Helpers

    /// Swipes `scrollable` up until `element` can be tapped, at most four swipes, and says whether
    /// it got there. The accessibility text sizes push the last controls under the fold, which is
    /// fine only while they scroll into reach.
    private func scrollsIntoReach(_ element: XCUIElement, in scrollable: XCUIElement) -> Bool {
        var swipes = 0
        while !(element.exists && element.isHittable), swipes < 4 {
            scrollable.swipeUp(velocity: .slow)
            swipes += 1
            pause(0.5) // the scroll's deceleration: no state says it stopped
        }
        return element.exists && element.isHittable
    }

    /// The banned Passport's Sign Out and Delete Account scroll into reach (under the fold at
    /// the accessibility text sizes; the 17-ax3 and se-ax3 matrix rows prove it).
    private func assertLeavingScrollsIntoReach(_ app: XCUIApplication, line: UInt = #line) {
        let sheet = app.descendants(matching: .any)["bannedNotice"].firstMatch
        XCTAssertTrue(scrollsIntoReach(app.buttons["banned.signOut"], in: sheet), "Sign Out scrolls into reach", line: line)
        XCTAssertTrue(scrollsIntoReach(app.buttons["banned.deleteAccount"], in: sheet), "Delete Account scrolls into reach", line: line)
    }

    /// The entry's arrow while it reads "Sending". A query, so asking after the arrow is gone
    /// answers false instead of failing the test as reading `label` would.
    private func sending(in entry: XCUIElement) -> XCUIElement {
        entry.buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@", "notice.send", L("Sending"))).firstMatch
    }

    private func shell(_ scenario: String) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesFixtures", "-PlainNotices", scenario]
        app.launch()
        return app
    }

    private func passport(_ scene: String, notices: String, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", scene, "-PlainNotices", notices] + extra
        app.launch()
        return app
    }

    private func open(_ app: XCUIApplication) {
        let row = app.buttons["passportNotices"]
        // Below the card on a short sheet (the Duo open, landscape): the Passport's list scrolls
        // until the row is made, a few swipes at most.
        let passport = app.descendants(matching: .any)["passport"].firstMatch
        var swipes = 0
        while !row.waitFor(timeout: swipes == 0 ? 15 : 2), swipes < 4 {
            (passport.exists ? passport : app).swipeUp()
            swipes += 1
        }
        row.tap()
        _ = app.descendants(matching: .any)["notices"].firstMatch.waitFor(timeout: 10)
    }

    private func noticeEntry(_ id: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["notice.\(id)"].firstMatch
    }

    private func typeAppeal(_ text: String, entry: XCUIElement, app: XCUIApplication) {
        let appeal = entry.buttons["notice.appeal"]
        _ = appeal.waitFor(timeout: 10)
        appeal.tap()
        let field = entry.descendants(matching: .any)["notice.field"].firstMatch
        _ = field.waitFor(timeout: 5)
        if !app.keyboards.firstMatch.waitFor(timeout: 2) { field.tap() }
        app.typeText(text)
    }

    private func strip(_ name: String, seconds: TimeInterval) {
        let start = Date()
        var index = 0
        while Date().timeIntervalSince(start) < seconds {
            attachMainScreen(String(format: "\(name)-%03d", index))
            index += 1
        }
    }
}
#endif
