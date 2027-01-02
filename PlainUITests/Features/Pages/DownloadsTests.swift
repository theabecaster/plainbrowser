import UIKit
import XCTest

/// End to end, against the test server's `/downloads` page.
@MainActor
final class DownloadsTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ arguments: [String] = ["-PlainInMemoryStore"]) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil {
            server = try startTestServer()
        }
        let app = XCUIApplication.isolated()
        app.launchArguments += arguments + ["-PlainUITestNoMenuDrag"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        return app
    }

    private func downloadsPage(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        app.go(to: server.address("/downloads"), heading: "Downloads", file: file, line: line)
    }

    private func tapLink(_ app: XCUIApplication, _ label: String, file: StaticString = #filePath, line: UInt = #line) {
        let link = app.webViews.links[label]
        XCTAssertTrue(link.waitFor(timeout: 5), "link \"\(label)\"", file: file, line: line)
        // The page's last links are below a small screen's end (the closed Duo).
        for _ in 0..<3 where !waitUntil(timeout: 1.5, { link.isHittable }) { app.webViews.firstMatch.swipeUp(velocity: .slow) }
        // A sheet still closing over the page would take the tap: wait until the link is clear.
        XCTAssertTrue(waitUntil(timeout: 5) { link.isHittable }, "link \"\(label)\" is clear to tap", file: file, line: line)
        link.tap()
    }

    /// Once it says `contains`.
    @discardableResult
    private func expectToast(
        _ app: XCUIApplication, _ contains: String, timeout: TimeInterval = 20, file: StaticString = #filePath, line: UInt = #line
    ) -> XCUIElement {
        let toast = app.descendants(matching: .any).matching(identifier: "toast").firstMatch
        let predicate = NSPredicate { _, _ in
            toast.exists && (toast.label.contains(contains) || toast.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", contains)).count > 0)
        }
        let found = fastWait(for: [XCTNSPredicateExpectation(predicate: predicate, object: nil)], timeout: timeout)
        // Kept for diagnosis: what was on screen when no toast came.
        if found != .completed { attachMainScreen("no-toast") }
        XCTAssertEqual(found, .completed, "a toast saying \"\(contains)\"", file: file, line: line)
        return toast
    }

    private func wait(_ what: String, timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line, until condition: @escaping () -> Bool) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(fastWait(for: [expectation], timeout: timeout), .completed, what, file: file, line: line)
    }

    /// More.
    private func openPageSheet(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let more = app.buttons["more"].firstMatch
        XCTAssertTrue(more.waitFor(timeout: 3), file: file, line: line)
        // Coming back to Plain, the bar is there while the window still slides in: a tap then
        // lands on the button beside it (Messages).
        XCTAssertTrue(waitUntil(timeout: 5) { more.isHittable }, "More is clear to tap", file: file, line: line)
        more.tap()
    }

    /// From the page sheet's row.
    @discardableResult
    private func openDownloads(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        openPageSheet(app, file: file, line: line)
        let row = app.buttons["menu.downloads"]
        // The page sheet is built as it opens: a download WebKit has not handed over yet (a loaded
        // test Mac) is not in it. Open it once more before calling it missing.
        if !row.waitFor(timeout: 3) {
            app.tapOutsideOverlay()
            // The sheet closes before it opens again; nothing on screen marks the end.
            pause(2)
            openPageSheet(app, file: file, line: line)
        }
        if !row.waitFor(timeout: 3) { attachMainScreen("no-downloads-row") }
        XCTAssertTrue(row.exists, "Downloads is in the page sheet", file: file, line: line)
        row.tap()
        let sheet = app.otherElements["downloadsSheet"]
        XCTAssertTrue(sheet.waitFor(timeout: 3), "the Downloads sheet", file: file, line: line)
        return sheet
    }

    private func closeDownloads(_ app: XCUIApplication) {
        let done = app.otherElements["downloadsSheet"].buttons[L("Done")]
        if done.exists { done.tap() } else { app.tapOutsideOverlay() }
        _ = app.otherElements["downloadsSheet"].waitForNonExistence(timeout: 3)
    }

    /// A button whose label has `name`.
    private func finishedRow(_ sheet: XCUIElement, _ name: String) -> XCUIElement {
        sheet.buttons.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
    }

    private func text(_ sheet: XCUIElement, _ text: String) -> XCUIElement {
        sheet.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    // MARK: What becomes a download

    /// Each with its toast, and the page stays on screen (zip, dmg, pkg are types WebKit can't
    /// show).
    func testAttachmentsAndUnshowableTypesDownload() throws {
        let app = try launch()
        downloadsPage(app)
        for (link, name) in [("Attachment", "plain-attachment.txt"), ("Zip archive", "archive.zip"),
                             ("Disk image", "installer.dmg"), ("Installer package", "package.pkg")] {
            tapLink(app, link)
            expectToast(app, LF("%@ downloaded", name))
            XCTAssertTrue(app.webViews.staticTexts["Downloads"].exists, "the page stays after \(link)")
        }
        let sheet = openDownloads(app)
        for name in ["plain-attachment.txt", "archive.zip", "installer.dmg", "package.pkg"] {
            XCTAssertTrue(finishedRow(sheet, name).waitFor(timeout: 3), "\(name)'s row")
        }
    }

    /// One sent as an attachment downloads.
    func testPDFShowsAndSavePDFStillWorks() throws {
        let app = try launch()
        downloadsPage(app)
        tapLink(app, "PDF to read")
        let pill = app.buttons["addressPill"].firstMatch
        wait("the PDF shows in the tab") { (pill.value as? String)?.contains("report.pdf") == true }
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "toast").firstMatch.waitFor(timeout: 2),
                       "showing a PDF is not a download")
        openPageSheet(app)
        let save = app.buttons["menu.savePDF"]
        XCTAssertTrue(save.waitFor(timeout: 3), "Save PDF to Files on a PDF")
        save.tap()
        expectToast(app, LF("%@ downloaded", "report.pdf"))

        downloadsPage(app)
        tapLink(app, "PDF to save")
        expectToast(app, LF("%@ downloaded", "plain-report.pdf"))
    }

    /// `<a download>`, and links a script made: under their own names.
    func testDownloadAttributeBlobAndDataLinks() throws {
        let app = try launch()
        downloadsPage(app)
        tapLink(app, "Download attribute")
        expectToast(app, LF("%@ downloaded", "page.txt"))
        tapLink(app, "Blob link")
        expectToast(app, LF("%@ downloaded", "blob-notes.txt"))
        tapLink(app, "Data link")
        expectToast(app, LF("%@ downloaded", "data-notes.txt"))
        let sheet = openDownloads(app)
        for name in ["page.txt", "blob-notes.txt", "data-notes.txt"] {
            XCTAssertTrue(finishedRow(sheet, name).waitFor(timeout: 3), "\(name)'s row")
        }
    }

    func testLinkMenuDownloadFile() throws {
        let app = try launch()
        downloadsPage(app)
        app.webViews.links["Zip archive"].press(forDuration: 1.2)
        let item = app.buttons["linkMenu.downloadLinkedFile"]
        XCTAssertTrue(item.waitFor(timeout: 5), "Download File in the link menu")
        item.tap()
        expectToast(app, LF("%@ downloaded", "archive.zip"))
    }

    // MARK: Progress, failure, cancel, names

    func testLargeDownloadShowsProgressThenFinishes() throws {
        let app = try launch()
        downloadsPage(app)
        // The slow file (6 MB over about 30 s), so it is still running when the sheet is up.
        tapLink(app, "Slow file")
        // The row appears once WebKit hands the download over; the page sheet lists it from then.
        pause(1.5)
        let sheet = openDownloads(app)
        XCTAssertTrue(sheet.buttons["downloads.cancel"].waitFor(timeout: 5), "Cancel while it runs")
        wait("bytes so far of the total") {
            sheet.staticTexts.matching(NSPredicate(format: "label CONTAINS ' of '")).count > 0
                || sheet.progressIndicators.count > 0
        }
        attachMainScreen("downloads-progress")
        XCTAssertTrue(finishedRow(sheet, "slow.zip").waitFor(timeout: 60), "the finished row")
        XCTAssertFalse(sheet.buttons["downloads.cancel"].exists)
    }

    /// The failed file never shows in the list as a file.
    func testFailedDownloadRetries() throws {
        let app = try launch()
        downloadsPage(app)
        tapLink(app, "Flaky file")
        expectToast(app, LF("%@ didn't download", "flaky.zip"), timeout: 20)
        let sheet = openDownloads(app)
        XCTAssertTrue(text(sheet, L("Failed")).waitFor(timeout: 3), "the failed row")
        XCTAssertFalse(finishedRow(sheet, "flaky.zip").exists, "a failed row is not a file")
        let retry = sheet.buttons["downloads.retry"]
        XCTAssertTrue(retry.waitFor(timeout: 3), "Retry on the failed row")
        attachMainScreen("downloads-failed")
        retry.tap()
        XCTAssertTrue(finishedRow(sheet, "flaky.zip").waitFor(timeout: 20), "the retried download finished")
        XCTAssertFalse(text(sheet, L("Failed")).exists, "the retry took the failed row's place")
    }

    /// The row says Cancelled, offers Retry, and is not a file.
    func testCancelStopsTheDownload() throws {
        let app = try launch()
        downloadsPage(app)
        tapLink(app, "Slow file")
        // The row appears once WebKit hands the download over; the page sheet lists it from then.
        pause(1.5)
        let sheet = openDownloads(app)
        let cancel = sheet.buttons["downloads.cancel"]
        XCTAssertTrue(cancel.waitFor(timeout: 5))
        cancel.tap()
        XCTAssertTrue(text(sheet, L("Cancelled")).waitFor(timeout: 5), "the row says Cancelled")
        XCTAssertTrue(sheet.buttons["downloads.retry"].exists, "Retry on a cancelled row")
        XCTAssertFalse(finishedRow(sheet, "slow.zip").exists)
    }

    /// "plain-attachment 2.txt".
    func testDuplicateNamesGetANumber() throws {
        let app = try launch()
        downloadsPage(app)
        tapLink(app, "Attachment")
        expectToast(app, LF("%@ downloaded", "plain-attachment.txt"))
        tapLink(app, "Attachment")
        expectToast(app, LF("%@ downloaded", "plain-attachment 2.txt"))
        let sheet = openDownloads(app)
        XCTAssertTrue(finishedRow(sheet, "plain-attachment 2.txt").waitFor(timeout: 3))
        XCTAssertTrue(finishedRow(sheet, "plain-attachment.txt").exists)
    }

    // MARK: Leaving and coming back

    func testDownloadGoesOnWhileTheAppIsAway() throws {
        let app = try launch()
        downloadsPage(app)
        tapLink(app, "Big file")
        // The download starts before the app leaves.
        pause(1)
        // The download runs on while the app is away: this time away is the test.
        leaveAppAndReturn(app, away: 8)
        let sheet = openDownloads(app)
        XCTAssertTrue(finishedRow(sheet, "big.zip").waitFor(timeout: 20), "finished after coming back")
    }

    /// The file stays after Clear List: downloading it again takes the next number.
    func testListIsKeptAcrossRelaunchAndClearListKeepsFiles() throws {
        var app = try launch(["-PlainTestStore", "-PlainResetStore"])
        downloadsPage(app)
        tapLink(app, "Attachment")
        expectToast(app, LF("%@ downloaded", "plain-attachment.txt"))
        // The finished download is saved before the app is killed; nothing shows that from outside.
        pause(1)
        app.terminate()

        app = try launch(["-PlainTestStore"])
        // The kept list is read after the first frame, once the database is open.
        let marker = app.descendants(matching: .any).matching(identifier: IsolatedApplication.markerIdentifier).firstMatch
        wait("the store is open", timeout: 10) { (marker.value as? String)?.contains(IsolatedApplication.storeReadyValue) == true }
        // The kept list loads a moment after the store opens; it shows only once the sheet opens.
        pause(1)
        // A relaunch opens with the search field up: close it first, as PrivateModeTests does.
        let field = app.textFields["searchField"]
        if field.exists, field.hasKeyboardFocus {
            app.closeSearchSheet()
            XCTAssertTrue(app.buttons["addressPill"].waitFor(timeout: 3))
            app.buttons["addressPill"].waitForStableFrame()
        }
        let sheet = openDownloads(app)
        XCTAssertTrue(finishedRow(sheet, "plain-attachment.txt").waitFor(timeout: 5), "kept across the relaunch")
        let clear = sheet.buttons["downloads.clear"]
        XCTAssertTrue(clear.exists, "Clear List")
        clear.tap()
        XCTAssertTrue(finishedRow(sheet, "plain-attachment.txt").waitForNonExistence(timeout: 3), "the list is empty")
        closeDownloads(app)
        openPageSheet(app)
        XCTAssertFalse(app.buttons["menu.downloads"].waitFor(timeout: 2), "no Downloads row with an empty list")
        app.tapOutsideOverlay()
        // The page sheet slides away; nothing on screen marks its end.
        pause(1)

        // Load the page afresh: the tab restored by the relaunch can show its links before it is
        // live, and a tap there starts no download. Go by another page first: reloading /downloads
        // in place, the old page's heading ends the wait at once and the tap lands while the new
        // page is still loading.
        app.go(to: server.address("/a"), heading: "Page A")
        downloadsPage(app)
        tapLink(app, "Attachment")
        expectToast(app, LF("%@ downloaded", "plain-attachment 2.txt"))
    }

    /// After a confirmation.
    func testDeleteFileRemovesTheRow() throws {
        let app = try launch()
        downloadsPage(app)
        tapLink(app, "Zip archive")
        expectToast(app, LF("%@ downloaded", "archive.zip"))
        let sheet = openDownloads(app)
        let row = finishedRow(sheet, "archive.zip")
        XCTAssertTrue(row.waitFor(timeout: 3))
        row.press(forDuration: 1.0)
        let delete = app.buttons[L("Delete File")]
        XCTAssertTrue(delete.waitFor(timeout: 3), "Delete File in the row's menu")
        delete.tap()
        let confirm = app.buttons.matching(NSPredicate(format: "label == %@", L("Delete File"))).firstMatch
        XCTAssertTrue(confirm.waitFor(timeout: 3), "the confirmation")
        confirm.tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 3), "the row went with the file")
        closeDownloads(app)
        // The name is free again.
        tapLink(app, "Zip archive")
        expectToast(app, LF("%@ downloaded", "archive.zip"))
    }

    // MARK: Private tabs, clearing

    /// It is listed while the private session lasts.
    func testPrivateDownloadsLeaveWithThePrivateSession() throws {
        let app = try launch()
        app.go(to: server.address("/a"), heading: "Page A")
        app.openTabsMenu()
        let newPrivate = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", L("New Private Tab"))).firstMatch
        XCTAssertTrue(newPrivate.waitFor(timeout: 3))
        newPrivate.tap()
        downloadsPage(app)
        tapLink(app, "Attachment")
        expectToast(app, LF("%@ downloaded", "plain-attachment.txt"))
        let sheet = openDownloads(app)
        XCTAssertTrue(finishedRow(sheet, "plain-attachment.txt").waitFor(timeout: 3), "listed in the private session")
        closeDownloads(app)

        // A second private tab, so the tabs menu offers Close All Private Tabs (as PrivateModeTests).
        app.openTabsMenu()
        XCTAssertTrue(newPrivate.waitFor(timeout: 3))
        newPrivate.tap()
        app.go(to: server.address("/b"), heading: "Page B")
        app.openTabsMenu()
        // "Close All 2 Private Tabs", which asks first.
        let closeAll = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Close All' AND label CONTAINS 'Private'")).firstMatch
        XCTAssertTrue(closeAll.waitFor(timeout: 3))
        closeAll.tap()
        let confirm = app.buttons["confirm.closeAllTabs"].firstMatch
        XCTAssertTrue(confirm.waitFor(timeout: 3), "Close All asks first")
        confirm.tap()
        // The private session ended; a fresh private start screen shows. Leave Private, then the
        // regular side's page sheet: no Downloads row, the list is empty.
        let field = app.textFields["searchField"]
        if field.waitFor(timeout: 3), field.hasKeyboardFocus { app.closeSearchSheet() }
        let leave = app.buttons["start.regularTab"]
        XCTAssertTrue(leave.waitFor(timeout: 5), "the private start screen")
        leave.tap()
        // The regular tab's field may come up after the tap, focused.
        if waitUntil(timeout: 1, { field.exists && field.hasKeyboardFocus }) { app.closeSearchSheet() }
        app.buttons["addressPill"].waitForStableFrame()
        openPageSheet(app)
        XCTAssertFalse(app.buttons["menu.downloads"].waitFor(timeout: 2), "the private download left the list")
    }

    /// Its rows are listed only while the private tabs are not locked, and a preview opened from one closes as they lock.
    func testPrivateDownloadsAreUnlistedWhileLocked() throws {
        let app = try launch(["-PlainInMemoryStore", "-PlainPrivateLock", "faceID", "-PlainPrivateLockAnswer", "unlock"])
        downloadsPage(app)
        tapLink(app, "Zip archive")
        expectToast(app, LF("%@ downloaded", "archive.zip"))
        openPrivateTab(app)
        downloadsPage(app)
        tapLink(app, "Attachment")
        expectToast(app, LF("%@ downloaded", "plain-attachment.txt"))
        let sheet = openDownloads(app)
        let hidden = finishedRow(sheet, "plain-attachment.txt"), listed = finishedRow(sheet, "archive.zip")
        XCTAssertTrue(hidden.waitFor(timeout: 3) && listed.exists, "both while private is open")
        attachMainScreen("downloads-unlocked")

        hidden.tap()
        let preview = app.descendants(matching: .any)["QLPreviewControllerView"].firstMatch
        XCTAssertTrue(preview.waitFor(timeout: 15), "Quick Look opens")
        leaveAppAndReturn(app)
        // The locked screen asks by itself and is answered: the sheet is back as it was, without the preview.
        XCTAssertTrue(hidden.waitFor(timeout: 10), "the row is back after the unlock")
        XCTAssertTrue(waitUntil(timeout: 5) { hidden.isHittable }, "nothing is over the sheet")
        XCTAssertFalse(preview.exists, "the preview closed with the lock")
        attachMainScreen("downloads-unlocked-again")
        closeDownloads(app)

        openPageSheet(app)
        let leave = app.buttons["more.leavePrivate"]
        XCTAssertTrue(leave.waitFor(timeout: 3))
        leave.tap()
        let field = app.textFields["searchField"]
        if field.waitFor(timeout: 3), field.hasKeyboardFocus { app.closeSearchSheet() }
        app.buttons["addressPill"].waitForStableFrame()
        openDownloads(app)
        XCTAssertTrue(listed.waitFor(timeout: 3))
        XCTAssertFalse(hidden.exists, "unlisted while the private tabs are locked")
        attachMainScreen("downloads-locked")
    }

    /// A file with a system sheet that ends then: no sheet, and its row is there after the unlock.
    func testAPrivateCalendarFileIsSavedWhileLocked() throws {
        let app = try launch(["-PlainInMemoryStore", "-PlainPrivateLock", "faceID", "-PlainPrivateLockAnswer", "unlock"])
        downloadsPage(app)
        tapLink(app, "Zip archive")
        expectToast(app, LF("%@ downloaded", "archive.zip"))
        openPrivateTab(app)
        app.go(to: server.address("/special"), heading: "Special Files")
        tapLink(app, "Slow event")
        // The file takes 7 s.
        openPageSheet(app)
        let leave = app.buttons["more.leavePrivate"]
        XCTAssertTrue(leave.waitFor(timeout: 3))
        leave.tap()
        let field = app.textFields["searchField"]
        if field.waitFor(timeout: 3), field.hasKeyboardFocus { app.closeSearchSheet() }
        let event = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS[c] %@ OR value CONTAINS[c] %@", "Plain launch party", "Plain launch party")).firstMatch
        XCTAssertFalse(event.waitFor(timeout: 12), "no sheet while the private tabs are locked")
        var sheet = openDownloads(app)
        XCTAssertTrue(finishedRow(sheet, "archive.zip").waitFor(timeout: 3))
        XCTAssertFalse(finishedRow(sheet, "slow.ics").exists, "unlisted while the private tabs are locked")
        attachMainScreen("calendar-file-locked")
        closeDownloads(app)

        openPrivateTab(app)
        XCTAssertFalse(event.waitFor(timeout: 3), "nothing opens by itself after the unlock")
        if field.exists, field.hasKeyboardFocus { app.closeSearchSheet() }
        sheet = openDownloads(app)
        XCTAssertTrue(finishedRow(sheet, "slow.ics").waitFor(timeout: 3), "listed after the unlock")
        attachMainScreen("calendar-file-unlocked")
    }

    private func openPrivateTab(_ app: XCUIApplication) {
        app.openTabsMenu()
        let newPrivate = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", L("New Private Tab"))).firstMatch
        XCTAssertTrue(newPrivate.waitFor(timeout: 3))
        newPrivate.tap()
    }

    func testClearHistoryAndDataEmptiesTheList() throws {
        let app = try launch()
        downloadsPage(app)
        tapLink(app, "Attachment")
        expectToast(app, LF("%@ downloaded", "plain-attachment.txt"))
        openPageSheet(app)
        XCTAssertTrue(app.buttons["menu.downloads"].waitFor(timeout: 3))
        let settings = app.buttons["menu.settings"]
        XCTAssertTrue(settings.waitFor(timeout: 3))
        settings.tap()
        // As SystemAccessTests: the row's label can carry more than its title.
        let clear = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", L("Clear History and Data")))
        // The row sits low in Settings; a list loads rows as they come on screen (iPad's form sheet).
        for _ in 0..<6 where !clear.firstMatch.waitFor(timeout: 1) {
            app.otherElements["settingsSheet"].exists ? app.otherElements["settingsSheet"].swipeUp() : app.swipeUp()
        }
        XCTAssertTrue(clear.firstMatch.waitFor(timeout: 5))
        clear.firstMatch.tap()
        // The confirmation's own button, over the row of the same name.
        let confirm = app.sheets.buttons[L("Clear History and Data")].exists
            ? app.sheets.buttons[L("Clear History and Data")] : clear.element(boundBy: clear.count - 1)
        XCTAssertTrue(confirm.waitFor(timeout: 3), "the confirmation")
        confirm.tap()
        // The clear runs; nothing on screen marks its end.
        pause(2)
        let done = app.buttons[L("Done")].firstMatch
        if done.exists { done.tap() } else { app.tapOutsideOverlay() }
        // The settings sheet slides away; nothing on screen marks the end.
        pause(1)
        openPageSheet(app)
        XCTAssertFalse(app.buttons["menu.downloads"].waitFor(timeout: 2), "the list is empty")
    }

    // MARK: Panes and sheets

    /// Its toast and its row (iPad).
    func testDownloadFromASplitPane() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "split panes: iPad (the Duo has DuoTests)")
        XCUIDevice.shared.orientation = .landscapeLeft
        addTeardownBlock { XCUIDevice.shared.orientation = .portrait }
        let app = try launch()
        downloadsPage(app)
        app.openTabsMenu()
        let newTab = app.buttons["menu.newTab"]
        XCTAssertTrue(newTab.waitFor(timeout: 3))
        newTab.tap()
        app.go(to: server.address("/b"), heading: "Page B")
        app.buttons["addressPill"].firstMatch.press(forDuration: 1.0)
        let otherPane = app.buttons["menu.otherPane"]
        XCTAssertTrue(otherPane.waitFor(timeout: 3), "Open in Other Pane")
        otherPane.tap()
        wait("both panes") { app.webViews.staticTexts["Downloads"].exists && app.webViews.staticTexts["Page B"].exists }
        tapLink(app, "Zip archive")
        expectToast(app, LF("%@ downloaded", "archive.zip"))
        let sheet = openDownloads(app)
        XCTAssertTrue(finishedRow(sheet, "archive.zip").waitFor(timeout: 3))
    }

    /// A finished file's long press offers it: a button that emits `share.open`, not SwiftUI's
    /// ShareLink, which has no hook for the signpost.
    func testShareFromADownloadsRowOpensTheShareSheet() throws {
        let app = try launch()
        app.go(to: server.address("/files"), heading: "Files")
        tapLink(app, "Download notes")
        XCTAssertTrue(app.buttons["toastButton"].waitFor(timeout: 5), "the downloaded toast")
        let sheet = openDownloads(app)
        let row = finishedRow(sheet, "plain-notes")
        XCTAssertTrue(row.waitFor(timeout: 3), "the finished file's row")
        row.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons[L("Delete File")].waitFor(timeout: 3), "the row's menu offers Delete File")
        let share = app.buttons[L("Share")]
        XCTAssertTrue(share.waitFor(timeout: 3), "the row's menu offers Share")
        share.tap()
        // The system share sheet with the file: Save to Files is one of its actions.
        let files = app.cells.matching(NSPredicate(format: "label CONTAINS 'Save to Files'")).firstMatch
        XCTAssertTrue(files.waitFor(timeout: 10), "the share sheet offers the file")
    }

    // MARK: Captures

    /// The toast, the list (finished, failed, running) and a private tab's list. Run once in light
    /// and once in dark (the job sets the simulator's appearance).
    func testCaptures() throws {
        // On request only, as the other capture tests.
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = try launch()
        downloadsPage(app)
        tapLink(app, "Zip archive")
        expectToast(app, LF("%@ downloaded", "archive.zip"))
        attachMainScreen("toast")
        tapLink(app, "Flaky file")
        expectToast(app, testLanguage == "es" ? "no se descargó" : "didn't download", timeout: 20)
        attachMainScreen("toast-failed")
        tapLink(app, "Slow file")
        // The row appears once WebKit hands the download over; the page sheet lists it from then.
        pause(1.5)
        let sheet = openDownloads(app)
        XCTAssertTrue(sheet.buttons["downloads.cancel"].waitFor(timeout: 5))
        // Capture only: the list settles before the shot.
        pause(1)
        attachMainScreen("list")
        sheet.buttons["downloads.cancel"].tap()
        closeDownloads(app)

        app.openTabsMenu()
        let newPrivate = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", L("New Private Tab"))).firstMatch
        XCTAssertTrue(newPrivate.waitFor(timeout: 3))
        newPrivate.tap()
        downloadsPage(app)
        tapLink(app, "Attachment")
        expectToast(app, LF("%@ downloaded", "plain-attachment.txt"))
        attachMainScreen("private-toast")
        openDownloads(app)
        // Capture only: the list settles before the shot.
        pause(1)
        attachMainScreen("private-list")
    }
}
