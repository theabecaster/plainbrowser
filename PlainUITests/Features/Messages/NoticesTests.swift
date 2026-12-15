#if DEBUG
import XCTest

/// Moderation notices and appeals (docs/research/mod-notices-design.md §4, docs/state-rules.md
/// "Notices") on the made-up server (`-PlainNotices <scenario>`): the toast once per change and
/// never again, Show into Notices, the list, an appeal sent, failed, limited and answered, a
/// decision that moved on, the banned Passport's appeal, and a server without Notices. Debug
/// builds (the scenarios are Debug hooks).
@MainActor
final class NoticesTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    // MARK: The toast

    /// A removed comment: one toast at the open, Show opens Notices on the entry; the next open
    /// says nothing (the server was told it was seen).
    func testRemovalToastShowsOnceAndOpensNotices() throws {
        let app = launchShell("removed")
        let toast = app.staticTexts["Plain removed your comment on example.com"]
        XCTAssertTrue(toast.waitFor(timeout: 15), "the removal's toast shows at the open")
        app.buttons["toastButton"].tap()
        XCTAssertTrue(notices(app).waitFor(timeout: 10), "Show opens Notices")
        let entry = noticeEntry(NoticeID.removed, in: app)
        XCTAssertTrue(entry.waitFor(timeout: 5), "the entry is listed")
        XCTAssertTrue(title(of: entry).label.hasPrefix("Comment Removed"), "its title and date")
        XCTAssertTrue(entry.staticTexts["Spam and scams"].exists, "the rule by its name")
        XCTAssertTrue(entry.staticTexts["A person at Plain decided this."].exists, "who decided")
        XCTAssertTrue(entry.buttons["notice.appeal"].exists, "Appeal is offered")
        XCTAssertTrue(entry.staticTexts.matching(identifier: "notice.appealBy").firstMatch.exists, "with its last day")

        // Leave and come back: no second toast.
        closePassport(app)
        leaveAppAndReturn(app)
        XCTAssertFalse(toast.waitFor(timeout: 6), "a seen change never toasts again")
    }

    /// With the tab gallery up while the activation's read lands, the toast waits until the
    /// gallery closes, then shows once in the same open (decision 127-2). A second unseen removal
    /// waits for the next open (review 132-5).
    func testToastWaitsForTheGalleryToClose() throws {
        let server = try startTestServer()
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainMessagesFixtures", "-PlainNotices", "removed-held",
            "-PlainOpen", "http://\(server.address("/a"))",
        ]
        app.launch()
        let tabs = app.buttons["tabs"]
        XCTAssertTrue(tabs.waitFor(timeout: 5), "the tabs button is ready")
        tabs.tap()
        let gallery = app.scrollViews["tabGallery"]
        XCTAssertTrue(gallery.waitFor(timeout: 3), "the tab gallery opened")
        func releaseReads() {
            CFNotificationCenterPostNotification(
                CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName("dev.plain.noticesRelease" as CFString), nil, nil, true
            )
        }
        releaseReads()
        let firstToast = app.staticTexts["Plain removed your comment on example.com"]
        let secondToast = app.staticTexts["Plain removed your comment on example.org"]
        let eitherToast = app.staticTexts.matching(
            NSPredicate(
                format: "label == %@ OR label == %@",
                "Plain removed your comment on example.com",
                "Plain removed your comment on example.org"
            )
        ).firstMatch
        XCTAssertFalse(eitherToast.waitFor(timeout: 2), "no toast while the gallery is up")
        app.buttons["galleryDone"].tap()
        XCTAssertTrue(gallery.waitForAbsence(timeout: 3), "the tab gallery closed")
        XCTAssertTrue(firstToast.waitFor(timeout: 10), "the toast shows once the gallery closes")
        XCTAssertTrue(firstToast.waitForAbsence(timeout: 8), "the toast hides")

        // Opening and closing the gallery again in the same open shows neither removal's toast.
        tabs.tap()
        XCTAssertTrue(gallery.waitFor(timeout: 3), "the tab gallery opened again")
        app.buttons["galleryDone"].tap()
        XCTAssertTrue(gallery.waitForAbsence(timeout: 3), "the tab gallery closed again")
        XCTAssertFalse(eitherToast.waitFor(timeout: 4), "at most one toast per open")

        // Leaving and coming back begins a new open, where the second unseen removal toasts.
        leaveAppAndReturn(app)
        releaseReads()
        XCTAssertTrue(secondToast.waitFor(timeout: 15), "the second removal's toast shows in the new open")
    }

    /// Under a top bar, a cold launch into search (address field focused, keyboard up) shows the
    /// Notices toast above the keyboard and hittable, not hidden under it (I1).
    func testRemovalToastShowsAboveTheKeyboardUnderATopBar() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesFixtures", "-PlainNotices", "removed-held"]
        app.launch()

        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 10), "launch opens straight into search")
        // Decide from the launched UI, never from the device model; skip only when chrome is at the bottom.
        try XCTSkipUnless(app.chromeOnTop, "top-bar toast placement applies only when chrome is on top")
        XCTAssertLessThan(field.frame.midY, app.windowFrame.midY, "top-bar address field sits in the top half of the window")

        if !waitUntil(timeout: 5, { field.hasKeyboardFocus }) {
            field.tap()
            XCTAssertTrue(waitUntil(timeout: 5) { field.hasKeyboardFocus }, "the address field has keyboard focus")
        }
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(
            waitUntil(timeout: 10) { keyboard.exists && keyboard.frame.height > 120 },
            "the keyboard is up: exists=\(keyboard.exists) frame=\(keyboard.frame)"
        )
        keyboard.waitForStableFrame(timeout: 3)

        func releaseReads() {
            CFNotificationCenterPostNotification(
                CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName("dev.plain.noticesRelease" as CFString), nil, nil, true
            )
        }
        let toastText = app.staticTexts["Plain removed your comment on example.com"]
        let toastContainer = app.otherElements["toast"].firstMatch
        let toastButton = app.buttons["toastButton"]
        releaseReads()
        XCTAssertTrue(
            waitUntil(timeout: 15) {
                if toastText.exists { return true }
                releaseReads()
                return false
            },
            "the removal's toast shows while the search keyboard is up"
        )

        XCTAssertTrue(toastContainer.waitFor(timeout: 3), "the toast container exists")

        // Wait for the toast's entrance slide to settle before comparing frames.
        let settledAbove = waitUntil(timeout: 3) {
            guard toastContainer.exists, keyboard.exists else { return false }
            let tf = toastContainer.frame, kf = keyboard.frame
            return !tf.isEmpty && kf.height > 120 && tf.maxY <= kf.minY
        }
        XCTAssertTrue(field.hasKeyboardFocus, "the address field still has keyboard focus while the toast shows")
        let keyboardFrame = keyboard.frame
        XCTAssertTrue(
            keyboard.exists && keyboardFrame.height > 120,
            "the keyboard is still up while the toast shows: exists=\(keyboard.exists) frame=\(keyboardFrame)"
        )
        let toastFrame = toastContainer.frame
        XCTAssertFalse(toastFrame.isEmpty, "the toast container has a non-empty frame")
        XCTAssertTrue(
            settledAbove && toastFrame.maxY <= keyboardFrame.minY,
            "toast container must sit above the keyboard: toast=\(toastFrame) keyboard=\(keyboardFrame)"
        )
        XCTAssertTrue(toastContainer.isHittable, "the toast container is hittable above the keyboard")
        XCTAssertTrue(toastButton.exists && toastButton.isHittable, "the toast's Show button is hittable above the keyboard")
    }

    /// A hold is listed, quietly: no toast, the row on the Passport, Appeal at once.
    func testHoldIsListedWithoutToast() throws {
        let app = launchShell("hidden")
        XCTAssertFalse(app.buttons["toastButton"].waitFor(timeout: 6), "a hold has no toast")
        app.terminate()
        let passport = launchPassport("home", notices: "hidden")
        openNotices(passport)
        let entry = noticeEntry(NoticeID.hidden, in: passport)
        XCTAssertTrue(entry.waitFor(timeout: 5), "the hold is listed")
        XCTAssertTrue(title(of: entry).label.hasPrefix("Comment Hidden"))
        XCTAssertTrue(entry.staticTexts["Hidden after reports. A person will decide."].exists)
        XCTAssertTrue(entry.buttons["notice.appeal"].waitFor(timeout: 5), "a hold can be appealed once shown")
    }

    // MARK: Appeals

    /// Appeal opens the field in place; the arrow waits for ten characters; sent, the entry says
    /// "Appeal sent"; at the next open the answer arrives with its toast and the operator's note.
    func testAppealSentThenAnswered() throws {
        let app = launchShell("answer-later")
        openPassportFromSettings(app)
        openNotices(app)
        let entry = noticeEntry(NoticeID.removed, in: app)
        XCTAssertTrue(entry.waitFor(timeout: 5))
        type("Too short", into: entry, in: app)
        XCTAssertFalse(entry.buttons["notice.send"].isEnabled, "the arrow waits for 10 characters")
        app.typeText(" and long enough now.")
        XCTAssertTrue(entry.buttons["notice.send"].isEnabled)
        send(entry.buttons["notice.send"], in: entry, app: app) { entry.descendants(matching: .any)["notice.waiting"].exists }
        XCTAssertTrue(entry.descendants(matching: .any)["notice.waiting"].waitFor(timeout: 10), "the entry says Appeal sent")
        XCTAssertFalse(entry.buttons["notice.appeal"].exists, "one appeal per decision")

        closePassport(app)
        leaveAppAndReturn(app)
        let toast = app.staticTexts["Plain answered your appeal"]
        XCTAssertTrue(toast.waitFor(timeout: 15), "the answer's toast")
        app.buttons["toastButton"].tap()
        let answered = noticeEntry(NoticeID.removed, in: app)
        XCTAssertTrue(answered.descendants(matching: .any)["notice.answered"].waitFor(timeout: 10), "the answer on the entry")
        XCTAssertTrue(answered.staticTexts["Plain kept its decision."].exists)
        XCTAssertTrue(answered.staticTexts["“The link went to a shop selling the same headphones.”"].exists, "the operator's note")
        XCTAssertTrue(answered.descendants(matching: .any).matching(identifier: "notice.support").firstMatch.exists, "the support line: never a dead end")
    }

    /// A reversed appeal keeps its record and shows the moderator's note alongside the reversal line.
    func testReversalShowsTheNote() throws {
        let app = launchShell("reverse-later")
        openPassportFromSettings(app)
        openNotices(app)
        let entry = noticeEntry(NoticeID.removed, in: app)
        XCTAssertTrue(entry.waitFor(timeout: 5))
        type("It was the site's own store, not spam.", into: entry, in: app)
        XCTAssertTrue(entry.buttons["notice.send"].isEnabled)
        send(entry.buttons["notice.send"], in: entry, app: app) { entry.descendants(matching: .any)["notice.waiting"].exists }
        XCTAssertTrue(entry.descendants(matching: .any)["notice.waiting"].waitFor(timeout: 10), "the entry says Appeal sent")

        closePassport(app)
        leaveAppAndReturn(app)
        let toast = app.staticTexts["Plain restored your comment on example.com"]
        XCTAssertTrue(toast.waitFor(timeout: 15), "the reversal's toast")
        app.buttons["toastButton"].tap()
        XCTAssertTrue(notices(app).waitFor(timeout: 10), "Show opens Notices")
        let reversed = noticeEntry(NoticeID.removed, in: app)
        XCTAssertTrue(reversed.descendants(matching: .any)["notice.back"].waitFor(timeout: 10), "the reversal line on the entry")
        let note = reversed.staticTexts.matching(identifier: "notice.note").firstMatch
        XCTAssertTrue(note.waitFor(timeout: 5), "the operator's note shows with a reversal")
        XCTAssertTrue(note.label.contains("Our mistake: the link was the site's own store."), "the note's text: \(note.label)")
    }

    /// A send that fails keeps the words with one line; Try Again (the arrow) sends.
    func testAppealFailureKeepsTheTextAndSendsAgain() throws {
        let app = launchPassport("home", notices: "fails")
        openNotices(app)
        let entry = noticeEntry(NoticeID.removed, in: app)
        type("It was my own shop, not spam.", into: entry, in: app)
        send(entry.buttons["notice.send"], in: entry, app: app) { entry.staticTexts["Couldn't send. Try again."].exists }
        XCTAssertTrue(entry.staticTexts["Couldn't send. Try again."].waitFor(timeout: 10), "the failure's line")
        let field = entry.textViews["notice.field"].exists ? entry.textViews["notice.field"] : entry.textFields["notice.field"]
        XCTAssertEqual(field.value as? String, "It was my own shop, not spam.", "the words stay")
        send(entry.buttons["notice.send"], in: entry, app: app) { entry.descendants(matching: .any)["notice.waiting"].exists }
        XCTAssertTrue(entry.descendants(matching: .any)["notice.waiting"].waitFor(timeout: 10), "the second send goes")
    }

    /// The server's limit: one line with the time it lifts; the words stay.
    func testRateLimitSaysWhen() throws {
        let app = launchPassport("home", notices: "limited")
        openNotices(app)
        let entry = noticeEntry(NoticeID.removed, in: app)
        type("It was my own shop, not spam.", into: entry, in: app)
        let line = entry.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'You can appeal again'")).firstMatch
        send(entry.buttons["notice.send"], in: entry, app: app) { line.exists }
        XCTAssertTrue(line.waitFor(timeout: 10), "the limit's line with its time")
        XCTAssertFalse(entry.descendants(matching: .any)["notice.waiting"].exists, "nothing was sent")
    }

    /// A draft written against a hold meets the removal: the new decision shows, the draft stays,
    /// and it can be sent against the removal.
    func testDecisionThatMovedOnKeepsTheDraft() throws {
        let app = launchPassport("home", notices: "changed")
        openNotices(app)
        let entry = noticeEntry(NoticeID.hidden, in: app)
        type("This was a fair point about the story.", into: entry, in: app)
        send(entry.buttons["notice.send"], in: entry, app: app) { titled("Comment Removed", entry).exists }
        XCTAssertTrue(titled("Comment Removed", entry).waitFor(timeout: 10), "the removal shows in the hold's place")
        XCTAssertTrue(entry.staticTexts["Spam and scams"].exists)
        send(entry.buttons["notice.send"], in: entry, app: app) { entry.descendants(matching: .any)["notice.waiting"].exists }
        XCTAssertTrue(entry.descendants(matching: .any)["notice.waiting"].waitFor(timeout: 10), "sent against the removal")
    }

    // MARK: A banned account

    /// The banned Passport: what the ban stops, the review link opening the appeal in place,
    /// "Appeal sent", the account's other entries one row away, Sign Out and Delete Account.
    func testBannedAccountAppealsInPlace() throws {
        // A ceiling, not a wait. On a loaded iPad simulator XCUITest's typing can leave its wait
        // for the app to idle stuck at 60 s before every later action ("App animations complete
        // notification not received") while the app's main thread is idle (spindump). Seen on
        // origin/dev too: AutoFillTests typing into the search field, 2026-12-10. Here the typing
        // and up to three idle-waiting actions after it (send, a retried send, Notices) come to
        // about 265 s with launch and checks. 300 s is the runner's cap (scripts/test.sh). No
        // plan runs this class on an iPad; the lane's iPad checks do (docs/testing.md, "Raise a
        // deadline only for a wait on something outside Plain").
        // TEMPORARY: a workaround, not the fix. The `ci-green` lane owns the root cause of this
        // iPad typing stall (build/flaky.log, 2026-12-10T09:30 and 11:05) and removes this line
        // with its fix.
        executionTimeAllowance = 300
        let app = launchPassport("banned", notices: "banned")
        XCTAssertTrue(app.descendants(matching: .any)["bannedNotice"].waitFor(timeout: 10))
        XCTAssertTrue(app.staticTexts["You can't use Messages or post comments. Your comments are hidden."].waitFor(timeout: 10))
        let reason = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Reason: Harassment in messages you sent.")).firstMatch
        XCTAssertTrue(reason.waitFor(timeout: 5), "the rule and what it was for, in one line")
        let review = app.buttons["notice.appeal"]
        XCTAssertTrue(review.waitFor(timeout: 5), "Ask for a Review opens the appeal")
        XCTAssertEqual(review.label, "Think it's a mistake? Ask for a Review")
        XCTAssertTrue(app.buttons["banned.signOut"].exists && app.buttons["banned.deleteAccount"].exists, "the ways out stay")
        review.tap()
        let field = app.descendants(matching: .any)["notice.field"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        // The field opens with the keyboard: no second tap on it (an iPad answers one on a
        // focused, empty field with its edit menu).
        if !waitUntil(timeout: 5, { field.hasKeyboardFocus }) { field.tap() }
        field.typeText("I never sent those messages to anyone.")
        XCTAssertTrue(waitUntil(timeout: 5) { (field.value as? String)?.hasSuffix("to anyone.") == true },
                      "the words went in: \(String(describing: field.value))")
        // The arrow is on before the tap that sends.
        let arrow = app.buttons["notice.send"]
        XCTAssertTrue(waitUntil(timeout: 5) { arrow.isEnabled && arrow.isHittable }, "the send arrow is on")
        send(arrow, in: app, app: app) { app.descendants(matching: .any)["notice.waiting"].exists }
        XCTAssertTrue(app.descendants(matching: .any)["notice.waiting"].waitFor(timeout: 10), "Appeal sent")

        app.buttons["banned.notices"].tap()
        XCTAssertTrue(notices(app).waitFor(timeout: 5), "the other entries")
        let answered = noticeEntry(NoticeID.answered, in: app)
        XCTAssertTrue(answered.waitFor(timeout: 5))
        XCTAssertTrue(answered.staticTexts["“The reply named a person and their street.”"].exists)
    }

    /// The answered ban's "Questions: …/support" opens the page in a tab: the Passport closes.
    func testSupportLineOpensInATab() throws {
        let app = launchPassport("banned", notices: "banned-answered")
        let support = app.links["notice.support"].firstMatch
        XCTAssertTrue(support.waitFor(timeout: 10), "the answer's support line")
        // Tapped 10 pt above its words: the line's target reaches 44 pt (`LinkReach`).
        support.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)).withOffset(CGVector(dx: 0, dy: -10)).tap()
        let passport = app.descendants(matching: .any)["passport"].firstMatch
        XCTAssertTrue(passport.waitForAbsence(timeout: 5), "the Passport closes")
        let pill = app.buttons["addressPill"].firstMatch
        XCTAssertTrue(pill.waitFor(timeout: 10), "a tab shows the page")
        // The pill's label names it ("Address"); its value is the page's address.
        XCTAssertTrue(waitUntil(timeout: 10) { (pill.value as? String)?.contains("plainbrowser.com/support") == true },
                      "the support page, in Plain: \(String(describing: pill.value))")
    }

    // MARK: A server without Notices

    /// The routes off (or an old server): no row, no toast, the banned Passport keeps its link.
    func testServerWithoutNoticesShowsNothing() throws {
        let home = launchPassport("home", notices: "off")
        XCTAssertTrue(home.descendants(matching: .any)["passportProfile"].waitFor(timeout: 10))
        XCTAssertFalse(home.buttons["passportNotices"].waitFor(timeout: 3), "no Notices row")
        home.terminate()
        let banned = launchPassport("banned", notices: "off")
        XCTAssertTrue(banned.links["banned.support"].waitFor(timeout: 10), "the support link, as before")
        XCTAssertFalse(banned.buttons["notice.appeal"].exists)
        XCTAssertFalse(banned.buttons["banned.notices"].exists)
    }

    // MARK: Helpers

    enum NoticeID {
        static let removed = "0193a000-0000-7000-8000-000000000001"
        static let hidden = "0193a000-0000-7000-8000-000000000002"
        static let answered = "0193a000-0000-7000-8000-000000000004"
    }

    private func launchShell(_ scenario: String) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesFixtures", "-PlainNotices", scenario]
        app.launch()
        return app
    }

    private func launchPassport(_ scene: String, notices scenario: String) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", scene, "-PlainNotices", scenario]
        app.launch()
        return app
    }

    private func notices(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["notices"].firstMatch
    }

    private func noticeEntry(_ id: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["notice.\(id)"].firstMatch
    }

    private func title(of entry: XCUIElement) -> XCUIElement {
        entry.descendants(matching: .any)["notice.title"].firstMatch
    }

    /// The entry's title when it starts with `prefix`. A query, so it answers false while the
    /// entry is briefly replaced (a changed decision shows a pending row until it is acknowledged)
    /// instead of failing the test as reading `label` would.
    private func titled(_ prefix: String, _ entry: XCUIElement) -> XCUIElement {
        entry.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@ AND label BEGINSWITH %@", "notice.title", prefix)).firstMatch
    }

    private func openNotices(_ app: XCUIApplication) {
        let row = app.buttons["passportNotices"]
        XCTAssertTrue(row.waitFor(timeout: 15), "the Passport has a Notices row")
        row.tap()
        XCTAssertTrue(notices(app).waitFor(timeout: 10), "Notices opens")
    }

    /// Settings' first row opens the Passport.
    private func openPassportFromSettings(_ app: XCUIApplication) {
        let field = app.textFields["searchField"]
        if field.waitFor(timeout: 3), field.hasKeyboardFocus { app.closeSearchSheet() }
        XCTAssertTrue(app.buttons["more"].waitFor(timeout: 10))
        app.buttons["more"].tap()
        XCTAssertTrue(app.buttons["menu.settings"].waitFor(timeout: 3))
        app.buttons["menu.settings"].tap()
        let row = app.buttons["settings.passport"].firstMatch
        XCTAssertTrue(row.waitFor(timeout: 10), "Settings' Passport row")
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["passport"].firstMatch.waitFor(timeout: 10), "the Passport opens")
    }

    /// Back out of Notices, Done on the Passport, then Done on Settings if it was under it:
    /// nothing may stay up, or the next open's toast waits for it.
    private func closePassport(_ app: XCUIApplication) {
        let passport = app.descendants(matching: .any)["passport"].firstMatch
        for _ in 0..<4 where passport.exists {
            if notices(app).exists {
                app.buttons["BackButton"].firstMatch.tap()
                _ = notices(app).waitForAbsence(timeout: 3)
                continue
            }
            app.buttons["Done"].firstMatch.tap()
            _ = passport.waitForAbsence(timeout: 3)
        }
        XCTAssertFalse(passport.exists, "the Passport closed")
        let settings = app.otherElements["settingsSheet"]
        if settings.exists {
            app.buttons["Done"].firstMatch.tap()
            XCTAssertTrue(settings.waitForAbsence(timeout: 3), "Settings closed")
        }
    }

    /// The arrow's tap, made where the arrow rests: an iPad's keyboard can rise after the typing
    /// and slide the sheet under a tap (`tapWhenSettled`). The caller asserts the outcome.
    private func send(_ arrow: XCUIElement, in scope: XCUIElement, app: XCUIApplication, landed: () -> Bool) {
        let failure = scope.descendants(matching: .any)["notice.failure"].firstMatch
        arrow.tapWhenSettled(label: "Send Appeal", failure: failure, keyboard: app.keyboards.firstMatch, landed: landed)
    }

    /// Appeal, then the words into its field.
    private func type(_ text: String, into entry: XCUIElement, in app: XCUIApplication) {
        let appeal = entry.buttons["notice.appeal"]
        XCTAssertTrue(appeal.waitFor(timeout: 10), "Appeal is offered")
        appeal.tap()
        let field = entry.descendants(matching: .any)["notice.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 5), "the field opens in place")
        if !app.keyboards.firstMatch.waitFor(timeout: 2) { field.tap() }
        app.typeText(text)
    }
}
#endif
