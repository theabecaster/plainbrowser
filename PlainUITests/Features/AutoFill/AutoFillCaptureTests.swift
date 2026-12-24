import XCTest

/// Shots of AutoFill for the device matrix (docs/device-matrix.md): the suggestion bar for an
/// address and for a card, a filled checkout, a provider's frame, the offer to save, and
/// Settings > AutoFill with its editors. Names: `autofill-*`.
@MainActor
final class AutoFillCaptureTests: XCTestCase {
    private var server: TestServer!

    override func setUp() {
        continueAfterFailure = false
    }

    private func launch(seed: String = "address,cards", extra: [String] = []) throws -> XCUIApplication {
        server = try startTestServer()
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainAutoFillSeed", seed, "-PlainAutoFillTrustsLoopback"] + extra
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 10))
        return app
    }

    private func open(_ path: String, in app: XCUIApplication) {
        app.submit(server.address(path))
        XCTAssertTrue(app.webViews.textFields["Card number"].firstMatch.waitFor(timeout: 30), "the checkout did not load")
    }

    private func suggestion(in app: XCUIApplication) -> XCUIElement {
        app.buttons["autoFill.suggestion.0"]
    }

    func testCaptureAddress() throws {
        let app = try launch()
        open("/checkout", in: app)
        app.webViews.textFields["First name"].firstMatch.tap()
        XCTAssertTrue(suggestion(in: app).waitFor(timeout: 5))
        pause(0.8)
        attachEveryScreen("autofill-address-bar")
        suggestion(in: app).tap()
        XCTAssertTrue(suggestion(in: app).waitForAbsence(timeout: 3))
        pause(0.6)
        attachEveryScreen("autofill-address-filled")
    }

    func testCaptureCard() throws {
        let app = try launch()
        open("/checkout-card", in: app)
        app.webViews.textFields["Card number"].firstMatch.tap()
        XCTAssertTrue(suggestion(in: app).waitFor(timeout: 5))
        pause(0.8)
        attachEveryScreen("autofill-card-bar")
        suggestion(in: app).tap()
        XCTAssertTrue(suggestion(in: app).waitForAbsence(timeout: 5))
        pause(0.8)
        attachEveryScreen("autofill-card-filled")
    }

    /// The capsule as it first shows, still arriving with the page moving clear of it, and the
    /// name on card's capsule beside the Pay button.
    func testCaptureFirstShow() throws {
        let app = try launch()
        open("/checkout-card", in: app)
        app.webViews.textFields["Card number"].firstMatch.tap()
        XCTAssertTrue(app.otherElements["autoFill.bar"].waitFor(timeout: 5))
        attachEveryScreen("autofill-first-show")
        pause(0.8)
        attachEveryScreen("autofill-first-show-rest")
        // At its leading edge: where field and Pay can't both fit (the Duo's inner screen), the
        // capsule may sit on the field's middle.
        app.webViews.textFields["Name on card"].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)).tap()
        // A shot, not a check: the focus move is AutoFillTests' to check.
        _ = waitUntil(timeout: 3) { app.webViews.textFields["Name on card"].firstMatch.hasKeyboardFocus }
        pause(0.8)
        attachEveryScreen("autofill-name-pay")
    }

    func testCaptureProviderFrame() throws {
        let app = try launch(seed: "card")
        open("/checkout-frame", in: app)
        app.webViews.textFields["Card number"].firstMatch.tap()
        XCTAssertTrue(suggestion(in: app).waitFor(timeout: 5))
        pause(0.8)
        attachEveryScreen("autofill-frame-site")
    }

    func testCaptureNoCardAndFailedAsk() throws {
        let app = try launch(seed: "")
        open("/checkout-card", in: app)
        app.webViews.textFields["Card number"].firstMatch.tap()
        XCTAssertTrue(suggestion(in: app).waitFor(timeout: 5))
        pause(0.8)
        attachEveryScreen("autofill-add-card-bar")
        suggestion(in: app).tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "autoFill.field.number").firstMatch.waitFor(timeout: 5))
        pause(0.8)
        attachEveryScreen("autofill-add-card-sheet")
    }

    func testCaptureFailedAsk() throws {
        let app = try launch(seed: "card", extra: ["-PlainAutoFillAuth", "fail"])
        open("/checkout-card", in: app)
        app.webViews.textFields["Card number"].firstMatch.tap()
        XCTAssertTrue(suggestion(in: app).waitFor(timeout: 5))
        suggestion(in: app).tap()
        XCTAssertTrue(app.staticTexts["autoFill.note"].waitFor(timeout: 5))
        pause(0.5)
        attachEveryScreen("autofill-not-confirmed")
    }

    func testCaptureSaveOffer() throws {
        let app = try launch(seed: "")
        open("/checkout-card", in: app)
        let number = app.webViews.textFields["Card number"].firstMatch
        number.tap()
        number.typeText("4242424242424242")
        let expiry = app.webViews.textFields["Expiry"].firstMatch
        expiry.tap()
        expiry.typeText("0329")
        // On a short, wide screen the keyboard covers the button.
        let pay = app.webViews.buttons["Pay $42.00"]
        if !pay.isHittable {
            // The keyboard's Done is WebKit's (its own words, in the app's language).
            let done = app.buttons.matching(NSPredicate(format: "label IN %@", [L("Done"), "OK", "Aceptar"])).firstMatch
            if done.waitFor(timeout: 2) { done.tap() }
            _ = app.keyboards.firstMatch.waitForAbsence(timeout: 5)
        }
        pay.tap()
        XCTAssertTrue(app.staticTexts[LF("Save %@?", "Visa •••• 4242")].waitFor(timeout: 20))
        pause(0.6)
        attachEveryScreen("autofill-save-offer")
        app.buttons["toastButton"].tap()
        XCTAssertTrue(app.staticTexts[L("Saved to AutoFill")].waitFor(timeout: 5))
        pause(0.5)
        attachEveryScreen("autofill-saved")
    }

    func testCaptureSettings() throws {
        let app = try launch()
        open("/checkout", in: app)
        app.buttons["more"].tap()
        XCTAssertTrue(app.buttons["menu.settings"].waitFor(timeout: 3))
        app.buttons["menu.settings"].tap()
        let row = app.buttons["settings.autoFill"]
        // Further down the list than a short screen shows. The sheet is swiped, not the first
        // collection view: on a wide screen that is the tab strip, and Settings never scrolled
        // (matrix row duo-inner, 2026-12-11).
        let sheet = app.otherElements["settingsSheet"]
        XCTAssertTrue(sheet.waitFor(timeout: 3))
        for _ in 0..<5 where !row.waitFor(timeout: 2) { sheet.swipeUp() }
        XCTAssertTrue(row.waitFor(timeout: 2))
        pause(0.6)
        attachEveryScreen("autofill-settings-row")
        row.tap()
        XCTAssertTrue(app.buttons["autoFill.card.4242"].waitFor(timeout: 3))
        pause(0.6)
        attachEveryScreen("autofill-settings")
        app.buttons["autoFill.card.4242"].tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "autoFill.field.number").firstMatch.waitFor(timeout: 5))
        pause(0.6)
        attachEveryScreen("autofill-card-editor")
        app.buttons["BackButton"].firstMatch.tap()
        XCTAssertTrue(app.buttons["autoFill.addAddress"].waitFor(timeout: 3))
        app.buttons["autoFill.addAddress"].tap()
        XCTAssertTrue(app.textFields["autoFill.field.givenName"].waitFor(timeout: 3))
        pause(0.8)
        attachEveryScreen("autofill-address-editor")
    }

    /// Settings > AutoFill in each of its states (owner, 2026-12-09: "too wordy"): nothing saved,
    /// a new card, a saved address opened, and a device with no passcode.
    func testCaptureSettingsStates() throws {
        var app = launchToSettings(seed: "")
        XCTAssertTrue(reveal(app.buttons["autoFill.addCard"], in: app))
        pause(0.6)
        attachEveryScreen("autofill-settings-empty")
        app.buttons["autoFill.addCard"].tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "autoFill.field.number").firstMatch.waitFor(timeout: 3))
        pause(0.8)
        attachEveryScreen("autofill-card-new")
        app.terminate()

        app = launchToSettings(seed: "address,cards")
        let address = app.buttons["autoFill.address.Ada Lovelace"]
        XCTAssertTrue(reveal(address, in: app))
        address.tap()
        XCTAssertTrue(app.textFields["autoFill.field.givenName"].waitFor(timeout: 3))
        pause(0.8)
        attachEveryScreen("autofill-address-edit")
        app.terminate()

        app = launchToSettings(seed: "address", extra: ["-PlainAutoFillAuth", "none"])
        XCTAssertTrue(reveal(app.buttons["autoFill.addCard"], in: app))
        pause(0.6)
        attachEveryScreen("autofill-settings-no-passcode")
        // At the accessibility sizes the line is under the fold: the list's end shows it whole.
        app.otherElements["settingsSheet"].swipeUp()
        pause(0.6)
        attachEveryScreen("autofill-settings-no-passcode-end")
    }

    /// Scrolls Settings until `element` is on screen (the accessibility text sizes push rows down).
    private func reveal(_ element: XCUIElement, in app: XCUIApplication) -> Bool {
        _ = element.waitFor(timeout: 3)
        for _ in 0..<5 where !(element.exists && element.isHittable) {
            app.otherElements["settingsSheet"].swipeUp()
        }
        return element.waitFor(timeout: 2) && element.isHittable
    }

    /// Plain with `seed` saved, on Settings > AutoFill, from the start screen.
    private func launchToSettings(seed: String, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainAutoFillSeed", seed] + extra
        app.launch()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 10))
        if app.textFields["searchField"].hasKeyboardFocus { app.closeSearchSheet() }
        XCTAssertTrue(app.buttons["more"].waitFor(timeout: 3))
        app.buttons["more"].tap()
        XCTAssertTrue(app.buttons["menu.settings"].waitFor(timeout: 3))
        app.buttons["menu.settings"].tap()
        let row = app.buttons["settings.autoFill"]
        let sheet = app.otherElements["settingsSheet"]
        for _ in 0..<5 where !(row.exists && row.isHittable) { sheet.swipeUp() }
        XCTAssertTrue(row.waitFor(timeout: 2))
        // At the accessibility sizes the row can rest half under the pinned header: its lower
        // edge takes the tap, and a tap the header took is tried again lower on the screen.
        let opened = app.buttons["autoFill.addAddress"]
        for _ in 0..<3 {
            row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85)).tap()
            if opened.waitFor(timeout: 2) { break }
            sheet.swipeDown()
        }
        XCTAssertTrue(opened.exists, "Settings > AutoFill did not open")
        return app
    }

    func testCapturePrivate() throws {
        let app = try launch()
        open("/checkout", in: app)
        app.openTabsMenu()
        let action = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", L("New Private Tab"))).firstMatch
        // The matrix's folded Duo row does not open the tabs button's menu on a press; the bar
        // in a private tab is the same view on every row, and the other rows capture it.
        guard action.waitFor(timeout: 3) else { throw XCTSkip("the tabs menu did not open on this row") }
        action.tap()
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
        open("/checkout-card", in: app)
        app.webViews.textFields["Card number"].firstMatch.tap()
        XCTAssertTrue(suggestion(in: app).waitFor(timeout: 5))
        pause(0.8)
        attachEveryScreen("autofill-private")
    }
}
