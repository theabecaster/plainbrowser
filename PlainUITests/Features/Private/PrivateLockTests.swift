import LocalAuthentication
import notify
import XCTest

/// docs/state-rules.md, "Private lock". The simulator has no passcode, so
/// `-PlainPrivateLock <biometry>` makes the lock act as on a device with that enrolled, and
/// `-PlainPrivateLockAnswer cancel,unlock` answers the unlocks in turn (the last one for every
/// later unlock). Real Face ID and Touch ID are device-pass checks (docs/polish-backlog.md).
@MainActor
final class PrivateLockTests: XCTestCase {
    private var server: TestServer!

    private func startServer() throws {
        continueAfterFailure = false
        guard server == nil else { return }
        server = try startTestServer()
    }

    private func launch(_ arguments: [String]) throws -> XCUIApplication {
        try startServer()
        let app = XCUIApplication.isolated()
        app.launchArguments += arguments
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        return app
    }

    /// `-PlainOpenPrivate`, locked by `biometry` (nil: no lock).
    private func launchPrivatePage(_ biometry: String? = "faceID", answer: String? = nil) throws -> XCUIApplication {
        try startServer()
        var arguments = ["-PlainOpenPrivate", "http://" + server.address("/a")]
        if let biometry { arguments += ["-PlainPrivateLock", biometry] }
        if let answer { arguments += ["-PlainPrivateLockAnswer", answer] }
        let app = try launch(arguments)
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 10), "the private page")
        // The private page settles as the tab on screen before the app leaves
        pause(0.5)
        return app
    }

    private func leaveAndReturn(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        leaveAppAndReturn(app, file: file, line: line)
    }

    private func unlockButton(_ app: XCUIApplication) -> XCUIElement { app.buttons["privateLock.unlock"] }

    /// Once the ask the locked screen made by itself is over (the button is off while an ask is
    /// up), so the tap is the retry, never the first ask.
    private func tapUnlock(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let unlock = unlockButton(app)
        XCTAssertTrue(unlock.waitFor(timeout: 3), file: file, line: line)
        // The locked screen starts its own first ask a moment after it shows; Unlock is enabled until then
        pause(0.8)
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == true"), object: unlock)
        XCTAssertEqual(fastWait(for: [enabled], timeout: 3), .completed, "the first ask ended", file: file, line: line)
        unlock.tap()
    }

    /// While private is locked, with the answers `cancel,unlock`: the ask comes over the regular
    /// list, which stays after the cancel; asked again, the private list comes with no locked
    /// screen.
    private func openLockedPrivateSide(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let privateSide = app.buttons["galleryPrivate"]
        XCTAssertTrue(privateSide.waitFor(timeout: 3), file: file, line: line)
        privateSide.tap()
        // Proves nothing comes of a cancel: there is no state to wait for
        pause(1)
        XCTAssertTrue(app.buttons["galleryRegular"].isSelected, "a cancel stays on the regular list", file: file, line: line)
        XCTAssertFalse(app.otherElements["privateShield"].exists, "with no locked screen", file: file, line: line)
        privateSide.tap()
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isSelected == true"), object: privateSide)
        XCTAssertEqual(fastWait(for: [selected], timeout: 3), .completed, "asked again and unlocked", file: file, line: line)
        XCTAssertFalse(app.otherElements["privateShield"].exists, "with no locked screen on the way", file: file, line: line)
    }

    // MARK: Tests

    /// Unlock opens the page where it was. The first ask, the one the screen makes by itself, is
    /// cancelled, so the screen stays to be read.
    func testLocksAfterLeavingAndUnlocks() throws {
        let app = try launchPrivatePage(answer: "cancel,unlock,cancel")
        XCTAssertFalse(unlockButton(app).exists, "not locked while in the app")
        leaveAndReturn(app)
        let unlock = unlockButton(app)
        XCTAssertTrue(unlock.waitFor(timeout: 3), "locked after leaving")
        XCTAssertTrue(app.staticTexts[L("Private Browsing is Locked")].exists)
        XCTAssertTrue(app.staticTexts["1 tab hidden"].exists, "the count of hidden tabs")
        XCTAssertEqual(unlock.label, "Unlock with Face ID")
        XCTAssertFalse(app.webViews.staticTexts["Page A"].exists, "VoiceOver finds nothing of the page")
        XCTAssertFalse(app.buttons["addressPill"].exists, "nor of the bar")
        tapUnlock(app)
        XCTAssertTrue(waitForGone(unlock), "unlocked")
        XCTAssertTrue(waitForGone(app.otherElements["privateShield"]))
        XCTAssertTrue(app.webViews.staticTexts["Page A"].isHittable, "the page is back")
        // A second return locks again.
        leaveAndReturn(app)
        XCTAssertTrue(unlockButton(app).waitFor(timeout: 3))
    }

    /// Leave Private goes to the regular tabs with no unlock, and the private tabs stay locked
    /// behind the switcher's Private side.
    func testCancelStaysLockedAndLeavePrivate() throws {
        let app = try launchPrivatePage(answer: "cancel")
        leaveAndReturn(app)
        let unlock = unlockButton(app)
        XCTAssertTrue(unlock.waitFor(timeout: 3))
        tapUnlock(app)
        // Proves a cancel leaves it locked: there is no state to wait for
        pause(1)
        XCTAssertTrue(unlock.exists, "a cancel stays locked")
        XCTAssertFalse(app.webViews.staticTexts["Page A"].exists, "and nothing of the page is there")
        app.buttons["privateLock.leave"].tap()
        XCTAssertTrue(waitForGone(unlock), "Leave Private needs no unlock")
        app.closeSearchSheet()
        let pill = app.buttons["addressPill"]
        XCTAssertTrue(pill.waitFor(timeout: 3))
        XCTAssertFalse(pill.label.contains("Private"), "out of private: \(pill.label)")
        // The switcher's Private side is still locked: its ask is cancelled too, and the regular list stays.
        app.openSwitcher()
        let privateSide = app.buttons["galleryPrivate"]
        XCTAssertTrue(privateSide.waitFor(timeout: 3))
        privateSide.tap()
        // Proves nothing comes of a cancel: there is no state to wait for
        pause(1)
        XCTAssertTrue(app.buttons["galleryRegular"].isSelected, "no private card without an unlock")
        XCTAssertFalse(unlockButton(app).exists)
    }

    /// As in Safari.
    func testLeavingPrivateInTheAppLocks() throws {
        let app = try launchPrivatePage(answer: "cancel,unlock")
        // The switcher's Tabs side over a private screen is not leaving yet: the page is under it.
        app.openSwitcher()
        let regular = app.buttons["galleryRegular"]
        XCTAssertTrue(regular.waitFor(timeout: 3))
        regular.tap()
        app.buttons["galleryPrivate"].waitForStableFrame()
        app.buttons["galleryPrivate"].tap()
        // Proves nothing appears: there is no state to wait for
        pause(0.6)
        XCTAssertFalse(unlockButton(app).exists, "still in private: no lock")
        app.terminate()

        // Leave Private does leave: back to private asks again.
        let fresh = try launchPrivatePage(answer: "cancel,unlock")
        lockAfterLeavingPrivate(fresh)
    }

    private func lockAfterLeavingPrivate(_ app: XCUIApplication) {
        app.buttons["more"].firstMatch.tap()
        let leave = app.buttons["more.leavePrivate"]
        XCTAssertTrue(leave.waitFor(timeout: 3))
        leave.tap()
        // Proves nothing appears: there is no state to wait for
        pause(0.6)
        XCTAssertFalse(unlockButton(app).exists, "a regular tab shows as it is")
        app.closeSearchSheet()
        app.openSwitcher()
        openLockedPrivateSide(app)
    }

    /// Search Tabs over the switcher's private list, on a regular page.
    func testLeavingClosesSearchTabs() throws {
        // Two private pages: Search Tabs is offered from two tabs on.
        try startServer()
        let pages = ["/b", "/a"].map { "http://" + server.address($0) }.joined(separator: ",")
        let app = try launch([
            "-PlainOpenPrivate", pages, "-PlainPrivateLock", "faceID", "-PlainPrivateLockAnswer", "cancel,unlock,cancel",
        ])
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 10), "the private page")
        // The private page settles as the tab on screen
        pause(0.5)
        lockAfterLeavingPrivate(app)
        app.buttons["galleryMenu"].tap()
        let search = app.buttons["gallery.searchTabs"]
        XCTAssertTrue(search.waitFor(timeout: 3))
        search.tap()
        let sheet = app.otherElements["tabSearchSheet"]
        XCTAssertTrue(sheet.waitFor(timeout: 4), "the Search Tabs sheet opened")
        leaveAndReturn(app)
        let leave = app.buttons["privateLock.leave"]
        XCTAssertTrue(leave.waitFor(timeout: 3))
        // The ask the locked screen makes by itself is over (canceled)
        pause(1)
        leave.tap()
        XCTAssertTrue(waitForGone(leave))
        XCTAssertFalse(sheet.exists, "the sheet went with the private list")
        XCTAssertTrue(app.buttons["galleryRegular"].isSelected, "the switcher shows the regular list")
    }

    /// By Leave Private, and when the last private page closes itself behind the lock.
    func testLeavingClosesTheShareSheet() throws {
        let app = try launchPrivatePage(answer: "cancel")
        let sheet = openShareSheet(app)
        leaveAndReturn(app)
        let leave = app.buttons["privateLock.leave"]
        XCTAssertTrue(leave.waitFor(timeout: 3))
        // The ask the locked screen makes by itself is over (canceled)
        pause(1)
        leave.tap()
        XCTAssertTrue(waitForGone(leave))
        XCTAssertFalse(sheet.exists, "the sheet went with the page")
        // Share works again in the same run, and the page after it.
        app.submit(server.address("/b"))
        app.waitForPage("Page B")
        XCTAssertTrue(openShareSheet(app).exists)
        app.terminate()

        let last = try launchPageThatClosesItself()
        let lastSheet = openShareSheet(last)
        leaveAndReturn(last)
        let locked = last.buttons["privateLock.leave"]
        XCTAssertTrue(locked.waitFor(timeout: 3))
        XCTAssertTrue(waitForGone(locked, timeout: 40), "the lock opens with the last page")
        XCTAssertFalse(lastSheet.exists, "the sheet went with the page")
        last.submit(server.address("/b"))
        last.waitForPage("Page B")
        XCTAssertTrue(openShareSheet(last).exists)
    }

    /// The system's sheet for a page's file stays under the locked screen, and is back with what was typed.
    func testAFilesSystemSheetStaysThroughTheLock() throws {
        for name in ["Add to Calendar", "View in AR"] {
            let app = try openFileSheet(name, answer: "cancel,unlock")
            leaveAndReturn(app)
            XCTAssertTrue(unlockButton(app).waitFor(timeout: 3), "locked over \(name)")
            // The ask the locked screen makes by itself is over (canceled)
            pause(1)
            XCTAssertFalse(fileSheet(name, in: app).exists, "nothing of \(name) is there while locked")
            attachMainScreen("file-sheet-locked-\(name)")
            tapUnlock(app)
            XCTAssertTrue(waitForGone(unlockButton(app)), "Unlock is clear to tap")
            XCTAssertTrue(fileSheet(name, in: app).waitFor(timeout: 5), "\(name) is back as it was")
            attachMainScreen("file-sheet-unlocked-\(name)")
            app.terminate()
        }
    }

    /// With its keyboard up it closes as the lock closes: the keyboard would lie over Unlock.
    func testAFilesSystemSheetWithItsKeyboardUpClosesWithTheLock() throws {
        for name in ["Add to Calendar", "Add Contact"] {
            let app = try openFileSheet(name, answer: "cancel,unlock", keepsKeyboard: true)
            leaveAndReturn(app)
            XCTAssertTrue(unlockButton(app).waitFor(timeout: 3), "locked over \(name)")
            pause(1)
            attachMainScreen("file-sheet-keyboard-locked-\(name)")
            tapUnlock(app)
            XCTAssertTrue(waitForGone(unlockButton(app)), "Unlock is clear to tap")
            let link = app.webViews.links[name]
            XCTAssertTrue(waitUntil(timeout: 10) { link.exists && link.isHittable }, "the page is clear")
            XCTAssertFalse(fileSheet(name, in: app).exists, "\(name) closed with the lock")
            app.terminate()
        }
    }

    func testLeavePrivateClosesAFilesSystemSheet() throws {
        let app = try openFileSheet("Add to Calendar", answer: "cancel")
        leaveAndReturn(app)
        let leave = app.buttons["privateLock.leave"]
        XCTAssertTrue(leave.waitFor(timeout: 3))
        // The ask the locked screen makes by itself is over (canceled)
        pause(1)
        leave.tap()
        XCTAssertTrue(waitForGone(leave))
        XCTAssertFalse(fileSheet("Add to Calendar", in: app).exists, "the sheet went with the page")
        app.submit(server.address("/b"))
        app.waitForPage("Page B")
        XCTAssertTrue(app.buttons["addressPill"].isHittable, "the page is clear")
    }

    /// From a private page, with words typed where it takes some.
    private func openFileSheet(_ name: String, answer: String, keepsKeyboard: Bool = false) throws -> XCUIApplication {
        try startServer()
        let app = try launch([
            "-PlainOpenPrivate", "http://" + server.address("/special"), "-PlainPrivateLock", "faceID",
            "-PlainPrivateLockAnswer", answer,
        ])
        app.waitForPage("Special Files")
        let link = app.webViews.links[name]
        XCTAssertTrue(waitUntil(timeout: 10) { link.exists && link.isHittable }, "\(name) is clear to tap")
        link.tap()
        if name != "View in AR" {
            let filled = element(app, name == "Add Contact" ? "Lovelace" : "Plain launch party")
            XCTAssertTrue(filled.waitFor(timeout: 15), "the sheet of \(name)")
            // It draws in another process.
            pause(1.5)
            // New Contact's fields are in another process, which has the keyboard from the start.
            let field = app.textFields.matching(NSPredicate(format: "value CONTAINS %@", "Lovelace")).firstMatch
            (field.exists ? field : filled).tap()
            pause(0.5)
            // Return ends the editing of an event's title.
            app.typeText(keepsKeyboard ? "zebra" : "zebra\n")
        }
        XCTAssertTrue(fileSheet(name, in: app).waitFor(timeout: 15), "\(name) is up as the test left it")
        pause(1)
        return app
    }

    /// By what was typed in it; the model's by its close button.
    private func fileSheet(_ name: String, in app: XCUIApplication) -> XCUIElement {
        name == "View in AR" ? app.buttons["QLOverlayDoneButtonAccessibilityIdentifier"] : element(app, "zebra")
    }

    private func element(_ app: XCUIApplication, _ words: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS[c] %@ OR value CONTAINS[c] %@", words, words)).firstMatch
    }

    /// It is the one private page left, and closes itself 25 s after it loaded. A page may do that
    /// only when another page opened it, so its opener opens it and is closed.
    private func launchPageThatClosesItself() throws -> XCUIApplication {
        try startServer()
        let app = try launch([
            "-PlainOpenPrivate", "http://" + server.address("/closes-itself-opener"),
            "-PlainPrivateLock", "faceID", "-PlainPrivateLockAnswer", "cancel",
        ])
        let link = app.webViews.links["Open it"]
        XCTAssertTrue(link.waitFor(timeout: 10), "the opener")
        link.tap()
        XCTAssertTrue(app.webViews.staticTexts["Closes Itself"].waitFor(timeout: 10), "the private page")
        app.openTabsMenu()
        let closeOthers = app.buttons["menu.closeOtherTabs"]
        XCTAssertTrue(closeOthers.waitFor(timeout: 3))
        closeOthers.tap()
        XCTAssertTrue(closeOthers.waitForNonExistence(timeout: 3))
        return app
    }

    private func openShareSheet(_ app: XCUIApplication) -> XCUIElement {
        app.buttons["more"].firstMatch.tap()
        let share = app.buttons["menu.share"]
        XCTAssertTrue(share.waitFor(timeout: 3))
        share.tap()
        let sheet = app.otherElements["ActivityListView"].firstMatch
        XCTAssertTrue(sheet.waitFor(timeout: 8), "the Share sheet opened")
        return sheet
    }

    /// An empty private tab has nothing to hide. A test run without `-PlainPrivateLock` never locks
    /// either (as a device with no passcode: `PrivateLockRules`).
    func testNoLockWithoutAPageOrAPasscode() throws {
        var app = try launch(["-PlainPrivate", "-PlainPrivateLock", "faceID"])
        // The empty private tab settles before the app leaves
        pause(1)
        leaveAndReturn(app)
        // Proves nothing appears: there is no state to wait for
        pause(1)
        XCTAssertFalse(unlockButton(app).exists, "an empty private tab stays open")
        app.terminate()

        app = try launchPrivatePage(nil)
        leaveAndReturn(app)
        // Proves nothing appears: there is no state to wait for
        pause(1)
        XCTAssertFalse(unlockButton(app).exists, "a test run never asks for the owner's face")
        XCTAssertTrue(waitForGone(app.otherElements["privateShield"]), "the cover goes once active")
    }

    /// As in Safari. Once it stops, the next return locks.
    func testPlayingMediaHoldsTheLock() throws {
        try startServer()
        let app = try launch([
            "-PlainOpenPrivate", "http://" + server.address("/audio"), "-PlainPrivateLock", "faceID",
            "-PlainPrivateLockAnswer", "cancel",
        ])
        let play = app.webViews.buttons["Play Audio"]
        XCTAssertTrue(play.waitFor(timeout: 10), "the audio page")
        play.tap()
        XCTAssertTrue(app.webViews.staticTexts["Audio playing"].waitFor(timeout: 10), "the audio plays")
        // Playback runs a moment before the app leaves (the app reads it on leaving)
        pause(1)
        leaveAndReturn(app)
        // Proves nothing appears: there is no state to wait for
        pause(1)
        XCTAssertFalse(unlockButton(app).exists, "playing private media keeps private open")
        XCTAssertTrue(app.webViews.staticTexts["Audio playing"].exists, "it played on while away")
        // Stopped: the next time away locks.
        app.webViews.buttons["Pause Audio"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Audio paused"].waitFor(timeout: 5))
        // The pause reaches the app before it leaves (it reads playback on leaving)
        pause(1)
        leaveAndReturn(app)
        XCTAssertTrue(unlockButton(app).waitFor(timeout: 3), "nothing plays: locked")
    }

    /// Its video and sound go on, and the page (or the field being typed in) is as it was once
    /// Control Center closes.
    func testControlCenterCoversAndGivesBack() throws {
        try startServer()
        let app = try launch([
            "-PlainOpenPrivate", "http://" + server.address("/autoplay"), "-PlainPrivateLock", "faceID",
            "-PlainPrivateLockAnswer", "cancel",
        ])
        XCTAssertTrue(app.webViews.staticTexts["Playing inline"].waitFor(timeout: 10), "the muted video plays")
        try underControlCenter(app)
        XCTAssertTrue(app.webViews.staticTexts["Never paused"].isHittable, "the page is back, its video never paused")

        app.submit(server.address("/audio"))
        let play = app.webViews.buttons["Play Audio"]
        XCTAssertTrue(play.waitFor(timeout: 10), "the audio page")
        play.tap()
        XCTAssertTrue(app.webViews.staticTexts["Audio playing"].waitFor(timeout: 10), "the audio plays")
        try underControlCenter(app)
        XCTAssertTrue(app.webViews.staticTexts["Audio playing"].isHittable, "the page is back, its sound never stopped")

        app.buttons["addressPill"].firstMatch.tap()
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 3) && field.hasKeyboardFocus)
        try underControlCenter(app)
        XCTAssertTrue(waitUntil(timeout: 3) { field.hasKeyboardFocus }, "the field has the keyboard again")
        field.typeText("words")
        XCTAssertTrue((field.value as? String)?.contains("words") == true, "typing goes on: \(String(describing: field.value))")
    }

    private func underControlCenter(_ app: XCUIApplication) throws {
        // The window's size, not the app's: on the open Duo the app's frame reads 669 points wide, its window's 951.
        let window = app.windows.firstMatch.frame
        let openScreen = isDuoDevice && max(window.width, window.height) >= 750
        let over = openSomethingOver(app)
        // The Duo's open screen may open nothing: `goingInactiveCoversAndGivesBack` stands there.
        if over == nil, openScreen { throw XCTSkip("nothing opened over Plain on the open screen") }
        XCTAssertNotNil(over, "covered")
        print("COVERED BY \(over ?? "nothing")")
        XCTAssertFalse(app.buttons["addressPill"].exists, "VoiceOver finds nothing under the cover")
        // Playback runs on for a moment under the cover
        pause(2)
        if openScreen {
            // The swipe up leaves Control Center open on the Duo simulator's open screen: the way back is
            // `goingInactiveCoversAndGivesBack`'s, in a window of that size.
            throw XCTSkip("covered; Control Center stays open on the open screen")
        }
        XCUIApplication.goHome()
        XCTAssertTrue(waitForGone(app.otherElements["privateShield"], timeout: 5), "active again: the cover goes")
        XCTAssertEqual(app.state, .runningForeground)
    }

    /// Plain stays on screen, inactive: Control Center, and on the Duo, whose open screen does not
    /// take that swipe, the same one from Plain's own top edge, then Notification Center. Returns
    /// what covered Plain; nil when nothing opened.
    private func openSomethingOver(_ app: XCUIApplication) -> String? {
        let shield = app.otherElements["privateShield"]
        openControlCenter(over: app)
        if shield.waitFor(timeout: 5) { return "Control Center" }
        guard isDuoDevice else { return nil }
        let window = app.windows.firstMatch
        for (name, x) in [("Control Center, corner", 0.98), ("Control Center, status", 0.95), ("Notification Center", 0.25)] {
            window.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.002))
                .press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.7)))
            if shield.waitFor(timeout: 3) { return name }
        }
        return nil
    }

    /// From the right end of Plain's own window: on the closed Duo the system's first window is
    /// half as wide as the screen, and a swipe from its end pulls down Notification Center, which
    /// sends Plain to the background, and that locks.
    private func openControlCenter(over app: XCUIApplication) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let width = app.windows.firstMatch.frame.width
        springboard.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: width - 20, dy: 4))
            .press(forDuration: 0.05, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.7)))
    }

    func testMediaEndingWhileAwayLocksOnReturn() throws {
        try startServer()
        let app = try launch([
            "-PlainOpenPrivate", "http://" + server.address("/audio-tail"), "-PlainPrivateLock", "faceID",
            "-PlainPrivateLockAnswer", "cancel",
        ])
        let play = app.webViews.buttons["Play Audio"]
        XCTAssertTrue(play.waitFor(timeout: 10), "the audio page")
        play.tap()
        XCTAssertTrue(app.webViews.staticTexts["Audio playing"].waitFor(timeout: 10), "the audio plays")
        // It plays on until Plain leaves, then four seconds more: it ends while Plain is away.
        leaveAppAndReturn(app, away: 8)
        XCTAssertTrue(unlockButton(app).waitFor(timeout: 5), "nothing plays any more: locked on return")
    }

    /// Behind a regular screen: a cold start is never private. The switcher's Private side shows
    /// the locked screen, which asks by itself; the unlocked tab has its page and its history back.
    /// Closing the last private tab leaves nothing for the next launch.
    func testRelaunchKeepsPrivateTabsLocked() throws {
        try startServer()
        var app = try launch([
            "-PlainTestStore", "-PlainResetStore", "-PlainPrivateLock", "faceID", "-PlainOpenPrivate", "http://" + server.address("/a"),
            // A regular page too, so every launch has the Tabs button.
            "-PlainOpen", "http://" + server.address("/c"),
        ])
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 10))
        // A second page in the same tab: its history comes back too.
        app.webViews.links["Go to B"].firstMatch.tap()
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 10))
        XCUIApplication.leaveForAnotherApp()
        // The app saves its tabs on leaving; nothing shows that from outside
        pause(2)
        app.terminate()

        app = try launch(["-PlainTestStore", "-PlainPrivateLock", "faceID", "-PlainPrivateLockAnswer", "cancel,unlock"])
        // Proves nothing appears: there is no state to wait for
        pause(1)
        XCTAssertFalse(unlockButton(app).exists, "a relaunch opens regular: nothing over it")
        app.closeSearchSheet()
        let pill = app.buttons["addressPill"]
        XCTAssertTrue(pill.waitFor(timeout: 3))
        XCTAssertFalse(pill.label.contains("Private"), "a relaunch is never private: \(pill.label)")
        app.openSwitcher()
        openLockedPrivateSide(app)
        let card = app.descendants(matching: .any).matching(identifier: "tabCard").firstMatch
        XCTAssertTrue(card.waitFor(timeout: 3), "the kept private tab is in the list")
        card.tap()
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 10), "its page came back")
        app.buttons["back"].firstMatch.tap()
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 10), "and its history")

        // The last private tab closed: the next launch has none.
        app.openTabsMenu()
        let close = app.buttons["menu.closeTab"]
        XCTAssertTrue(close.waitFor(timeout: 3))
        close.tap()
        // The close is saved before the app is killed; nothing shows that from outside
        pause(2)
        app.terminate()
        app = try launch(["-PlainTestStore", "-PlainPrivateLock", "faceID"])
        app.closeSearchSheet()
        app.openSwitcher()
        XCTAssertTrue(app.buttons["galleryPrivate"].waitFor(timeout: 3))
        app.buttons["galleryPrivate"].tap()
        // Proves nothing appears: there is no state to wait for
        pause(1)
        XCTAssertFalse(unlockButton(app).exists, "nothing kept, nothing locked")
        let kept = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@ AND label BEGINSWITH %@", "tabCard", "Plain Test"))
        XCTAssertFalse(kept.firstMatch.exists, "no private tab came back")
    }

    /// Locked like the other private tabs. Wide windows only (a split needs two panes): an iPad.
    func testRelaunchKeepsAPrivateSplit() throws {
        try skipUnlessAWideWindowIsPossible()
        try startServer()
        var app = try launch([
            "-PlainTestStore", "-PlainResetStore", "-PlainPrivateLock", "faceID", "-PlainSplit",
            "-PlainOpen", "http://" + server.address("/c"),
            "-PlainOpenPrivate", "http://" + server.address("/a") + ",http://" + server.address("/b"),
        ])
        try XCTSkipUnless(app.windows.firstMatch.frame.width >= 700, "a split needs a wide window")
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 10))
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 15), "the private split shows both pages")
        XCUIApplication.leaveForAnotherApp()
        // The app saves its tabs on leaving; nothing shows that from outside
        pause(2)
        app.terminate()

        app = try launch(["-PlainTestStore", "-PlainPrivateLock", "faceID", "-PlainPrivateLockAnswer", "cancel,unlock"])
        app.closeSearchSheet()
        app.openSwitcher()
        openLockedPrivateSide(app)
        let splitClose = app.buttons.matching(identifier: "closeSplit").firstMatch
        XCTAssertTrue(splitClose.waitFor(timeout: 3), "the private split came back as one split card")
        app.descendants(matching: .any).matching(identifier: "tabCard").firstMatch.tap()
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 10), "its left page")
        XCTAssertTrue(app.webViews.staticTexts["Page B"].waitFor(timeout: 10), "and its right page, side by side")
    }

    /// A cancel stays locked with no second ask (no loop as the system's sheet comes and goes); the
    /// button asks again. The next return asks by itself again, and a yes opens the page with no
    /// tap.
    func testAsksByItselfOncePerAppearance() throws {
        let app = try launchPrivatePage(answer: "cancel,cancel,unlock")
        leaveAndReturn(app)
        let unlock = unlockButton(app)
        XCTAssertTrue(unlock.waitFor(timeout: 3), "locked")
        // Proves no second ask comes: there is no state to wait for
        pause(2)
        XCTAssertTrue(unlock.exists, "one ask per appearance: a cancel is not asked again")
        tapUnlock(app)
        // Proves a cancel leaves it locked: there is no state to wait for
        pause(1)
        XCTAssertTrue(unlock.exists, "the button asked: cancelled again")
        leaveAndReturn(app)
        XCTAssertTrue(waitForGone(app.otherElements["privateShield"], timeout: 5), "the return asked by itself and unlocked")
        XCTAssertTrue(app.webViews.staticTexts["Page A"].isHittable, "the page with no tap")
    }

    /// Closing one while others remain is not leaving private. From the tabs menu, as the strip,
    /// the sidebar and ⌘W close, and from the switcher.
    func testClosingAPrivateTabKeepsPrivateOpen() throws {
        try startServer()
        let app = try launch([
            "-PlainOpenPrivate", "http://" + server.address("/a") + ",http://" + server.address("/b") + ",http://" + server.address("/c"),
            "-PlainPrivateLock", "faceID", "-PlainPrivateLockAnswer", "cancel",
        ])
        XCTAssertTrue(app.webViews.staticTexts["Page C"].waitFor(timeout: 10))
        app.openTabsMenu()
        let close = app.buttons["menu.closeTab"]
        XCTAssertTrue(close.waitFor(timeout: 3))
        close.tap()
        // Proves nothing appears: there is no state to wait for
        pause(1)
        XCTAssertFalse(unlockButton(app).exists, "a close that stays in private never locks")
        XCTAssertFalse(app.otherElements["privateShield"].exists)
        // The switcher's ×.
        app.openSwitcher()
        let cardClose = app.buttons["closeTab"].firstMatch
        XCTAssertTrue(cardClose.waitFor(timeout: 3))
        cardClose.tap()
        // Proves nothing appears: there is no state to wait for
        pause(1)
        XCTAssertFalse(unlockButton(app).exists, "nor from the switcher")
    }

    /// A news site's autoplay is not media the user hears.
    func testMutedAutoplayDoesNotHoldTheLock() throws {
        try startServer()
        let app = try launch([
            "-PlainOpenPrivate", "http://" + server.address("/autoplay"), "-PlainPrivateLock", "faceID",
            "-PlainPrivateLockAnswer", "cancel",
        ])
        XCTAssertTrue(app.webViews.staticTexts["Playing inline"].waitFor(timeout: 10), "the muted video plays")
        // Playback runs a moment before the app leaves (the app reads it on leaving)
        pause(1)
        leaveAndReturn(app)
        XCTAssertTrue(unlockButton(app).waitFor(timeout: 3), "muted playback: locked")
    }

    /// `PLAIN_CAPTURE=1`: the cover while Control Center makes the app inactive, and the locked
    /// screen with each button.
    func testCaptureLock() throws {
        // Capture only: the pauses pace the shots.
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        var covered = false
        for biometry in ["faceID", "touchID", "opticID", "none"] {
            let app = try launchPrivatePage(biometry, answer: biometry == "faceID" ? "cancel,unlock" : "cancel")
            if biometry == "faceID" {
                attachEveryScreen("lock-0-page")
                // Control Center over the app: it resigns active and the cover goes up.
                covered = openSomethingOver(app) != nil
                if covered {
                    pause(1)
                    attachEveryScreen("lock-1-cover-control-center")
                }
                leaveAppAndReturn(app)
            } else {
                leaveAndReturn(app)
            }
            XCTAssertTrue(unlockButton(app).waitFor(timeout: 3))
            pause(0.5)
            attachEveryScreen("lock-2-locked-\(biometry)")
            if biometry == "faceID" {
                if !isDuoDevice {
                    XCUIDevice.shared.orientation = .landscapeLeft
                    pause(1)
                    attachEveryScreen("lock-2-locked-landscape")
                    XCUIDevice.shared.orientation = .portrait
                    pause(1)
                }
                tapUnlock(app)
                pause(0.12)
                attachEveryScreen("lock-3-unlocking-fade")
                pause(0.6)
                attachEveryScreen("lock-4-unlocked")
            }
            app.terminate()
        }
        if !covered, isDuoDevice { throw XCTSkip("nothing opened over Plain: the cover has no picture") }
        XCTAssertTrue(covered, "Control Center opened")
    }

    /// For a 30 fps frame strip (`PLAIN_CAPTURE=1`; the run records the screen): the locked screen
    /// held, then Unlock and the fade back to the page.
    func testCaptureUnlockMotion() throws {
        // Capture only: the pauses pace the shots.
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = try launchPrivatePage(answer: "cancel,unlock")
        leaveAndReturn(app)
        XCTAssertTrue(unlockButton(app).waitFor(timeout: 3))
        pause(2)
        tapUnlock(app)
        XCTAssertTrue(waitForGone(app.otherElements["privateShield"]))
        pause(1.5)
    }

    /// For a film: the system's own prompt, answered as the Simulator's menu does, then the ink: New Private Tab
    /// from a page, a link's Open in Private Tab, and the switcher's Private side.
    func testCaptureTheAskThenTheInk() throws {
        // Capture only: the pauses pace the shots.
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        executionTimeAllowance = 600
        try startServer()
        Self.enrollBiometrics(true)
        addTeardownBlock { await Self.enrollBiometrics(false) }
        let app = try launch([
            "-PlainUITestNoMenuDrag", "-PlainPrivateLock", "system", "-PlainOpen", "http://" + server.address("/opener"),
        ])
        // The ink's part of the GPU is made at idle.
        pause(6)
        func openLink() {
            app.webViews.links["Read the long page"].firstMatch.press(forDuration: 1.2)
            let item = app.buttons["Open in Private Tab"]
            XCTAssertTrue(item.waitFor(timeout: 8))
            pause(1)
            item.tap()
        }
        func leave() {
            app.buttons["more"].firstMatch.tap()
            let leave = app.buttons["more.leavePrivate"].firstMatch
            XCTAssertTrue(leave.waitFor(timeout: 8) && leave.waitForStableFrame())
            leave.tap()
            pause(4)
            app.closeSearchSheet()
            pause(2)
            // Back on the page the links are on.
            app.pickInTabsMenu("menu.closeTab")
            app.waitForPage("Opener Page")
            pause(2)
        }
        func answer(_ name: String, until isOpen: () -> Bool) {
            pause(2)
            attachEveryScreen("ask-\(name)")
            // The first ask of an app: may it use Face ID?
            let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
            if allow.exists {
                allow.tap()
                pause(2)
                attachEveryScreen("ask-\(name)-allowed")
            }
            XCTAssertFalse(app.otherElements["privateShield"].exists, "no locked screen under the prompt")
            // An answer is lost until the prompt has started to look, which the first one takes long to do.
            for _ in 1...25 where !isOpen() {
                Self.answerBiometrics()
                pause(1)
            }
            pause(3)
        }
        openLink()
        pause(4)
        leave()
        openLink()
        answer("link") { app.webViews.staticTexts["Long Read"].exists }
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].exists && !app.otherElements["privateShield"].exists)
        leave()
        app.pickInTabsMenu("menu.newPrivateTab")
        answer("new-tab") { app.textFields["searchField"].firstMatch.exists }
        XCTAssertTrue(app.textFields["searchField"].firstMatch.exists, "the field after the prompt")
        app.closeSearchSheet()
        pause(2)
        leave()
        app.openSwitcher()
        pause(2)
        app.buttons["galleryPrivate"].firstMatch.tap()
        answer("switcher") { app.buttons["galleryPrivate"].isSelected }
        XCTAssertTrue(app.buttons["galleryPrivate"].isSelected)
        app.terminate()
    }

    /// For its Face ID and Touch ID: its Features menu posts them.
    private static func enrollBiometrics(_ isEnrolled: Bool) {
        var token: Int32 = 0
        notify_register_check("com.apple.BiometricKit.enrollmentChanged", &token)
        notify_set_state(token, isEnrolled ? 1 : 0)
        notify_post("com.apple.BiometricKit.enrollmentChanged")
        notify_cancel(token)
    }

    private static func answerBiometrics() {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        notify_post("com.apple.BiometricKit_Sim.\(context.biometryType == .touchID ? "fingerTouch" : "pearl").match")
    }

    /// The two ways private leaves the locked screen without an unlock, for a frame strip
    /// (`PLAIN_CAPTURE=1`; the run records the screen). Under the shield, lists change at once.
    func testCaptureLeaveMotion() throws {
        // Capture only: the pauses pace the shots.
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        try startServer()
        let leave: (XCUIApplication) -> XCUIElement = { $0.buttons["privateLock.leave"] }
        let pages = ["/opener", "/b", "/a"].map { "http://" + server.address($0) }.joined(separator: ",")
        let lock = ["-PlainPrivateLock", "faceID", "-PlainPrivateLockAnswer", "cancel"]
        let app = try launch(["-PlainOpenPrivate", pages] + lock)
        XCTAssertTrue(app.webViews.staticTexts["Page A"].waitFor(timeout: 10), "the private page")
        pause(1)
        leaveAndReturn(app)
        XCTAssertTrue(leave(app).waitFor(timeout: 3))
        pause(2)
        leave(app).tap()
        XCTAssertTrue(waitForGone(leave(app)))
        pause(1.5)
        app.terminate()

        let last = try launchPageThatClosesItself()
        leaveAndReturn(last)
        XCTAssertTrue(leave(last).waitFor(timeout: 3))
        XCTAssertTrue(waitForGone(leave(last), timeout: 40), "the lock opens with the last page")
        pause(1.5)
    }

    /// For a frame strip (`PLAIN_CAPTURE=1`; the run records the screen): from another app, from
    /// the Home Screen and from the app switcher. Only the locked screen shows on the way.
    func testCaptureReturnMotion() throws {
        // Capture only: the pauses pace the shots.
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let app = try launchPrivatePage(answer: "cancel")
        let leave = app.buttons["privateLock.leave"]
        leaveAndReturn(app)
        XCTAssertTrue(leave.waitFor(timeout: 5), "locked after another app")
        pause(2)

        // The Duo simulator drops Home presses: the Home Screen and the app switcher are shot elsewhere.
        guard !isDuoDevice else { return }
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.waitForBackground())
        pause(2)
        let icon = springboard.icons.matching(NSPredicate(format: "label == 'Plain'")).firstMatch
        XCTAssertTrue(icon.waitFor(timeout: 5), "Plain's icon")
        icon.tap()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5) && leave.waitFor(timeout: 5), "locked after the Home Screen")
        pause(2)

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.waitForBackground())
        pause(2)
        springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.999)).press(
            forDuration: 0.05, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)),
            withVelocity: .slow, thenHoldForDuration: 1
        )
        pause(1.5)
        attachMainScreen("return-switcher")
        let card = springboard.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'card:' AND identifier CONTAINS 'plainbrowser:'")).firstMatch
        XCTAssertTrue(card.waitFor(timeout: 5), "Plain's card in the app switcher")
        card.tap()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5) && leave.waitFor(timeout: 5), "locked after the app switcher")
        pause(2)
    }

    private func waitForGone(_ element: XCUIElement, timeout: TimeInterval = 3) -> Bool {
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        return fastWait(for: [gone], timeout: timeout) == .completed
    }

}
