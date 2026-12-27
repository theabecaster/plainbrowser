import XCTest

/// Captures of a group's photo (docs/decisions.md, "Messages: group photos"): the list, the
/// conversation's header and Info with and without one, the photo menu, the photo going and the
/// line when it can't, and frame strips of a new photo landing in Info, the header and the list.
/// Debug builds only; it skips itself unless `PLAIN_CAPTURE=1` reaches the runner. Run it through
/// `scripts/matrix.sh --quick -only-testing:PlainUITests/GroupPhotoCaptureTests`.
@MainActor
final class GroupPhotoCaptureTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
    }

    /// The list, the conversation and Info: a group with a photo, then one without (today's look).
    func testCapture1Places() throws {
        for mode in ["preset", "none"] {
            let app = launch(mode)
            pause(2)
            shot("group-photo-\(mode)-list")
            openRunClub(app)
            pause(1.5)
            shot("group-photo-\(mode)-conversation")
            onScreen(app.descendants(matching: .any).matching(identifier: "chat.title")).tap()
            pause(1.5)
            shot("group-photo-\(mode)-info")
            let menu = app.buttons["chat.info.photoMenu"].firstMatch
            if menu.waitFor(timeout: 5) {
                menu.tap()
                pause(1)
                shot("group-photo-\(mode)-menu")
            }
            app.terminate()
        }
    }

    /// The list's search results, and Send in Plain's grid on a page: a group with a photo
    /// shows it in both.
    func testCapture3SearchAndSend() throws {
        let app = launch("preset")
        let search = app.descendants(matching: .any).matching(identifier: "messages.search").firstMatch
        XCTAssertTrue(search.waitFor(timeout: 10), "the list has a search field")
        search.tap()
        search.typeText("Run")
        pause(1.5)
        shot("group-photo-search")
        app.terminate()

        let server = try TestServer()
        try server.start()
        defer { server.stop() }
        let page = XCUIApplication.introSeen()
        page.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainFixturePhotos", "-PlainMessagesGroupPhoto", "preset"]
        page.launch()
        let field = page.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 20))
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(page.webViews.staticTexts["Long Read"].waitFor(timeout: 30))
        let more = page.buttons["more"].firstMatch
        XCTAssertTrue(more.waitFor(timeout: 10))
        more.tap()
        let send = page.buttons["menu.sendInPlain"].firstMatch
        XCTAssertTrue(send.waitFor(timeout: 10), "a page with someone to send to has Send in Plain")
        send.tap()
        XCTAssertTrue(page.descendants(matching: .any).matching(identifier: "sendPage.person").firstMatch.waitFor(timeout: 10))
        pause(1.5)
        shot("group-photo-send")
        page.terminate()
    }

    /// The crop circle from Info, the photo going, and landed; then the line when it can't go.
    func testCapture2Change() throws {
        let app = launch("crop")
        openRunClub(app)
        onScreen(app.descendants(matching: .any).matching(identifier: "chat.title")).tap()
        let choose = app.buttons["photoCropChoose"].firstMatch
        XCTAssertTrue(choose.waitFor(timeout: 12), "the crop circle shows")
        pause(1)
        shot("group-photo-crop")
        choose.tap()
        // One about every 0.1 s: the crop leaving, the photo going (dimmed, a spinner), landing
        // in Info and in the header behind it, and its line arriving in the conversation.
        for i in 0..<16 { shot(String(format: "group-photo-frames-land-%02d", i)) }
        pause(1)
        shot("group-photo-landed-info")
        let done = app.buttons[L("Done")].firstMatch
        if done.waitFor(timeout: 3), done.isHittable { done.tap() }
        pause(1.2)
        shot("group-photo-landed-conversation")
        let back = app.buttons["chat.back"].firstMatch
        if back.waitFor(timeout: 3), back.isHittable { back.tap() }
        pause(1.2)
        shot("group-photo-landed-list")
        app.terminate()

        let failing = launch("crop-fails")
        openRunClub(failing)
        onScreen(failing.descendants(matching: .any).matching(identifier: "chat.title")).tap()
        let again = failing.buttons["photoCropChoose"].firstMatch
        XCTAssertTrue(again.waitFor(timeout: 12))
        // The cover is still coming up: a tap before it rests is lost.
        pause(1)
        again.tap()
        XCTAssertTrue(failing.staticTexts["chat.info.photoFailed"].firstMatch.waitFor(timeout: 8))
        pause(0.6)
        shot("group-photo-failed")
        failing.terminate()

        // Still on its way: the same line's place says so.
        let waiting = launch("crop-pending")
        openRunClub(waiting)
        onScreen(waiting.descendants(matching: .any).matching(identifier: "chat.title")).tap()
        let third = waiting.buttons["photoCropChoose"].firstMatch
        XCTAssertTrue(third.waitFor(timeout: 12))
        pause(1)
        third.tap()
        XCTAssertTrue(waiting.staticTexts["chat.info.photoFailed"].firstMatch.waitFor(timeout: 8))
        pause(0.6)
        shot("group-photo-pending")
        waiting.terminate()
    }

    // MARK: Pieces

    private func launch(_ mode: String) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "list", "-PlainFixturePhotos", "-PlainMessagesGroupPhoto", mode]
        app.launch()
        let cancel = app.buttons["search.cancel"].firstMatch
        if cancel.waitFor(timeout: 3), cancel.isHittable { cancel.tap() }
        return app
    }

    private func openRunClub(_ app: XCUIApplication) {
        let groups = app.descendants(matching: .any)
            .matching(NSPredicate(format: "(identifier == 'messages.pinned' OR identifier == 'messages.row') AND label BEGINSWITH 'Run club'"))
        XCTAssertTrue(groups.firstMatch.waitFor(timeout: 10), "Run club is in the list")
        onScreen(groups).tap()
    }

    private func onScreen(_ query: XCUIElementQuery, timeout: TimeInterval = 10) -> XCUIElement {
        _ = query.firstMatch.waitFor(timeout: timeout)
        for _ in 0..<10 {
            if let element = query.allElementsBoundByIndex.first(where: { $0.isHittable }) { return element }
            pause(0.5)
        }
        return query.firstMatch
    }

    private func shot(_ name: String) { attachEveryScreen(name) }
}
