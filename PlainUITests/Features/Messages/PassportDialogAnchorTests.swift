import XCTest

/// Every Passport confirmation comes from the control that asked (owner, 2026-12-09, on the Duo:
/// "the dialogs for Sign Out and Delete Account show way off, like in the top of the screen;
/// they should come from the button it came from"). iOS 27 draws a confirmation dialog as a
/// popover pointing at the view it hangs on, on the phones too: these check that it sits beside
/// its control, on the screen. A wide screen must show the popover; a phone may show the bottom
/// sheet instead (the system's choice), which is checked at the bottom.
/// Each dialog still answers: a tap outside (or Cancel) closes it and the control works again.
/// Scenes: `-PlainPassport home|setup-missing|banned` (`PassportHost.startDebug`).
@MainActor
final class PassportDialogAnchorTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    private func launch(_ scene: String, ready: String, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", scene] + extra
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)[ready].firstMatch.waitFor(timeout: 15), "no \(ready) in the \(scene) scene")
        return app
    }

    /// To the list's end, where Sign Out and Delete Account are.
    private func scrollToEnd(_ app: XCUIApplication) {
        scrollUntilHittable(app, app.buttons["passportDelete"])
    }

    private static let signOutTitle = "Messages on this"
    private static let deleteTitle = "Your Passport, username and messages are deleted."
    /// Start Fresh's warning, its own words under the title (MessagesWording.startFreshWarning).
    static let startFreshWarning = "Earlier messages stay on your other devices"

    /// Asked, cancelled, asked again (nothing left stuck), then answered: the account signs out.
    func testSignOutAsksFromItsRow() {
        let app = launch("home", ready: "passportCard")
        scrollToEnd(app)
        let signOut = app.buttons["passportSignOut"]
        XCTAssertTrue(signOut.waitFor(timeout: 3) && signOut.isHittable, "Sign Out can't be reached")
        signOut.tap()
        assertDialog(in: app, title: Self.signOutTitle, confirm: "Sign Out", comesFrom: signOut, shot: "passport-signout-confirm")
        signOut.tap()
        assertDialog(in: app, title: Self.signOutTitle, confirm: "Sign Out", comesFrom: signOut, answer: true)
        XCTAssertTrue(app.descendants(matching: .any)["passportContinueWithApple"].firstMatch.waitFor(timeout: 10), "the answer did not sign out")
    }

    /// Asked and cancelled, then the other question (one question's state never blocks the
    /// other), then answered: an Apple account is deleted.
    func testDeleteAccountAsksFromItsWords() {
        let app = launch("delete-apple", ready: "passportCard")
        scrollToEnd(app)
        let delete = app.buttons["passportDelete"]
        let signOut = app.buttons["passportSignOut"]
        XCTAssertTrue(delete.isHittable, "Delete Account can't be reached")
        delete.tap()
        assertDialog(in: app, title: Self.deleteTitle, confirm: "Delete Account", comesFrom: delete, shot: "passport-delete-confirm")
        signOut.tap()
        assertDialog(in: app, title: Self.signOutTitle, confirm: "Sign Out", comesFrom: signOut)
        delete.tap()
        assertDialog(in: app, title: Self.deleteTitle, confirm: "Delete Account", comesFrom: delete, answer: true)
        XCTAssertTrue(app.descendants(matching: .any)["passportContinueWithApple"].firstMatch.waitFor(timeout: 10), "the answer did not delete")
    }

    /// Asked twice, cancelled twice: the choice stays where it was.
    func testStartFreshAsksFromItsButton() {
        let app = launch("setup-missing", ready: "passportStartFresh")
        let button = app.buttons["passportStartFresh"]
        XCTAssertTrue(button.isHittable, "Start Fresh can't be reached")
        for round in 0..<2 {
            button.tap()
            assertDialog(in: app, title: "Start fresh on this", confirm: "Start Fresh", comesFrom: button,
                         shot: round == 0 ? "passport-startfresh-confirm" : nil, message: Self.startFreshWarning, alertAtLargeText: true)
        }
        XCTAssertTrue(button.isHittable, "Start Fresh went away after Cancel")
    }

    /// The plain Start Fresh under Try Again asks the same way, and is answered the same way.
    func testThePlainStartFreshAsksFromItsButton() {
        let app = launch("setup-many", ready: "passportStartFresh")
        let button = app.buttons["passportStartFresh"]
        XCTAssertTrue(button.isHittable, "Start Fresh can't be reached")
        button.tap()
        assertDialog(in: app, title: "Start fresh on this", confirm: "Start Fresh", comesFrom: button,
                     shot: "passport-startfresh-plain-confirm", message: Self.startFreshWarning, alertAtLargeText: true)
        XCTAssertTrue(button.isHittable, "Start Fresh went away after Cancel")
    }

    /// The banned Passport's two buttons, each with its own question; Sign Out's answer works.
    func testBannedSignOutAndDeleteAskFromTheirButtons() {
        let app = launch("banned", ready: "banned.signOut")
        let signOut = app.buttons["banned.signOut"]
        scrollUntilHittable(app, signOut)
        signOut.tap()
        assertDialog(in: app, title: Self.signOutTitle, confirm: "Sign Out", comesFrom: signOut, shot: "passport-banned-signout-confirm")
        let delete = app.buttons["banned.deleteAccount"]
        // Below the fold at the largest text on a short screen (the Duo's inner, matrix-t3): the
        // notice scrolls to it, as a person would.
        scrollUntilHittable(app, delete)
        XCTAssertTrue(delete.isHittable, "the banned Delete Account can't be reached")
        delete.tap()
        assertDialog(in: app, title: Self.deleteTitle, confirm: "Delete Account", comesFrom: delete, shot: "passport-banned-delete-confirm")
        scrollUntilHittable(app, signOut)
        signOut.tap()
        assertDialog(in: app, title: Self.signOutTitle, confirm: "Sign Out", comesFrom: signOut, answer: true)
        XCTAssertTrue(app.descendants(matching: .any)["bannedNotice"].firstMatch.waitForNonExistence(timeout: 10),
                      "the banned Passport's Sign Out did not sign out")
    }

    /// A frame strip of Delete Account's question arriving from its words, at a tenth of the
    /// speed (`-PlainAnimationSpeed`), for reading the motion. Runs on request (`PLAIN_CAPTURE=1`).
    func testCaptureDeleteAccountArrivalStrip() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = launch("home", ready: "passportCard", extra: ["-PlainAnimationSpeed", "0.1"])
        pause(6)
        let delete = app.buttons["passportDelete"]
        scrollUntilHittable(app, delete)
        pause(8)
        XCTAssertTrue(delete.isHittable, "Delete Account can't be reached")
        delete.tap()
        let start = Date()
        var index = 0
        while Date().timeIntervalSince(start) < 6 {
            index += 1
            attachScreens("passport-delete-strip-\(String(format: "%02d", index))")
        }
    }
}

extension XCTestCase {
    /// The confirmation titled `title` (its start) is up with `confirm`, and comes from `source`:
    /// a popover beside it, on the screen, its arrow toward it (a phone may show the bottom sheet
    /// instead). Its answer is enabled and can be tapped. Then `answer` taps it, or
    /// a dismissal (Cancel, or a tap outside a popover) closes it and leaves `source` usable.
    @MainActor
    func assertDialog(in app: XCUIApplication, title: String, confirm: String, comesFrom source: XCUIElement, shot name: String? = nil,
                      message: String? = nil, answer: Bool = false, alertAtLargeText: Bool = true,
                      file: StaticString = #filePath, line: UInt = #line) {
        let titleText = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        XCTAssertTrue(titleText.waitFor(timeout: 5), "no confirmation \"\(title)…\"", file: file, line: line)
        // At the accessibility text sizes every question (Start Fresh, Sign Out, Delete Account)
        // is Plain's own question sheet: a popover there is a narrow column over its own control,
        // and the system's alert cut its Cancel at the largest size on the Duo's inner screen
        // (`AccessibleQuestion`). At other sizes that sheet is the bug. The row's text size comes
        // from the matrix (`PLAIN_MATRIX_TEXT_SIZE`); without it the simulator's default, Large.
        // Not the title's height: on the Duo's inner screen the sheet is wide and the title one
        // line, as short as two lines at Large (matrix-t3, duo-inner-ax3). The system's alert is
        // never the form for these questions.
        let textSize = ProcessInfo.processInfo.environment["PLAIN_MATRIX_TEXT_SIZE"] ?? "large"
        let isAccessibilitySize = textSize.hasPrefix("accessibility")
        let question = app.descendants(matching: .any)["plainQuestion"].firstMatch
        let alert = app.alerts.firstMatch
        XCTAssertFalse(alert.exists && alert.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch.exists,
                       "the system's alert, not Plain's question", file: file, line: line)
        if question.exists, question.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch.exists {
            XCTAssertTrue(alertAtLargeText, "Plain's question sheet, not a question from its control", file: file, line: line)
            XCTAssertTrue(isAccessibilitySize, "Plain's question sheet at \(textSize), where the question comes from its control", file: file, line: line)
            let answerButton = question.buttons[confirm].firstMatch
            let cancelButton = question.buttons["Cancel"].firstMatch
            // Settled: read and shot once the sheet has stopped sliding in (duo-inner-ax5 once
            // caught an alert part way).
            var last = CGRect.null
            for _ in 0..<20 {
                let now = question.frame.union(answerButton.frame).union(cancelButton.frame)
                if now == last { break }
                last = now
                pause(0.15)
            }
            if let name { attachScreens(name) }
            // The whole warning readable: its start in sight above the answers, and its end
            // scrolled there where it does not fit (ship-gaps' condition, every text size).
            assertWordsReadable(in: app, question: question, answers: [answerButton, cancelButton], message: message, file: file, line: line)
            // Both answers whole inside the question, on the screen: the words may scroll, never them.
            let window = app.windows.firstMatch.frame
            for button in [answerButton, cancelButton] {
                let report = "\(button.label) \(button.frame), question \(question.frame), window \(window)"
                XCTAssertTrue(question.frame.insetBy(dx: -1, dy: -1).contains(button.frame), "an answer cut by the question's edge: \(report)", file: file, line: line)
                XCTAssertTrue(window.contains(button.frame), "an answer off the screen: \(report)", file: file, line: line)
                XCTAssertTrue(button.exists && button.isEnabled && button.isHittable, "the question's \(button.label) is dead: \(report)", file: file, line: line)
            }
            // The answers apart: neither lies over the other.
            XCTAssertFalse(answerButton.frame.intersects(cancelButton.frame), "the answers overlap", file: file, line: line)
            (answer ? answerButton : cancelButton).tap()
            XCTAssertTrue(titleText.waitForNonExistence(timeout: 5), "the question stayed after its answer", file: file, line: line)
            if !answer { assertUsable(app, source, file: file, line: line) }
            return
        }
        if let message {
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", message)).firstMatch.exists,
                          "the confirmation lacks its warning \"\(message)…\"", file: file, line: line)
        }
        XCTAssertFalse(alertAtLargeText && isAccessibilitySize, "the question from its control at \(textSize), where Plain's question sheet is the form",
                       file: file, line: line)
        // The dialog's own answer: the one that can be tapped. Another screen's button with the
        // same words (the Messages list's Start Fresh, under the Passport) is not it.
        let answers = app.buttons.matching(NSPredicate(format: "label == %@ AND identifier != %@", confirm, source.identifier))
        var found: XCUIElement?
        for _ in 0..<20 {
            found = answers.allElementsBoundByIndex.first { $0.isHittable }
            if found != nil { break }
            pause(0.15)
        }
        XCTAssertNotNil(found, "the confirmation has no \(confirm) to tap", file: file, line: line)
        guard let button = found else { return }
        // Settled: the frames are read once the dialog has stopped moving.
        var last = CGRect.null
        for _ in 0..<20 {
            let now = titleText.frame.union(button.frame)
            if now == last { break }
            last = now
            pause(0.15)
        }
        if let name { attachScreens(name) }
        let dialog = titleText.frame.union(button.frame)
        let anchor = source.frame
        let screen = app.windows.firstMatch.frame
        // A sheet runs across the screen; the popover is narrow.
        let isSheet = dialog.width >= screen.width * 0.75
        // 600 pt or wider (the Duo's inner screen, an iPad) must show the popover: the owner's
        // bug was a dialog there that came from nowhere. A narrower screen is checked as
        // whichever form it shows, with the same rules.
        let expected: Bool? = screen.width >= 600 ? false : nil
        // The dialog's own Cancel (the compact sheet always has one), not another screen's.
        let cancel = app.buttons.matching(NSPredicate(format: "label == %@", "Cancel")).allElementsBoundByIndex.first {
            $0.isHittable && $0.frame.midX >= dialog.minX && $0.frame.midX <= dialog.maxX && $0.frame.minY >= titleText.frame.minY
        }
        let report = "dialog \(dialog), control \(anchor), window \(screen), sheet \(isSheet)"
        if let expected { XCTAssertEqual(isSheet, expected, "the wrong form for this width: \(report)", file: file, line: line) }
        XCTAssertTrue(button.isEnabled && button.isHittable, "the confirmation's \(confirm) is dead: \(report)", file: file, line: line)
        XCTAssertTrue(screen.contains(dialog.insetBy(dx: 1, dy: 1)), "the dialog is off the screen: \(report)", file: file, line: line)
        if isSheet {
            // The phone's form, unchanged: the sheet at the bottom of the screen.
            XCTAssertGreaterThan(dialog.maxY, screen.maxY - screen.height * 0.4, "the compact dialog is not at the bottom: \(report)", file: file, line: line)
        } else {
            // Beside the control: the popover's edge (content inset plus its arrow) is close to it,
            // and the arrow's axis runs through it.
            let gap = max(dialog.minX - anchor.maxX, anchor.minX - dialog.maxX, dialog.minY - anchor.maxY, anchor.minY - dialog.maxY, 0)
            XCTAssertLessThanOrEqual(gap, 64, "the popover is not beside its control: \(report)", file: file, line: line)
            let pointsAcross = anchor.midX >= dialog.minX - 32 && anchor.midX <= dialog.maxX + 32
            let pointsAlong = anchor.midY >= dialog.minY - 32 && anchor.midY <= dialog.maxY + 32
            XCTAssertTrue(pointsAcross || pointsAlong, "the popover does not point at its control: \(report)", file: file, line: line)
            // The control stays in sight: the popover sits wholly on one side of the control's
            // middle line (above or below a row, whose words run along that line wherever they
            // are aligned; a footer button's frame is the footer's size, its words on that line
            // too), or wholly beside the control.
            let clear = dialog.maxY <= anchor.midY || dialog.minY >= anchor.midY
                || dialog.maxX <= anchor.minX + 4 || dialog.minX >= anchor.maxX - 4
            XCTAssertTrue(clear, "the popover covers its control: \(report)", file: file, line: line)
        }
        if answer {
            button.tap()
            XCTAssertTrue(titleText.waitForNonExistence(timeout: 5), "the confirmation stayed after its answer", file: file, line: line)
            return
        }
        // A way out: Cancel, or a tap away from the popover and its control: mid-width (the Duo's
        // inner screen keeps its system bar along an edge, where a tap reaches no app), at the
        // first height clear of both.
        if let cancel {
            cancel.tap()
        } else {
            let heights = stride(from: 0.15, through: 0.9, by: 0.05).map { screen.minY + screen.height * $0 }
            let clear = heights.first { y in
                let point = CGPoint(x: screen.midX, y: y)
                return !dialog.insetBy(dx: -16, dy: -16).contains(point) && !anchor.insetBy(dx: -16, dy: -16).contains(point)
            }
            guard let y = clear else {
                XCTFail("no point to tap away from the popover: \(report)", file: file, line: line)
                return
            }
            // From the window itself: the app's own frame on a phone with two screens (the Duo held
            // open lists both) need not start where the window does (matrix-t, duo-inner).
            app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: screen.width / 2, dy: y - screen.minY)).tap()
        }
        XCTAssertTrue(titleText.waitForNonExistence(timeout: 5), "the confirmation stayed after its dismissal", file: file, line: line)
        assertUsable(app, source, file: file, line: line)
    }

    /// After Cancel the control is there, enabled, and can be tapped again (scrolled to only when
    /// it cannot: at the largest text on the Duo's inner screen the plain Start Fresh sits whole
    /// in sight at the list's foot, its tap area past the window's edge, and scrolling for a wholly
    /// visible frame swiped the Passport away; matrix-t4).
    @MainActor
    func assertUsable(_ app: XCUIApplication, _ source: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(source.exists && source.isEnabled, "the control did not come back usable", file: file, line: line)
        if !source.isHittable { scrollUntilHittable(app, source) }
        XCTAssertTrue(source.isHittable, "the control can't be tapped after Cancel: \(source.frame)", file: file, line: line)
    }

    /// Plain's question sheet: the title and words start in sight above the answers, and their end
    /// comes into sight there once the words are dragged (they scroll under the pinned answers
    /// where they do not fit). `message`, when given, is a separate warning that must be there.
    /// Dragged in window space, held at the end: on the Duo's inner screen a swipe's direction
    /// follows the device, and a swipe down would dismiss the sheet.
    @MainActor
    func assertWordsReadable(in app: XCUIApplication, question: XCUIElement, answers: [XCUIElement], message: String?,
                             file: StaticString = #filePath, line: UInt = #line) {
        let texts = question.staticTexts.allElementsBoundByIndex.filter { text in
            // By label, not frame: words scrolled under the pinned answers are still the words.
            text.exists && !text.label.isEmpty && !answers.contains { $0.label == text.label }
        }
        XCTAssertFalse(texts.isEmpty, "the question shows no words", file: file, line: line)
        if let message {
            XCTAssertTrue(texts.contains { $0.label.hasPrefix(message) }, "the question lacks its warning \"\(message)…\"", file: file, line: line)
        }
        func answersTop() -> CGFloat { answers.map(\.frame.minY).min() ?? question.frame.maxY }
        guard let first = texts.min(by: { $0.frame.minY < $1.frame.minY }),
              let last = texts.max(by: { $0.frame.maxY < $1.frame.maxY }) else { return }
        let report = { "words \(texts.map(\.frame)), question \(question.frame), answers' top \(answersTop())" }
        XCTAssertGreaterThanOrEqual(first.frame.minY, question.frame.minY - 1, "the words start above the question: \(report())", file: file, line: line)
        XCTAssertLessThan(first.frame.minY + 20, answersTop(), "the words start under the answers: \(report())", file: file, line: line)
        let window = app.windows.firstMatch
        func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
            window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x - window.frame.minX, dy: y - window.frame.minY))
        }
        var drags = 0
        while last.frame.maxY > answersTop() + 1, drags < 10 {
            let top = max(question.frame.minY, window.frame.minY) + 24, bottom = answersTop() - 12
            guard bottom - top > 24 else { break }
            point(question.frame.midX, bottom).press(forDuration: 0.05, thenDragTo: point(question.frame.midX, top),
                                                     withVelocity: .slow, thenHoldForDuration: 0.2)
            drags += 1
        }
        XCTAssertLessThanOrEqual(last.frame.maxY, answersTop() + 1, "the warning's end can't be brought into sight: \(report())", file: file, line: line)
    }

    /// Swipes the Passport's list until `element` can be tapped (across the screen: a swipe within
    /// one row barely moves the list at the large text sizes). On the Duo's inner screen
    /// XCUITest's swipe directions follow the device's orientation, not the app's (sideways in landscape, upside down held upright), so up may
    /// move the list sideways or back: left, right and down are tried after it, and the first
    /// that brings `element` in wins.
    @MainActor
    func scrollUntilHittable(_ app: XCUIApplication, _ element: XCUIElement) {
        let swipes: [(XCUIElement) -> Void] = [{ $0.swipeUp() }, { $0.swipeLeft() }, { $0.swipeRight() }, { $0.swipeDown() }]
        var tries = swipes.flatMap { Array(repeating: $0, count: 6) }[...]
        // Wholly on the screen, not just its middle at the bottom edge, where a tap asked nothing.
        let window = app.windows.firstMatch
        func inView() -> Bool { element.exists && element.isHittable && window.frame.contains(element.frame) }
        // Swiped on the window, not the app: on a phone with two screens (the Duo held open) the
        // app's frame spans both, so its middle is off the list and a swipe there moved nothing
        // (matrix-t, duo-inner).
        while !inView(), let swipe = tries.popFirst() {
            swipe(window)
        }
        // Settled: a tap on a list still coasting only stops it.
        var last = CGRect.null
        for _ in 0..<20 {
            let now = element.frame
            if now == last { break }
            last = now
            pause(0.2)
        }
    }

    /// Every screen's shot, kept (the Duo has two).
    @MainActor
    func attachScreens(_ name: String) {
        for screen in XCUIScreen.screens {
            let image = screen.screenshot()
            let size = image.image.size
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = XCUIScreen.screens.count > 1 ? "\(name)-\(Int(size.width))x\(Int(size.height))" : name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
