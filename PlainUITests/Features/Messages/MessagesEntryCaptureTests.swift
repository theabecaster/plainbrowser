import XCTest

/// Messages, easy to find (owner, 2026-12-07): the bar's Messages button in every bar state, with
/// and without unread (its dot), selected while Messages is on screen, the side pane's picker on
/// every section, and a link from a thread opening beside the pane. Skips itself unless `PLAIN_CAPTURE=1`
/// reaches the runner. Run it through
/// `scripts/matrix.sh --rows 17,17-dark,se,duo-outer,duo-inner,duo-inner-dark,ipad-mini -only-testing:PlainUITests/MessagesEntryCaptureTests`.
@MainActor
final class MessagesEntryCaptureTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        server = try TestServer()
        try server.start()
    }

    override func tearDown() async throws {
        server?.stop()
    }

    /// The bar's states on a page, collapsed, editing, private and the start screen, with unread
    /// ("standard": Ana's 2) and without ("empty").
    func testCapture1BarStates() throws {
        for scenario in ["standard", "empty"] {
            let unread = scenario == "standard" ? "unread" : "read"
            // A page, resting.
            var app = launch(scenario, [])
            app.go(to: server.address("/long"), heading: "Long Read")
            let glyph = app.buttons["bar.messages"].firstMatch
            // Always in the bar; its dot says what is unread.
            XCTAssertTrue(glyph.waitFor(timeout: 20), "the bar has Messages")
            pause(2)
            if scenario == "standard" {
                XCTAssertEqual(glyph.value as? String, LF("%lld unread", 2), "VoiceOver hears the count")
            }
            shot("entry-page-\(unread)")
            // Collapsed: the host alone.
            app.webViews.firstMatch.swipeUp()
            pause(1.2)
            shot("entry-collapsed-\(unread)")
            app.webViews.firstMatch.swipeDown()
            pause(1.2)
            // Editing: the field takes the pill.
            let pill = app.descendants(matching: .any)["addressPill"].firstMatch
            if pill.waitFor(timeout: 5) { pill.tap() }
            pause(1.2)
            XCTAssertFalse(glyph.exists && glyph.isHittable, "the bar steps aside while typing")
            shot("entry-editing-\(unread)")
            app.terminate()

            // Private.
            app = launch(scenario, ["-PlainPrivate"])
            app.go(to: server.address("/long"), heading: "Long Read")
            XCTAssertTrue(app.buttons["bar.messages"].firstMatch.waitFor(timeout: 20), "private tabs keep Messages")
            pause(2)
            shot("entry-private-\(unread)")
            app.terminate()

            // The start screen, the keyboard down: the bar's Messages button is there too.
            app = launch(scenario, [])
            let field = app.textFields["searchField"]
            if field.waitFor(timeout: 8), field.hasKeyboardFocus { app.closeSearchSheet() }
            let button = app.buttons["bar.messages"].firstMatch
            XCTAssertTrue(button.waitFor(timeout: 10), "the start screen's bar has Messages")
            XCTAssertFalse(app.buttons["start.messages"].exists, "no Messages shortcut under the mark")
            pause(1.5)
            shot("entry-start-\(unread)")
            // It opens Messages (beside the page on a wide screen).
            button.tap()
            pause(2)
            shot("entry-start-opened-\(unread)")
            app.terminate()
        }
    }

    /// On a wide screen: the glyph opens Messages in the side pane and is selected there; a
    /// second tap hides the pane.
    func testCapture2GlyphOpensThePane() throws {
        let app = launch("standard", [])
        app.go(to: server.address("/long"), heading: "Long Read")
        let glyph = app.buttons["bar.messages"].firstMatch
        XCTAssertTrue(glyph.waitFor(timeout: 20))
        pause(2)
        glyph.tap()
        pause(2)
        shot("entry-glyph-opened")
        let pane = app.descendants(matching: .any)["sidePane"].firstMatch
        // A phone's full-screen Messages takes the bar with it (its Done goes back).
        guard glyph.exists else { return }
        // Selected while Messages is on screen; a second tap goes back to the page.
        XCTAssertTrue(glyph.isSelected, "the button is selected while Messages is on screen")
        if pane.exists {
            glyph.tap()
            pause(1.5)
            XCTAssertFalse(pane.isHittable, "a second tap hides the pane")
        } else if glyph.isHittable {
            // Beside the Duo's vertical bar: the surface goes, the page's buttons come back.
            glyph.tap()
            pause(1.5)
            XCTAssertTrue(app.buttons["more"].firstMatch.waitFor(timeout: 3), "back to the page")
        }
        shot("entry-glyph-closed")
    }

    /// The side pane's picker with each section selected (the owner's "squished" titles), at the
    /// default and an accessibility text size.
    func testCapture3PickerSections() throws {
        for size in ["default", "AX3"] {
            var extra = ["-PlainSidePane", "reader"]
            if size == "AX3" { extra += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"] }
            let app = launch("standard", extra)
            let picker = app.descendants(matching: .any)["sidePane.picker"].firstMatch
            guard picker.waitFor(timeout: 20) else { app.terminate(); throw XCTSkip("no side pane here") }
            pause(2)
            for section in ["reader", "find", "history", "messages"] {
                let segment = app.buttons["sidePane.section.\(section)"].firstMatch
                XCTAssertTrue(segment.waitFor(timeout: 5))
                segment.tap()
                pause(1.2)
                XCTAssertTrue(segment.isSelected, "\(section) is selected")
                shot("picker-\(section)-\(size)")
            }
            app.terminate()
        }
    }

    /// The picker's motion for a screen recording: Reader, History, Messages, Find, then a tap
    /// mid-flight (`-PlainPaneWalk`). A shot every 0.1 s while it walks.
    func testCapture4PickerWalk() throws {
        try walk(width: "narrow")
        // Half: room for the words, so they fade out and in as the pill moves.
        try walk(width: "half")
    }

    private func walk(width: String) throws {
        let app = launch("standard", ["-PlainSidePane", "find", "-PlainSidePaneWidth", width, "-PlainPaneWalk", "3"])
        let picker = app.descendants(matching: .any)["sidePane.picker"].firstMatch
        guard picker.waitFor(timeout: 20) else { app.terminate(); throw XCTSkip("no side pane here") }
        // A screen recording on the test Mac starts on this mark (the capture job's recorder).
        FileManager.default.createFile(atPath: "/tmp/plain-entry-walk.flag", contents: Data())
        defer { try? FileManager.default.removeItem(atPath: "/tmp/plain-entry-walk.flag") }
        // The walk starts 3 s after the pane opens (itself 4 s after launch): shoot through it.
        pause(2.5)
        for index in 0..<35 {
            shot(String(format: "walk-\(width)-%02d", index))
            Thread.sleep(forTimeInterval: 0.1)
        }
        app.terminate()
    }

    /// A card in a thread beside the page: with the pane at full width it steps down to Narrow;
    /// already Narrow, the page arrives from under it. Frames before, during and after.
    func testCapture5LinkMakesWay() throws {
        let app = launch("standard", ["-PlainOpen", server.address("/long"), "-PlainMessagesOpen", "conversation:3"])
        let conversation = app.descendants(matching: .any)["chat.conversation"].firstMatch
        XCTAssertTrue(conversation.waitFor(timeout: 30))
        let expand = app.buttons["sidePane.expand"].firstMatch
        guard expand.waitFor(timeout: 5) else { app.terminate(); throw XCTSkip("no side pane here") }
        expand.tap()
        pause(1.5)
        // A screen recording on the test Mac runs while this mark is there (the job's recorder).
        FileManager.default.createFile(atPath: "/tmp/plain-entry-walk.flag", contents: Data())
        defer { try? FileManager.default.removeItem(atPath: "/tmp/plain-entry-walk.flag") }
        pause(1)
        shot("link-full-before")
        let card = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Ivy Tran")).firstMatch
        XCTAssertTrue(card.waitFor(timeout: 5), "the card is on screen")
        card.tap()
        for index in 0..<6 {
            shot("link-full-after-\(index)")
            Thread.sleep(forTimeInterval: 0.08)
        }
        pause(1.5)
        shot("link-full-settled")
        let pane = app.descendants(matching: .any)["sidePane"].firstMatch
        let window = app.windows.firstMatch.frame
        XCTAssertLessThan(pane.frame.width, window.width * 0.6, "the pane made way for the page")

        // Already Narrow: the page arrives.
        let other = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Casa Lumen")).firstMatch
        let again = other.exists ? other : card
        if again.isHittable {
            again.tap()
            for index in 0..<5 {
                shot("link-narrow-after-\(index)")
                Thread.sleep(forTimeInterval: 0.08)
            }
            pause(1.2)
            shot("link-narrow-settled")
        }
        app.terminate()
    }

    /// The phone bar with somewhere forward: on a narrow phone (the SE) no Forward in the row,
    /// and Back's long press lists the page forward after the pages back.
    func testCapture6ForwardOnANarrowPhone() throws {
        let app = launch("standard", [])
        app.go(to: server.address("/a"), heading: "Page A")
        app.go(to: server.address("/b"), heading: "Page B")
        app.go(to: server.address("/c"), heading: "Page C")
        let back = app.buttons["back"].firstMatch
        XCTAssertTrue(back.waitFor(timeout: 5))
        back.tap()
        app.waitForPage("Page B")
        pause(2)
        // Back and forward both: on a narrow phone, Back alone in the row.
        shot("forward-bar")
        back.press(forDuration: 1.0)
        pause(1.5)
        // Its long press lists the page forward after the page back.
        shot("forward-back-menu")
        app.tapOutsideOverlay()
        pause(1)
        back.tap()
        app.waitForPage("Page A")
        pause(2)
        // Nowhere back: Forward in Back's place.
        shot("forward-first")
        app.terminate()
    }

    // MARK: Helpers

    private func launch(_ scenario: String, _ extra: [String]) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", scenario] + extra
        app.launch()
        return app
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

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
