import XCTest

/// Every Passport confirmation comes from the control that asked (owner, 2026-12-09, on the Duo:
/// "the dialogs for Sign Out and Delete Account show way off, like in the top of the screen;
/// they should come from the button it came from"). In a regular width the system draws a
/// confirmation dialog as a popover pointing at the view it hangs on: these check that it sits
/// beside its control, on the screen. In a compact width it stays the bottom sheet it always was.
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
        for _ in 0..<4 { app.swipeUp() }
        _ = app.buttons["passportDelete"].waitFor(timeout: 2)
    }

    func testSignOutAsksFromItsRow() {
        let app = launch("home", ready: "passportCard")
        scrollToEnd(app)
        let signOut = app.buttons["passportSignOut"]
        XCTAssertTrue(signOut.waitFor(timeout: 3) && signOut.isHittable, "Sign Out can't be reached")
        signOut.tap()
        assertDialog(in: app, title: "Messages on this", confirm: "Sign Out", comesFrom: signOut, shot: "passport-signout-confirm")
    }

    func testDeleteAccountAsksFromItsWords() {
        let app = launch("home", ready: "passportCard")
        scrollToEnd(app)
        let delete = app.buttons["passportDelete"]
        XCTAssertTrue(delete.isHittable, "Delete Account can't be reached")
        delete.tap()
        assertDialog(in: app, title: "Your Passport, username and messages are deleted.", confirm: "Delete Account", comesFrom: delete,
                     shot: "passport-delete-confirm")
    }

    func testStartFreshAsksFromItsButton() {
        let app = launch("setup-missing", ready: "passportStartFresh")
        let button = app.buttons["passportStartFresh"]
        XCTAssertTrue(button.isHittable, "Start Fresh can't be reached")
        button.tap()
        assertDialog(in: app, title: "Start fresh on this", confirm: "Start Fresh", comesFrom: button, shot: "passport-startfresh-confirm")
    }

    /// The banned Passport's two buttons, each with its own question.
    func testBannedSignOutAndDeleteAskFromTheirButtons() {
        let app = launch("banned", ready: "banned.signOut")
        let signOut = app.buttons["banned.signOut"]
        signOut.tap()
        assertDialog(in: app, title: "Messages on this", confirm: "Sign Out", comesFrom: signOut, shot: "passport-banned-signout-confirm")
        let delete = app.buttons["banned.deleteAccount"]
        XCTAssertTrue(delete.isHittable, "the banned Delete Account can't be reached")
        delete.tap()
        assertDialog(in: app, title: "Your Passport, username and messages are deleted.", confirm: "Delete Account", comesFrom: delete,
                     shot: "passport-banned-delete-confirm")
    }

    /// A frame strip of Delete Account's question arriving from its words, at a tenth of the
    /// speed (`-PlainAnimationSpeed`), for reading the motion. Runs on request (`PLAIN_CAPTURE=1`).
    func testCaptureDeleteAccountArrivalStrip() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = launch("home", ready: "passportCard", extra: ["-PlainAnimationSpeed", "0.1"])
        pause(6)
        for _ in 0..<4 { app.swipeUp() }
        pause(8)
        let delete = app.buttons["passportDelete"]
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
    /// in a regular width a popover beside it, on the screen, its arrow toward it; in a compact
    /// width the bottom sheet. Then a dismissal closes it and leaves `source` usable.
    @MainActor
    func assertDialog(in app: XCUIApplication, title: String, confirm: String, comesFrom source: XCUIElement, shot name: String? = nil,
                      file: StaticString = #filePath, line: UInt = #line) {
        let titleText = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        XCTAssertTrue(titleText.waitFor(timeout: 5), "no confirmation \"\(title)…\"", file: file, line: line)
        let button = app.buttons.matching(NSPredicate(format: "label == %@ AND identifier != %@", confirm, source.identifier)).firstMatch
        XCTAssertTrue(button.waitFor(timeout: 3), "the confirmation has no \(confirm)", file: file, line: line)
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
        // The compact form is a sheet across the screen; a regular width's popover is narrow.
        let isSheet = dialog.width >= screen.width * 0.75
        // The dialog's own Cancel (the compact sheet always has one), not another screen's.
        let cancel = app.buttons.matching(NSPredicate(format: "label == %@", "Cancel")).allElementsBoundByIndex.first {
            $0.isHittable && $0.frame.midX >= dialog.minX && $0.frame.midX <= dialog.maxX && $0.frame.minY >= titleText.frame.minY
        }
        let report = "dialog \(dialog), control \(anchor), window \(screen), sheet \(isSheet)"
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
            XCTAssertFalse(dialog.intersects(anchor.insetBy(dx: 4, dy: 4)), "the popover covers its control: \(report)", file: file, line: line)
        }
        // A way out: Cancel, or a tap away from the popover and its control.
        if let cancel {
            cancel.tap()
        } else {
            let away = dialog.midY > screen.midY ? CGPoint(x: screen.minX + 24, y: screen.minY + screen.height * 0.3)
                                                  : CGPoint(x: screen.minX + 24, y: screen.maxY - screen.height * 0.2)
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: away.x, dy: away.y)).tap()
        }
        XCTAssertTrue(titleText.waitForNonExistence(timeout: 5), "the confirmation stayed after its dismissal", file: file, line: line)
        XCTAssertTrue(source.exists && source.isEnabled, "the control did not come back usable", file: file, line: line)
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
