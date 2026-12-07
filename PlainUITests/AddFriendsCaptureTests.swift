import XCTest

/// Every way to add someone, as a first-time person meets it (docs/research/add-friends-redesign.md),
/// on the Passport's scripted scenes (`-PlainPassport <scene>`) and Messages' made-up data
/// (`-PlainMessagesDesign`). Debug builds only; it skips itself unless `PLAIN_CAPTURE=1` reaches the
/// runner. Run it through
/// `scripts/matrix.sh --rows 17 -only-testing:PlainUITests/AddFriendsCaptureTests`.
@MainActor
final class AddFriendsCaptureTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        executionTimeAllowance = 900
    }

    /// The Passport: its home top to bottom, Add a Friend, a typed handle, the found card in each
    /// of its states, My Code, a scan on the other side, the scanner, People Nearby and Requests.
    func testCapture1Passport() throws {
        // The home, scrolled: where each way to add sits among the account's rows.
        var app = launch("home")
        pause(3)
        shot("01-passport-home")
        let passport = app.descendants(matching: .any)["passport"].firstMatch
        let surface = passport.exists ? passport : app
        surface.swipeUp()
        pause(1.2)
        shot("02-passport-home-scrolled")
        surface.swipeUp()
        pause(1.2)
        shot("03-passport-home-bottom")
        app.terminate()

        // Add a Friend, then a handle typed with the keyboard up, then Find.
        app = launch("add")
        pause(3)
        shot("04-add-friend")
        let field = app.textFields["addFriendHandle"].firstMatch
        if field.waitForExistence(timeout: 5) {
            field.tap()
            field.typeText("ben")
            pause(1)
            shot("05-add-friend-typed")
            let find = app.buttons["addFriendFind"].firstMatch
            if find.exists { find.tap() }
            pause(2.5)
            shot("06-add-friend-found")
        }
        app.terminate()

        let scenes: [(String, String)] = [
            ("search:nobody", "07-search-nobody"),
            ("search:leo", "08-search-leo-no-name"),
            ("search:ana", "09-search-already-friend"),
            ("link:ben", "10-link-ben"),
            ("found:ben", "11-scan-ben-verified"),
            ("found:mia", "12-scan-identity-changed"),
            ("found:eve", "13-scan-mismatch"),
            ("found:newbie", "14-scan-not-ready"),
            ("mycode", "15-my-code"),
            ("scanned", "16-my-code-scanned"),
            ("requests", "18-requests"),
            ("nearby-ask", "19-nearby-ask"),
            ("nearby-looking", "20-nearby-looking"),
            ("nearby-found", "21-nearby-found"),
            ("nearby-denied", "22-nearby-denied"),
            ("offer", "23-signed-out-offer"),
        ]
        for (scene, name) in scenes {
            app = launch(scene)
            if scene.hasPrefix("nearby-") { bringNearbyOnScreen(app) }
            pause(scene == "scanned" ? 6 : 4)
            shot(name)
            app.terminate()
        }

        // The scanner: no camera on the simulator, so a fixture string it reads as not Plain's.
        app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", "scanner", "-PlainScanFixture", "https://example.com/"]
        app.launch()
        pause(2.2)
        shot("17-scanner")
        app.terminate()
    }

    /// Messages: the empty list, the list with requests waiting, New Message with its Add a
    /// Friend row (a group's Add People: MessagesCaptureTests).
    func testCapture2Messages() throws {
        var app = launchMessages("empty")
        _ = app.descendants(matching: .any)["messages.empty"].firstMatch.waitForExistence(timeout: 30)
        pause(1.5)
        shot("30-messages-empty")
        app.terminate()

        app = launchMessages("standard")
        _ = app.descendants(matching: .any)["messages.list"].firstMatch.waitForExistence(timeout: 30)
        pause(2)
        shot("31-messages-list-requests")
        let new = app.buttons["messages.new"].firstMatch
        if new.waitForExistence(timeout: 5) {
            new.tap()
            pause(1.5)
            shot("32-new-message")
            app.buttons["messages.people.cancel"].firstMatch.tap()
            pause(1)
        }
        app.terminate()
    }

    // MARK: Pieces

    private func launch(_ scene: String) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", scene]
        app.launch()
        return app
    }

    private func launchMessages(_ scenario: String) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", scenario, "-PlainMessagesOpen", "list"]
        app.launch()
        return app
    }

    /// People Nearby opens by itself in its scenes; the list may need to come up to it.
    private func bringNearbyOnScreen(_ app: XCUIApplication) {
        let row = app.buttons["passportNearby"].firstMatch
        _ = row.waitForExistence(timeout: 10)
        let passport = app.descendants(matching: .any)["passport"].firstMatch
        let surface = passport.exists ? passport : app
        var swipes = 0
        while !(row.exists && !row.frame.isEmpty && row.isHittable), swipes < 6 {
            surface.swipeUp()
            swipes += 1
        }
    }

    private func shot(_ name: String) {
        for screen in XCUIScreen.screens {
            let attachment = XCTAttachment(screenshot: screen.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
