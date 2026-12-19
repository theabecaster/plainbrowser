#if DEBUG
import XCTest

/// The Packages place (docs/research/tracking-codes.md §7.5, §7.6), on the made-up data
/// (`-PlainMessagesDesign packages`): More shows Packages only once something is saved; a saved
/// strip's glyph opens the package's detail, which lists the chat that mentioned it and jumps to
/// the message; the list marks a package received with a swipe.
@MainActor
final class PackagesPlaceTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    func testASavedPackageOpensItsDetailAndJumpsToItsMention() throws {
        let app = launch()
        XCTAssertTrue(open("Leo Park", in: app), "Leo's chat opens")
        save("Speakers", carrier: "UPS", in: app)
        // Saved: the glyph opens the detail.
        glyph(carrier: "UPS", in: app).tap()
        let sheet = app.otherElements["packagesSheet"]
        XCTAssertTrue(sheet.waitFor(timeout: 5), "the Packages sheet opens at the package")
        let name = app.textFields["package.detail.name"]
        XCTAssertTrue(name.waitFor(timeout: 3))
        XCTAssertEqual(name.value as? String, "Speakers")
        // Back is the sheet's own, inside it (not the Duo's outer status rail).
        let back = sheet.buttons["BackButton"].firstMatch
        XCTAssertTrue(back.exists, "Back in the sheet's header")
        XCTAssertTrue(sheet.frame.insetBy(dx: -1, dy: -1).contains(back.frame), "Back sits inside the sheet")
        XCTAssertTrue(app.buttons["package.detail.track"].exists)
        let mention = app.buttons["package.detail.mention"].firstMatch
        XCTAssertTrue(mention.waitFor(timeout: 5), "Mentioned In lists Leo's chat")
        XCTAssertTrue(mention.label.contains("Leo Park"), mention.label)
        mention.tap()
        XCTAssertTrue(sheet.waitForAbsence(timeout: 5), "the sheet goes")
        let message = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "The speakers shipped")).firstMatch
        XCTAssertTrue(message.waitFor(timeout: 10), "the chat shows the message")
    }

    func testMoreShowsPackagesOnceSavedAndTheListMarksReceived() throws {
        let app = launch()
        closeMessages(app)
        openMore(app)
        XCTAssertFalse(app.buttons["menu.packages"].exists, "no Packages before a save")
        dismissMenu(app)
        let messages = app.buttons["bar.messages"].firstMatch
        XCTAssertTrue(messages.waitFor(timeout: 3))
        messages.tap()
        XCTAssertTrue(open("Leo Park", in: app), "Leo's chat opens")
        save("Speakers", carrier: "UPS", in: app)
        closeMessages(app)
        openMore(app)
        let packages = app.buttons["menu.packages"]
        XCTAssertTrue(packages.waitFor(timeout: 3), "Packages is a place once something is saved")
        packages.tap()
        let row = app.descendants(matching: .any).matching(identifier: "packages.row").firstMatch
        XCTAssertTrue(row.waitFor(timeout: 5))
        XCTAssertTrue(row.label.contains("Speakers"), row.label)
        row.swipeRight()
        let received = app.buttons["Received"].firstMatch
        XCTAssertTrue(received.waitFor(timeout: 3))
        received.tap()
        XCTAssertTrue(app.staticTexts["Received"].firstMatch.waitFor(timeout: 3), "a Received section")
    }

    /// Frame strips for the design lead: the place with one package and with twenty, the
    /// detail (with Mentioned In), and a row's long-press menu.
    func testCapturePlace() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        for count in [1, 20] {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainMessagesDesign", "packages", "-PlainPackagesSeed", "\(count)", "-PlainNoLaunchSearch"]
            app.launch()
            XCTAssertTrue(app.buttons["more"].waitFor(timeout: 10))
            // The seeded packages are read at launch, off the main thread: More lists them then.
            pause(3)
            openMore(app)
            let packages = app.buttons["menu.packages"]
            XCTAssertTrue(packages.waitFor(timeout: 5))
            shot("place-\(count)-0-more")
            packages.tap()
            let row = app.descendants(matching: .any).matching(identifier: "packages.row").firstMatch
            XCTAssertTrue(row.waitFor(timeout: 5))
            pause(0.8)
            shot("place-\(count)-1-list")
            if count > 1 {
                app.swipeUp()
                pause(0.8)
                shot("place-\(count)-2-list-scrolled")
                app.swipeDown()
                pause(0.8)
            }
            row.press(forDuration: 1.0)
            pause(0.8)
            shot("place-\(count)-3-menu")
            // A tap on the lifted row closes its menu (a point on the screen maps differently on
            // the open Duo); a second one opens the detail if the first did not.
            row.tap()
            pause(0.8)
            if !app.textFields["package.detail.name"].waitFor(timeout: 2) { row.tap() }
            XCTAssertTrue(app.textFields["package.detail.name"].waitFor(timeout: 5))
            pause(1.5)
            shot("place-\(count)-4-detail")
            app.terminate()
        }
    }

    private func shot(_ name: String) { attachShowingScreen(name) }

    // MARK: Helpers

    private func launch() -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "packages", "-PlainMessagesOpen", "list", "-PlainNoLaunchSearch"]
        app.launch()
        return app
    }

    private func glyph(carrier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'chat.package.save' AND (label == %@ OR label BEGINSWITH 'Saved')", "Save package, \(carrier)")
        ).firstMatch
    }

    private func save(_ name: String, carrier: String, in app: XCUIApplication) {
        let save = glyph(carrier: carrier, in: app)
        XCTAssertTrue(save.waitFor(timeout: 15))
        save.tap()
        let field = app.textFields["package.nameField"]
        XCTAssertTrue(field.waitFor(timeout: 5))
        field.typeText(name)
        app.buttons["package.nameSave"].tap()
        let saved = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'chat.package.save' AND label == %@", "Saved, \(name)")
        ).firstMatch
        XCTAssertTrue(saved.waitFor(timeout: 5), "saved")
    }

    private func closeMessages(_ app: XCUIApplication) {
        // From a chat on a phone: back to the list first, where Done is.
        let back = app.buttons["chat.back"].firstMatch
        if back.exists, back.isHittable {
            back.tap()
            pause(0.6)
        }
        let done = app.buttons["messages.done"].firstMatch
        if done.waitFor(timeout: 3), done.isHittable { done.tap() }
        pause(1)
    }

    private func openMore(_ app: XCUIApplication) {
        let more = app.buttons["more"]
        XCTAssertTrue(more.waitFor(timeout: 5))
        more.tap()
        XCTAssertTrue(app.buttons["menu.settings"].waitFor(timeout: 3))
    }

    private func dismissMenu(_ app: XCUIApplication) {
        if app.buttons["menu.settings"].exists {
            // Empty start screen, clear of the bar (a tap there would edit the address on a wide
            // screen) and of a phone's More sheet.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.68)).tap()
        }
        pause(0.5)
    }

    private func open(_ title: String, in app: XCUIApplication) -> Bool {
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        guard list.waitFor(timeout: 30) else { return false }
        pause(1)
        let match = NSPredicate(format: "label BEGINSWITH %@", title)
        let row = app.descendants(matching: .any).matching(identifier: "messages.row").matching(match).firstMatch
        for _ in 0..<4 where !(row.exists && row.isHittable) {
            list.swipeUp()
            pause(0.5)
        }
        guard row.exists else { return false }
        row.tap()
        return app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 10)
    }
}
#endif
