#if DEBUG
import XCTest

/// React with any emoji (any-emoji-reactions, owner 2026-12-19): the quick reactions end in an
/// emoji button that brings up the emoji keyboard over the message; the emoji typed is the
/// reaction. The quick row learns it: held again, the message's menu has it in the slot of the
/// default it beat. The who-reacted card names it and filters by it.
/// On the made-up data: Run club's "Okay even if it is" holds 👍 from the user and two others.
@MainActor
final class AnyEmojiReactionsTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    func testReactWithAnyEmojiFromTheMenuAndTheRowLearnsIt() throws {
        let app = launch()
        XCTAssertTrue(open("Run club", in: app), "Run club opens")
        let row = noorsMessage(in: app)
        XCTAssertTrue(row.waitForStableFrame(timeout: 5))

        // The menu: one row of as many defaults as fit (five on a phone, fewer in the Duo's side
        // pane, the lowest-ranked left out), then the emoji button.
        hold(row, in: app)
        let more = app.descendants(matching: .any)["chat.react.more"].firstMatch
        XCTAssertTrue(more.waitFor(timeout: 5), "the emoji button ends the quick reactions")
        // No field holds the keys under the menu, the hidden emoji field least of all: it takes
        // the focus only on the emoji button's tap (lead's design review).
        app.assertNoFieldHoldsTheKeyboard()
        let fit = reactions(in: app).count
        XCTAssertTrue((1...5).contains(fit), "one to five fit: \(fit)")
        XCTAssertEqual(reactions(in: app), Array(["❤️", "👍", "👎", "😂", "‼️"].prefix(fit)), "the defaults first")
        assertOneRow(endingWith: more, in: app)
        shot("any-emoji-menu")

        // The emoji button: the card over the message, the emoji keyboard up (two shots apart:
        // the keyboard rising, the card riding above it).
        more.tap()
        let card = app.descendants(matching: .any)["chat.tapback"].firstMatch
        XCTAssertTrue(card.waitFor(timeout: 5), "the quick reactions' card opens over the message")
        shot("any-emoji-picker-0")
        pause(0.6)
        shot("any-emoji-picker-1")
        let keyboard = app.keyboards.firstMatch
        if keyboard.waitFor(timeout: 3) {
            let buttons = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'chat.tapback.'"))
                .allElementsBoundByIndex.filter { $0.identifier != "chat.tapback.field" }
            let bottom = buttons.map(\.frame.maxY).max() ?? 0
            XCTAssertLessThanOrEqual(bottom, keyboard.frame.minY + 1, "the card stays clear of the keyboard")
        } else {
            print("ANY-EMOJI no software keyboard on this simulator: typed through the field")
        }
        XCTAssertTrue(app.descendants(matching: .any)["chat.tapback.more"].firstMatch.isSelected, "the emoji button shows picked")

        // Any emoji: one the row has never shown.
        app.typeText("🦖")
        XCTAssertTrue(card.waitForAbsence(timeout: 5), "picking closes the card")
        let reacted = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'chat.bubble' AND label CONTAINS %@ AND label CONTAINS %@", "Okay even if it is", "🦖")
        ).firstMatch
        XCTAssertTrue(reacted.waitFor(timeout: 5), "the message shows the new reaction")
        XCTAssertTrue(reacted.label.contains("👍 2"), "the user's 👍 became 🦖: \(reacted.label)")
        XCTAssertTrue(keyboard.waitForAbsence(timeout: 5), "the keyboard goes with the card")
        shot("any-emoji-reacted")

        // Held again: 🦖 took the slot of the last default there, picked.
        pause(0.8)
        hold(reacted, in: app)
        XCTAssertTrue(more.waitFor(timeout: 5))
        app.assertNoFieldHoldsTheKeyboard()
        XCTAssertEqual(reactions(in: app), Array(["❤️", "👍", "👎", "😂"].prefix(fit - 1)) + ["🦖"], "the row learnt it, in place")
        assertOneRow(endingWith: more, in: app)
        let dino = app.descendants(matching: .any)["chat.react.🦖"].firstMatch
        XCTAssertTrue(dino.isSelected || (dino.value as? String) == "1", "the user's own is marked")
        shot("any-emoji-menu-learnt")
        closeMenu(in: app)

        // The who-reacted card names it and filters by it.
        let card2 = app.descendants(matching: .any)["chat.reactions"].firstMatch
        XCTAssertTrue(tapPill(of: reacted, until: card2), "a tap on the reactions opens the card")
        let mine = app.descendants(matching: .any)["chat.reactions.mine"].firstMatch
        XCTAssertTrue(mine.waitFor(timeout: 3))
        XCTAssertTrue(mine.label.hasPrefix("You, 🦖"), "the user's own row: \(mine.label)")
        let tabs = app.descendants(matching: .any).matching(identifier: "chat.reactions.filter").allElementsBoundByIndex.map(\.label)
        XCTAssertTrue(tabs.contains("🦖, 1") && tabs.contains("👍, 2"), "the filter has the new emoji: \(tabs)")
        app.descendants(matching: .any).matching(identifier: "chat.reactions.filter").matching(NSPredicate(format: "label BEGINSWITH '🦖'")).firstMatch.tap()
        XCTAssertTrue(waitUntil(timeout: 3) { mine.exists && !app.descendants(matching: .any)["chat.reactions.row"].firstMatch.exists }, "🦖 shows the user alone")
        shot("any-emoji-who")
    }

    /// The double tap's card has the emoji button too; a ZWJ emoji with a skin tone is one
    /// reaction, and text typed on another keyboard is not taken.
    func testTheDoubleTapPicksAnyEmoji() throws {
        let app = launch()
        XCTAssertTrue(open("Run club", in: app), "Run club opens")
        let row = noorsMessage(in: app)
        XCTAssertTrue(row.waitForStableFrame(timeout: 5))
        row.coordinate(withNormalizedOffset: .zero).withOffset(textPoint(in: row)).doubleTap()
        let more = app.descendants(matching: .any)["chat.tapback.more"].firstMatch
        XCTAssertTrue(more.waitFor(timeout: 5), "the double tap's card ends in the emoji button")
        more.tap()
        XCTAssertTrue(waitUntil(timeout: 3) { more.isSelected })
        app.typeText("x")
        XCTAssertTrue(app.descendants(matching: .any)["chat.tapback"].firstMatch.exists, "a letter is not a reaction")
        app.typeText("👩🏽‍🚀")
        let reacted = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'chat.bubble' AND label CONTAINS %@ AND label CONTAINS %@", "Okay even if it is", "👩🏽‍🚀")
        ).firstMatch
        XCTAssertTrue(reacted.waitFor(timeout: 5), "the message shows the astronaut")
        shot("any-emoji-doubletap")
    }

    // MARK: Helpers

    private func launch() -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "list", "-PlainNoLaunchSearch"]
        app.launch()
        return app
    }

    private func noorsMessage(in app: XCUIApplication) -> XCUIElement {
        let row = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'chat.bubble' AND label CONTAINS %@", "Okay even if it is")
        ).firstMatch
        let history = app.descendants(matching: .any).matching(identifier: "chat.messages").firstMatch
        for _ in 0..<6 where !row.waitFor(timeout: 3) {
            history.swipeDown(velocity: .slow)
            pause(0.8)
        }
        XCTAssertTrue(row.waitFor(timeout: 10), "Noor's message")
        return row
    }

    /// The quick reactions in the open menu, leading to trailing (the emoji button left out).
    /// The quick reactions and the emoji button: one row, the button last, every one whole on
    /// the screen. Prints the frames, the measure behind `messagesMenuReactionCount`.
    private func assertOneRow(endingWith more: XCUIElement, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let items = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'chat.react.'"))
            .allElementsBoundByIndex.filter(\.exists)
        let window = app.windows.firstMatch.frame
        let conversation = app.descendants(matching: .any)["chat.conversation"].firstMatch
        let reply = app.buttons["Reply"].firstMatch
        print("ANY-EMOJI-MENU window=\(window) conversation=\(conversation.exists ? conversation.frame : .zero) reply=\(reply.exists ? reply.frame : .zero) items=\(items.map { "\($0.identifier)@\($0.frame)" })")
        for item in items {
            XCTAssertEqual(item.frame.midY, more.frame.midY, accuracy: 2, "one row: \(item.identifier)", file: file, line: line)
            XCTAssertTrue(item.isHittable, "whole on the screen: \(item.identifier)", file: file, line: line)
            XCTAssertTrue(window.contains(item.frame), "inside the window: \(item.identifier) \(item.frame)", file: file, line: line)
            if item.identifier != "chat.react.more" {
                XCTAssertLessThan(item.frame.maxX, more.frame.minX + 1, "the emoji button last: \(item.identifier)", file: file, line: line)
            }
        }
    }

    private func reactions(in app: XCUIApplication) -> [String] {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'chat.react.' AND identifier != 'chat.react.more'"))
            .allElementsBoundByIndex.filter(\.exists)
            .sorted { $0.frame.minY != $1.frame.minY ? $0.frame.minY < $1.frame.minY : $0.frame.minX < $1.frame.minX }
            .map { String($0.identifier.dropFirst("chat.react.".count)) }
    }

    /// A point on the message's text: past the sender's face, on the first line under the name.
    private func textPoint(in row: XCUIElement) -> CGVector {
        let height = row.frame.height
        return CGVector(dx: 16 + 28 + 6 + 24, dy: height > 60 ? min(40, height / 2) : min(20, height / 2))
    }

    private func hold(_ row: XCUIElement, in app: XCUIApplication) {
        let menu = app.descendants(matching: .any)["chat.react.more"].firstMatch
        let first = textPoint(in: row)
        for dy in [first.dy, row.frame.height * 0.5, row.frame.height * 0.3] where !menu.exists {
            row.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: first.dx, dy: dy)).press(forDuration: 0.9)
            _ = menu.waitFor(timeout: 3)
        }
        pause(0.6)
    }

    private func closeMenu(in app: XCUIApplication) {
        let any = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'chat.menu.' OR identifier BEGINSWITH 'chat.react.'")).firstMatch
        let history = app.descendants(matching: .any).matching(identifier: "chat.messages").firstMatch
        for dy in [0.12, 0.3, 0.2] where any.exists {
            history.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: dy)).tap()
            _ = any.waitForAbsence(timeout: 3)
        }
        XCTAssertFalse(any.exists, "the menu closes")
        pause(0.8)
    }

    /// The pill sits on the bubble's lower edge: taps along it until the card shows.
    private func tapPill(of row: XCUIElement, until card: XCUIElement) -> Bool {
        let frame = row.frame
        for dy in [frame.height - 10, frame.height - 6] {
            var x: CGFloat = 60
            while x < frame.width - 16 {
                row.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: dy)).tap()
                if card.waitFor(timeout: 2) { return true }
                x += 20
            }
        }
        return false
    }

    private func open(_ title: String, in app: XCUIApplication) -> Bool {
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        guard list.waitFor(timeout: 30) else { return false }
        pause(1)
        if app.keyboards.firstMatch.exists {
            app.closeSearchSheet()
            pause(1)
        }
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

    /// Every screen (the Duo's inner screen is not `main` while it is open).
    private func shot(_ name: String) {
        for screen in XCUIScreen.screens {
            let image = screen.screenshot()
            let size = image.image.size
            let suffix = XCUIScreen.screens.count > 1 ? "-\(Int(size.width))x\(Int(size.height))" : ""
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = "\(name)\(suffix)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
#endif
