import XCTest

/// People Nearby end to end on two simulators at once (docs/research/nearby.md, "Two-simulator
/// test"): two fresh accounts on the dev server open People Nearby, find each other, and one adds
/// the other. `scripts/nearby-pair.sh` runs this test twice in parallel, once per simulator, with
/// `PLAIN_NEARBY_ROLE` a or b. Skipped unless the role, the run and the dev sign-in's secret reach
/// the runner (`TEST_RUNNER_…`); the secret goes to the app's environment only, never to a file.
@MainActor
final class NearbyPairTests: XCTestCase {
    private var env: [String: String] { ProcessInfo.processInfo.environment }

    override func setUp() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["PLAIN_NEARBY_ROLE"] != nil && env["PLAIN_NEARBY_RUN"] != nil
            && !(env["PLAIN_DEV_AUTH_SECRET"] ?? "").isEmpty, "the two-simulator pair runs from scripts/nearby-pair.sh only")
        continueAfterFailure = false
    }

    func testPairFindsAndAdds() throws {
        let role = try XCTUnwrap(env["PLAIN_NEARBY_ROLE"]), run = try XCTUnwrap(env["PLAIN_NEARBY_RUN"])
        let peer = role == "a" ? "b" : "a"
        let me = "nb\(role)\(run)", them = "nb\(peer)\(run)"
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainDevAccount", me]
        app.launchEnvironment["PLAIN_DEV_AUTH_SECRET"] = env["PLAIN_DEV_AUTH_SECRET"]
        app.launch()

        signUp(app, handle: me, name: role == "a" ? "Ana Pair" : "Ben Pair")
        openNearby(app)
        shot("\(role)-open")

        // The other phone shows within a few seconds of both being open (the peer may still be
        // signing up: up to two minutes for it to arrive at all).
        let add = app.buttons["passportNearbyAdd.\(them)"].firstMatch
        let found = add.waitForExistence(timeout: 120)
        shot("\(role)-found")
        XCTAssertTrue(found, "\(me) never saw @\(them) nearby")

        if role == "a" {
            // Ana adds Ben: one tap sends the request.
            add.tap()
            let sent = app.descendants(matching: .any)["passportNearbyRequested.\(them)"].firstMatch
            XCTAssertTrue(sent.waitForExistence(timeout: 30), "Add on @\(them) shows it was sent")
            shot("a-sent")
            // Ben accepts on his phone: Ana sees the match live.
            let matched = app.descendants(matching: .any)["passportNearbyMatched.\(them)"].firstMatch
            XCTAssertTrue(matched.waitForExistence(timeout: 90), "Ana sees Ben accept, live")
            shot("a-matched")
        } else {
            // Ben sees "Ana wants to add you" live, and accepts in place.
            let accept = app.buttons["passportNearbyAccept.\(them)"].firstMatch
            XCTAssertTrue(accept.waitForExistence(timeout: 90), "Ben sees Ana's add live")
            shot("b-incoming")
            accept.tap()
            let matched = app.descendants(matching: .any)["passportNearbyMatched.\(them)"].firstMatch
            XCTAssertTrue(matched.waitForExistence(timeout: 30), "Ben sees the match")
            shot("b-matched")
            // Stay open a while, so Ana's phone sees the accept before this one closes.
            pause(20)
        }
    }

    /// Signed out: Messages opens the Passport's sign-in. Test Sign-In, then the name and handle.
    private func signUp(_ app: XCUIApplication, handle: String, name: String) {
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitForExistence(timeout: 15))
        if field.hasKeyboardFocus { app.closeSearchSheet() }
        XCTAssertTrue(app.buttons["more"].waitForExistence(timeout: 5))
        app.buttons["more"].tap()
        let messages = app.buttons["menu.messages"]
        XCTAssertTrue(messages.waitForExistence(timeout: 5), "Messages in More")
        messages.tap()
        let testSignIn = app.buttons["passportTestSignIn"].firstMatch
        for _ in 0..<6 where !testSignIn.waitForExistence(timeout: 2) {
            app.descendants(matching: .any)["passport"].firstMatch.swipeUp()
        }
        XCTAssertTrue(testSignIn.exists, "Test Sign-In on the sign-in form")
        testSignIn.tap()
        let handleField = app.textFields["passportHandleField"].firstMatch
        XCTAssertTrue(handleField.waitForExistence(timeout: 30), "the handle step after sign-in")
        let nameField = app.textFields["passportNameField"].firstMatch
        if nameField.exists {
            nameField.tap()
            _ = waitUntil(timeout: 2) { nameField.hasKeyboardFocus }
            if nameField.hasKeyboardFocus { nameField.typeText(name) }
        }
        // The name suggests a username: the field is focused (a tap can land before it takes
        // focus), emptied, then typed.
        for _ in 0..<5 where !handleField.hasKeyboardFocus {
            handleField.tap()
            _ = waitUntil(timeout: 2) { handleField.hasKeyboardFocus }
        }
        XCTAssertTrue(handleField.hasKeyboardFocus, "the username field takes focus")
        if let typed = handleField.value as? String, !typed.isEmpty, typed != "username" {
            handleField.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: typed.count + 2))
        }
        handleField.typeText(handle)
        let next = app.buttons["passportHandleContinue"].firstMatch
        XCTAssertTrue(waitUntil(timeout: 20) { next.isEnabled }, "the handle is free")
        // Continue, until the profile step is gone (a tap while the check settles can be lost).
        for _ in 0..<4 where handleField.exists {
            if next.exists, next.isHittable { next.tap() } else { handleField.typeText("\n") }
            _ = handleField.waitForAbsence(timeout: 8)
        }
        XCTAssertFalse(handleField.exists, "the profile step finished")
        shot("\(handle)-signed-up")
    }

    /// The Passport's home, then People Nearby, with Continue under its explanation the first time.
    private func openNearby(_ app: XCUIApplication) {
        let row = app.buttons["passportNearby"].firstMatch
        let passportButton = app.buttons["messages.passport"].firstMatch
        let deadline = Date().addingTimeInterval(60)
        while !row.exists, Date() < deadline {
            // A finished sign-up lands on Messages: its Passport button opens the home.
            if passportButton.exists, passportButton.isHittable { passportButton.tap() }
            let notNow = app.buttons["introNotNow"].firstMatch
            if notNow.exists, notNow.isHittable { notNow.tap() }
            pause(1)
        }
        XCTAssertTrue(row.exists, "People Nearby on the Passport")
        let passport = app.descendants(matching: .any)["passport"].firstMatch
        for _ in 0..<8 where !row.isHittable { (passport.exists ? passport : app).swipeUp() }
        row.tap()
        let next = app.buttons["passportNearbyContinue"].firstMatch
        if next.waitForExistence(timeout: 3) { next.tap() }
        // The list follows the rows as they come: keep the drop-down on screen.
        pause(1)
        for _ in 0..<4 where !row.isHittable { (passport.exists ? passport : app).swipeUp() }
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "pair-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
