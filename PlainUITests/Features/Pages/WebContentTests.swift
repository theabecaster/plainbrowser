import UIKit
import XCTest

/// What pages hand to the rest of iOS (docs/decisions.md): phone numbers, addresses and dates
/// become tappable; the picture menus; calendar files, contact cards and 3D models go to the
/// system's sheets; and an address loads without its click identifiers. The screenshots are the
/// proof for the image menu and each sheet.
@MainActor
final class WebContentTests: XCTestCase {
    private var server: TestServer!

    private func launch(_ path: String, heading: String) throws -> XCUIApplication {
        continueAfterFailure = false
        if server == nil { server = try startTestServer() }
        let app = XCUIApplication.isolated()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainUITestNoMenuDrag"]
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen())
        app.go(to: server.address(path), heading: heading)
        // Pictures load and data detection runs after the heading.
        pause(1.5)
        return app
    }

    private func tapLink(_ app: XCUIApplication, _ label: String, file: StaticString = #filePath, line: UInt = #line) {
        let link = app.webViews.links[label]
        XCTAssertTrue(link.waitFor(timeout: 5), "link \"\(label)\"", file: file, line: line)
        XCTAssertTrue(waitUntil(timeout: 5) { link.isHittable }, "link \"\(label)\" is clear to tap", file: file, line: line)
        link.tap()
    }

    /// Anything in the app, a system sheet's too, whose label or value has one of `texts`.
    private func anything(_ app: XCUIApplication, _ texts: [String]) -> XCUIElement {
        let format = texts.map { _ in "label CONTAINS[c] %@ OR value CONTAINS[c] %@" }.joined(separator: " OR ")
        let arguments = texts.flatMap { [$0, $0] }
        return app.descendants(matching: .any).matching(NSPredicate(format: format, argumentArray: arguments)).firstMatch
    }

    private func toast(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "toast").firstMatch
    }

    /// Long-presses `element` until the link menu shows `item` (two tries: the synthesized press
    /// misses now and then).
    private func openMenu(on element: XCUIElement, showing item: String, in app: XCUIApplication,
                          file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.waitFor(timeout: 5), "\(element)", file: file, line: line)
        for _ in 0..<2 {
            element.press(forDuration: 1.2)
            if app.buttons[item].waitFor(timeout: 6) { return }
        }
        XCTFail("the menu didn't open with \(item)", file: file, line: line)
    }

    // MARK: Phone numbers and addresses

    func testPhoneNumbersAddressesAndDatesBecomeTappable() throws {
        let app = try launch("/details", heading: "Details")
        let links = app.webViews.links
        XCTAssertTrue(waitUntil(timeout: 10) { links.matching(NSPredicate(format: "label CONTAINS %@", "555-0132")).count > 0 },
                      "the phone number is a link")
        XCTAssertTrue(links.matching(NSPredicate(format: "label CONTAINS %@", "Infinite Loop")).count > 0, "the address is a link")
        XCTAssertTrue(links.matching(NSPredicate(format: "label CONTAINS %@", "March 3")).count > 0, "the date is a link")
        XCTAssertEqual(links.matching(NSPredicate(format: "label CONTAINS %@", "784512369021")).count, 0,
                       "an order number stays text")
        attachMainScreen("details-page")

        // A press on the phone number: the system's own menu (Call, Message, Add to Contacts).
        links.matching(NSPredicate(format: "label CONTAINS %@", "555-0132")).firstMatch.press(forDuration: 1.2)
        pause(1.5)
        attachMainScreen("details-phone-press")
        app.tapOutsideOverlay()
        pause(1)

        // Plain's own link menu is unchanged on a real link.
        openMenu(on: links["A plain link"], showing: "linkMenu.copyLink", in: app)
        XCTAssertTrue(app.buttons["linkMenu.openInNewTab"].exists)
        attachMainScreen("details-link-menu")
    }

    // MARK: The image menu

    /// A picture that is no link gets WebKit's own picture menu: WebKit never asks the app for
    /// one (`WKUIDelegate` hands it links only). It has Share, Save to Photos, Copy, Copy Subject
    /// and Look Up (docs/decisions.md, "The image menu").
    func testALonePictureGetsTheSystemPictureMenu() throws {
        let app = try launch("/picture", heading: "Picture")
        let share = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Share")).firstMatch
        let picture = app.webViews.images["Lone sunset"]
        XCTAssertTrue(picture.waitFor(timeout: 5))
        for _ in 0..<2 where !share.exists {
            picture.press(forDuration: 1.2)
            _ = share.waitFor(timeout: 6)
        }
        XCTAssertTrue(share.exists, "the picture menu's Share")
        XCTAssertTrue(app.buttons["Copy Subject"].exists)
        XCTAssertTrue(app.buttons["Look Up"].exists)
        XCTAssertFalse(app.buttons["linkMenu.copyLink"].exists, "no link items on a lone picture")
        attachMainScreen("image-menu-lone")
        app.tapOutsideOverlay()
    }

    /// A linked picture keeps the link's items, with Save and Copy for the picture (and WebKit's
    /// Copy Subject and Look Up where the device found something: not in the simulator).
    func testALinkedPictureKeepsTheLinksItems() throws {
        let app = try launch("/photo", heading: "Photo")
        openMenu(on: app.webViews.images["Sunset"], showing: "linkMenu.copyImage", in: app)
        XCTAssertTrue(app.buttons["linkMenu.openInNewTab"].exists)
        XCTAssertTrue(app.buttons["linkMenu.share"].exists)
        attachMainScreen("image-menu-linked")
    }

    // MARK: Calendar, contact and AR files

    func testACalendarFileOpensTheAddEventSheet() throws {
        let app = try launch("/special", heading: "Special Files")
        tapLink(app, "Add to Calendar")
        XCTAssertTrue(anything(app, ["Plain launch party", "New Event"]).waitFor(timeout: 15), "the Add to Calendar sheet")
        pause(1)
        attachMainScreen("special-calendar-sheet")
        XCTAssertFalse(toast(app).exists, "no download toast")
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitFor(timeout: 5), "the sheet's Cancel")
        cancel.tap()
        XCTAssertTrue(app.webViews.staticTexts["Special Files"].waitFor(timeout: 5), "back on the page")
        // Nothing landed in Downloads.
        app.buttons["more"].firstMatch.tap()
        XCTAssertFalse(app.buttons["menu.downloads"].waitFor(timeout: 3), "no Downloads row")
        app.tapOutsideOverlay()
    }

    func testAContactCardOpensTheNewContactSheet() throws {
        let app = try launch("/special", heading: "Special Files")
        tapLink(app, "Add Contact")
        XCTAssertTrue(anything(app, ["New Contact"]).waitFor(timeout: 15), "the New Contact sheet")
        // The card's own name, filled in (the sheet draws in another process: give it time).
        XCTAssertTrue(anything(app, ["Lovelace"]).waitFor(timeout: 10), "the card's name in the sheet")
        pause(2)
        attachMainScreen("special-contact-sheet")
        XCTAssertFalse(toast(app).exists, "no download toast")
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitFor(timeout: 5), "the sheet's Cancel")
        cancel.tap()
        XCTAssertTrue(app.webViews.staticTexts["Special Files"].waitFor(timeout: 5), "back on the page")
    }

    func testAModelOpensInARQuickLook() throws {
        let app = try launch("/special", heading: "Special Files")
        tapLink(app, "View in AR")
        // Quick Look's close button (the simulator shows the file's card: no 3D view there).
        let close = app.buttons["QLOverlayDoneButtonAccessibilityIdentifier"]
        XCTAssertTrue(close.waitFor(timeout: 15), "Quick Look")
        XCTAssertTrue(app.navigationBars["chair"].exists, "Quick Look shows the model")
        pause(1)
        attachMainScreen("special-ar-quick-look")
        XCTAssertFalse(toast(app).exists, "no download toast")
        close.tap()
        XCTAssertTrue(app.webViews.staticTexts["Special Files"].waitFor(timeout: 5), "back on the page")
    }

    /// Two events in one file: the sheet takes one, so the file is saved and its toast says so.
    func testACalendarWithTwoEventsIsSavedAsADownload() throws {
        let app = try launch("/special", heading: "Special Files")
        tapLink(app, "Two events")
        let toast = self.toast(app)
        XCTAssertTrue(toast.waitFor(timeout: 10), "the download toast")
        XCTAssertTrue(anything(app, ["two.ics"]).exists, "the toast names the file")
    }

    // MARK: Link tracking parameters

    /// An address pasted or typed into the field loads without its click identifiers; campaign
    /// tags and the page's own parameters stay.
    func testATypedAddressLoadsWithoutClickIdentifiers() throws {
        let app = try launch("/echo?id=7&utm_source=news&fbclid=IwAR0abc&gclid=Cj0K", heading: "Echo")
        XCTAssertTrue(app.webViews.staticTexts["query=id=7&utm_source=news"].waitFor(timeout: 5),
                      "the server got the address without fbclid and gclid")
    }
}
