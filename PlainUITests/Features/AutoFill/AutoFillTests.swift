import UIKit
import XCTest

/// AutoFill for addresses and cards (docs/decisions.md, "AutoFill"). Pages come from the local
/// TestServer; the store is the isolated run's in-memory one, seeded by launch arguments, and its
/// stand-in for Face ID answers as `-PlainAutoFillAuth` says. Test card numbers only.
@MainActor
final class AutoFillTests: XCTestCase {
    private var server: TestServer!

    override func setUp() {
        continueAfterFailure = false
    }

    /// - Parameter trusted: the local server (plain HTTP) counts as secure for cards.
    private func launch(seed: String = "address,card", auth: String? = nil, trusted: Bool = true) throws -> XCUIApplication {
        server = try startTestServer()
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainAutoFillSeed", seed]
        if let auth { app.launchArguments += ["-PlainAutoFillAuth", auth] }
        if trusted { app.launchArguments += ["-PlainAutoFillTrustsLoopback"] }
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 10))
        return app
    }

    private func open(_ path: String, in app: XCUIApplication) {
        app.submit(server.address(path))
        XCTAssertTrue(app.webViews.buttons["Pay $42.00"].waitFor(timeout: 30), "the checkout did not load")
    }

    private func field(_ label: String, in app: XCUIApplication) -> XCUIElement {
        app.webViews.textFields[label].firstMatch
    }

    private func suggestion(_ index: Int = 0, in app: XCUIApplication) -> XCUIElement {
        app.buttons["autoFill.suggestion.\(index)"]
    }

    private func value(_ label: String, in app: XCUIApplication) -> String {
        field(label, in: app).value as? String ?? ""
    }

    func testOneTapFillsTheAddress() throws {
        let app = try launch()
        open("/checkout", in: app)
        XCTAssertFalse(suggestion(in: app).exists, "nothing is offered before a field is focused")
        field("First name", in: app).tap()
        let ada = suggestion(in: app)
        XCTAssertTrue(ada.waitFor(timeout: 5), "the suggestion did not show")
        XCTAssertEqual(ada.label, "Fill address, Ada Lovelace")
        // The keyboard's own bar is untouched (a phone's: an iPad's keyboard has no Done bar).
        if UIDevice.current.userInterfaceIdiom == .phone { XCTAssertTrue(app.buttons["Done"].exists) }
        ada.tap()
        XCTAssertTrue(waitUntil(timeout: 5) { self.value("First name", in: app) == "Ada" }, "the form was not filled")
        XCTAssertEqual(value("Last name", in: app), "Lovelace")
        XCTAssertEqual(value("Address", in: app), "1 Infinite Loop")
        XCTAssertEqual(value("City", in: app), "Cupertino")
        XCTAssertEqual(value("ZIP code", in: app), "95014")
        XCTAssertEqual(value("Email", in: app), "ada@example.com")
        // An address never fills the card.
        XCTAssertEqual(value("Card number", in: app), "1234 1234 1234 1234", "the placeholder still shows")
        XCTAssertTrue(ada.waitForAbsence(timeout: 3), "the bar leaves once the form is filled")
    }

    func testACardFillsAfterTheAskAndTheKeyboardGoesToTheCode() throws {
        let app = try launch()
        open("/checkout-card", in: app)
        field("Card number", in: app).tap()
        let card = suggestion(in: app)
        XCTAssertTrue(card.waitFor(timeout: 5))
        XCTAssertEqual(card.label, "Fill Visa ending in 4 2 4 2")
        card.tap()
        XCTAssertTrue(waitUntil(timeout: 5) { self.value("Card number", in: app) == "4242424242424242" }, "the card was not filled")
        XCTAssertEqual(value("Expiry", in: app), "03/29")
        XCTAssertEqual(value("Name on card", in: app), "Ada Lovelace")
        // The security code is never filled: the keyboard waits there.
        XCTAssertEqual(value("Security code", in: app), "CVC")
        XCTAssertTrue(waitUntil(timeout: 3) { self.field("Security code", in: app).hasKeyboardFocus }, "the keyboard is not on the security code")
        XCTAssertTrue(card.waitForAbsence(timeout: 3))
    }

    /// From the moment the capsule first shows (the keyboard still rising, the page still moving)
    /// it never sits on the focused field, on the field after it or on the form's Pay button,
    /// and it is clear again after a turn to landscape and back (docs/decisions.md, "AutoFill's
    /// capsule at its first show"). On the SE the card number's capsule used to land on the name
    /// on card and on Pay.
    func testTheCapsuleLeavesTheFieldAndPayClearFromItsFirstShow() throws {
        try skipIfDuoRotation()
        let app = try launch(seed: "card")
        open("/checkout-card", in: app)
        let number = field("Card number", in: app)
        let next = [field("Name on card", in: app), app.webViews.buttons["Pay $42.00"]]
        let bar = app.otherElements["autoFill.bar"]
        number.tap()
        XCTAssertTrue(bar.waitFor(timeout: 5), "the suggestion did not show")
        assertClear(bar, of: number, and: next, in: app, for: 1.5, "at its first show")
        // The window as it was: the Duo's inner screen is wide in portrait too.
        let size = app.windows.firstMatch.frame.size
        XCUIDevice.shared.orientation = .landscapeLeft
        pause(1.5)
        // In landscape the field still has the keyboard and the capsule stays off it.
        XCTAssertTrue(bar.waitFor(timeout: 3), "the capsule left in landscape")
        assertClear(bar, of: number, and: [], in: app, for: 0.5, "in landscape")
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(waitUntil(timeout: 5) { app.windows.firstMatch.frame.size == size }, "the window did not turn back")
        pause(1)
        XCTAssertTrue(bar.waitFor(timeout: 3), "the capsule left after a turn")
        assertClear(bar, of: number, and: next, in: app, for: 0.5, "after a turn")
    }

    /// Samples the capsule's place for `seconds`: never on `focused`; never on a control of
    /// `next` that is above the keyboard's top (the capsule's bottom plus its margin) and fits on
    /// screen with the focused field (docs/decisions.md: past that the focused field wins and the
    /// keyboard's own Next reaches the rest).
    private func assertClear(
        _ bar: XCUIElement, of focused: XCUIElement, and next: [XCUIElement], in app: XCUIApplication,
        for seconds: TimeInterval, _ when: String
    ) {
        let window = app.windows.firstMatch.frame
        // A wide window has the bar on top with the tab strip under it (docs/state-rules.md): the
        // page rests under both, about 118 pt down on the Duo's inner screen.
        let pageTop = app.webViews.firstMatch.frame.minY + (window.width > window.height ? 120 : 0)
        let end = Date().addingTimeInterval(seconds)
        repeat {
            let capsule = bar.frame
            XCTAssertFalse(capsule.isEmpty, "the capsule has no place \(when)")
            let field = focused.frame
            XCTAssertFalse(capsule.intersects(field), "the capsule covers the focused field \(when): \(capsule) \(field)")
            for control in next {
                let frame = control.frame
                guard frame.minY < capsule.maxY + 8, frame.maxY - field.minY <= capsule.minY - 4 - pageTop else { continue }
                XCTAssertFalse(capsule.intersects(frame), "the capsule covers \(control.label) \(when): \(capsule) \(frame)")
            }
        } while Date() < end
    }

    func testACancelledAskFillsNothingAndKeepsTheSuggestion() throws {
        let app = try launch(auth: "cancel")
        open("/checkout-card", in: app)
        field("Card number", in: app).tap()
        let card = suggestion(in: app)
        XCTAssertTrue(card.waitFor(timeout: 5))
        card.tap()
        pause(1)
        XCTAssertEqual(value("Card number", in: app), "1234 1234 1234 1234")
        XCTAssertTrue(card.exists, "the suggestion stays for another try")
    }

    func testAFailedAskSaysSoInTheBar() throws {
        let app = try launch(auth: "fail")
        open("/checkout-card", in: app)
        field("Card number", in: app).tap()
        XCTAssertTrue(suggestion(in: app).waitFor(timeout: 5))
        suggestion(in: app).tap()
        XCTAssertTrue(app.staticTexts["Couldn’t confirm it’s you. Card not filled."].waitFor(timeout: 5))
        XCTAssertEqual(value("Card number", in: app), "1234 1234 1234 1234")
    }

    func testNoCardIsOfferedOverPlainHTTP() throws {
        let app = try launch(trusted: false)
        open("/checkout", in: app)
        field("Card number", in: app).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 5))
        pause(1.5)
        XCTAssertFalse(suggestion(in: app).exists, "a card was offered on an HTTP page")
        // An address still is.
        field("First name", in: app).tap()
        XCTAssertTrue(suggestion(in: app).waitFor(timeout: 5))
    }

    func testAProvidersFrameNamesItsSite() throws {
        let app = try launch()
        app.submit(server.address("/checkout-frame"))
        let number = field("Card number", in: app)
        XCTAssertTrue(number.waitFor(timeout: 30))
        number.tap()
        let card = suggestion(in: app)
        XCTAssertTrue(card.waitFor(timeout: 5))
        XCTAssertEqual(card.label, "Fill Visa ending in 4 2 4 2, on 127.0.0.1")
        card.tap()
        XCTAssertTrue(waitUntil(timeout: 5) { self.value("Card number", in: app) == "4242424242424242" })
    }

    func testTypingPutsTheSuggestionAway() throws {
        let app = try launch()
        open("/checkout", in: app)
        let first = field("First name", in: app)
        first.tap()
        XCTAssertTrue(suggestion(in: app).waitFor(timeout: 5))
        first.typeText("G")
        XCTAssertTrue(suggestion(in: app).waitForAbsence(timeout: 3), "typing did not put the suggestion away")
    }

    func testASentCheckoutOffersToSaveOnce() throws {
        let app = try launch(seed: "")
        open("/checkout-card", in: app)
        let number = field("Card number", in: app)
        number.tap()
        // No card saved: the field offers to add one.
        XCTAssertTrue(suggestion(in: app).waitFor(timeout: 5))
        XCTAssertEqual(suggestion(in: app).label, "Add Card")
        number.typeText("4242424242424242")
        field("Expiry", in: app).tap()
        field("Expiry", in: app).typeText("0329")
        field("Security code", in: app).tap()
        field("Security code", in: app).typeText("123")
        // On a short screen the keyboard covers the button.
        if !app.webViews.buttons["Pay $42.00"].isHittable { putKeyboardAway(app) }
        app.webViews.buttons["Pay $42.00"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Thanks, your order is placed."].waitFor(timeout: 15))
        XCTAssertTrue(app.staticTexts["Save Visa •••• 4242?"].waitFor(timeout: 8), "no offer to save")
        app.buttons["toastButton"].tap()
        XCTAssertTrue(app.staticTexts["Saved to AutoFill"].waitFor(timeout: 5))

        // The card is there for the next checkout, and is not offered again.
        open("/checkout-card", in: app)
        field("Card number", in: app).tap()
        XCTAssertTrue(suggestion(in: app).waitFor(timeout: 5))
        XCTAssertEqual(suggestion(in: app).label, "Fill Visa ending in 4 2 4 2")
    }

    func testSettingsListsWhatIsSavedAndOpensACardAfterTheAsk() throws {
        let app = try launch(seed: "address,cards")
        open("/checkout", in: app)
        let row = autoFillRow(in: app)
        XCTAssertTrue(waitUntil(timeout: 3) { row.label == "AutoFill, 1 address, 2 cards" }, row.label)
        row.tap()
        XCTAssertTrue(app.buttons["autoFill.card.4242"].waitFor(timeout: 3))
        XCTAssertTrue(app.staticTexts["Visa •••• 4242"].exists)
        XCTAssertTrue(app.staticTexts["Mastercard •••• 4444"].exists)
        XCTAssertTrue(app.staticTexts["Ada Lovelace"].exists)
        // The list never shows a whole number; the card does, after the ask.
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS '4242 4242'")).firstMatch.exists)
        app.buttons["autoFill.card.4242"].tap()
        let number = app.descendants(matching: .any).matching(identifier: "autoFill.field.number").firstMatch
        XCTAssertTrue(number.waitFor(timeout: 5))
        XCTAssertEqual(number.value as? String, "4242 4242 4242 4242")
        // No field for a security code anywhere.
        // The number wraps at large text, so it is a text view; the others are text fields.
        let fields = NSPredicate(format: "identifier BEGINSWITH 'autoFill.field.'")
        XCTAssertEqual(app.textFields.matching(fields).count + app.textViews.matching(fields).count, 3)
        app.buttons["autoFill.deleteCard"].tap()
        XCTAssertTrue(app.buttons["autoFill.card.4242"].waitForAbsence(timeout: 3))
        XCTAssertTrue(app.buttons["autoFill.card.4444"].exists)
    }

    /// Settings > AutoFill states the feature and nothing else (owner, 2026-12-09: "too wordy"):
    /// no line under the lists or the card's fields while everything works.
    func testSettingsExplainsNothing() throws {
        let app = try launch(seed: "address,card")
        open("/checkout", in: app)
        let explains = NSPredicate(format: """
            label CONTAINS[c] 'iCloud' OR label CONTAINS[c] 'security code' OR label CONTAINS[c] 'passcode' \
            OR label CONTAINS[c] 'into forms'
            """)
        let row = autoFillRow(in: app)
        // Settings' own words only: the checkout page under the sheet says "Security code".
        let words = app.otherElements["settingsSheet"].staticTexts
        XCTAssertFalse(words.matching(explains).firstMatch.exists, "Settings' AutoFill row has a footer")
        row.tap()
        XCTAssertTrue(app.buttons["autoFill.card.4242"].waitFor(timeout: 3))
        XCTAssertTrue(app.buttons["autoFill.addCard"].isEnabled)
        XCTAssertFalse(words.matching(explains).firstMatch.exists, "a footer explains AutoFill")
        app.buttons["autoFill.card.4242"].tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "autoFill.field.number").firstMatch.waitFor(timeout: 5))
        XCTAssertFalse(words.matching(explains).firstMatch.exists, "the card's fields have a footer")
    }

    /// A card typed into Settings' editor: the number groups as it is typed (one wrapping field),
    /// takes the next digits where it ends, the expiry gains its slash without losing a key (it lost
    /// one under load, "03/9" for "03/29", 2026-12-10), and Save lists the card. (Each filled field's name above
    /// it is hidden from VoiceOver, which reads the field's label: the matrix shots show it.)
    func testACardTypedInSettingsGroupsItsNumberAndKeepsItsFieldNames() throws {
        let app = try launch(seed: "")
        open("/checkout", in: app)
        autoFillRow(in: app).tap()
        let add = app.buttons["autoFill.addCard"]
        XCTAssertTrue(add.waitFor(timeout: 3))
        add.tap()
        let number = app.descendants(matching: .any).matching(identifier: "autoFill.field.number").firstMatch
        XCTAssertTrue(number.waitFor(timeout: 3))
        XCTAssertTrue(waitUntil(timeout: 3) { number.hasKeyboardFocus }, "the number field opens with the keyboard")
        number.typeText("4242424242424242")
        XCTAssertEqual(number.value as? String, "4242 4242 4242 4242")
        // At most 19 digits: a twentieth is not kept, and the field shows it was not; Delete then
        // takes the digits that were kept.
        number.typeText("4244")
        XCTAssertEqual(number.value as? String, "4242 4242 4242 4242 424")
        number.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 3))
        XCTAssertEqual(number.value as? String, "4242 4242 4242 4242")
        let expiry = app.textFields["autoFill.field.expiry"]
        expiry.tap()
        expiry.typeText("0329")
        XCTAssertEqual(expiry.value as? String, "03/29")
        // Delete over the slash takes the month's last digit with it; typed again, every key stays.
        expiry.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 3))
        XCTAssertEqual(expiry.value as? String, "0")
        expiry.typeText("329")
        XCTAssertEqual(expiry.value as? String, "03/29")
        // A fifth digit has no place in MM/YY, and the field shows it was not kept.
        expiry.typeText("5")
        XCTAssertEqual(expiry.value as? String, "03/29")
        expiry.typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertEqual(expiry.value as? String, "03/2")
        expiry.typeText("9")
        XCTAssertEqual(expiry.value as? String, "03/29")
        let name = app.textFields["autoFill.field.name"]
        name.tap()
        name.typeText("Ada Lovelace")
        app.buttons["autoFill.save"].tap()
        let saved = app.buttons["autoFill.card.4242"]
        XCTAssertTrue(saved.waitFor(timeout: 5), "the saved card is listed")
        // Opened again, it holds what was typed.
        saved.tap()
        let reopened = app.textFields["autoFill.field.expiry"]
        XCTAssertTrue(reopened.waitFor(timeout: 5))
        XCTAssertEqual(reopened.value as? String, "03/29")
    }

    /// The card fields keep each edit where it was made: a digit typed or deleted in the middle (the
    /// groups move, the caret stays by the key), Select All with a paste or keys over it, a part
    /// selected and deleted, and no more digits than the brand has. Keys come from the hardware
    /// keyboard, as a person with one types them.
    func testCardFieldsKeepEachEditWhereItWasMade() throws {
        let app = try launch(seed: "")
        open("/checkout", in: app)
        autoFillRow(in: app).tap()
        let add = app.buttons["autoFill.addCard"]
        XCTAssertTrue(add.waitFor(timeout: 3))
        add.tap()
        let number = app.descendants(matching: .any).matching(identifier: "autoFill.field.number").firstMatch
        XCTAssertTrue(number.waitFor(timeout: 3))
        XCTAssertTrue(waitUntil(timeout: 3) { number.hasKeyboardFocus }, "the number field opens with the keyboard")
        number.typeText("4242424242424242")
        // Back 14 places to "4242 |4242 ...", a 1 typed there, then deleted.
        let keys = app.keyEventsReached
        for _ in 0..<14 { number.typeKey(XCUIKeyboardKey.leftArrow.rawValue, modifierFlags: []) }
        // The Duo simulator can lose every key (`typeKeyReachingPlain`): a tap by the first gap then sets the caret.
        let keysAreLost = keys != nil && app.keyEventsReached == keys
        if keysAreLost { number.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 40, dy: number.frame.height / 2)).tap() }
        number.typeText("1")
        XCTAssertEqual(number.value as? String, "4242 1424 2424 2424 2")
        number.typeText("7")
        XCTAssertEqual(number.value as? String, "4242 1742 4242 4242 42", "the caret stayed after the 1")
        number.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 2))
        XCTAssertEqual(number.value as? String, "4242 4242 4242 4242")
        if keysAreLost {
            throw XCTSkip("the simulator delivered no key to Plain: the edit in the middle was checked with a tap, Select All and Paste were not")
        }
        // Select All, then a number pasted with dashes.
        UIPasteboard.general.string = "4000-0566-5566-5556"
        number.typeKey("a", modifierFlags: .command)
        number.typeKey("v", modifierFlags: .command)
        XCTAssertEqual(number.value as? String, "4000 0566 5566 5556")
        // Select All, then an American Express number typed over it: 15 digits, no more.
        number.typeKey("a", modifierFlags: .command)
        number.typeText("3782822463100051")
        XCTAssertEqual(number.value as? String, "3782 822463 10005")
        let expiry = app.textFields["autoFill.field.expiry"]
        expiry.tap()
        expiry.typeText("1230")
        XCTAssertEqual(expiry.value as? String, "12/30")
        // The year selected and deleted.
        expiry.typeKey(XCUIKeyboardKey.leftArrow.rawValue, modifierFlags: .shift)
        expiry.typeKey(XCUIKeyboardKey.leftArrow.rawValue, modifierFlags: .shift)
        expiry.typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertEqual(expiry.value as? String, "12/")
        // Undo brings the year back, still selected: a new year typed replaces it.
        expiry.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(expiry.value as? String, "12/30")
        expiry.typeText("29")
        XCTAssertEqual(expiry.value as? String, "12/29")
        // Select All, then a date pasted with a four-digit year.
        UIPasteboard.general.string = "3/2029"
        expiry.typeKey("a", modifierFlags: .command)
        expiry.typeKey("v", modifierFlags: .command)
        XCTAssertEqual(expiry.value as? String, "03/29")
    }

    /// With no passcode cards can't be kept: Add Card dims and one short line says what to do.
    func testWithoutAPasscodeOneLineSaysWhatToDo() throws {
        let app = try launch(seed: "address", auth: "none")
        open("/checkout", in: app)
        autoFillRow(in: app).tap()
        let add = app.buttons["autoFill.addCard"]
        XCTAssertTrue(add.waitFor(timeout: 3))
        XCTAssertFalse(add.isEnabled, "Add Card works without a passcode")
        XCTAssertTrue(app.staticTexts["Set a passcode to save cards."].exists)
    }

    func testACardInSettingsStaysShutWhenTheAskIsRefused() throws {
        let app = try launch(seed: "card", auth: "cancel")
        open("/checkout", in: app)
        autoFillRow(in: app).tap()
        XCTAssertTrue(app.buttons["autoFill.card.4242"].waitFor(timeout: 3))
        app.buttons["autoFill.card.4242"].tap()
        pause(1)
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "autoFill.field.number").firstMatch.exists, "the card opened without the ask")
    }

    /// On a long page the keyboard and its bar cover the fields below the focused one, and a
    /// tap aimed at one of them would land on the keyboard's bar.
    private func putKeyboardAway(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        if UIDevice.current.userInterfaceIdiom == .pad {
            // An iPad's keyboard has no Done bar, and a swipe on the page leaves it up: its own
            // Hide key puts it away. Right after typeText it may not stay away: on the simulator
            // XCTest types through a virtual hardware keyboard, and while UIKit settles from it,
            // Hide can shrink the keyboard to its shortcut bar with the field still focused, and
            // UIKit then brings the whole keyboard back by itself (no call from Plain or WebKit;
            // traced in lane fix-autofill-private-keyboard, 2026-12-14). A tap on the page's text
            // does not blur the field. So Hide is tapped again, up to three times, until the
            // keyboard stays down.
            let keyboard = app.keyboards.firstMatch
            let hide = app.keyboards.buttons.matching(NSPredicate(format: "label BEGINSWITH[c] 'hide' OR label BEGINSWITH[c] 'dismiss'")).firstMatch
            for _ in 0..<3 {
                guard hide.waitFor(timeout: 5) else { break }
                hide.tap()
                // What stays is at most the keyboard's thin bar at the bottom, clear of the fields. A bar shown only for a moment may be missed: then Hide is tapped again.
                guard waitUntil(timeout: 5, { !keyboard.exists || keyboard.frame.height < 120 }) else { continue }
                // A check that nothing happens: the keyboard does not come back. A slow Mac only makes it pass.
                if !waitUntil(timeout: 3, { keyboard.exists && keyboard.frame.height >= 120 }) { return }
            }
            XCTFail("the keyboard stayed up after three Hide taps: \(keyboard.frame), keys \(app.keyboards.buttons.allElementsBoundByIndex.map(\.label).prefix(8))", file: file, line: line)
            return
        }
        // A freshly reset simulator's keyboard first shows its slide-to-type introduction over the
        // keys and the Done bar (iPhone 17, 2026-12-14, lane fix-autofill-private-keyboard).
        let slide = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "Speed up your typing")).firstMatch
        // Its Continue has no identifier.
        let close = app.buttons.matching(NSPredicate(format: "label == %@ AND identifier == %@", "Continue", "")).firstMatch
        if slide.exists, close.exists {
            close.tap()
            XCTAssertTrue(slide.waitForAbsence(timeout: 5), "the keyboard's introduction stayed", file: file, line: line)
        }
        let done = app.buttons["Done"].firstMatch
        if done.waitFor(timeout: 2) { done.tap() } else { app.webViews.firstMatch.swipeDown() }
        XCTAssertTrue(app.keyboards.firstMatch.waitForAbsence(timeout: 5))
    }

    /// Settings > AutoFill's row, scrolled to on a short screen.
    private func autoFillRow(in app: XCUIApplication) -> XCUIElement {
        app.buttons["more"].tap()
        XCTAssertTrue(app.buttons["menu.settings"].waitFor(timeout: 3))
        app.buttons["menu.settings"].tap()
        let row = app.buttons["settings.autoFill"]
        for _ in 0..<4 where !row.waitFor(timeout: 2) { app.swipeUp() }
        XCTAssertTrue(row.waitFor(timeout: 2), "Settings has no AutoFill row")
        return row
    }

    private func newPrivateTab(_ app: XCUIApplication) {
        app.openTabsMenu()
        let action = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'New Private Tab'")).firstMatch
        XCTAssertTrue(action.waitFor(timeout: 3))
        action.tap()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
    }

    func testAPrivateTabFillsAndNeverOffersToSave() throws {
        let app = try launch(seed: "address")
        open("/checkout", in: app)
        newPrivateTab(app)
        open("/checkout", in: app)
        // Fill is offered in private.
        field("First name", in: app).tap()
        XCTAssertTrue(suggestion(in: app).waitFor(timeout: 5))
        // The keyboard covers the card fields: put it away, so the next tap scrolls to them.
        putKeyboardAway(app)
        // No card saved: a private tab never offers to add one.
        let number = field("Card number", in: app)
        number.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 5))
        pause(1.5)
        XCTAssertFalse(suggestion(in: app).exists, "a private tab offered to add a card")
        number.typeText("4242424242424242")
        putKeyboardAway(app)
        field("Expiry", in: app).tap()
        field("Expiry", in: app).typeText("0329")
        putKeyboardAway(app)
        app.webViews.buttons["Pay $42.00"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Thanks, your order is placed."].waitFor(timeout: 15))
        pause(3)
        XCTAssertFalse(app.buttons["toastButton"].exists, "a private tab offered to save")
        XCTAssertFalse(app.staticTexts["Save Visa •••• 4242?"].exists)
    }
}
