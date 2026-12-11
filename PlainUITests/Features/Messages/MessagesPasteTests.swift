#if DEBUG
import XCTest

/// A photo on the pasteboard pastes into the chat's composer (TestFlight, 2026-12-09: "they can't
/// paste images from the phone clipboard"): Paste is offered, the photo waits in the tray as a
/// picked one does, and Send sends it with the text as its caption. The made-up conversation
/// (`-PlainMessagesDesign media`), so nothing leaves the simulator.
@MainActor
final class MessagesPasteTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    func testAPastedPhotoAttachesAndSends() throws {
        // A simulator's pasteboard only: a phone's clipboard is its owner's and is never replaced.
        #if !targetEnvironment(simulator)
        throw XCTSkip("runs on a simulator only: it replaces the pasteboard")
        #endif
        UIPasteboard.general.image = Self.photo()
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "media", "-PlainMessagesOpen", "conversation:0"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["chat.messages"].firstMatch.waitFor(timeout: 30), "the conversation opens")
        let cancel = app.buttons["search.cancel"].firstMatch
        if cancel.waitFor(timeout: 3), cancel.isHittable { cancel.tap() }

        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 10))
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 5), "the field has the keyboard")
        let tray = app.buttons["chat.composer.tray.remove"].firstMatch
        XCTAssertFalse(tray.exists, "nothing in the tray before the paste")

        // The edit menu's Paste: a tap in the focused, empty field brings the menu up.
        let paste = app.menuItems["Paste"].firstMatch
        field.tap()
        if !paste.waitFor(timeout: 3) {
            field.press(forDuration: 0.9)
        }
        var way = "the edit menu"
        if paste.waitFor(timeout: 3) {
            paste.tap()
        } else {
            // No menu on this simulator: Command-V, the hardware keyboard's Paste.
            way = "Command-V"
            try app.typeKeyReachingPlain("v", modifierFlags: .command)
        }
        // iOS asks before a paste it did not see the person make (a synthesized key): allowed
        // here, and said in the log, since a real Paste never asks.
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow Paste"].firstMatch
        if !tray.waitFor(timeout: 4), allow.waitFor(timeout: 2) {
            XCTContext.runActivity(named: "paste: iOS asked to allow the paste (\(way))") { _ in }
            allow.tap()
        }
        XCTAssertTrue(tray.waitFor(timeout: 10), "the pasted photo waits in the tray (\(way))")
        XCTAssertEqual(app.buttons.matching(identifier: "chat.composer.tray.remove").count, 1, "one photo, once")
        XCTAssertEqual(field.value as? String ?? "", field.placeholderValue ?? "", "a photo adds no words to the field")
        pause(0.6)
        attach("paste-1-tray")

        // The caption: typed until the field holds it (the first keys after a paste can be lost
        // to the simulator's keyboard).
        for _ in 0 ..< 3 where (field.value as? String) != "Pasted here" {
            if let held = field.value as? String, held != field.placeholderValue, !held.isEmpty {
                field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: held.count))
            }
            field.tap()
            field.typeText("Pasted here")
            pause(0.5)
        }
        XCTAssertEqual(field.value as? String, "Pasted here", "the caption is typed beside the photo")
        // Send, until the tray empties: on a busy test Mac the first tap can land before the
        // button takes touches.
        let send = app.buttons["chat.composer.send"].firstMatch
        for attempt in 0 ..< 3 where tray.exists {
            if attempt == 0 { send.tap() } else { send.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
            if tray.waitForAbsence(timeout: 4) { break }
            XCTContext.runActivity(named: "paste: Send tap \(attempt + 1) did not send") { _ in }
        }
        let sent = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == 'chat.bubble.own' AND label CONTAINS %@", "Pasted here"
        )).firstMatch
        XCTAssertTrue(sent.waitFor(timeout: 30), "the photo is sent with its caption")
        XCTAssertTrue(tray.waitForAbsence(timeout: 5), "the tray is empty after the send")
        pause(2)
        attach("paste-2-sent")
        XCTContext.runActivity(named: "paste: attached and sent through \(way)") { _ in }
    }

    /// Words copied beside a photo (two items on the pasteboard): the photo goes to the tray and
    /// the words into the field.
    func testWordsCopiedBesideAPhotoGoIntoTheField() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("runs on a simulator only: it replaces the pasteboard")
        #endif
        let png = try XCTUnwrap(Self.photo().pngData())
        UIPasteboard.general.items = [["public.utf8-plain-text": "Look at this"], ["public.png": png]]
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "media", "-PlainMessagesOpen", "conversation:0"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["chat.messages"].firstMatch.waitFor(timeout: 30), "the conversation opens")
        let cancel = app.buttons["search.cancel"].firstMatch
        if cancel.waitFor(timeout: 3), cancel.isHittable { cancel.tap() }
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 10))
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 5), "the field has the keyboard")
        let paste = app.menuItems["Paste"].firstMatch
        field.tap()
        if !paste.waitFor(timeout: 3) { field.press(forDuration: 0.9) }
        XCTAssertTrue(paste.waitFor(timeout: 3), "the edit menu offers Paste")
        paste.tap()
        let tray = app.buttons["chat.composer.tray.remove"].firstMatch
        XCTAssertTrue(tray.waitFor(timeout: 10), "the photo waits in the tray")
        let words = NSPredicate { _, _ in (field.value as? String) == "Look at this" }
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: words, object: nil)], timeout: 5), .completed,
                       "the words are in the field: \(String(describing: field.value))")
        XCTAssertEqual(app.buttons.matching(identifier: "chat.composer.tray.remove").count, 1, "one photo")
        pause(0.6)
        attach("paste-3-words-and-photo")
    }

    private func attach(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// A small landscape picture with a horizon, so the tray's square reads as a photo.
    private static func photo() -> UIImage {
        let size = CGSize(width: 600, height: 400)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor(red: 0.45, green: 0.70, blue: 0.95, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor(red: 0.25, green: 0.55, blue: 0.30, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 260, width: 600, height: 140))
            UIColor(red: 1, green: 0.85, blue: 0.35, alpha: 1).setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 420, y: 60, width: 90, height: 90))
        }
    }
}
#endif
