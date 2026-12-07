import XCTest

/// Add Friends (docs/research/add-friends-redesign.md), every state, on the Passport's scripted
/// scenes (`-PlainPassport <scene>`) and Messages' made-up data (`-PlainMessagesDesign`). Debug
/// builds only; it skips itself unless `PLAIN_CAPTURE=1` reaches the runner. Run it through
/// `scripts/matrix.sh --rows 17,se,duo-inner,17-dark,se-dark,duo-inner-dark -only-testing:PlainUITests/AddFriendsCaptureTests`.
/// `testCapture4LargestText` runs on the 17 row only.
@MainActor
final class AddFriendsCaptureTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        executionTimeAllowance = 1500
    }

    /// The screen in each of its states.
    func testCapture1AddFriends() throws {
        let scenes: [(String, String, TimeInterval)] = [
            ("add-empty", "af-01-first-run", 3),
            ("add", "af-02-requests", 3),
            ("add-live", "af-03-live", 5),
            ("add-many", "af-04-show-all", 3),
            ("add-accepted", "af-05-accepted", 3.5),
            ("find:ben", "af-06-found", 3.5),
            ("add-requested:ben", "af-07-requested", 4),
            ("find:leo", "af-08-asked-you", 3.5),
            ("find:ana", "af-09-friend", 3.5),
            ("find:nobody", "af-10-not-found", 3.5),
            ("find:abe", "af-11-you", 3.5),
            ("find-invalid:a..b", "af-12-invalid", 3),
            ("find-offline:ben", "af-13-offline", 3.5),
            ("find:max", "af-14-blocked", 3.5),
            ("find:newbie", "af-15-not-ready", 3.5),
            ("nearby-ask", "af-16-nearby-ask", 3),
            ("nearby-looking", "af-17-nearby-looking", 7),
            ("nearby-denied", "af-18-nearby-denied", 3),
            ("nearby-off", "af-19-nearby-wifi-off", 3),
            ("nearby-quiet", "af-24-nearby-quiet", 24),
            ("nearby-network", "af-25-nearby-network", 5),
            ("nearby-sent", "af-26-nearby-sent", 6),
            ("nearby-incoming", "af-27-nearby-incoming", 6),
            ("nearby-matched", "af-28-nearby-matched", 7),
            ("add-setup", "af-20-setup", 3),
            ("add-pushed", "af-21-pushed", 3),
        ]
        for (scene, name, wait) in scenes {
            let app = launch(scene)
            pause(wait)
            if scene.hasPrefix("nearby-") || scene == "add-live" { scrollTo(app.descendants(matching: .any)["addFriends.nearbyAsk"], or: "addFriends.looking", in: app) }
            shot(name)
            if scene == "add" {
                let more = app.descendants(matching: .any)["addFriends.requestMore"].firstMatch
                if more.waitForExistence(timeout: 5) {
                    more.tap()
                    pause(1)
                    shot("af-22-request-menu")
                }
            }
            if scene == "add-live" {
                let menu = app.descendants(matching: .any)["addFriends.nearbyMenu"].firstMatch
                if menu.waitForExistence(timeout: 5) {
                    menu.tap()
                    pause(1)
                    shot("af-23-nearby-menu")
                }
            }
            app.terminate()
        }
    }

    /// The person card, My Code, the scanner, the Passport's row and the signed-out start.
    func testCapture2CardsAndPassport() throws {
        let scenes: [(String, String, TimeInterval)] = [
            ("found:ben", "pc-01-scan", 3.5),
            ("found-added:ben", "pc-02-scan-requested", 4),
            ("found:eve", "pc-03-mismatch", 3.5),
            ("found:mia", "pc-04-key-changed", 3.5),
            ("link:ben", "pc-05-link", 3.5),
            ("link:leo", "pc-06-link-asked-you", 3.5),
            ("mycode", "pc-07-my-code", 4),
            ("scanned", "pc-08-my-code-scanned", 6),
            ("home", "pc-09-passport", 3),
            ("offer", "pc-10-signed-out", 3),
        ]
        for (scene, name, wait) in scenes {
            let app = launch(scene)
            pause(wait)
            shot(name)
            app.terminate()
        }
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", "scanner", "-PlainScanFixture", "https://example.com/"]
        app.launch()
        pause(2.2)
        shot("pc-11-scanner")
        app.terminate()
    }

    /// The username field with the keyboard up: typing, then the result over the keyboard.
    func testCapture3Keyboard() throws {
        let app = launch("add-empty")
        let field = app.textFields["addFriends.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10), "Add Friends has its field")
        field.tap()
        pause(1)
        shot("kb-01-focused")
        field.typeText("ben")
        pause(3)
        shot("kb-02-found")
        app.descendants(matching: .any)["addFriends.add.ben"].firstMatch.tap()
        pause(1.5)
        shot("kb-03-requested")
        app.terminate()
    }

    /// The largest text size (AX5): rows stack their buttons under the names. The 17 row only.
    func testCapture4LargestText() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"]?.hasSuffix("-17") ?? false, "the 17 row only")
        for (scene, name) in [("add-live", "ax-01-live"), ("find:ben", "ax-02-found"), ("found:ben", "ax-03-card"), ("nearby-ask", "ax-04-nearby-ask")] {
            let app = launch(scene, textSize: "UICTContentSizeCategoryAccessibilityXXXL")
            pause(4)
            shot(name)
            if scene == "add-live" {
                app.swipeUp()
                pause(1)
                shot("ax-05-live-scrolled")
            }
            app.terminate()
        }
    }

    /// Messages: the header's Add Friends, the requests row, the empty list, New Message with
    /// its Add Friends row and "Add @zoe", and a group's Add People with someone asked.
    func testCapture5Messages() throws {
        var app = launchMessages("empty")
        _ = app.descendants(matching: .any)["messages.empty"].firstMatch.waitForExistence(timeout: 30)
        pause(1.5)
        shot("ms-01-empty")
        app.terminate()

        app = launchMessages("standard")
        _ = app.descendants(matching: .any)["messages.list"].firstMatch.waitForExistence(timeout: 30)
        pause(2)
        shot("ms-02-list")
        let new = onScreen(app.buttons.matching(identifier: "messages.new"))
        if new.waitForExistence(timeout: 5) {
            new.tap()
            pause(1.5)
            shot("ms-03-new-message")
            let search = app.descendants(matching: .any)["messages.people.search"].firstMatch
            if search.waitForExistence(timeout: 5) {
                search.tap()
                search.typeText("zoe")
                pause(1.2)
                shot("ms-04-new-message-find")
            }
            onScreen(app.buttons.matching(identifier: "messages.people.cancel")).tap()
            pause(1)
        }
        let groups = app.descendants(matching: .any)
            .matching(NSPredicate(format: "(identifier == 'messages.pinned' OR identifier == 'messages.row') AND label BEGINSWITH 'Run club'"))
        if groups.firstMatch.waitForExistence(timeout: 5) {
            onScreen(groups).tap()
            pause(1.5)
            onScreen(app.descendants(matching: .any).matching(identifier: "chat.title")).tap()
            pause(1.2)
            let infoTitle = app.staticTexts["Info"].firstMatch
            if !app.buttons["chat.info.add"].firstMatch.isHittable, infoTitle.waitForExistence(timeout: 5) {
                infoTitle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                    .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)))
                pause(1)
            }
            for _ in 0..<3 where !app.buttons["chat.info.add"].firstMatch.isHittable {
                let inSheet = app.staticTexts["Members"].firstMatch
                (inSheet.exists && inSheet.isHittable ? inSheet : app).swipeUp()
                pause(0.6)
            }
            let add = app.buttons["chat.info.add"].firstMatch
            if add.waitForExistence(timeout: 5) {
                add.tap()
                pause(1.5)
                shot("ms-05-add-people")
            }
        }
        app.terminate()
    }

    /// Frame sequences of the key transitions, animations slowed 5x (`UIAnimationDragCoefficient`):
    /// Add turning into Requested, Accept into Friends, people nearby arriving, and "scanned your
    /// code" rising on My Code. The 17 row only.
    func testCapture6Motion() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"]?.hasSuffix("-17") ?? false, "the 17 row only")
        var app = launch("find:ben", slow: true)
        let add = app.descendants(matching: .any)["addFriends.add.ben"].firstMatch
        if add.waitForExistence(timeout: 15) {
            add.tap()
            burst("mo-add")
        }
        app.terminate()
        app = launch("add", slow: true)
        let accept = app.descendants(matching: .any)["addFriends.requestAccept"].firstMatch
        if accept.waitForExistence(timeout: 15) {
            pause(2)
            accept.tap()
            burst("mo-accept")
        }
        app.terminate()
        app = launch("add-live", slow: true)
        burst("mo-nearby", count: 14, every: 0.25)
        app.terminate()
        app = launch("scanned", slow: true)
        pause(1.2)
        burst("mo-scanned", count: 14, every: 0.2)
        app.terminate()
    }

    // MARK: Pieces

    private func launch(_ scene: String, textSize: String? = nil, slow: Bool = false) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", scene]
        if slow { app.launchArguments += ["-UIAnimationDragCoefficient", "5"] }
        if let textSize { app.launchArguments += ["-UIPreferredContentSizeCategoryName", textSize] }
        app.launch()
        return app
    }

    private func launchMessages(_ scenario: String) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", scenario, "-PlainMessagesOpen", "list"]
        app.launch()
        // Beside the page (a wide window) launch opens the address field's search: Cancel first.
        let cancel = app.buttons["search.cancel"].firstMatch
        if cancel.waitForExistence(timeout: 3), cancel.isHittable {
            cancel.tap()
            pause(1)
        }
        return app
    }

    /// The copy of an element that is on screen: beside the page the full-screen Messages keeps
    /// a hidden copy of the same controls.
    private func onScreen(_ query: XCUIElementQuery) -> XCUIElement {
        _ = query.firstMatch.waitForExistence(timeout: 10)
        return query.allElementsBoundByIndex.first { $0.isHittable } ?? query.firstMatch
    }

    /// People Nearby is below the in-person part on short screens: the sheet's list comes up.
    private func scrollTo(_ element: XCUIElement, or other: String, in app: XCUIApplication) {
        let second = app.descendants(matching: .any)[other]
        let sheet = app.descendants(matching: .any)["addFriends"].firstMatch
        let surface = sheet.exists ? sheet : app
        for _ in 0..<4 where !((element.exists && element.isHittable) || (second.exists && second.isHittable)) {
            surface.swipeUp()
            pause(0.6)
        }
    }

    private func shot(_ name: String) {
        for screen in XCUIScreen.screens {
            let image = screen.screenshot()
            let size = image.image.size
            let suffix = XCUIScreen.screens.count > 1 ? "-\(Int(size.width))x\(Int(size.height))" : ""
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = "\(name)\(suffix)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    /// Quick screenshots in a row: a transition as frames.
    private func burst(_ name: String, count: Int = 10, every: TimeInterval = 0.15) {
        for index in 0..<count {
            shot(String(format: "%@-%02d", name, index))
            pause(every)
        }
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
