#if DEBUG
import XCTest

/// Package tracking codes in a chat (docs/research/tracking-codes.md §7.2, §7.3; packages-polish),
/// on the made-up data (`-PlainMessagesDesign packages`): Leo's UPS code is a chip inside his
/// words; its glyph saves the package with a name and fills; the long-press menu offers Track
/// Package, Save Package… or Show Package, and Copy Tracking Number; the user's own message with three codes
/// shows three chips; a number with no cue word stays plain text; Leo's message that is only a
/// Royal Mail code is the strip alone, with no text bubble, and tracks, saves and has its menu.
///
/// With `PLAIN_CAPTURE=1`: `testCapturePackageStrip` walks the save slowly with shots between,
/// for the matrix's sheets and a screen recording made alongside (frame strips).
@MainActor
final class PackageStripTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    func testSavingFromTheStripNamesItAndFillsTheGlyph() throws {
        let app = launch()
        XCTAssertTrue(open("Leo Park", in: app), "Leo's chat opens")
        let save = saveGlyph(carrier: "UPS", in: app)
        XCTAssertTrue(save.waitFor(timeout: 15), "the UPS strip's save glyph")
        save.tap()
        let card = app.descendants(matching: .any)["package.nameCard"].firstMatch
        XCTAssertTrue(card.waitFor(timeout: 5), "the naming card hangs on the glyph")
        let field = app.textFields["package.nameField"]
        XCTAssertTrue(field.waitFor(timeout: 3))
        XCTAssertEqual(field.value as? String, "From Leo · UPS", "the suggestion is the sender and carrier")
        // It sits in the chat's pane, its Save above the keyboard: nothing covers it.
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitFor(timeout: 3), "the keyboard comes with the card")
        pause(0.6)
        let chat = app.descendants(matching: .any)["chat.conversation"].firstMatch
        XCTAssertGreaterThanOrEqual(card.frame.minY, chat.frame.minY - 1, "the card's top is inside the chat's pane")
        XCTAssertLessThanOrEqual(app.buttons["package.nameSave"].frame.maxY, keyboard.frame.minY + 1, "Save is above the keyboard")
        // The suggestion is selected: typing replaces it.
        field.typeText("Speakers")
        XCTAssertEqual(field.value as? String, "Speakers")
        app.buttons["package.nameSave"].tap()
        XCTAssertTrue(card.waitForAbsence(timeout: 5), "the card folds away")
        // The card takes its keyboard with it, before any menu could put the keys down.
        XCTAssertTrue(keyboard.waitForAbsence(timeout: 3), "the keyboard goes with the card")
        let saved = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'chat.package.save' AND label == %@", "Saved, Speakers")
        ).firstMatch
        XCTAssertTrue(saved.waitFor(timeout: 5), "the glyph says it is saved, by name")

        // Saved: the menu offers Show Package instead of Save Package….
        holdMessage(saying: "The speakers shipped", in: app)
        XCTAssertTrue(app.descendants(matching: .any)["chat.menu.showPackage"].firstMatch.waitFor(timeout: 3))
        XCTAssertFalse(app.descendants(matching: .any)["chat.menu.savePackage"].firstMatch.exists)
        // The menu has the screen: the card's field let go of the keys (it was never typing).
        // Every row, the Duo's too (fix-duo-menu-keyboard, 2026-12-19: the keyboard the Duo
        // showed there is the simulator's, drawn with no field in focus).
        app.assertNoFieldHoldsTheKeyboard()
    }

    func testTheMenuOffersTrackSaveAndCopy() throws {
        let app = launch()
        XCTAssertTrue(open("Leo Park", in: app), "Leo's chat opens")
        XCTAssertTrue(saveGlyph(carrier: "UPS", in: app).waitFor(timeout: 15))
        holdMessage(saying: "The speakers shipped", in: app)
        for item in ["chat.menu.trackPackage", "chat.menu.savePackage", "chat.menu.copyCode"] {
            XCTAssertTrue(app.descendants(matching: .any)[item].firstMatch.waitFor(timeout: 3), item)
        }
    }

    func testThreeCodesShowThreeChipsAndANumberStaysPlain() throws {
        let app = launch()
        XCTAssertTrue(open("Leo Park", in: app), "Leo's chat opens")
        XCTAssertTrue(saveGlyph(carrier: "USPS", in: app).waitFor(timeout: 15), "the first of the three")
        XCTAssertTrue(saveGlyph(carrier: "Amazon", in: app).exists, "the second")
        XCTAssertTrue(saveGlyph(carrier: "Correos", in: app).exists, "the third is a chip too: no \"+1 more\"")
        XCTAssertFalse(app.descendants(matching: .any)["chat.package.more"].firstMatch.exists)
        // "Call me on 986578788855": a FedEx-shaped number, no cue word: no chip.
        XCTAssertFalse(saveGlyph(carrier: "FedEx", in: app).exists)
        // The chips sit inside the user's own bubble, where the codes are written.
        let own = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'chat.bubble.own' AND label CONTAINS %@", "Mine are coming too")
        ).firstMatch
        XCTAssertTrue(own.exists)
        for carrier in ["USPS", "Amazon", "Correos"] {
            let chip = trackElement(carrier: carrier, in: app)
            XCTAssertTrue(chip.exists, carrier)
            XCTAssertTrue(own.frame.insetBy(dx: -1, dy: -1).contains(chip.frame), "\(carrier)'s chip is inside the bubble: \(chip.frame) in \(own.frame)")
        }
        // Every code is in the menu, each its own submenu.
        holdMessage(saying: "Mine are coming too", in: app)
        for title in ["USPS", "Amazon", "Correos"] {
            XCTAssertTrue(
                app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "\(title) ·")).firstMatch.waitFor(timeout: 3),
                "the menu lists \(title)"
            )
        }
    }

    func testAMessageThatIsOnlyACodeIsTheStripAloneAndTracksSavesAndHolds() throws {
        let app = launch()
        XCTAssertTrue(open("Leo Park", in: app), "Leo's chat opens")
        let save = saveGlyph(carrier: "Royal Mail", in: app)
        XCTAssertTrue(save.waitFor(timeout: 15), "the code's strip")
        let strip = trackElement(carrier: "Royal Mail", in: app)
        XCTAssertTrue(strip.exists)
        // No text bubble: the message's own element is the strip's capsule, nothing above it.
        let message = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'chat.bubble.theirs' AND label CONTAINS %@", "RR123456785GB")
        ).firstMatch
        XCTAssertTrue(message.exists, "the message")
        XCTAssertLessThan(message.frame.height, 50, "one strip tall, not a bubble with a strip under it: \(message.frame)")
        XCTAssertEqual(message.frame.minY, strip.frame.minY, accuracy: 2, "the strip is the message")

        // The glyph saves it with a name.
        save.tap()
        let field = app.textFields["package.nameField"]
        XCTAssertTrue(field.waitFor(timeout: 5), "the naming card")
        field.typeText("Lamp")
        app.buttons["package.nameSave"].tap()
        let saved = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'chat.package.save' AND label == %@", "Saved, Lamp")
        ).firstMatch
        XCTAssertTrue(saved.waitFor(timeout: 5), "the glyph fills, by name")

        // Its menu: Track Package, Show Package (saved), Copy Tracking Number.
        holdMessage(saying: "RR123456785GB", in: app)
        for item in ["chat.menu.trackPackage", "chat.menu.showPackage", "chat.menu.copyCode"] {
            XCTAssertTrue(app.descendants(matching: .any)[item].firstMatch.waitFor(timeout: 3), item)
        }
        XCTAssertFalse(app.descendants(matching: .any)["chat.menu.savePackage"].firstMatch.exists)
        app.descendants(matching: .any)["chat.menu.trackPackage"].firstMatch.tap()
        // Track opens Royal Mail's own page with the code in a tab.
        let pill = app.buttons["addressPill"].firstMatch
        let opened = NSPredicate(format: "value CONTAINS 'royalmail.com'")
        XCTAssertEqual(XCTWaiter().wait(for: [expectation(for: opened, evaluatedWith: pill)], timeout: 15), .completed, "the carrier's page")
    }

    func testTappingTheStripsWordsTracks() throws {
        let app = launch()
        XCTAssertTrue(open("Leo Park", in: app), "Leo's chat opens")
        let strip = trackElement(carrier: "Royal Mail", in: app)
        XCTAssertTrue(strip.waitFor(timeout: 15))
        strip.tap()
        let pill = app.buttons["addressPill"].firstMatch
        let opened = NSPredicate(format: "value CONTAINS 'royalmail.com'")
        XCTAssertEqual(XCTWaiter().wait(for: [expectation(for: opened, evaluatedWith: pill)], timeout: 15), .completed, "the carrier's page")
    }

    func testCapturePackageStrip() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = launch()
        XCTAssertTrue(open("Leo Park", in: app), "Leo's chat opens")
        let save = saveGlyph(carrier: "UPS", in: app)
        XCTAssertTrue(save.waitFor(timeout: 15))
        pause(2)
        // Scrolled to its end: the message that is only a code, under the ones with chips.
        shot("packages-1-strips")
        print("package-capture: tap save")
        save.tap()
        pause(0.12)
        shot("packages-2-card-opening")
        pause(1)
        shot("packages-3-card")
        app.textFields["package.nameField"].typeText("Speakers")
        pause(0.6)
        shot("packages-4-named")
        print("package-capture: save")
        app.buttons["package.nameSave"].tap()
        for step in 0..<4 {
            pause(0.12)
            shot("packages-5-saving-\(step)")
        }
        pause(1.5)
        shot("packages-6-saved")
        holdMessage(saying: "The speakers shipped", in: app)
        pause(0.9)
        shot("packages-7-menu")
    }

    // MARK: Helpers

    private func launch() -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "packages", "-PlainMessagesOpen", "list", "-PlainNoLaunchSearch"]
        app.launch()
        return app
    }

    private func saveGlyph(carrier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'chat.package.save' AND (label == %@ OR label BEGINSWITH %@)", LF("Save package, %@", carrier), testLanguage == "es" ? "Guardad" : "Saved")
        ).firstMatch
    }

    /// A strip's words (Track): the chip in a text, or the strip that is the whole message.
    private func trackElement(carrier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'chat.package.strip' AND label BEGINSWITH %@", L("Track Package") + ", \(carrier),")
        ).firstMatch
    }

    private func holdMessage(saying text: String, in app: XCUIApplication) {
        let row = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'chat.bubble' AND label CONTAINS %@", text)
        ).firstMatch
        XCTAssertTrue(row.waitFor(timeout: 5))
        // A narrow pane (the Duo open) may have scrolled it out of sight: bring it back.
        let history = app.descendants(matching: .any).matching(identifier: "chat.messages").allElementsBoundByIndex
            .first { $0.isHittable } ?? app.descendants(matching: .any)["chat.messages"].firstMatch
        // Above the history's top (under the header) only: a row already in sight is pressed as it is.
        for _ in 0..<4 where !row.isHittable || row.frame.minY < history.frame.minY {
            history.swipeDown()
            pause(0.5)
        }
        let menu = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'chat.menu.'")).firstMatch
        // A press that lands while the history still settles (a save's strip refresh) can be
        // taken as a scroll: pressed again once.
        for _ in 0..<2 where !menu.exists {
            row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).press(forDuration: 0.9)
            _ = menu.waitFor(timeout: 3)
        }
        XCTAssertTrue(menu.exists, "the message's menu opens")
    }

    private func open(_ title: String, in app: XCUIApplication) -> Bool {
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        guard list.waitFor(timeout: 30) else { return false }
        pause(1)
        let match = NSPredicate(format: "label BEGINSWITH %@", title)
        let pinned = app.descendants(matching: .any).matching(identifier: "messages.pinned").matching(match).firstMatch
        let row = app.descendants(matching: .any).matching(identifier: "messages.row").matching(match).firstMatch
        for _ in 0..<4 where !(pinned.exists && pinned.isHittable) && !(row.exists && row.isHittable) {
            list.swipeUp()
            pause(0.5)
        }
        if pinned.exists, pinned.isHittable { pinned.tap() } else if row.exists { row.tap() } else { return false }
        return app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 10)
    }

    private func shot(_ name: String) { attachShowingScreen(name) }
}
#endif
