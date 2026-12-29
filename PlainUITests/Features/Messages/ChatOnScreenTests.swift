#if DEBUG
import XCTest

/// A message that comes for the chat on screen is read, and no notice shows for it, whichever way
/// the chat came there (owner, 2026-12-23: every message in the open chat stayed unread and gave a
/// notice). The app says what each of its parts holds (`-PlainOnScreenProbe`).
///
/// The Duo folds only with Device Hub: with `TEST_RUNNER_PLAIN_DUO_STEPS=1` a test prints
/// `DUOSTEP <n> <C|O>` and waits while the job presses it (`scripts/duo-fold.sh`).
@MainActor
final class ChatOnScreenTests: XCTestCase {
    private var server: TestServer!
    private static var steps = 0
    private var foldsByJob: Bool { isDuoDevice && ProcessInfo.processInfo.environment["PLAIN_DUO_STEPS"] == "1" }

    func testOpenedAtOnce() throws {
        let app = try launch()
        arrive(app, "opened")
    }

    func testBackFromAnotherApp() throws {
        let app = try launch()
        for n in 1...2 {
            leaveApp(app)
            pause(3)
            app.activate()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
            arrive(app, "back \(n)")
        }
    }

    func testOpenedFromItsNotice() throws {
        let app = try launch(open: false)
        post()
        let card = app.descendants(matching: .any)["inAppNotice"].firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 5), "a chat out of sight gives a notice: \(said(app))")
        XCTAssertTrue(app.waitForNoticeAtRest(card), "it lies still")
        card.tap()
        XCTAssertTrue(wait(app, for: "chat=1"), said(app))
        arrive(app, "from its notice")
    }

    func testPaneClosedAndOpenedAgain() throws {
        if foldsByJob {
            fold("O")
            addTeardownBlock { @MainActor in self.fold("C") }
        }
        let app = try launch()
        try XCTSkipUnless(said(app).contains("place=pane"), "no side pane on this screen")
        for n in 1...2 {
            app.buttons["sidePane.close"].firstMatch.tap()
            XCTAssertTrue(wait(app, for: "open=0"), said(app))
            app.buttons["bar.messages"].firstMatch.tap()
            XCTAssertTrue(wait(app, for: "open=1"), said(app))
            arrive(app, "pane again \(n)")
        }
        leaveApp(app)
        pause(3)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        arrive(app, "pane again, back from another app")
        nothingIsLeftUnread(app, "pane again")
    }

    func testFoldedAndUnfolded() throws {
        try XCTSkipUnless(foldsByJob, "the Duo, folded by the job through Device Hub")
        fold("O")
        addTeardownBlock { @MainActor in self.fold("C") }
        let app = try launch()
        XCTAssertTrue(said(app).contains("place=pane"), said(app))
        arrive(app, "open Duo, before a fold")
        fold("C")
        XCTAssertTrue(wait(app, for: "place=surface"), said(app))
        arrive(app, "folded")
        fold("O")
        XCTAssertTrue(wait(app, for: "place=pane"), said(app))
        arrive(app, "unfolded")
        nothingIsLeftUnread(app, "unfolded")
    }

    // MARK: Steps

    private func launch(open: Bool = true) throws -> XCUIApplication {
        continueAfterFailure = true
        server = try startTestServer()
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainNoLaunchSearch", "-PlainMessagesFixtures", "-PlainOnScreenProbe", "-PlainOpen", "http://" + server.address("/article")]
        if open { app.launchArguments += ["-PlainMessagesOpen", "conversation:0"] }
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["onScreenProbe"].firstMatch.waitForExistence(timeout: 20), "the probe")
        XCTAssertTrue(wait(app, for: open ? "chat=1" : "open=0"), said(app))
        return app
    }

    /// A message comes for the chat in front: read, and no notice.
    private func arrive(_ app: XCUIApplication, _ what: String) {
        // The move that brought it has ended.
        pause(1.5)
        let before = count(app)
        post()
        XCTAssertTrue(wait(app, for: "arrived=\(before + 1) "), "\(what): it came: \(said(app))")
        // For what must not come: a pause.
        pause(1.5)
        let now = said(app), card = app.descendants(matching: .any)["inAppNotice"].firstMatch.exists
        print("ONSCREEN \(what): \(now) card=\(card ? 1 : 0)")
        attachShowingScreen("on-screen-\(what.replacingOccurrences(of: " ", with: "-"))")
        XCTAssertTrue(now.contains("visible=1"), "\(what): it is not on screen for the service: \(now)")
        XCTAssertTrue(now.contains("unread=0"), "\(what): it stayed unread: \(now)")
        XCTAssertFalse(card, "\(what): a notice for the chat on screen: \(now)")
    }

    private func fold(_ step: String) {
        Self.steps += 1
        print("DUOSTEP \(Self.steps) \(step)")
        // The job presses Device Hub outside this process: nothing here says when it is done.
        pause(12)
    }

    /// What the person sees next (owner, 2026-12-23): the pane closed, the Messages button has no
    /// dot, and the chat's row counts nothing.
    private func nothingIsLeftUnread(_ app: XCUIApplication, _ what: String) {
        let name = what.replacingOccurrences(of: " ", with: "-"), button = app.buttons["bar.messages"].firstMatch
        app.buttons["sidePane.close"].firstMatch.tap()
        XCTAssertTrue(wait(app, for: "open=0"), said(app))
        pause(1)
        attachShowingScreen("on-screen-\(name)-closed")
        let value = button.value as? String ?? ""
        print("ONSCREEN \(what), closed: button '\(value)' \(said(app))")
        XCTAssertFalse(value.contains("unread"), "\(what): the button still says '\(value)'")
        button.tap()
        XCTAssertTrue(wait(app, for: "open=1"), said(app))
        let back = app.buttons["chat.back"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        pause(1)
        back.tap()
        let row = app.descendants(matching: .any).matching(identifier: "messages.row").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5), "the list")
        pause(1)
        attachShowingScreen("on-screen-\(name)-list")
        print("ONSCREEN \(what), list: \(row.label)")
        XCTAssertFalse(row.label.localizedCaseInsensitiveContains("unread"), "\(what): the row still counts: \(row.label)")
    }

    private func said(_ app: XCUIApplication) -> String {
        app.descendants(matching: .any)["onScreenProbe"].firstMatch.value as? String ?? "nothing"
    }

    private func count(_ app: XCUIApplication) -> Int {
        said(app).split(separator: " ").first { $0.hasPrefix("arrived=") }.flatMap { Int($0.dropFirst(8)) } ?? 0
    }

    private func wait(_ app: XCUIApplication, for part: String) -> Bool {
        let probe = app.descendants(matching: .any)["onScreenProbe"].firstMatch
        let found = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS %@", part), object: probe)
        return XCTWaiter.wait(for: [found], timeout: 10) == .completed
    }

    private func post() {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName("dev.plain.onScreen.arrive" as CFString), nil, nil, true
        )
    }
}
#endif
