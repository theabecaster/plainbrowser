import UIKit
import XCTest

/// An empty tab's card (docs/decisions.md, "Empty-tab cards are drawn at rest"): the switcher
/// from a New Tab's open field, the card always the resting start screen, in the appearance of
/// the moment, and the same picture after a relaunch.
@MainActor
final class EmptyTabCardTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ arguments: [String] = ["-PlainInMemoryStore"]) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil {
            server = try startTestServer()
        }
        let app = XCUIApplication.isolated()
        app.launchArguments += arguments
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        return app
    }

    private func closeSheet(_ app: XCUIApplication) {
        let grabber = app.buttons["search.close"], cancel = app.buttons["search.cancel"]
        let ready = NSPredicate { _, _ in (grabber.exists && grabber.isHittable) || cancel.exists }
        _ = fastWait(for: [XCTNSPredicateExpectation(predicate: ready, object: nil)], timeout: 3)
        (grabber.exists && grabber.isHittable ? grabber : cancel).tap()
        let field = app.textFields["searchField"]
        let closed = NSPredicate { _, _ in !(field.exists && field.hasKeyboardFocus) }
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: closed, object: nil)], timeout: 3), .completed)
    }

    private func gallery(_ app: XCUIApplication) -> XCUIElement { app.scrollViews["tabGallery"] }

    private func newTabCard(_ app: XCUIApplication) -> XCUIElement {
        gallery(app).descendants(matching: .any).matching(identifier: "tabCard")
            .matching(NSPredicate(format: "label == 'New Tab'")).firstMatch
    }

    /// Page A's card, which the cascade keeps mostly under the selected New Tab: a tap on its
    /// uncovered edge.
    private func openPageCard(_ app: XCUIApplication) {
        let page = gallery(app).descendants(matching: .any).matching(identifier: "tabCard")
            .matching(NSPredicate(format: "label BEGINSWITH 'Plain Test A'")).firstMatch
        XCTAssertTrue(page.waitFor(timeout: 3))
        page.coordinate(withNormalizedOffset: CGVector(dx: 0.06, dy: 0.5)).tap()
        XCTAssertTrue(gallery(app).waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.webViews.staticTexts["Page A"].firstMatch.waitFor(timeout: 5), "Page A's card opened")
    }

    /// Settings > Appearance > `choice`: Plain's own setting, over the system's.
    private func chooseAppearance(_ app: XCUIApplication, _ choice: String) {
        app.buttons["more"].tap()
        let settings = app.buttons["menu.settings"]
        XCTAssertTrue(settings.waitFor(timeout: 3))
        settings.tap()
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Appearance'")).firstMatch
        XCTAssertTrue(row.waitFor(timeout: 3))
        let enabled = NSPredicate(format: "isEnabled == true")
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(predicate: enabled, object: row)], timeout: 3), .completed)
        row.tap()
        let option = app.buttons[choice]
        XCTAssertTrue(option.waitFor(timeout: 2))
        option.tap()
        app.buttons["Done"].tap()
    }

    private func showAllTabsKey(_ app: XCUIApplication) throws {
        try app.typeKeyReachingPlain("\\", modifierFlags: [.command, .shift])
    }

    /// The card's picture once the switcher has settled.
    private func cardImage(_ app: XCUIApplication) -> UIImage {
        let card = newTabCard(app)
        XCTAssertTrue(card.waitFor(timeout: 3))
        // The card's picture settles before it is compared.
        pause(1.2)
        return card.screenshot().image
    }

    /// The mean difference of two pictures per channel, 0 to 255, at a coarse size, so the
    /// layout (where the mark and the button are) counts and single pixels do not.
    private func difference(_ a: UIImage, _ b: UIImage) -> Double {
        let side = 48
        func pixels(_ image: UIImage) -> [UInt8] {
            var data = [UInt8](repeating: 0, count: side * side * 4)
            let context = CGContext(
                data: &data, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            context.interpolationQuality = .medium
            context.draw(image.cgImage!, in: CGRect(x: 0, y: 0, width: side, height: side))
            return data
        }
        let p = pixels(a), q = pixels(b)
        var total = 0
        for i in 0..<p.count where i % 4 != 3 { total += abs(Int(p[i]) - Int(q[i])) }
        return Double(total) / Double(side * side * 3)
    }

    /// How light the middle of a card is, 0 to 1.
    private func lightness(_ image: UIImage) -> Double {
        let side = 16
        var data = [UInt8](repeating: 0, count: side * side * 4)
        let context = CGContext(
            data: &data, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.draw(image.cgImage!, in: CGRect(x: 0, y: 0, width: side, height: side))
        var total = 0
        for y in 4..<12 { for x in 2..<14 { let i = (y * side + x) * 4; total += Int(data[i]) + Int(data[i + 1]) + Int(data[i + 2]) } }
        return Double(total) / Double(8 * 12 * 3 * 255)
    }

    /// ⌘⇧\ from a New Tab with its field up: the field closes into the switcher, the New Tab is
    /// its selected card, and a tap on it goes back to its start screen.
    func testShowAllTabsKeyFromANewTabsOpenField() throws {
        let app = try launch()
        app.go(to: server.address("/a"), heading: "Page A")
        try app.typeKeyReachingPlain("t", modifierFlags: .command)
        let field = app.textFields["searchField"]
        XCTAssertEqual(fastWait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: field)], timeout: 3), .completed)
        try showAllTabsKey(app)
        XCTAssertTrue(gallery(app).waitFor(timeout: 3), "the switcher opens over the open field")
        let counted = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '2 tabs'"), object: gallery(app))
        XCTAssertEqual(fastWait(for: [counted], timeout: 4), .completed, "Page A and the New Tab")
        XCTAssertTrue(newTabCard(app).waitFor(timeout: 2))
        XCTAssertTrue(newTabCard(app).isSelected)
        XCTAssertFalse(field.exists && field.hasKeyboardFocus, "the field closed")
        newTabCard(app).tap()
        XCTAssertTrue(gallery(app).waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.otherElements["emptyTab"].waitFor(timeout: 3), "back in the New Tab")

        // A page's open field too.
        app.buttons["tabs"].firstMatch.tap()
        openPageCard(app)
        app.buttons["addressPill"].tap()
        XCTAssertTrue(field.waitFor(timeout: 2))
        try showAllTabsKey(app)
        XCTAssertTrue(gallery(app).waitFor(timeout: 3), "the switcher opens over a page's open field")
    }

    /// The switcher at once from a New Tab's open field (no idle moment before it): the card is
    /// the resting start screen, the same picture the start screen gives at rest.
    func testNewTabCardUnderTheOpenFieldIsTheRestingStartScreen() throws {
        let app = try launch()
        app.go(to: server.address("/a"), heading: "Page A")
        try app.typeKeyReachingPlain("t", modifierFlags: .command)
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 3))
        try showAllTabsKey(app)
        XCTAssertTrue(gallery(app).waitFor(timeout: 3))
        let underField = cardImage(app)
        newTabCard(app).tap()
        XCTAssertTrue(gallery(app).waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.otherElements["emptyTab"].waitFor(timeout: 3))
        // The start screen comes to rest so the switcher's picture is of it at rest.
        pause(1)
        app.buttons["tabs"].firstMatch.tap()
        let atRest = cardImage(app)
        let diff = difference(inset(underField), inset(atRest))
        XCTAssertLessThan(diff, 6, "the card under the open field is the resting start screen (difference \(diff))")
    }

    /// An empty tab's card follows the appearance: switched to Dark while it is off screen, its
    /// card is Dark the next time the switcher opens.
    func testNewTabCardFollowsTheAppearance() throws {
        let app = try launch()
        app.go(to: server.address("/a"), heading: "Page A")
        // Light whatever the system's appearance.
        chooseAppearance(app, "Light")
        app.buttons["tabs"].firstMatch.tap()
        XCTAssertTrue(gallery(app).waitFor(timeout: 3))
        app.buttons["galleryNewTab"].tap()
        closeSheet(app)
        XCTAssertTrue(app.otherElements["emptyTab"].waitFor(timeout: 3))
        app.buttons["tabs"].firstMatch.tap()
        let light = cardImage(app)
        XCTAssertGreaterThan(lightness(light), 0.6, "a light start screen to begin with")
        openPageCard(app)
        chooseAppearance(app, "Dark")
        // The new appearance reaches the start screen before the switcher takes its picture.
        pause(2.5)
        app.buttons["tabs"].firstMatch.tap()
        XCTAssertTrue(gallery(app).waitFor(timeout: 3))
        // Page A is selected: the New Tab card rests beside it, partly off screen.
        XCTAssertTrue(newTabCard(app).waitFor(timeout: 3))
        gallery(app).swipeLeft(velocity: .fast)
        let dark = cardImage(app)
        // Night paper under the mark, the sentence and the button: well below the light card.
        XCTAssertLessThan(lightness(dark), lightness(light) - 0.3, "the New Tab card turned Dark with the appearance")
    }

    /// After a relaunch an empty tab's card is its start screen (not the card's paper and mark),
    /// the same picture its start screen gives when it opens.
    func testNewTabCardAfterARelaunchIsItsStartScreen() throws {
        var app = try launch(["-PlainTestStore", "-PlainResetStore"])
        app.go(to: server.address("/a"), heading: "Page A")
        app.buttons["tabs"].firstMatch.tap()
        XCTAssertTrue(gallery(app).waitFor(timeout: 3))
        app.buttons["galleryNewTab"].tap()
        // Typed, so the close keeps it whatever the way in.
        app.textFields["searchField"].typeText("x")
        closeSheet(app)
        app.buttons["tabs"].firstMatch.tap()
        openPageCard(app)
        XCUIApplication.leaveForAnotherApp()
        // The app saves its tabs on leaving; nothing on screen shows when that is done.
        pause(2)
        app.terminate()

        app = try launch(["-PlainTestStore"])
        XCTAssertTrue(app.webViews.staticTexts["Page A"].firstMatch.waitFor(timeout: 10))
        // The relaunched tab comes to rest so the switcher's picture is of it at rest.
        pause(1.5)
        app.buttons["tabs"].firstMatch.tap()
        XCTAssertTrue(gallery(app).waitFor(timeout: 3))
        // Page A is the selected card: the New Tab rests beside it, mostly off screen. A flick
        // brings it into view whole.
        XCTAssertTrue(newTabCard(app).waitFor(timeout: 3))
        gallery(app).swipeLeft(velocity: .fast)
        let restored = cardImage(app)
        newTabCard(app).tap()
        XCTAssertTrue(gallery(app).waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.otherElements["emptyTab"].waitFor(timeout: 3))
        // The start screen comes to rest so the switcher's picture is of it at rest.
        pause(1)
        app.buttons["tabs"].firstMatch.tap()
        let live = cardImage(app)
        // The selection ring moved to the New Tab: compare the inside of the card only.
        let diff = difference(inset(restored), inset(live))
        XCTAssertLessThan(diff, 6, "the restored card is its start screen (difference \(diff))")
    }

    /// The default-browser card (forced on: its entitlement is not decided) takes the start
    /// screen's sentence and Search button, and is in the empty tab's card, drawn at rest as it
    /// shows; closed, it leaves the screen and the card.
    func testDefaultBrowserCardIsInTheNewTabCard() throws {
        let app = try launch(["-PlainInMemoryStore", "-PlainForceDefaultBrowserPrompts"])
        app.go(to: server.address("/a"), heading: "Page A")
        try app.typeKeyReachingPlain("t", modifierFlags: .command)
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 3))
        try showAllTabsKey(app)
        XCTAssertTrue(gallery(app).waitFor(timeout: 3))
        // Drawn by the resting copy: the start screen has not been at rest yet.
        let drawn = cardImage(app)
        newTabCard(app).tap()
        XCTAssertTrue(gallery(app).waitForNonExistence(timeout: 3))
        let offer = app.buttons["defaultBrowserCardButton"]
        XCTAssertTrue(offer.waitFor(timeout: 3), "the card on the start screen")
        XCTAssertTrue(app.buttons["defaultBrowserCardClose"].exists)
        XCTAssertFalse(app.buttons["emptyTabAction"].exists, "the card's button in place of Search")
        // The start screen comes to rest so the switcher's picture is of it at rest.
        pause(1)
        app.buttons["tabs"].firstMatch.tap()
        let live = cardImage(app)
        let diff = difference(inset(drawn), inset(live))
        XCTAssertLessThan(diff, 6, "the drawn card shows the default-browser card as the screen does (difference \(diff))")

        newTabCard(app).tap()
        XCTAssertTrue(gallery(app).waitForNonExistence(timeout: 3))
        app.buttons["defaultBrowserCardClose"].tap()
        XCTAssertTrue(offer.waitForNonExistence(timeout: 2), "closed, the card goes")
        XCTAssertTrue(app.buttons["emptyTabAction"].waitFor(timeout: 2), "Search is back")
        // The start screen comes to rest so the switcher's picture is of it at rest.
        pause(1.5)
        app.buttons["tabs"].firstMatch.tap()
        XCTAssertTrue(gallery(app).waitFor(timeout: 3))
        let closed = cardImage(app)
        newTabCard(app).tap()
        XCTAssertTrue(gallery(app).waitForNonExistence(timeout: 3))
        XCTAssertFalse(offer.waitFor(timeout: 1), "the card stays closed")
        // The start screen comes to rest so the switcher's picture is of it at rest.
        pause(1)
        app.buttons["tabs"].firstMatch.tap()
        let plain = cardImage(app)
        let after = difference(inset(closed), inset(plain))
        XCTAssertLessThan(after, 6, "closed, the empty tab's card is drawn without it (difference \(after))")
    }

    /// A web link from another app retires the default-browser card: iOS sends those only to the
    /// default browser (TestFlight, 2026-12-07: the card showed where Plain already was it).
    /// `XCUIApplication.open` hands Plain the link as a cold launch, the in-memory store starting
    /// over, so the card's first showing is the proof it would be there without the link.
    func testAWebLinkFromAnotherAppRetiresTheDefaultBrowserCard() throws {
        let app = try launch(["-PlainInMemoryStore", "-PlainForceDefaultBrowserPrompts"])
        app.go(to: server.address("/a"), heading: "Page A")
        try app.typeKeyReachingPlain("t", modifierFlags: .command)
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 3))
        // The start screen shows its card once the field is closed.
        closeSheet(app)
        let offer = app.buttons["defaultBrowserCardButton"]
        XCTAssertTrue(offer.waitFor(timeout: 3), "the card shows on a new tab before any link")
        app.open(URL(string: "http://" + server.address("/b"))!)
        app.waitForPage("Page B", timeout: 15)
        try app.typeKeyReachingPlain("t", modifierFlags: .command)
        XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 3))
        closeSheet(app)
        XCTAssertTrue(app.buttons["emptyTabAction"].waitFor(timeout: 3), "Search in the card's place")
        XCTAssertFalse(offer.exists, "the link retired the card")
    }

    /// The middle of a card's picture, without its ring and title.
    private func inset(_ image: UIImage) -> UIImage {
        guard let cg = image.cgImage else { return image }
        let rect = CGRect(x: cg.width / 8, y: cg.height / 6, width: cg.width * 3 / 4, height: cg.height * 2 / 3)
        return cg.cropping(to: rect).map { UIImage(cgImage: $0) } ?? image
    }
}
