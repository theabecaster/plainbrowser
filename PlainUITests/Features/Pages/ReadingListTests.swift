import XCTest

/// Read Later and the Reading List (docs/research/bookmarks.md): saving a page with its reader
/// copy, the list's sections and swipes, the address bar ranking, and the saved copy opening when
/// the page can't load. Storage and the list's model are tested in StorageTests and FeatureUITests.
@MainActor
final class ReadingListTests: XCTestCase {
    private var server: TestServer!

    private func launch() throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil {
            server = try startTestServer()
        }
        let app = XCUIApplication.isolated()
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

    private func save(_ app: XCUIApplication) {
        openPageMenu(app)
        let readLater = app.buttons["menu.readLater"]
        XCTAssertTrue(readLater.waitFor(timeout: 3))
        XCTAssertTrue(readLater.label.hasPrefix("Read Later"), readLater.label)
        readLater.tap()
        // The save lands and the menu closes; nothing on screen marks the end.
        pause(1)
    }

    private func openReadingList(_ app: XCUIApplication) -> XCUIElement {
        openPageMenu(app)
        app.buttons["menu.readingList"].tap()
        let sheet = app.otherElements["readingListSheet"]
        XCTAssertTrue(sheet.waitFor(timeout: 3))
        return sheet
    }

    func testReadLaterSavesTheArticleAndTheListMarksItRead() throws {
        let app = try launch()
        app.go(to: server.address("/article"), heading: "The Quiet Page")
        // Show Reader waits for the article check; Read Later saves the article with it.
        pause(1.5)
        save(app)
        // Page B, not A: typed after the article, "/a" completes to "/article" (as in Safari).
        app.go(to: server.address("/b"), heading: "Page B")
        save(app)

        openPageMenu(app)
        XCTAssertEqual(app.buttons["menu.readLater"].label, "Remove from Reading List", "the menu knows the page is saved")
        attachMainScreen("r1-menu-saved")
        app.buttons["menu.readingList"].tap()
        XCTAssertTrue(app.otherElements["readingListSheet"].waitFor(timeout: 3))
        let rows = app.buttons.matching(identifier: "readingListRow")
        XCTAssertTrue(rows.firstMatch.waitFor(timeout: 3))
        XCTAssertEqual(rows.count, 2)
        // Newest first; the article shows its reading time, the plain page only its site.
        XCTAssertTrue(rows.element(boundBy: 0).label.contains("Plain Test B"), rows.element(boundBy: 0).label)
        let article = rows.element(boundBy: 1)
        XCTAssertTrue(article.label.contains("The Quiet Page"), article.label)
        XCTAssertTrue(article.label.contains("min"), "a saved copy has a reading time: \(article.label)")
        attachMainScreen("r2-list")

        // Swipe right: read, in the Read section.
        rows.element(boundBy: 0).swipeRight()
        let markRead = app.buttons["Mark Read"]
        XCTAssertTrue(markRead.waitFor(timeout: 2))
        markRead.tap()
        XCTAssertTrue(app.staticTexts["Read"].waitFor(timeout: 2), "the Read section shows")
        XCTAssertEqual(rows.element(boundBy: 1).value as? String, "Read")
        attachMainScreen("r3-read")

        // Opening the article loads it and marks it read.
        rows.element(boundBy: 0).tap()
        XCTAssertTrue(app.webViews.staticTexts["The Quiet Page"].waitFor(timeout: 10))
        _ = openReadingList(app)
        XCTAssertTrue(rows.firstMatch.waitFor(timeout: 3))
        XCTAssertTrue((0..<rows.count).allSatisfy { rows.element(boundBy: $0).value as? String == "Read" })
    }

    func testSavedPagesRankInTheAddressBar() throws {
        let app = try launch()
        app.go(to: server.address("/article"), heading: "The Quiet Page")
        // Show Reader waits for the article check; Read Later saves the article with it.
        pause(1.5)
        save(app)
        app.buttons["addressPill"].tap()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 2))
        field.typeText("quiet")
        let first = app.buttons["suggestion.page.0"]
        XCTAssertTrue(first.waitFor(timeout: 3))
        XCTAssertTrue(first.label.contains("The Quiet Page"), first.label)
        attachMainScreen("r4-suggestion")
    }

    func testTheSavedCopyOpensWhenThePageCannotLoad() throws {
        let app = try launch()
        app.go(to: server.address("/article"), heading: "The Quiet Page")
        // Show Reader waits for the article check; Read Later saves the article with it.
        pause(1.5)
        save(app)
        // Page B, not A: typed after the article, "/a" completes to "/article" (as in Safari).
        app.go(to: server.address("/b"), heading: "Page B")
        // The site goes away: opening the saved page fails, and its copy shows in the reader.
        server.stop()
        _ = openReadingList(app)
        let row = app.buttons.matching(identifier: "readingListRow").firstMatch
        XCTAssertTrue(row.waitFor(timeout: 3))
        row.tap()
        let reader = app.webViews["readerView"]
        // The toast comes once the copy is on screen and stays 4 s. Wait for it, not for the
        // reader first: on a loaded runner one look at the reader took that long, and the toast
        // had gone when the test looked for it (hosted run 474). The reader is checked right after.
        let toast = app.staticTexts["Showing your saved copy."]
        let toastShown = toast.waitFor(timeout: webKitWait)
        XCTAssertTrue(reader.waitFor(timeout: webKitWait), "the saved copy opens in the reader")
        XCTAssertTrue(toastShown, "a toast says why the page reads as the reader")
        attachMainScreen("r5-offline-copy")
        XCTAssertTrue(reader.staticTexts["The Quiet Page"].waitFor(timeout: 5))
        // The menu acts on the saved page, not on Page B still under the error.
        openPageMenu(app)
        let item = app.buttons["menu.readLater"]
        XCTAssertTrue(item.waitFor(timeout: 3))
        XCTAssertEqual(item.label, "Remove from Reading List")
        attachMainScreen("r6-offline-menu")
    }

}
