#if DEBUG
import XCTest

/// The Packages place (docs/research/tracking-codes.md §7.5, §7.6; packages-polish), on the
/// made-up data (`-PlainMessagesDesign packages`): More shows Packages always; empty, it offers Add
/// Package, which reads a typed code's carrier and saves it by hand; with packages, "+" in its
/// header does the same, a code with no carrier is saved too, and a code saved already opens its
/// package; a saved strip's glyph opens the package's detail, which lists the chat that mentioned
/// it and jumps to the message; the list marks a package received with a swipe.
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

    func testMoreShowsPackagesBeforeASaveAndTheListMarksReceived() throws {
        let app = launch()
        closeMessages(app)
        openMore(app)
        XCTAssertTrue(app.buttons["menu.packages"].waitFor(timeout: 3), "Packages is a place before any save")
        dismissMenu(app)
        let messages = app.buttons["bar.messages"].firstMatch
        XCTAssertTrue(messages.waitFor(timeout: 3))
        messages.tap()
        XCTAssertTrue(open("Leo Park", in: app), "Leo's chat opens")
        save("Speakers", carrier: "UPS", in: app)
        closeMessages(app)
        openMore(app)
        let packages = app.buttons["menu.packages"]
        XCTAssertTrue(packages.waitFor(timeout: 3))
        packages.tap()
        let row = app.descendants(matching: .any).matching(identifier: "packages.row").firstMatch
        XCTAssertTrue(row.waitFor(timeout: 5))
        XCTAssertTrue(row.label.contains("Speakers"), row.label)
        row.swipeRight()
        let received = app.buttons[L("Received")].firstMatch
        XCTAssertTrue(received.waitFor(timeout: 3))
        received.tap()
        XCTAssertTrue(app.staticTexts[L("Received")].firstMatch.waitFor(timeout: 3), "a Received section")
    }

    func testTheEmptyPlaceAddsAPackageByHand() throws {
        let app = launchWithoutMessages()
        openPackages(app)
        let empty = app.descendants(matching: .any)["sheetEmptyState"].firstMatch
        XCTAssertTrue(empty.waitFor(timeout: 5), "the empty place says where packages come from")
        XCTAssertFalse(app.searchFields.firstMatch.exists, "no search over nothing")
        let add = app.buttons["packages.add"].firstMatch
        XCTAssertTrue(add.exists, "Add Package")
        XCTAssertEqual(app.buttons.matching(identifier: "packages.add").count, 1, "one Add: the empty state's, no \"+\" over nothing")
        add.tap()
        let code = app.textFields["packages.add.code"]
        XCTAssertTrue(code.waitFor(timeout: 5), "the code's field")
        let save = app.buttons["packages.add.save"]
        XCTAssertFalse(save.isEnabled, "nothing to save yet")
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 5), "the keyboard comes up once the screen is in")
        code.typeText("9400 1112 0108 0805 4830 16")
        let carrier = app.descendants(matching: .any).matching(identifier: "packages.add.carrier").firstMatch
        XCTAssertTrue(carrier.waitFor(timeout: 5), "the carrier is read")
        XCTAssertTrue(carrier.label.contains("USPS"), carrier.label)
        XCTAssertTrue(save.isEnabled)
        let name = app.textFields["packages.add.name"]
        name.tap()
        name.typeText("Desk lamp")
        save.tap()
        let row = app.descendants(matching: .any).matching(identifier: "packages.row").firstMatch
        XCTAssertTrue(row.waitFor(timeout: 5), "back on the list, with the package")
        XCTAssertTrue(row.label.contains("Desk lamp"), row.label)
        XCTAssertTrue(row.label.contains("USPS"), row.label)
        XCTAssertFalse(empty.exists, "the empty state is gone")
    }

    func testTheListAddsAnyCodeAndFindsOneSavedAlready() throws {
        let app = launchWithoutMessages(seed: 1)
        openPackages(app)
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "packages.row").firstMatch.waitFor(timeout: 5), "the seeded package")
        let add = app.buttons["packages.add"].firstMatch
        XCTAssertTrue(add.waitFor(timeout: 3), "+ in the list's header")
        add.tap()
        let code = app.textFields["packages.add.code"]
        XCTAssertTrue(code.waitFor(timeout: 5))
        // Words are no code.
        code.typeText("hello")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "packages.add.notACode").firstMatch.waitFor(timeout: 5))
        XCTAssertFalse(app.buttons["packages.add.save"].isEnabled)
        clear(code)
        // A code saved already: a tap opens its package.
        code.typeText("1Z999AA10123456784")
        let savedLine = app.buttons["packages.add.saved"].firstMatch
        XCTAssertTrue(savedLine.waitFor(timeout: 5), "it says the code is saved")
        XCTAssertTrue(savedLine.label.contains("Speakers"), savedLine.label)
        XCTAssertFalse(app.buttons["packages.add.save"].isEnabled, "never saved twice")
        savedLine.tap()
        let detail = app.textFields["package.detail.name"]
        XCTAssertTrue(detail.waitFor(timeout: 5), "its detail")
        XCTAssertEqual(detail.value as? String, "Speakers")
        // Back to the list, then a code no rule knows: saved with no carrier.
        app.buttons["BackButton"].firstMatch.tap()
        XCTAssertTrue(add.waitFor(timeout: 5))
        add.tap()
        XCTAssertTrue(code.waitFor(timeout: 5))
        code.typeText("C11031500001879")
        let unknown = app.descendants(matching: .any).matching(identifier: "packages.add.carrier").firstMatch
        XCTAssertTrue(unknown.waitFor(timeout: 5))
        XCTAssertTrue(unknown.label.contains(L("Carrier unknown")), unknown.label)
        app.buttons["packages.add.save"].tap()
        let generic = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'packages.row' AND label CONTAINS 'C110'")).firstMatch
        XCTAssertTrue(generic.waitFor(timeout: 5), "saved with its code")
        XCTAssertTrue(generic.label.hasPrefix(L("Package")), generic.label)
    }

    /// Frame strips for the design lead (packages-polish): More with nothing saved, the empty
    /// place, Add Package empty, with a code read, named, and the list it lands in.
    func testCapturePlaceEmptyAndAdd() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = launchWithoutMessages()
        openMore(app)
        XCTAssertTrue(app.buttons["menu.packages"].waitFor(timeout: 5))
        pause(0.8)
        shot("place-0-0-more")
        app.buttons["menu.packages"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["sheetEmptyState"].firstMatch.waitFor(timeout: 5))
        pause(1)
        shot("place-0-1-empty")
        app.buttons["packages.add"].firstMatch.tap()
        let code = app.textFields["packages.add.code"]
        XCTAssertTrue(code.waitFor(timeout: 5))
        pause(1)
        shot("place-0-2-add")
        code.typeText("9400 1112 0108 0805 4830 16")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "packages.add.carrier").firstMatch.waitFor(timeout: 5))
        pause(0.8)
        shot("place-0-3-add-read")
        let name = app.textFields["packages.add.name"]
        name.tap()
        name.typeText("Desk lamp")
        pause(0.6)
        shot("place-0-4-add-named")
        app.buttons["packages.add.save"].tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "packages.row").firstMatch.waitFor(timeout: 5))
        pause(1)
        shot("place-0-5-list")
    }

    /// A rename the store refuses (owner, 2026-12-20): "Couldn't save." with Try Again under the
    /// name, the typed name kept; the list says it too.
    func testCaptureRenameRefused() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainNoLaunchSearch", "-PlainPackagesSeed", "1", "-PlainPackagesRenameFails"]
        app.launch()
        XCTAssertTrue(app.buttons["more"].waitFor(timeout: 10))
        pause(2)
        openPackages(app)
        let row = app.descendants(matching: .any).matching(identifier: "packages.row").firstMatch
        XCTAssertTrue(row.waitFor(timeout: 5))
        row.tap()
        let name = app.textFields["package.detail.name"]
        XCTAssertTrue(name.waitFor(timeout: 5))
        clear(name)
        name.typeText("Shoes\n")
        let failed = app.staticTexts[L("Couldn't save.")].firstMatch
        XCTAssertTrue(failed.waitFor(timeout: 5), "it says the name was not saved")
        XCTAssertTrue(app.buttons["sheetTryAgain"].firstMatch.exists, "with Try Again")
        XCTAssertEqual(name.value as? String, "Shoes", "the typed name stays")
        pause(1)
        shot("rename-refused-detail")
        app.buttons["BackButton"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts[L("Couldn't save.")].firstMatch.waitFor(timeout: 5), "the list says it too")
        XCTAssertTrue(row.label.contains("Shoes"), row.label)
        pause(1)
        shot("rename-refused-list")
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
                let sheet = app.otherElements["packagesSheet"]
                app.scroll(sheet)
                shot("place-\(count)-2-list-scrolled")
                app.scroll(sheet, from: 0.3, to: 0.8)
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

    /// Plain with no chat open, optionally with `seed` saved packages.
    private func launchWithoutMessages(seed: Int = 0) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainNoLaunchSearch"]
        if seed > 0 { app.launchArguments += ["-PlainPackagesSeed", "\(seed)"] }
        app.launch()
        XCTAssertTrue(app.buttons["more"].waitFor(timeout: 10))
        return app
    }

    private func openPackages(_ app: XCUIApplication) {
        openMore(app)
        let packages = app.buttons["menu.packages"]
        XCTAssertTrue(packages.waitFor(timeout: 5), "Packages in More")
        packages.tap()
        XCTAssertTrue(app.otherElements["packagesSheet"].waitFor(timeout: 5), "the Packages sheet")
    }

    private func clear(_ field: XCUIElement) {
        let text = field.value as? String ?? ""
        field.tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: text.count + 2))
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

    /// Messages closed, on any screen. A wide window (an iPad, the open Duo) shows Messages in the
    /// side pane, which has no Done: its own close button hides it. Left open, the bar's Messages
    /// button would close the pane instead of opening the list.
    private func closeMessages(_ app: XCUIApplication) {
        let paneClose = app.buttons["sidePane.close"].firstMatch
        let done = app.buttons["messages.done"].firstMatch
        let back = app.buttons["chat.back"].firstMatch
        // Messages may still be on its way in after the launch: wait for the pane or the list.
        let deadline = Date().addingTimeInterval(5)
        func ready(_ element: XCUIElement) -> Bool { element.exists && element.isHittable }
        while Date() < deadline, !ready(paneClose), !ready(done), !ready(back) {
            pause(0.2)
        }
        if paneClose.exists, paneClose.isHittable {
            paneClose.tap()
            XCTAssertTrue(paneClose.waitForAbsence(timeout: 3), "the side pane closes")
            return
        }
        // From a chat on a phone: back to the list first, where Done is.
        if back.exists, back.isHittable {
            back.tap()
            pause(0.6)
        }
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
