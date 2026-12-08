import XCTest

/// Browse for Me and Summarize Page through the UI, with the app's scripted model and pages
/// (`-PlainTestSummaries`: no network, no Apple Intelligence), and without a model
/// (`-PlainAIUnavailable`: the entries are left out). The pipeline itself is tested in
/// IntelligenceTests; Apple's model is checked on the device.
@MainActor
final class SummaryTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ extra: [String] = ["-PlainTestSummaries"]) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil {
            server = try startTestServer()
        }
        let app = XCUIApplication.isolated()
        app.launchArguments += extra
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
        return app
    }

    private func openPageMenu(_ app: XCUIApplication) {
        let more = app.buttons["more"]
        XCTAssertTrue(more.waitFor(timeout: 2))
        more.tap()
        XCTAssertTrue(app.buttons["menu.settings"].waitFor(timeout: 3))
    }

    /// The row shows while the text would search, fades out for an address, and opens the summary:
    /// honest progress, then the streamed answer with citations and its sources. A source opens in
    /// a new tab; Back on it brings the summary back; Done closes it.
    func testBrowseForMe() throws {
        let app = try launch()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.hasKeyboardFocus)
        let row = app.buttons["browseForMe"]
        XCTAssertFalse(row.exists, "no row for an empty field")

        field.typeText("example.com")
        XCTAssertFalse(row.waitFor(timeout: 1), "an address has nothing to browse")
        field.clearText()
        field.typeText("trail running shoes")
        XCTAssertTrue(row.waitFor(timeout: 2))
        XCTAssertEqual(row.value as? String, "trail running shoes")
        attachMainScreen("b1-row")

        row.tap()
        let screen = app.otherElements["summaryScreen"].firstMatch
        XCTAssertTrue(app.staticTexts["Browse for Me"].waitFor(timeout: 3) || screen.waitFor(timeout: 1))
        XCTAssertTrue(app.staticTexts["field-notes.example"].waitFor(timeout: 3), "the sites being read are named")
        XCTAssertFalse(app.staticTexts["youtube.com"].exists, "a video site is never read")
        // The screen settles before the shot.
        pause(0.6)
        attachMainScreen("b2-reading")

        XCTAssertTrue(app.staticTexts["The short answer"].waitFor(timeout: 15), "the summary streams in")
        attachMainScreen("b3-writing")
        let source = app.buttons["summarySource.1"]
        XCTAssertTrue(source.waitFor(timeout: 15), "the sources end the summary")
        // Each point reads with the sites it cites (VoiceOver).
        let last = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "The sources differ on timing")).firstMatch
        XCTAssertTrue(last.exists)
        XCTAssertTrue(last.label.contains("Sources: "), last.label)
        attachMainScreen("b4-done")
        app.swipeUp()
        attachMainScreen("b5-sources")
        // The title and Done stay pinned while the summary scrolls (the Duo's outer screen too).
        XCTAssertTrue(app.buttons["Done"].isHittable, "Done stays on screen")
        XCTAssertTrue(app.staticTexts["Browse for Me"].isHittable, "the title stays on screen")

        source.tap()
        XCTAssertTrue(app.buttons["addressPill"].waitFor(timeout: 5), "the source opened in a tab")
        XCTAssertFalse(app.staticTexts["The short answer"].exists)
        let back = app.buttons["back"]
        XCTAssertTrue(back.waitFor(timeout: 3))
        XCTAssertTrue(back.isEnabled, "Back returns to the summary")
        back.tap()
        XCTAssertTrue(app.staticTexts["The short answer"].waitFor(timeout: 3), "the summary came back")
        attachMainScreen("b6-back")

        app.buttons["Done"].tap()
        XCTAssertFalse(app.staticTexts["The short answer"].waitFor(timeout: 1))
    }

    /// Closing while the pages are read stops the run: the screen goes and nothing comes back.
    func testBrowseForMeCancels() throws {
        let app = try launch()
        app.textFields["searchField"].typeText("tide tables")
        let row = app.buttons["browseForMe"]
        XCTAssertTrue(row.waitFor(timeout: 2))
        row.tap()
        XCTAssertTrue(app.staticTexts["field-notes.example"].waitFor(timeout: 3))
        // A swipe down on the sheet itself: in a regular window it is a card in the middle, and a
        // swipe from the app's own frame (portrait axes on the Duo's inner screen) missed it.
        let sheet = app.otherElements["summarySheet"]
        (sheet.exists ? sheet : app.windows.firstMatch).swipeDown(velocity: .fast)
        XCTAssertFalse(app.staticTexts["field-notes.example"].waitFor(timeout: 2), "the sheet closed")
        // Proves a cancelled run shows nothing later: as long as the scripted run would take.
        pause(8)
        XCTAssertFalse(app.staticTexts["The short answer"].exists, "a cancelled run shows nothing later")
    }

    /// Summarize Page joins Find and Reader on an article, and writes from the page alone.
    func testSummarizePage() throws {
        let app = try launch()
        app.go(to: server.address("/a"), heading: "Page A")
        openPageMenu(app)
        XCTAssertFalse(app.buttons["menu.summarize"].exists, "a page with no article has nothing to summarize")
        app.tapOutsideOverlay()
        // The menu fades out; nothing on screen marks the end.
        pause(0.5)

        app.go(to: server.address("/article"), heading: "The Quiet Page")
        // Summarize waits for the page's article check, which shows nowhere before the menu opens.
        pause(1)
        openPageMenu(app)
        let summarize = app.buttons["menu.summarize"]
        XCTAssertTrue(summarize.waitFor(timeout: 3))
        attachMainScreen("p1-menu")
        summarize.tap()
        XCTAssertTrue(app.staticTexts["Summary"].waitFor(timeout: 3))
        XCTAssertTrue(app.staticTexts["The short answer"].waitFor(timeout: 15))
        XCTAssertFalse(app.buttons["summarySource.1"].waitFor(timeout: 4), "a page's own summary lists no sources")
        attachMainScreen("p2-summary")
        app.buttons["Done"].tap()
    }

    /// The Report row: only on a finished summary; its sheet shows exactly what is sent, Send waits
    /// for a reason, a failed send says so and stays for one more try, and a sent report turns the
    /// row into Reported. No network: the shell answers for the server (`-PlainAIReportFails`
    /// fails the first Send).
    func testReportSummary() throws {
        let app = try launch(["-PlainTestSummaries", "-PlainAIReportFails"])
        let field = app.textFields["searchField"]
        field.typeText("trail running shoes")
        let row = app.buttons["browseForMe"]
        XCTAssertTrue(row.waitFor(timeout: 2))
        row.tap()
        let report = app.buttons["summaryReport"]
        XCTAssertTrue(app.staticTexts["The short answer"].waitFor(timeout: 15))
        XCTAssertFalse(report.exists, "nothing to report while the summary is written")
        XCTAssertTrue(app.buttons["summarySource.1"].waitFor(timeout: 15))
        app.swipeUp()
        XCTAssertTrue(report.waitFor(timeout: 3), "the row ends a finished summary")
        attachEveryScreen("r1-row")

        report.tap()
        let query = app.descendants(matching: .any)["summaryReport.query"].firstMatch
        XCTAssertTrue(query.waitFor(timeout: 3))
        XCTAssertTrue(query.label.contains("trail running shoes"), query.label)
        XCTAssertTrue(app.descendants(matching: .any)["summaryReport.sources"].firstMatch.exists, "the cited sources are shown")
        XCTAssertTrue(app.descendants(matching: .any)["summaryReport.answer"].firstMatch.label.contains("The short answer"))
        let send = app.buttons["summaryReport.send"]
        XCTAssertFalse(send.isEnabled, "Send waits for a reason")
        pause(0.4)
        attachEveryScreen("r2-sheet")

        let reason = app.buttons["summaryReport.reason.1"]
        // The reasons sit under the preview: scroll the sheet's list (not the summary behind a
        // centered sheet on a wide screen) until the first one is on screen.
        for _ in 0..<4 where !(reason.exists && reason.isHittable) {
            query.swipeUp()
        }
        reason.tap()
        XCTAssertTrue(send.isEnabled)
        send.tap()
        // The footer sits under the reasons, below the fold on a phone.
        pause(0.8)
        reason.swipeUp()
        let failed = app.staticTexts.matching(NSPredicate(format: "label == %@", "Couldn't send the report.")).firstMatch
        XCTAssertTrue(failed.waitFor(timeout: 3), "a failed send says so and the sheet stays")
        attachEveryScreen("r3-failed")

        XCTAssertTrue(send.waitFor(timeout: 2))
        send.tap()
        XCTAssertTrue(query.waitForAbsence(timeout: 4), "a sent report closes its sheet")
        let reported = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@", "summaryReport", "Reported")).firstMatch
        XCTAssertTrue(reported.waitFor(timeout: 3), "the row says Reported")
        XCTAssertFalse(reported.isEnabled, "one report per summary")
        pause(0.5)
        attachEveryScreen("r4-reported")
    }

    /// The pinch tip in the sheet of a summary chosen from the menu (forced here: its time is
    /// after a few menu summaries).
    func testPinchTipInTheSummarySheet() throws {
        let app = try launch(["-PlainTestSummaries", "-PlainShowTip", "pinch"])
        app.go(to: server.address("/article"), heading: "The Quiet Page")
        // Summarize waits for the page's article check, which shows nowhere before the menu opens.
        pause(1)
        openPageMenu(app)
        let summarize = app.buttons["menu.summarize"]
        XCTAssertTrue(summarize.waitFor(timeout: 3))
        summarize.tap()
        XCTAssertTrue(app.staticTexts["Pinch to Summarize"].waitFor(timeout: 4))
        XCTAssertTrue(app.staticTexts["The short answer"].waitFor(timeout: 15))
        attachMainScreen("t1-pinch-tip")
    }

    /// Without the on-device model, neither entry is there, and nothing says why.
    func testEntriesLeftOutWithoutTheModel() throws {
        let app = try launch(["-PlainAIUnavailable"])
        app.textFields["searchField"].typeText("trail running shoes")
        // The rows settle first (the search row, if any), so the check below sees the full list.
        _ = app.buttons["suggestion.search.0"].waitFor(timeout: 3)
        XCTAssertFalse(app.buttons["browseForMe"].waitFor(timeout: 1))
        attachMainScreen("u1-no-row")
        app.textFields["searchField"].clearText()
        app.go(to: server.address("/article"), heading: "The Quiet Page")
        // Summarize waits for the page's article check, which shows nowhere before the menu opens.
        pause(1)
        openPageMenu(app)
        XCTAssertTrue(app.buttons["menu.reader"].waitFor(timeout: 2))
        XCTAssertFalse(app.buttons["menu.summarize"].exists)
        attachMainScreen("u2-menu")
    }

    /// Browse for Me end to end: the user's engine (Google), the live web and Apple's model (on a
    /// simulator, the Mac's). Captures only, on request (`TEST_RUNNER_PLAIN_CAPTURE=1`): it needs
    /// the network and Apple Intelligence.
    func testCaptureBrowseForMeLive() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = try launch([])
        app.textFields["searchField"].typeText("how do ocean tides work")
        let row = app.buttons["browseForMe"]
        guard row.waitFor(timeout: 5) else { throw XCTSkip("Apple Intelligence isn't available here") }
        row.tap()
        // The screen settles before the shot.
        pause(2.5)
        attachMainScreen("live1-reading")
        XCTAssertTrue(app.otherElements["summaryText"].firstMatch.waitFor(timeout: 40))
        // The screen settles before the shot.
        pause(1.5)
        attachMainScreen("live2-writing")
        XCTAssertTrue(app.otherElements["summarySources"].firstMatch.waitFor(timeout: 60))
        attachMainScreen("live3-done")
        app.swipeUp()
        attachMainScreen("live4-sources")
    }

    /// A readerable page in another language offers Translate Page, not Summarize Page: the
    /// summary would be written in that language.
    func testForeignArticleOffersTranslateNotSummarize() throws {
        let app = try launch(["-PlainTestSummaries", "-PlainTestTranslator", "-PlainTranslateHintShown", "YES"])
        app.go(to: server.address("/french-article"), heading: "La page tranquille")
        // Translate Page waits for the page's language check, which shows nowhere before the menu opens.
        pause(1.5)
        openPageMenu(app)
        XCTAssertTrue(app.buttons["menu.translate"].waitFor(timeout: 3))
        XCTAssertFalse(app.buttons["menu.summarize"].exists)
        attachMainScreen("m1-foreign-menu")
    }

}
