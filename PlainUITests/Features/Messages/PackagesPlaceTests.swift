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

    /// Frame strips of live status (owner, 2026-12-18 18:35: show the status designs before
    /// polishing): the list with every state, each state's detail twice (the current step pulses),
    /// and the quiet sign-in row when signed out.
    func testCaptureLiveStatus() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        for signedOut in [false, true] {
            let app = XCUIApplication.introSeen()
            app.launchArguments += ["-PlainMessagesDesign", "packages", "-PlainPackagesSeed", "-PlainNoLaunchSearch"]
                + (signedOut ? ["-PlainPackagesSignedOut"] : [])
            app.launch()
            let prefix = signedOut ? "status-signedout" : "status"
            XCTAssertTrue(app.buttons["more"].waitFor(timeout: 10))
            openMore(app)
            dismissMenu(app)
            pause(2)
            openMore(app)
            let packages = app.buttons["menu.packages"]
            XCTAssertTrue(packages.waitFor(timeout: 5))
            packages.tap()
            let row = app.descendants(matching: .any).matching(identifier: "packages.row").firstMatch
            XCTAssertTrue(row.waitFor(timeout: 5))
            pause(1)
            shot("\(prefix)-1-list")
            pause(0.6)
            shot("\(prefix)-2-list-later")
            let rows = app.descendants(matching: .any).matching(identifier: "packages.row")
            let count = signedOut ? 1 : min(rows.count, 4)
            for index in 0..<count {
                rows.element(boundBy: index).tap()
                XCTAssertTrue(app.textFields["package.detail.name"].waitFor(timeout: 5))
                pause(0.8)
                shot("\(prefix)-3-detail-\(index)-a")
                pause(0.6)
                shot("\(prefix)-3-detail-\(index)-b")
                app.navigationBars.buttons.firstMatch.tap()
                XCTAssertTrue(row.waitFor(timeout: 5))
            }
            app.terminate()
        }
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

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
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)).tap()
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
