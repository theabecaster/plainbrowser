import XCTest

@MainActor
final class SearchSheetTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ extra: [String] = []) throws -> XCUIApplication {
        continueAfterFailure = false
        server = try startTestServer()
        let app = XCUIApplication.introSeen()
        app.launchArguments += extra
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 20))
        field.typeText(server.address("/a") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 15))
        return app
    }

    private func focus(_ app: XCUIApplication) -> XCUIElement {
        let pill = app.buttons["addressPill"]
        XCTAssertTrue(pill.waitFor(timeout: 3))
        pill.tap()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 2))
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 3))
        // The sheet at rest.
        field.waitForStableFrame()
        return field
    }

    private func waitForClosed(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let pill = app.buttons["addressPill"]
        XCTAssertTrue(pill.waitFor(timeout: 3), "the pill rests again", file: file, line: line)
        let gone = NSPredicate { _, _ in !app.keyboards.firstMatch.exists && !app.otherElements["searchCard"].exists }
        let waited = fastWait(for: [XCTNSPredicateExpectation(predicate: gone, object: nil)], timeout: 3)
        XCTAssertEqual(waited, .completed, "the sheet and the keyboard left", file: file, line: line)
        XCTAssertTrue(app.webViews.staticTexts["Page A"].exists, "the page is still there", file: file, line: line)
    }

    /// On every screen it is there, tappable and enabled exactly when its neighbour is, and nothing
    /// else offers Messages.
    func testMessagesActsAsItsNeighboursWhileTheFieldIsOpen() throws {
        server = try startTestServer()
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainMessagesDesign"]
        app.launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 20))
        field.waitForStableFrame()

        func compare(_ state: String) {
            let messages = app.buttons["bar.messages"].firstMatch
            // The vertical bar sends More to its overflow first; Tabs shares Messages' priority.
            let tabs = app.buttons["tabs"].firstMatch
            let neighbour = tabs.exists ? tabs : app.buttons["more"].firstMatch
            func face(_ element: XCUIElement) -> String {
                element.exists ? "exists hittable=\(element.isHittable) enabled=\(element.isEnabled)" : "gone"
            }
            let shown = app.buttons.matching(NSPredicate(format: "label == 'Messages'"))
                .allElementsBoundByIndex.filter { $0.identifier != "bar.messages" && $0.isHittable }
            let same = face(messages) == face(neighbour) && shown.isEmpty
            print("SAMEBAR \(state) same=\(same) messages[\(face(messages))] neighbour[\(face(neighbour))] "
                + "others=\(shown.map(\.identifier))")
            XCTAssertTrue(same, "\(state): Messages is not as its neighbour")
            attachEveryScreen("messages-\(state)")
        }
        func open() {
            app.buttons["addressPill"].tap()
            XCTAssertTrue(field.waitFor(timeout: 5))
            field.waitForStableFrame()
        }
        func close() {
            app.closeSearchSheet()
            XCTAssertTrue(app.buttons["addressPill"].waitFor(timeout: 5))
            app.buttons["addressPill"].waitForStableFrame()
        }

        compare("empty-open")
        field.typeText("abc")
        compare("empty-typed")
        close()
        compare("empty-closed")
        open()
        let opened = field.value as? String ?? ""
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: opened.count + 1))
        field.typeText(server.address("/a") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 15))
        compare("page-rest")
        open()
        compare("page-open")
        field.typeText("pag")
        compare("page-typed")
        close()
        compare("page-closed")
        // Cancelled half way: closed at once, and a short drag that springs back.
        app.buttons["addressPill"].tap()
        close()
        compare("page-cancelled-at-once")
        open()
        if app.buttons["search.close"].exists {
            let start = field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 1.6))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 40)),
                        withVelocity: 120, thenHoldForDuration: 0.3)
            field.waitForStableFrame()
            compare("page-half-drag")
        }
        close()

        app.openTabsMenu()
        let newPrivate = app.buttons["New Private Tab"].firstMatch
        XCTAssertTrue(newPrivate.waitFor(timeout: 3))
        newPrivate.tap()
        XCTAssertTrue(field.waitFor(timeout: 5), "the private tab opens with its field")
        field.waitForStableFrame()
        compare("private-empty-open")
    }

    func testTapPutsTheFieldAtTheTopWithRowsUnderIt() throws {
        let app = try launch(["-PlainSeedFavorites", "-PlainSeedHistory"])
        let rest = app.buttons["addressPill"].frame
        let field = focus(app)
        let window = app.windows.firstMatch.frame
        let card = app.otherElements["searchCard"]
        XCTAssertTrue(card.exists)
        XCTAssertLessThan(field.frame.midY, window.height * 0.4, "the field is at the top")
        XCTAssertLessThan(field.frame.minY - card.frame.minY, 40, "the field is the sheet's first thing")
        XCTAssertTrue(app.buttons["field.copy"].waitFor(timeout: 1), "Copy inside the field, on the page's address")
        let page = app.buttons["suggestion.page.0"]
        XCTAssertTrue(page.waitFor(timeout: 1), "a recent page's row")
        let favorite = app.buttons["favorite.0"]
        XCTAssertTrue(favorite.exists)
        XCTAssertGreaterThan(favorite.frame.minY, field.frame.maxY - 1, "favorites under the field")
        XCTAssertGreaterThan(page.frame.minY, favorite.frame.maxY - 1, "rows under the favorites")
        XCTAssertLessThan(page.frame.maxY, app.keyboards.firstMatch.frame.minY + 1, "rows over the keyboard")
        if rest.midY > window.height / 2 {
            // A bottom pill: the page shows above the sheet.
            XCTAssertGreaterThan(card.frame.minY, window.height * 0.1)
            XCTAssertTrue(app.buttons["search.close"].exists, "the sheet's handle")
        }
        field.typeText("pag")
        let first = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'suggestion.'")).firstMatch
        XCTAssertTrue(first.waitFor(timeout: 3))
        XCTAssertLessThan(first.frame.minY - field.frame.maxY, 80, "the best suggestion is right under the field")
    }

    /// XCUITest reads the tree VoiceOver does: the page leaves it with the sheet's opening and is
    /// back after each way out.
    func testThePageIsOutOfReachWhileTheSheetIsOpen() throws {
        let app = try launch()
        let page = app.webViews.staticTexts["Page A"]
        let pill = app.buttons["addressPill"]
        XCTAssertEqual((pill.value as? String)?.hasPrefix("Not Secure, http://"), true, "\(pill.value ?? "nil")")

        let field = focus(app)
        XCTAssertFalse(page.exists, "the page is behind the sheet")
        XCTAssertTrue(field.isHittable)
        app.buttons[app.buttons["search.close"].exists ? "search.close" : "search.cancel"].tap()
        waitForClosed(app)

        _ = focus(app)
        XCTAssertFalse(page.exists)
        leaveAppAndReturn(app)
        // Whether the sheet is still there or went with the app, the page follows it.
        let card = app.otherElements["searchCard"]
        XCTAssertTrue(waitUntil(timeout: 5) { page.exists != card.exists }, "back from the background")
        if card.exists { app.buttons[app.buttons["search.close"].exists ? "search.close" : "search.cancel"].tap() }
        XCTAssertTrue(waitUntil(timeout: 5) { page.exists }, "in reach again after the background")

        _ = focus(app)
        XCTAssertFalse(page.exists)
        field.typeText(server.address("/b") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 15), "a new page is in reach; the pill: \(pill.exists ? pill.value ?? "" : "gone")")
    }

    func testSwipeDownDismisses() throws {
        let app = try launch()
        let field = focus(app)
        try XCTSkipUnless(app.buttons["search.close"].exists, "a top bar's sheet has no swipe")
        let start = field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 1.6))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 320)), withVelocity: 900, thenHoldForDuration: 0)
        waitForClosed(app)
    }

    /// The field keeps the keyboard.
    func testShortDragSpringsBack() throws {
        let app = try launch()
        let field = focus(app)
        try XCTSkipUnless(app.buttons["search.close"].exists, "a top bar's sheet has no swipe")
        let top = field.frame.minY
        let start = field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 1.6))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 40)), withVelocity: 120, thenHoldForDuration: 0.3)
        field.waitForStableFrame()
        XCTAssertTrue(field.hasKeyboardFocus)
        XCTAssertEqual(field.frame.minY, top, accuracy: 1, "the field is back at the top")
    }

    func testTapOnThePageDismisses() throws {
        let app = try launch()
        _ = focus(app)
        let card = app.otherElements["searchCard"].frame
        let window = app.windows.firstMatch
        // Outside the card: above a sheet, beside a top bar's card.
        let point = card.minY > 60
            ? CGVector(dx: window.frame.width / 2, dy: card.minY / 2)
            : CGVector(dx: max(8, card.minX / 2), dy: window.frame.height * 0.5)
        window.coordinate(withNormalizedOffset: .zero).withOffset(point).tap()
        waitForClosed(app)
    }

    /// The sheet's handle, or Cancel beside a top bar's field.
    func testTheVisibleAffordanceDismisses() throws {
        let app = try launch()
        _ = focus(app)
        let handle = app.buttons["search.close"]
        let cancel = app.buttons["search.cancel"]
        XCTAssertTrue(handle.exists || cancel.exists, "a visible way out")
        (handle.exists ? handle : cancel).tap()
        waitForClosed(app)
    }

    /// It would sit over the rows, the closed tab's row among them.
    func testAToastLeavesWhenTheSheetOpens() throws {
        let app = try launch()
        func tabsMenu(_ item: String) {
            app.openTabsMenu()
            let action = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", item)).firstMatch
            XCTAssertTrue(action.waitFor(timeout: 3), "\"\(item)\" is not in the tabs menu")
            action.tap()
        }
        tabsMenu("New Tab")
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 3))
        field.typeText(server.address("/b") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 15))
        tabsMenu("Close Tab")
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 10))
        let toast = app.buttons["toastButton"]
        XCTAssertTrue(toast.waitFor(timeout: 3.5), "the close offers Reopen")
        _ = focus(app)
        // Never under the sheet: the toast sits above it, and the sheet's opening hides it
        // (`BrowserViewController+SearchSheet`); "not hittable" here is its fade-out, not a cover.
        let gone = NSPredicate { _, _ in !toast.exists || !toast.isHittable }
        let result = fastWait(for: [XCTNSPredicateExpectation(predicate: gone, object: nil)], timeout: 2)
        XCTAssertEqual(result, .completed, "the toast left with the sheet's opening")
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "toast-after-open"
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// The second tap takes the sheet mid-flight.
    func testReopeningMidCloseEndsOpen() throws {
        let app = try launch()
        let field = focus(app)
        let handle = app.buttons["search.close"]
        try XCTSkipUnless(handle.exists, "a top bar's field does not move")
        handle.tap()
        app.buttons["addressPill"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 3))
        field.waitForStableFrame()
        XCTAssertTrue(field.hasKeyboardFocus)
        XCTAssertLessThan(field.frame.midY, app.windows.firstMatch.frame.height * 0.4)
        XCTAssertTrue(app.otherElements["searchCard"].exists)
    }

    /// Armed while empty, Return browses; and the row under the field while typing. Over a page the
    /// field opens on its address with Copy; the options come back once it is cleared.
    func testBrowseForMeIsReachableFromTheField() throws {
        let app = try launch(["-PlainTestSummaries"])
        let field = focus(app)
        let option = app.buttons["field.browse"]
        XCTAssertTrue(app.buttons["field.copy"].exists, "the page's address, untouched: Copy")
        XCTAssertFalse(option.exists)
        field.typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertTrue(option.waitFor(timeout: 2), "Browse for Me in the emptied field")
        field.typeText("trail shoes")
        let row = app.buttons["browseForMe"]
        XCTAssertTrue(row.waitFor(timeout: 2), "the row under the field while typing")
        XCTAssertLessThan(row.frame.minY - field.frame.maxY, 30)
        XCTAssertFalse(option.exists, "typing swaps the options for the clear button")
        field.clearText()
        XCTAssertTrue(option.waitFor(timeout: 2))
        option.tap()
        XCTAssertEqual(option.value as? String, "On")
        field.typeText("trail shoes\n")
        XCTAssertTrue(app.staticTexts["Browse for Me"].waitFor(timeout: 5), "Return browsed")
    }

    /// A scripted phrase here.
    func testMicrophoneDictatesIntoTheField() throws {
        let app = try launch(["-PlainTestDictation"])
        let field = focus(app)
        // The page's address is selected: clearing it brings the microphone back.
        field.typeText(XCUIKeyboardKey.delete.rawValue)
        let mic = app.buttons["field.mic"]
        XCTAssertTrue(mic.waitFor(timeout: 2))
        mic.tap()
        let heard = NSPredicate { _, _ in (field.value as? String) == "plain browser" }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: heard, object: nil)], timeout: 3), .completed)
        XCTAssertTrue(field.hasKeyboardFocus)
    }

    /// iOS says no to on-device speech at launch and as the field closes, and yes in the middle of
    /// the next opening: the microphone shows once the field is at rest, without closing it. (The
    /// app itself stops if it shows while the field moves.) Here and not in a package test, whose
    /// window gets no frames, so a motion never ends by itself there.
    func testAYesDuringTheOpeningShowsTheMicrophone() throws {
        continueAfterFailure = false
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainTestDictation", "-PlainTestDictationLate"]
        app.launch()
        let field = app.textFields["searchField"], mic = app.buttons["field.mic"]
        XCTAssertTrue(field.waitFor(timeout: 20))
        field.waitForStableFrame()
        XCTAssertFalse(mic.exists, "iOS said no")
        app.closeSearchSheet()
        let pill = app.buttons["addressPill"]
        XCTAssertTrue(pill.waitFor(timeout: 5))
        pill.waitForStableFrame()
        pill.tap()
        XCTAssertTrue(field.waitFor(timeout: 5))
        XCTAssertTrue(mic.waitFor(timeout: 10), "the microphone shows in the field that was opening")
        XCTAssertTrue(mic.isHittable)
        XCTAssertTrue(field.hasKeyboardFocus, "the field never closed")
        attachEveryScreen("late-yes")
    }

    /// From the row, and from the armed binoculars with Return: dictation ends, and the words heard
    /// are the question.
    func testBrowseForMeWhileDictating() throws {
        executionTimeAllowance = 300
        for armed in [false, true] {
            let name = armed ? "armed" : "row"
            let app = try launch(["-PlainTestDictation", "-PlainTestDictationKeepsListening", "-PlainTestSummaries"])
            let field = focus(app)
            field.typeText(XCUIKeyboardKey.delete.rawValue)
            let mic = app.buttons["field.mic"]
            XCTAssertTrue(mic.waitFor(timeout: 2))
            let browse = app.buttons["field.browse"]
            let places = [mic.frame, browse.frame]
            if armed { browse.tap() }
            mic.tap()
            let row = app.buttons["browseForMe"]
            XCTAssertTrue(row.waitFor(timeout: 3), name)
            XCTAssertEqual(row.value as? String, "plain browser", name)
            XCTAssertEqual(mic.label, "Stop Dictation", "\(name): still listening")
            XCTAssertEqual([mic.frame, browse.frame], places, "\(name): both options keep their places while it listens")
            // With a run that is 20 s old: a pause after words ends nothing.
            if !armed {
                let ended = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in mic.label != "Stop Dictation" }, object: nil)
                XCTAssertEqual(fastWait(for: [ended], timeout: 20), .timedOut, "a pause ended dictation")
                XCTAssertEqual(field.value as? String, "plain browser")
            }
            dictateShot("browse-\(name)-listening")
            if armed { field.typeText("\n") } else { row.tap() }
            XCTAssertTrue(app.staticTexts["field-notes.example"].waitFor(timeout: 5), "\(name): the sites being read are named")
            XCTAssertTrue(app.staticTexts["plain browser"].exists, "\(name): the words heard are the question")
            dictateShot("browse-\(name)-reading")
            XCTAssertTrue(app.buttons["summarySource.1"].waitFor(timeout: 25), "\(name): the summary is finished")
            dictateShot("browse-\(name)-done")
            app.terminate()
        }
    }

    /// The microphone moves once at 8 s, and dictation ends in sight at 30 s, at the real times.
    /// Typing ends a run at once.
    func testSilentDictationIsNudgedAndEnds() throws {
        executionTimeAllowance = 300
        let app = try launch(["-PlainTestDictation", "-PlainTestDictationSilent"])
        let field = focus(app)
        field.typeText(XCUIKeyboardKey.delete.rawValue)
        let mic = app.buttons["field.mic"]
        XCTAssertTrue(mic.waitFor(timeout: 2))
        mic.tap()
        let start = Date()
        print("DICTATE-SILENT tapped \(start.timeIntervalSince1970)")
        let listening = NSPredicate { _, _ in mic.label == "Stop Dictation" }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: listening, object: nil)], timeout: 3), .completed)
        let resting = NSPredicate { _, _ in mic.label == "Dictate" }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: resting, object: nil)], timeout: 45), .completed, "it never ended")
        XCTAssertGreaterThan(Date().timeIntervalSince(start), 28, "it ended before 30 s")
        XCTAssertTrue(field.hasKeyboardFocus, "the field stays open")
        dictateShot("silent-ended")
        mic.tap()
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: listening, object: nil)], timeout: 3), .completed)
        field.typeText("a")
        XCTAssertTrue(mic.waitForNonExistence(timeout: 3), "typing ends it")
        XCTAssertEqual(field.value as? String, "a")
        field.typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertTrue(mic.waitFor(timeout: 3))
        mic.tap()
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: listening, object: nil)], timeout: 3), .completed)
        field.typeText("\n")
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: resting, object: nil)], timeout: 3), .completed, "Return ends it")
    }

    /// With a switch off, or a recogniser that gives up at once: one line says why, at every tap,
    /// and the field stays open.
    func testMicrophoneSaysWhyItCannotListen() throws {
        // Five launches: more than the default two minutes on a loaded Mac.
        executionTimeAllowance = 300
        let cases: [(name: String, arguments: [String], line: String, button: Bool)] = [
            ("mic-off", ["-PlainSystemAccess", "microphone=denied"], "Microphone is off for Plain", true),
            ("speech-off", ["-PlainSystemAccess", "speech=denied"], "Speech recognition is off for Plain", true),
            ("both-off", ["-PlainSystemAccess", "microphone=denied,speech=denied"], "Mic and speech recognition are off for Plain", true),
            ("dictation-off", ["-PlainTestDictationFails", "201"], "Dictation is off. Tap the mic on the keyboard to turn it on.", false),
            ("unavailable", ["-PlainTestDictationFails", "300"], "Dictation isn't available right now", false),
        ]
        for (name, arguments, line, button) in cases {
            let app = try launch(["-PlainTestDictation"] + arguments)
            let field = focus(app)
            // The keyboard's own key: on some Macs the simulator puts its keyboard away after a typed
            // one, and brings it back at the next tap.
            app.keyboards.keys["delete"].firstMatch.tap()
            let mic = app.buttons["field.mic"]
            XCTAssertTrue(mic.waitFor(timeout: 2))
            // One line points at the keyboard's microphone; without a keyboard it is another one
            // (`FieldDictationTests`).
            XCTAssertTrue(app.keyboards.firstMatch.exists, "\(name): the keyboard is up")
            mic.tap()
            let toast = app.staticTexts[line]
            XCTAssertTrue(toast.waitFor(timeout: 3), "\(name): nothing said why")
            dictateShot(name)
            XCTAssertEqual(app.buttons["toastButton"].isHittable, button, name)
            XCTAssertTrue(toast.isHittable, "\(name): the line is covered")
            XCTAssertTrue(field.hasKeyboardFocus, "\(name): the field stays open")
            app.terminate()
        }
    }

    /// The field closes under the system's own question, and Allow still dictates into it, with no
    /// second tap.
    func testTheFirstAllowDictates() throws {
        XCUIApplication.introSeen().resetAuthorizationStatus(for: .microphone)
        let launched = try launch(["-PlainTestDictation", "-PlainTestDictationAsks"])
        let field = focus(launched)
        field.typeText(XCUIKeyboardKey.delete.rawValue)
        let mic = launched.buttons["field.mic"]
        XCTAssertTrue(mic.waitFor(timeout: 2))
        mic.tap()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"].firstMatch
        XCTAssertTrue(allow.waitFor(timeout: 10), "the system did not ask")
        XCTAssertTrue(launched.keyboards.firstMatch.waitForNonExistence(timeout: 5), "the field closes under the question")
        dictateShot("first-question")
        allow.tap()
        // Speech recognition comes first and the microphone after it; a simulator already asked
        // about speech has the one question.
        if launched.wait(for: .runningForeground, timeout: 1), allow.waitFor(timeout: 3) { allow.tap() }
        let heard = NSPredicate { _, _ in (field.value as? String) == "plain browser" }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: heard, object: nil)], timeout: 6), .completed)
        XCTAssertTrue(field.hasKeyboardFocus)
        dictateShot("first-allow")
    }

    private func dictateShot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "dictate-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// The field stays on screen at the top, inside its card, and turning back restores it.
    func testRotationWhileOpenLaysOutAgain() throws {
        try skipIfDuoRotation()
        let app = try launch()
        let field = focus(app)
        addTeardownBlock { XCUIDevice.shared.orientation = .portrait }
        for orientation in [UIDeviceOrientation.landscapeLeft, .portrait] {
            XCUIDevice.shared.orientation = orientation
            app.otherElements["searchCard"].waitForStableFrame()
            let window = app.windows.firstMatch.frame
            let card = app.otherElements["searchCard"].frame
            XCTAssertTrue(field.hasKeyboardFocus, "the field keeps the keyboard")
            XCTAssertTrue(window.insetBy(dx: -1, dy: -1).contains(field.frame), "the field is on screen: \(field.frame) in \(window)")
            XCTAssertTrue(card.insetBy(dx: -1, dy: -1).contains(field.frame), "the field is in its card: \(field.frame) in \(card)")
            XCTAssertLessThan(field.frame.minY, window.height * 0.45)
        }
    }
}
