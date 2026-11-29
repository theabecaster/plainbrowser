import XCTest

/// Translate Page, Print and Save as PDF, and cookie banners, through the page menu. The engine
/// side is tested in WebEngineTests (TranslationTests, PageExportTests) and ContentBlockingTests
/// (CookieBannerTests). Apple's Translation framework doesn't run in the simulator, so the app
/// uses its test translator here (`-PlainTestTranslator`), which knows `/french`'s sentences.
@MainActor
final class PageFeatureTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ extra: [String] = []) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil {
            server = try TestServer()
            try server.start()
            addTeardownBlock { [server] in server?.stop() }
        }
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainTestTranslator", "-PlainTranslateHintShown", "YES"] + extra
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitForExistence(timeout: 5))
        return app
    }

    private func go(_ app: XCUIApplication, to path: String, heading: String) {
        let field = app.textFields["searchField"]
        if !(field.exists && field.hasKeyboardFocus) {
            app.buttons["addressPill"].tap()
            XCTAssertTrue(field.waitForExistence(timeout: 2))
        }
        field.typeText(server.address(path) + "\n")
        XCTAssertTrue(app.webViews.staticTexts[heading].waitForExistence(timeout: 10), "page \"\(heading)\" did not show")
    }

    private func openPageMenu(_ app: XCUIApplication) {
        let more = app.buttons["more"]
        XCTAssertTrue(more.waitForExistence(timeout: 2))
        more.tap()
        XCTAssertTrue(app.buttons["menu.settings"].waitForExistence(timeout: 3))
    }

    private func closeMenu(_ app: XCUIApplication) {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)).tap()
        Thread.sleep(forTimeInterval: 0.5)
    }

    func testTranslatePageAndShowOriginal() throws {
        let app = try launch()
        go(app, to: "/a", heading: "Page A")
        openPageMenu(app)
        XCTAssertFalse(app.buttons["menu.translate"].waitForExistence(timeout: 1), "a page the user reads is not offered")
        closeMenu(app)

        go(app, to: "/french", heading: "Le marché du samedi")
        Thread.sleep(forTimeInterval: 1)
        openPageMenu(app)
        let translate = app.buttons["menu.translate"]
        XCTAssertTrue(translate.waitForExistence(timeout: 3), "a French page offers Translate Page")
        XCTAssertTrue(translate.label.hasPrefix("Translate Page"), translate.label)
        // The tile keeps its language pair, as a second caption line (state rules §4).
        XCTAssertTrue(translate.label.hasSuffix("French to English"), translate.label)
        shot("t1-menu-translate")
        translate.tap()
        XCTAssertTrue(app.webViews.staticTexts["The Saturday market"].waitForExistence(timeout: 10), "the page is translated")
        XCTAssertTrue(app.webViews.links["Read more"].exists, "links keep working, translated")
        Thread.sleep(forTimeInterval: 0.8)
        shot("t2-translated")

        openPageMenu(app)
        let original = app.buttons["menu.translate"]
        XCTAssertTrue(original.waitForExistence(timeout: 3))
        XCTAssertTrue(original.label.hasPrefix("Show Original"), original.label)
        shot("t3-menu-show-original")
        original.tap()
        XCTAssertTrue(app.webViews.staticTexts["Le marché du samedi"].waitForExistence(timeout: 5), "the original is back")
        Thread.sleep(forTimeInterval: 0.5)
        shot("t4-original")
    }

    /// Under the reader, Translate Page translates the article the user reads (and the page
    /// under it); Show Original brings both back. Hiding the reader shows the page translated.
    func testTranslateInTheReader() throws {
        let app = try launch()
        go(app, to: "/french-article", heading: "La page tranquille")
        // Show Reader waits for the article check, Translate Page for the language check.
        Thread.sleep(forTimeInterval: 2)
        openPageMenu(app)
        let reader = app.buttons["menu.reader"]
        XCTAssertTrue(reader.waitForExistence(timeout: 3))
        reader.tap()
        let readerView = app.webViews["readerView"]
        XCTAssertTrue(readerView.waitForExistence(timeout: 5))
        let paragraph = readerView.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Paragraphe 1 '")).firstMatch
        XCTAssertTrue(paragraph.waitForExistence(timeout: 5), "the reader shows the article")
        Thread.sleep(forTimeInterval: 0.6)

        openPageMenu(app)
        let translate = app.buttons["menu.translate"]
        XCTAssertTrue(translate.waitForExistence(timeout: 3), "Translate Page is offered under the reader")
        XCTAssertTrue(translate.label.hasPrefix("Translate Page"), translate.label)
        shot("r1-reader-menu-translate")
        translate.tap()
        let translated = readerView.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '[EN] Paragraphe 1 '")).firstMatch
        XCTAssertTrue(translated.waitForExistence(timeout: 10), "the reader's article is translated")
        Thread.sleep(forTimeInterval: 0.8)
        shot("r2-reader-translated")

        openPageMenu(app)
        let original = app.buttons["menu.translate"]
        XCTAssertTrue(original.waitForExistence(timeout: 3))
        XCTAssertTrue(original.label.hasPrefix("Show Original"), original.label)
        shot("r3-reader-menu-show-original")
        original.tap()
        XCTAssertTrue(paragraph.waitForExistence(timeout: 5), "the reader's original is back")
        XCTAssertFalse(translated.exists)
    }

    func testForeignPageHintShowsOnce() throws {
        let app = try launch(["-PlainTranslateHintShown", "NO"])
        go(app, to: "/french", heading: "Le marché du samedi")
        let button = app.buttons["Translate"]
        XCTAssertTrue(button.waitForExistence(timeout: 5), "the one quiet hint offers Translate")
        // The toast leaves after a few seconds: tap first, look after.
        shot("t5-hint")
        button.tap()
        XCTAssertTrue(app.webViews.staticTexts["The Saturday market"].waitForExistence(timeout: 10))
    }

    /// Print and Save as PDF are in the share sheet (Safari's and Chrome's place), not the page menu.
    func testPrintAndSaveAsPDF() throws {
        let app = try launch()
        go(app, to: "/article", heading: "The Quiet Page")
        openPageMenu(app)
        XCTAssertFalse(app.buttons["menu.print"].exists, "Print is in the share sheet")
        XCTAssertFalse(app.buttons["menu.saveAsPDF"].exists, "Save as PDF is in the share sheet")
        XCTAssertTrue(app.buttons["menu.find"].exists)
        closeMenu(app)

        openShareSheet(app)
        let print = shareActivity(app, "Print")
        XCTAssertTrue(print.waitForExistence(timeout: 5), "the share sheet offers Print")
        XCTAssertTrue(shareActivity(app, "Save as PDF").exists, "the share sheet offers Save as PDF")
        shot("p1-share-export")
        print.tap()
        // The system print sheet: a preview with its Print button.
        let printButton = app.buttons.matching(NSPredicate(format: "label == 'Print'")).firstMatch
        XCTAssertTrue(printButton.waitForExistence(timeout: 10), "the print sheet shows")
        Thread.sleep(forTimeInterval: 1.5)
        shot("p2-print-sheet")
        let cancel = app.buttons.matching(NSPredicate(format: "label == 'Cancel' OR label == 'Close'")).firstMatch
        if cancel.exists { cancel.tap() } else { app.swipeDown(velocity: .fast) }
        Thread.sleep(forTimeInterval: 1)

        openShareSheet(app)
        let save = shareActivity(app, "Save as PDF")
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        save.tap()
        // The share sheet with the PDF: Save to Files is one of its actions.
        let files = app.cells.matching(NSPredicate(format: "label CONTAINS 'Save to Files'")).firstMatch
        XCTAssertTrue(files.waitForExistence(timeout: 10), "the share sheet offers the PDF")
        Thread.sleep(forTimeInterval: 1)
        shot("p3-pdf-share")
    }

    /// The page menu fits the screen without scrolling on its tallest page: a readerable article
    /// in a language the user doesn't read, with a closed tab to reopen (the tabs items as a row).
    func testPageMenuFitsTheScreen() throws {
        let app = try launch()
        go(app, to: "/a", heading: "Page A")
        let tabs = app.buttons["tabs"]
        XCTAssertTrue(tabs.waitForExistence(timeout: 2))
        tabs.press(forDuration: 1.0)
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'New Tab'")).firstMatch.tap()
        go(app, to: "/b", heading: "Page B")
        tabs.press(forDuration: 1.0)
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Close Tab'")).firstMatch.tap()
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitForExistence(timeout: 5))
        go(app, to: "/french-article", heading: "La page tranquille")
        // Show Reader waits for the article check, Translate Page for the language check.
        Thread.sleep(forTimeInterval: 2)
        openPageMenu(app)
        let ids = ["pageSheet.address", "menu.copyLink", "menu.reload", "menu.find", "menu.reader", "menu.translate",
                   "menu.share", "menu.zoomIn", "menu.favorite", "menu.readLater", "menu.siteSettings", "more.newPrivateTab", "more.reopenClosedTab",
                   "menu.history", "menu.readingList", "menu.editFavorites", "menu.settings"]
        for id in ids {
            XCTAssertTrue(app.buttons[id].waitForExistence(timeout: 3), "\(id) is in the page sheet")
        }
        Thread.sleep(forTimeInterval: 0.6)
        shot("m1-menu-tallest")
        // Every item on screen at once, without scrolling the sheet.
        let window = app.windows.firstMatch.frame
        for id in ids {
            let item = app.buttons[id]
            XCTAssertTrue(item.isHittable, "\(id) shows without scrolling")
            XCTAssertTrue(window.insetBy(dx: -1, dy: -1).contains(item.frame), "\(id) is on screen: \(item.frame) in \(window)")
        }
    }

    private func openShareSheet(_ app: XCUIApplication) {
        openPageMenu(app)
        let share = app.buttons["menu.share"]
        XCTAssertTrue(share.waitForExistence(timeout: 2))
        share.tap()
    }

    /// A share sheet action, by its title.
    private func shareActivity(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        app.cells.matching(NSPredicate(format: "label == %@", title)).firstMatch
    }

    func testCookieBannerIsAnsweredAndTheSiteCanTurnItOff() throws {
        let app = try launch()
        go(app, to: "/consent", heading: "Fresh bread, every morning.")
        // Rejected by the engine, or hidden by the cookie list: either way the banner is gone and
        // nothing was accepted.
        let accept = app.webViews.buttons["Accept All"]
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: accept)
        XCTAssertEqual(XCTWaiter().wait(for: [gone], timeout: 10), .completed, "the cookie banner is gone")
        XCTAssertFalse(app.webViews.staticTexts["Cookies accepted"].exists)
        Thread.sleep(forTimeInterval: 0.5)
        shot("c1-banner-gone")

        openPageMenu(app)
        let site = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Site Settings'")).firstMatch
        XCTAssertTrue(site.waitForExistence(timeout: 2))
        site.tap()
        let toggle = app.buttons["menu.cookieBanners"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 2))
        XCTAssertEqual(toggle.label, "Cookie Banner Blocking")
        XCTAssertTrue(toggle.isSelected, "checked: on for the site")
        shot("c2-site-settings")
        toggle.tap()
        Thread.sleep(forTimeInterval: 1.5)
        openPageMenu(app)
        site.tap()
        XCTAssertTrue(app.buttons["menu.cookieBanners"].waitForExistence(timeout: 2))
        XCTAssertEqual(app.buttons["menu.cookieBanners"].label, "Cookie Banner Blocking")
        XCTAssertFalse(app.buttons["menu.cookieBanners"].isSelected, "off, remembered for the site")
        closeMenu(app)
    }

    /// The reader and Translate for screenshots (`TEST_RUNNER_PLAIN_CAPTURE=1`, the matrix sets
    /// it): an article in the reader, a French article's page sheet (the tile's language pair),
    /// the reader translated, and on a regular width (the Duo's inner screen) the side pane's
    /// reader at its narrow width and at Full Width.
    func testCaptureReader() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        var app = try launch()
        // The side pane's reader first, where the screen has room for the pane (its own launch).
        go(app, to: "/article", heading: "The Quiet Page")
        Thread.sleep(forTimeInterval: 1.5)
        openPageMenu(app)
        let sidePane = app.buttons["menu.sidePane"]
        if sidePane.waitForExistence(timeout: 2) {
            sidePane.tap()
            let picker = app.segmentedControls["sidePane.picker"]
            XCTAssertTrue(picker.waitForExistence(timeout: 3))
            picker.buttons.element(boundBy: 0).tap()
            XCTAssertTrue(app.webViews["sidePane.readerView"].waitForExistence(timeout: 10))
            Thread.sleep(forTimeInterval: 1.2)
            shot("pane-reader")
            let full = app.buttons.matching(NSPredicate(format: "label == 'Full Width'")).firstMatch
            if full.waitForExistence(timeout: 2) {
                full.tap()
                Thread.sleep(forTimeInterval: 1.2)
                shot("pane-reader-full-width")
            }
            app.terminate()
            app = try launch()
            go(app, to: "/article", heading: "The Quiet Page")
            Thread.sleep(forTimeInterval: 1.5)
        } else {
            closeMenu(app)
        }

        // Captures, not checks (testTranslateInTheReader checks these): on the inner screen
        // XCUITest can wait on the app's idle past a step's timeout.
        openPageMenu(app)
        app.buttons["menu.reader"].tap()
        let readerView = app.webViews["readerView"]
        if readerView.waitForExistence(timeout: 10) {
            Thread.sleep(forTimeInterval: 1)
            shot("reader-article")
        }

        go(app, to: "/french-article", heading: "La page tranquille")
        Thread.sleep(forTimeInterval: 2)
        openPageMenu(app)
        XCTAssertTrue(app.buttons["menu.translate"].waitForExistence(timeout: 3))
        Thread.sleep(forTimeInterval: 0.6)
        shot("sheet-translate-pair")
        app.buttons["menu.reader"].tap()
        let translated = readerView.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '[EN] '")).firstMatch
        if readerView.waitForExistence(timeout: 10) {
            Thread.sleep(forTimeInterval: 0.8)
            openPageMenu(app)
            XCTAssertTrue(app.buttons["menu.translate"].waitForExistence(timeout: 3))
            Thread.sleep(forTimeInterval: 0.6)
            shot("reader-sheet-translate")
            app.buttons["menu.translate"].tap()
            if translated.waitForExistence(timeout: 10) {
                Thread.sleep(forTimeInterval: 0.8)
                shot("reader-translated")
            }
            openPageMenu(app)
            app.buttons["menu.translate"].tap()
            Thread.sleep(forTimeInterval: 0.5)
            openPageMenu(app)
            app.buttons["menu.reader"].tap()
            Thread.sleep(forTimeInterval: 0.8)
        } else {
            closeMenu(app)
        }
    }

    /// Every screen (the Duo has two, and the one that is off is black); the matrix keeps the one
    /// that shows something.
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
}
