import XCTest

/// Through the page menu. The engine side is tested in WebEngineTests (TranslationTests,
/// PageExportTests) and ContentBlockingTests (CookieBannerTests). Apple's Translation framework
/// doesn't run in the simulator, so the app uses its test translator here (`-PlainTestTranslator`),
/// which knows `/french`'s sentences.
@MainActor
final class PageFeatureTests: XCTestCase {
    private var server: TestServer!

    /// `hintShown`: the one quiet Translate hint counts as shown already (every test but the
    /// hint's own). Without the argument the run's fresh defaults decide, as on a new install.
    private func launch(_ extra: [String] = [], hintShown: Bool = true) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil {
            server = try startTestServer()
        }
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainTestTranslator"] + (hintShown ? ["-PlainTranslateHintShown", "YES"] : []) + extra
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

    private func closeMenu(_ app: XCUIApplication) {
        app.tapOutsideOverlay()
        // The menu fades out; nothing on screen marks the end
        pause(0.5)
    }

    func testTranslatePageAndShowOriginal() throws {
        let app = try launch()
        app.go(to: server.address("/a"), heading: "Page A")
        openPageMenu(app)
        XCTAssertFalse(app.buttons["menu.translate"].waitFor(timeout: 1), "a page the user reads is not offered")
        closeMenu(app)

        app.go(to: server.address("/french"), heading: "Le marché du samedi")
        // Translate Page waits for the page's language check, which shows nowhere before the menu opens
        pause(1)
        openPageMenu(app)
        let translate = app.buttons["menu.translate"]
        XCTAssertTrue(translate.waitFor(timeout: 3), "a French page offers Translate Page")
        XCTAssertTrue(translate.label.hasPrefix("Translate Page"), translate.label)
        // The tile keeps its language pair, as a second caption line (docs/state-rules.md §4).
        XCTAssertTrue(translate.label.hasSuffix("French to English"), translate.label)
        attachEveryScreen("t1-menu-translate")
        translate.tap()
        XCTAssertTrue(app.webViews.staticTexts["The Saturday market"].waitFor(timeout: 10), "the page is translated")
        XCTAssertTrue(app.webViews.links["Read more"].exists, "links keep working, translated")
        // The screen settles before the shot
        pause(0.8)
        attachEveryScreen("t2-translated")

        openPageMenu(app)
        let original = app.buttons["menu.translate"]
        XCTAssertTrue(original.waitFor(timeout: 3))
        XCTAssertTrue(original.label.hasPrefix("Show Original"), original.label)
        attachEveryScreen("t3-menu-show-original")
        original.tap()
        XCTAssertTrue(app.webViews.staticTexts["Le marché du samedi"].waitFor(timeout: 5), "the original is back")
        // The screen settles before the shot
        pause(0.5)
        attachEveryScreen("t4-original")
    }

    /// The article the user reads is translated, and the page under it; Show Original brings both
    /// back. Hiding the reader shows the page translated.
    func testTranslateInTheReader() throws {
        let app = try launch()
        app.go(to: server.address("/french-article"), heading: "La page tranquille")
        // Show Reader waits for the article check, Translate Page for the language check.
        pause(2)
        openPageMenu(app)
        let reader = app.buttons["menu.reader"]
        XCTAssertTrue(reader.waitFor(timeout: 3))
        reader.tap()
        let readerView = app.webViews["readerView"]
        XCTAssertTrue(readerView.waitFor(timeout: 5))
        let paragraph = readerView.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Paragraphe 1 '")).firstMatch
        XCTAssertTrue(paragraph.waitFor(timeout: 5), "the reader shows the article")
        // Translate Page waits for the reader's language check, which shows nowhere before the menu opens
        pause(0.6)

        openPageMenu(app)
        let translate = app.buttons["menu.translate"]
        XCTAssertTrue(translate.waitFor(timeout: 3), "Translate Page is offered under the reader")
        XCTAssertTrue(translate.label.hasPrefix("Translate Page"), translate.label)
        attachEveryScreen("r1-reader-menu-translate")
        translate.tap()
        let translated = readerView.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '[EN] Paragraphe 1 '")).firstMatch
        XCTAssertTrue(translated.waitFor(timeout: 10), "the reader's article is translated")
        // The screen settles before the shot
        pause(0.8)
        attachEveryScreen("r2-reader-translated")

        openPageMenu(app)
        let original = app.buttons["menu.translate"]
        XCTAssertTrue(original.waitFor(timeout: 3))
        XCTAssertTrue(original.label.hasPrefix("Show Original"), original.label)
        attachEveryScreen("r3-reader-menu-show-original")
        original.tap()
        XCTAssertTrue(paragraph.waitFor(timeout: 5), "the reader's original is back")
        XCTAssertFalse(translated.exists)
    }

    func testForeignPageHintShowsOnce() throws {
        // No hint argument: the run's fresh defaults, as on a new install (an argument would pin
        // the flag for the whole run, and the hint could never count as shown).
        let app = try launch(hintShown: false)
        app.go(to: server.address("/french"), heading: "Le marché du samedi")
        let button = app.buttons["Translate"]
        XCTAssertTrue(button.waitFor(timeout: 5), "the one quiet hint offers Translate")
        // The toast leaves after a few seconds: tap first, look after.
        attachEveryScreen("t5-hint")
        button.tap()
        XCTAssertTrue(app.webViews.staticTexts["The Saturday market"].waitFor(timeout: 10))
        // Once: another page in a language the user doesn't read gets no hint.
        // The page may come translated already (the test translator marks it "[EN] …"): either.
        app.submit(server.address("/french-article"))
        let heading = app.webViews.staticTexts.matching(NSPredicate(format: "label CONTAINS 'La page tranquille'")).firstMatch
        XCTAssertTrue(heading.waitFor(timeout: 15), "the second French page showed")
        XCTAssertFalse(button.waitFor(timeout: 4), "the hint shows only the first time")
    }

    /// In the share sheet, not the page menu.
    func testPrintAndSaveAsPDF() throws {
        let app = try launch()
        app.go(to: server.address("/article"), heading: "The Quiet Page")
        openPageMenu(app)
        XCTAssertTrue(app.buttons["menu.find"].exists)
        closeMenu(app)

        openShareSheet(app)
        let print = shareActivity(app, "Print")
        XCTAssertTrue(print.waitFor(timeout: 5), "the share sheet offers Print")
        XCTAssertTrue(shareActivity(app, "Save as PDF").exists, "the share sheet offers Save as PDF")
        attachEveryScreen("p1-share-export")
        print.tap()
        // The system print sheet: a preview with its Print button.
        let printButton = app.buttons.matching(NSPredicate(format: "label == 'Print'")).firstMatch
        XCTAssertTrue(printButton.waitFor(timeout: 10), "the print sheet shows")
        // The screen settles before the shot
        pause(1.5)
        attachEveryScreen("p2-print-sheet")
        let cancel = app.buttons.matching(NSPredicate(format: "label == 'Cancel' OR label == 'Close'")).firstMatch
        if cancel.exists { cancel.tap() } else { app.swipeDown(velocity: .fast) }
        _ = printButton.waitForAbsence(timeout: 3)

        openShareSheet(app)
        let save = shareActivity(app, "Save as PDF")
        XCTAssertTrue(save.waitFor(timeout: 5))
        save.tap()
        // The share sheet with the PDF: Save to Files is one of its actions.
        let files = app.cells.matching(NSPredicate(format: "label CONTAINS 'Save to Files'")).firstMatch
        XCTAssertTrue(files.waitFor(timeout: 10), "the share sheet offers the PDF")
        // The screen settles before the shot
        pause(1)
        attachEveryScreen("p3-pdf-share")
    }

    /// Without scrolling, on its tallest everyday page: a readerable article in a language the user
    /// doesn't read, with a closed tab.
    func testPageMenuFitsTheScreen() throws {
        let app = try launch()
        app.go(to: server.address("/a"), heading: "Page A")
        app.openTabsMenu()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'New Tab'")).firstMatch.tap()
        app.go(to: server.address("/b"), heading: "Page B")
        app.openTabsMenu()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Close Tab'")).firstMatch.tap()
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 5))
        app.go(to: server.address("/french-article"), heading: "La page tranquille")
        // Show Reader waits for the article check, Translate Page for the language check.
        pause(2)
        openPageMenu(app)
        let ids = ["pageSheet.address", "menu.copyLink", "menu.reload", "menu.find", "menu.reader", "menu.translate",
                   "menu.share", "menu.favorite", "menu.readLater", "menu.siteSettings",
                   "menu.history", "menu.readingList", "menu.editFavorites", "menu.settings"]
        for id in ids {
            XCTAssertTrue(app.buttons[id].waitFor(timeout: 3), "\(id) is in the page sheet")
        }
        // The sheet settles before the shot and the frame checks
        pause(0.6)
        attachEveryScreen("m1-menu-tallest")
        // Every item on screen at once, without scrolling the sheet.
        let window = app.windows.firstMatch.frame
        for id in ids {
            let item = app.buttons[id]
            XCTAssertTrue(item.isHittable, "\(id) shows without scrolling")
            XCTAssertTrue(window.insetBy(dx: -1, dy: -1).contains(item.frame), "\(id) is on screen: \(item.frame) in \(window)")
        }
    }

    /// A step keeps the menu open and shows the new size, and the next opening of the sheet shows
    /// it too (docs/decisions.md, "The page sheet, simplified").
    func testZoomInSiteSettingsStaysOpenAndShowsTheSize() throws {
        let app = try launch()
        app.go(to: server.address("/a"), heading: "Page A")
        app.openSiteSettings()
        let zoomIn = app.buttons["menu.zoomIn"]
        XCTAssertTrue(zoomIn.waitFor(timeout: 3), "Zoom is in Site Settings")
        let percent = app.buttons["menu.zoomReset"]
        XCTAssertEqual(percent.label, "Zoom, 100%")
        zoomIn.tap()
        // The first step's size is FixedChoices.pageZoomSteps' (115%): any size but 100% is the answer.
        let grown = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS 'Actual Size'"), object: percent)
        XCTAssertEqual(fastWait(for: [grown], timeout: 3), .completed, "the menu shows the new size in place")
        XCTAssertTrue(zoomIn.exists && zoomIn.isHittable, "the menu stayed open")
        percent.tap()
        let reset = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'Zoom, 100%'"), object: percent)
        XCTAssertEqual(fastWait(for: [reset], timeout: 3), .completed, "the percent resets to 100%")
        closeMenu(app)
        if app.otherElements["pageSheet"].exists { closeMenu(app) }
    }

    /// More has none of New Private Tab, Reopen Closed Tab or Archived Tabs, even with a closed tab
    /// and an archive; the tabs menu has them. On the phone bar, which has no "+" and no Tabs
    /// button, New Tab and Show All Tabs make a row of their own above the places; where only New
    /// Tab is on the sheet, it leads the places.
    func testPageSheetLeavesTheTabItemsToTheTabs() throws {
        let app = try launch(["-PlainSeedArchive"])
        app.go(to: server.address("/a"), heading: "Page A")
        app.pickInTabsMenu("menu.newTab")
        app.go(to: server.address("/b"), heading: "Page B")
        app.pickInTabsMenu("menu.closeTab")
        app.waitForPage("Page A")
        openPageMenu(app)
        let sheet = app.otherElements["pageSheet"]
        for id in ["menu.newPrivateTab", "menu.reopenClosedTab", "menu.archivedTabs",
                   "more.newPrivateTab", "more.reopenClosedTab", "more.archivedTabs", "menu.zoomIn", "menu.hideItems"] {
            XCTAssertFalse(sheet.buttons[id].exists, "\(id) is not on the page sheet's face")
        }
        let newTab = sheet.buttons["more.newTab"]
        let allTabs = sheet.buttons["more.allTabs"]
        if newTab.exists, allTabs.exists {
            XCTAssertLessThan(newTab.frame.minX, allTabs.frame.minX, "New Tab leads the tabs' row")
            XCTAssertEqual(newTab.frame.midY, allTabs.frame.midY, accuracy: 2, "one row")
            XCTAssertLessThan(newTab.frame.midY, sheet.buttons["menu.history"].frame.midY, "above the places")
        } else if newTab.exists {
            XCTAssertLessThan(newTab.frame.minX, sheet.buttons["menu.history"].frame.minX, "New Tab leads the places")
            XCTAssertEqual(newTab.frame.midY, sheet.buttons["menu.history"].frame.midY, accuracy: 2, "in the places' row")
        }
        closeMenu(app)
        app.openTabsMenu()
        for id in ["menu.newPrivateTab", "menu.reopenClosedTab", "menu.archivedTabs"] {
            XCTAssertTrue(app.buttons[id].waitFor(timeout: 3), "\(id) is in the tabs menu")
        }
        closeMenu(app)
        // And visibly, without the long press: the switcher's Private side and its More menu.
        app.openSwitcher()
        XCTAssertTrue(app.buttons["galleryPrivate"].waitFor(timeout: 3), "the switcher's Private side")
        app.buttons["galleryMenu"].tap()
        XCTAssertTrue(app.buttons["Reopen Closed Tab"].waitFor(timeout: 3), "Reopen Closed Tab in the switcher's More")
        XCTAssertTrue(app.buttons["gallery.archive"].exists, "Archived Tabs in the switcher's More")
        closeMenu(app)
    }

    private func openShareSheet(_ app: XCUIApplication) {
        openPageMenu(app)
        let share = app.buttons["menu.share"]
        XCTAssertTrue(share.waitFor(timeout: 2))
        share.tap()
    }

    /// By its title.
    private func shareActivity(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        app.cells.matching(NSPredicate(format: "label == %@", title)).firstMatch
    }

    func testCookieBannerIsAnsweredAndTheSiteCanTurnItOff() throws {
        let app = try launch()
        app.go(to: server.address("/consent"), heading: "Fresh bread, every morning.")
        // Rejected by the engine, or hidden by the cookie list: either way the banner is gone and
        // nothing was accepted.
        let accept = app.webViews.buttons["Accept All"]
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: accept)
        XCTAssertEqual(fastWait(for: [gone], timeout: 10), .completed, "the cookie banner is gone")
        XCTAssertFalse(app.webViews.staticTexts["Cookies accepted"].exists)
        // The screen settles before the shot
        pause(0.5)
        attachEveryScreen("c1-banner-gone")

        openPageMenu(app)
        let site = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Site Settings'")).firstMatch
        XCTAssertTrue(site.waitFor(timeout: 2))
        site.tap()
        let toggle = app.buttons["menu.cookieBanners"]
        XCTAssertTrue(toggle.waitFor(timeout: 2))
        XCTAssertEqual(toggle.label, "Cookie Banner Blocking")
        XCTAssertTrue(toggle.isSelected, "checked: on for the site")
        attachEveryScreen("c2-site-settings")
        toggle.tap()
        // The site setting is applied and the menu closes; nothing on screen marks the end
        pause(1.5)
        openPageMenu(app)
        site.tap()
        XCTAssertTrue(app.buttons["menu.cookieBanners"].waitFor(timeout: 2))
        XCTAssertEqual(app.buttons["menu.cookieBanners"].label, "Cookie Banner Blocking")
        XCTAssertFalse(app.buttons["menu.cookieBanners"].isSelected, "off, remembered for the site")
        closeMenu(app)
    }

    /// Reader where content blocking stops a picture and a film: no frame, no sign, no gap.
    func testCaptureReaderWithStoppedPictures() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = try launch()
        // The first launch on a simulator compiles the rule lists in the background.
        let blocked = app.webViews.staticTexts["Ad blocked"], deadline = Date().addingTimeInterval(90)
        repeat { app.submit(server.address("/blocking")) } while !blocked.waitFor(timeout: 3) && Date() < deadline
        app.go(to: server.address("/article-pictures"), heading: "The Picture Page")
        pause(1.5)
        attachEveryScreen("stopped-page")
        openPageMenu(app)
        app.buttons["menu.reader"].tap()
        XCTAssertTrue(app.webViews["readerView"].waitFor(timeout: 10))
        pause(1.5)
        attachEveryScreen("stopped-reader")
    }

    /// `TEST_RUNNER_PLAIN_CAPTURE=1`, which the matrix sets: an article in the reader, a French
    /// article's page sheet (the tile's language pair), the reader translated, and on a regular
    /// width (the Duo's inner screen) the side pane's reader at its narrow width and at Full Width.
    func testCaptureReader() throws {
        // Capture only: the pauses pace the shots.
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        var app = try launch()
        // The side pane's reader first, where the screen has room for the pane (its own launch).
        app.go(to: server.address("/article"), heading: "The Quiet Page")
        pause(1.5)
        openPageMenu(app)
        let sidePane = app.buttons["menu.sidePane"]
        if sidePane.waitFor(timeout: 2) {
            sidePane.tap()
            let picker = app.descendants(matching: .any)["sidePane.picker"].firstMatch
            XCTAssertTrue(picker.waitFor(timeout: 3))
            picker.buttons.element(boundBy: 0).tap()
            XCTAssertTrue(app.webViews["sidePane.readerView"].waitFor(timeout: 10))
            pause(1.2)
            attachEveryScreen("pane-reader")
            let full = app.buttons.matching(NSPredicate(format: "label == 'Full Width'")).firstMatch
            if full.waitFor(timeout: 2) {
                full.tap()
                pause(1.2)
                attachEveryScreen("pane-reader-full-width")
            }
            app.terminate()
            app = try launch()
            app.go(to: server.address("/article"), heading: "The Quiet Page")
            pause(1.5)
        } else {
            closeMenu(app)
        }

        // Captures, not checks (testTranslateInTheReader checks these): on the inner screen
        // XCUITest can wait on the app's idle past a step's timeout.
        openPageMenu(app)
        app.buttons["menu.reader"].tap()
        let readerView = app.webViews["readerView"]
        if readerView.waitFor(timeout: 10) {
            pause(1)
            attachEveryScreen("reader-article")
        }

        app.go(to: server.address("/french-article"), heading: "La page tranquille")
        pause(2)
        openPageMenu(app)
        XCTAssertTrue(app.buttons["menu.translate"].waitFor(timeout: 3))
        pause(0.6)
        attachEveryScreen("sheet-translate-pair")
        app.buttons["menu.reader"].tap()
        let translated = readerView.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '[EN] '")).firstMatch
        if readerView.waitFor(timeout: 10) {
            pause(0.8)
            openPageMenu(app)
            XCTAssertTrue(app.buttons["menu.translate"].waitFor(timeout: 3))
            pause(0.6)
            attachEveryScreen("reader-sheet-translate")
            app.buttons["menu.translate"].tap()
            if translated.waitFor(timeout: 10) {
                pause(0.8)
                attachEveryScreen("reader-translated")
            }
            openPageMenu(app)
            app.buttons["menu.translate"].tap()
            pause(0.5)
            openPageMenu(app)
            app.buttons["menu.reader"].tap()
            pause(0.8)
        } else {
            closeMenu(app)
        }
    }

}
