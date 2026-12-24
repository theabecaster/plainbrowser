#if DEBUG
import XCTest

/// The in-app notice goes on the first try (owner, 2026-12-22): a slow small swipe up or aside, a
/// flick each way, and a finger that catches it while it is still being put on.
@MainActor
final class InAppNoticeDismissTests: XCTestCase {
    func testEverySwipeDismissesAtTheFirstTry() throws {
        let (server, app, card) = try launch()
        defer { server.stop() }
        let slow = XCUIGestureVelocity(100)
        let ways: [(String, CGVector, XCUIGestureVelocity, TimeInterval)] = [
            ("slow, 30 pt up", CGVector(dx: 0, dy: -30), slow, 0.15),
            ("slow, 70 pt right", CGVector(dx: 70, dy: 0), slow, 0.15),
            ("slow, 70 pt left", CGVector(dx: -70, dy: 0), slow, 0.15),
            ("a flick up", CGVector(dx: 0, dy: -60), .fast, 0),
            ("a flick right", CGVector(dx: 120, dy: 0), .fast, 0),
            ("a flick left", CGVector(dx: -120, dy: 0), .fast, 0),
        ]
        for (name, by, velocity, hold) in ways {
            arrive(4)
            XCTAssertTrue(card.waitForExistence(timeout: 5), name)
            let from = card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
            from.press(forDuration: 0.05, thenDragTo: from.withOffset(by), withVelocity: velocity, thenHoldForDuration: hold)
            // Long before its own time is over: a touch stops that.
            XCTAssertTrue(card.waitForNonExistence(timeout: 1), name)
            XCTAssertFalse(app.descendants(matching: .any)["inAppNotice.held"].exists, "\(name): a swipe is not a hold")
        }
    }

    func testAFingerCatchesItAsItComes() throws {
        // Its arrival takes 4.5 s here: a test's finger is slower than a person's.
        let (server, app, card) = try launch(["-PlainStickerSlow"])
        defer { server.stop() }
        arrive(4)
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        let place = card.frame
        arrive(99)
        XCTAssertTrue(card.waitForNonExistence(timeout: 3))
        for by in [CGVector(dx: 0, dy: -40), CGVector(dx: 80, dy: 0)] {
            arrive(4)
            XCTAssertTrue(card.waitForExistence(timeout: 5))
            let from = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: place.midX, dy: place.midY))
            from.press(forDuration: 0.05, thenDragTo: from.withOffset(by), withVelocity: XCUIGestureVelocity(100), thenHoldForDuration: 0.15)
            XCTAssertTrue(card.waitForNonExistence(timeout: 1), "caught as it came, by \(by)")
        }
    }

    /// A tap that lands as the sticker does was meant for the page.
    func testATapAsItComesDoesNothing() throws {
        let (server, app, card) = try launch(["-PlainStickerSlow"])
        defer { server.stop() }
        let messages = app.descendants(matching: .any)["messages"].firstMatch
        arrive(4)
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        let shown = Date()
        card.tap()
        // Else the tap came too late to say anything.
        XCTAssertLessThan(Date().timeIntervalSince(shown), 4, "the tap was made while it arrived")
        XCTAssertFalse(messages.waitForExistence(timeout: 1), "a tap on its way in does nothing")
        XCTAssertTrue(card.exists)
    }

    func testATapAtRestOpensTheChat() throws {
        let (server, app, card) = try launch()
        defer { server.stop() }
        arrive(4)
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        let messages = app.descendants(matching: .any)["messages"].firstMatch
        card.tap()
        // The first one may have come before it lay still.
        if !messages.waitForExistence(timeout: 1) { card.tap() }
        XCTAssertTrue(messages.waitForExistence(timeout: 5), "a tap opens the chat")
    }

    /// A message that comes as Plain is back from another app and an address is being typed waits
    /// for the field to close, then shows.
    func testOneThatWaitsAsPlainComesBackStillShows() throws {
        let (server, app, card) = try launch()
        defer { server.stop() }
        IsolatedApplication.leaveForAnotherApp()
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10))
        app.activate()
        let pill = app.buttons["addressPill"], field = app.textFields["searchField"]
        XCTAssertTrue(pill.waitForExistence(timeout: 5))
        pill.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        arrive(4)
        XCTAssertFalse(card.waitForExistence(timeout: 2), "it came over the address being typed")
        app.closeSearchSheet()
        XCTAssertTrue(card.waitForExistence(timeout: 5), "the one that waited never came")
    }

    /// A finger already down on the page when the sticker comes under it stays the page's.
    func testAFingerAlreadyDownStaysThePages() throws {
        let (server, app, card) = try launch()
        defer { server.stop() }
        arrive(4)
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        let place = card.frame
        arrive(99)
        XCTAssertTrue(card.waitForNonExistence(timeout: 3))
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.6) { Self.post(4) }
        // Down before the sticker, then slowly aside under it: far enough to swipe it away if it had
        // taken the finger. Moving all the time, since a long press selects the page's text, and the
        // sticker rightly leaves a selection.
        let down = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: place.maxX - 40, dy: place.midY))
        down.press(
            forDuration: 0.05, thenDragTo: down.withOffset(CGVector(dx: -240, dy: 0)), withVelocity: XCUIGestureVelocity(100),
            thenHoldForDuration: 0.05
        )
        XCTAssertTrue(card.waitForExistence(timeout: 1), "it came, and the finger neither held nor swiped it")
        XCTAssertFalse(app.descendants(matching: .any)["inAppNotice.held"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["messages"].firstMatch.exists)
    }

    private func launch(_ extra: [String] = []) throws -> (TestServer, XCUIApplication, XCUIElement) {
        let server = try TestServer()
        try server.start()
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainNoLaunchSearch", "-PlainMessagesDesign", "standard", "-PlainInAppNotices", "-PlainOpen", "http://" + server.address("/article"),
        ] + extra
        app.launch()
        XCTAssertTrue(app.webViews.staticTexts["The Quiet Page"].firstMatch.waitForExistence(timeout: 20), "the page")
        return (server, app, app.descendants(matching: .any)["inAppNotice"].firstMatch)
    }

    private func arrive(_ n: Int) { Self.post(n) }

    nonisolated private static func post(_ n: Int) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName("dev.plain.inAppNotice.\(n)" as CFString), nil, nil, true
        )
    }
}
#endif
