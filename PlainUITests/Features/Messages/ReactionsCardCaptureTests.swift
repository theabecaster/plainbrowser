#if DEBUG
import XCTest

/// Who reacted with what (reaction-who): a tap on a message's reactions opens the reactions' card
/// above it, the user's own row first; a tap on that row takes the reaction back and closes the
/// card. On the made-up data: Run club's "Okay even if it is" holds 👍 from the user and two others.
@MainActor
final class ReactionsCardCaptureTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    func testTheReactionsCardNamesWhoAndTakesYoursBack() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "list"]
        app.launch()
        XCTAssertTrue(open("Run club", in: app), "Run club opens")
        let row = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'chat.bubble' AND label CONTAINS %@ AND label CONTAINS %@", "Okay even if it is", "👍 3")
        ).firstMatch
        // Further up on a tall screen's history (the iPad, the Duo's inner screen): scrolled to.
        let history = app.descendants(matching: .any).matching(identifier: "chat.messages").firstMatch
        for _ in 0..<6 where !row.waitFor(timeout: 3) {
            history.swipeDown(velocity: .slow)
            pause(0.8)
        }
        XCTAssertTrue(row.waitFor(timeout: 10), "Noor's message with three 👍")
        XCTAssertTrue(row.waitForStableFrame(timeout: 5))
        // Read now: while the card shows it is all VoiceOver and the tests reach.
        let rowFrame = row.frame

        let card = app.descendants(matching: .any)["chat.reactions"].firstMatch
        XCTAssertTrue(tapPill(of: row, until: card), "a tap on the reactions opens the card")
        let mine = app.descendants(matching: .any)["chat.reactions.mine"].firstMatch
        XCTAssertTrue(mine.waitFor(timeout: 3))
        report(card, "first")
        XCTAssertTrue(mine.label.hasPrefix("You, 👍"), "the user's own row: \(mine.label)")
        let others = app.descendants(matching: .any).matching(identifier: "chat.reactions.row").allElementsBoundByIndex.map(\.label)
        XCTAssertEqual(others.count, 2, "two others reacted: \(others)")
        XCTAssertTrue(others.allSatisfy { $0.hasSuffix(", 👍") })
        XCTAssertLessThan(mine.frame.minY, app.descendants(matching: .any).matching(identifier: "chat.reactions.row").firstMatch.frame.minY, "the user first")
        // Above the message, or below its reactions where there is no room above: never on it.
        let rows = [mine] + app.descendants(matching: .any).matching(identifier: "chat.reactions.row").allElementsBoundByIndex
        let top = rows.map(\.frame.minY).min() ?? 0, bottom = rows.map(\.frame.maxY).max() ?? 0
        XCTAssertTrue(bottom <= rowFrame.midY || top >= rowFrame.maxY - 12, "the card clear of the message: rows \(top)...\(bottom), message \(rowFrame)")
        shot("reactions-card")

        mine.tap()
        XCTAssertTrue(card.waitForAbsence(timeout: 3), "taking it back closes the card")
        let after = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'chat.bubble' AND label CONTAINS %@ AND label CONTAINS %@", "Okay even if it is", "👍 2")
        ).firstMatch
        XCTAssertTrue(after.waitFor(timeout: 5), "the count drops to two")

        // Open again: the user is no longer in it.
        XCTAssertTrue(tapPill(of: after, until: card))
        report(card, "again")
        XCTAssertFalse(mine.exists)
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "chat.reactions.row").count, 2)
        // A tap outside closes it: anywhere on the screen clear of the card's rows (while the card
        // shows, it is all VoiceOver and the tests see, so the point is the window's).
        let screen = app.windows.firstMatch.frame
        let shown = app.descendants(matching: .any).matching(identifier: "chat.reactions.row").allElementsBoundByIndex.map(\.frame)
        // Above the card where there is room under the header, else below it.
        let cardTop = shown.map(\.minY).min() ?? screen.midY, cardBottom = shown.map(\.maxY).max() ?? screen.midY
        let y = cardTop - 40 > screen.minY + 140 ? cardTop - 40 : min(cardBottom + 40, screen.maxY - 40)
        // In the conversation's own column (on an iPad or the Duo's inner screen it is a pane beside
        // the page, and the card belongs to the conversation, as the quick reactions do).
        let x = shown.isEmpty ? screen.midX : (shown.map(\.minX).min()! + shown.map(\.maxX).max()!) / 2
        app.windows.firstMatch.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y)).tap()
        XCTAssertTrue(card.waitForAbsence(timeout: 3))
    }

    /// The filter by emoji (reaction-details): Ivy's "Who's in for Sunday?" holds 👍 (the user's
    /// and Sam's), 🔥 (Leo) and ❤️ (Noor). The strip says All 4, 👍 2, 🔥 1, ❤️ 1; a tab shows only
    /// its people; All shows everyone again, the user first.
    func testTheFilterShowsEachEmojiAndItsPeople() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "list"]
        app.launch()
        XCTAssertTrue(open("Run club", in: app), "Run club opens")
        let row = ivysQuestion(in: app)
        XCTAssertTrue(row.waitForStableFrame(timeout: 5))
        let card = app.descendants(matching: .any)["chat.reactions"].firstMatch
        XCTAssertTrue(tapPill(of: row, until: card), "a tap on the reactions opens the card")
        let all = app.descendants(matching: .any)["chat.reactions.filter.all"].firstMatch
        XCTAssertTrue(all.waitFor(timeout: 3), "the filter shows with three kinds")
        XCTAssertTrue(all.label.hasSuffix(", 4"), "All and its count: \(all.label)")
        XCTAssertTrue(all.isSelected)
        let tabs = app.descendants(matching: .any).matching(identifier: "chat.reactions.filter").allElementsBoundByIndex.map(\.label)
        XCTAssertEqual(tabs, ["👍, 2", "🔥, 1", "❤️, 1"])
        XCTAssertEqual(people(in: app).count, 4)
        shot("reactions-filter-all")

        app.descendants(matching: .any).matching(identifier: "chat.reactions.filter").matching(NSPredicate(format: "label BEGINSWITH '🔥'")).firstMatch.tap()
        XCTAssertTrue(waitUntil(timeout: 3) { self.people(in: app) == ["Leo Park, 🔥"] }, "🔥 shows Leo alone: \(people(in: app))")
        shot("reactions-filter-fire")

        all.tap()
        XCTAssertTrue(waitUntil(timeout: 3) { self.people(in: app).count == 4 }, "All again: \(people(in: app))")
        XCTAssertTrue(people(in: app).first?.hasPrefix("You, 👍") == true)
        // Your own row still takes yours back, from a picked filter too.
        app.descendants(matching: .any).matching(identifier: "chat.reactions.filter").matching(NSPredicate(format: "label BEGINSWITH '👍'")).firstMatch.tap()
        XCTAssertTrue(waitUntil(timeout: 3) { self.people(in: app).count == 2 }, "👍 shows you and Sam: \(people(in: app))")
        app.descendants(matching: .any)["chat.reactions.mine"].firstMatch.tap()
        XCTAssertTrue(card.waitForAbsence(timeout: 3), "taking it back closes the card")
    }

    /// The same card through the app's own Messages model and service (`-PlainMessagesFixtures`,
    /// the engine's preview), the path real chats take (owner, 2026-12-19: on TestFlight a tap on
    /// the reactions did nothing). The group "Saturday hike", Eli's "Count me in": 👍 from the
    /// user and Ana, ❤️ from Dario. The card names them, the user first, with the filter.
    func testTheCardNamesWhoOnTheServicePath() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesFixtures", "-PlainMessagesOpen", "list", "-PlainNoLaunchSearch"]
        app.launch()
        XCTAssertTrue(open("Saturday hike", in: app), "Saturday hike opens")
        let row = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'chat.bubble' AND label CONTAINS %@", "Count me in")
        ).firstMatch
        XCTAssertTrue(row.waitFor(timeout: 10), "Eli's message")
        XCTAssertTrue(row.waitForStableFrame(timeout: 5))
        let card = app.descendants(matching: .any)["chat.reactions"].firstMatch
        XCTAssertTrue(tapPill(of: row, until: card), "a tap on the reactions opens the card")
        report(card, "service")
        XCTAssertTrue(waitUntil(timeout: 3) { self.people(in: app).count == 3 }, "three people: \(people(in: app))")
        let named = people(in: app)
        XCTAssertTrue(named.first?.hasPrefix("You, 👍") == true, "the user first: \(named)")
        XCTAssertEqual(Array(named.dropFirst()), ["Ana, 👍", "Dario, ❤️"])
        let tabs = app.descendants(matching: .any).matching(identifier: "chat.reactions.filter").allElementsBoundByIndex.map(\.label)
        XCTAssertEqual(tabs, ["👍, 2", "❤️, 1"])
        shot("reactions-service")
        app.descendants(matching: .any).matching(identifier: "chat.reactions.filter").matching(NSPredicate(format: "label BEGINSWITH '❤️'")).firstMatch.tap()
        XCTAssertTrue(waitUntil(timeout: 3) { self.people(in: app) == ["Dario, ❤️"] }, "❤️ shows Dario alone: \(people(in: app))")
        shot("reactions-service-filter")
        dismissCard(card, in: app)
        XCTAssertTrue(card.waitForAbsence(timeout: 3))
    }

    /// The moments of the frame strips, at a quarter speed, for a screen recording made alongside
    /// (`scripts/matrix.sh --record`): the card growing from the pill, a filter's pick (the
    /// selection sliding, the rows crossfading, the card following their height), and All again.
    /// XCUITest waits for the app to settle after each tap, so screenshots alone see only the end.
    func testCaptureTheCardsMotion() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "list", "-PlainAnimationSpeed", "0.25"]
        app.launch()
        XCTAssertTrue(open("Run club", in: app), "Run club opens")
        let row = ivysQuestion(in: app)
        XCTAssertTrue(row.waitForStableFrame(timeout: 8))
        let card = app.descendants(matching: .any)["chat.reactions"].firstMatch
        // Find the pill, close the card, then open it again from there with the frames running.
        XCTAssertTrue(tapPill(of: row, until: card))
        dismissCard(card, in: app)
        XCTAssertTrue(card.waitForAbsence(timeout: 5))
        pause(1)
        let frame = row.frame
        moment("open")
        row.coordinate(withNormalizedOffset: .zero).withOffset(pillOffset ?? CGVector(dx: frame.width / 2, dy: frame.height - 8)).tap()
        shot("reactions-open")
        XCTAssertTrue(card.waitFor(timeout: 3))
        let fire = app.descendants(matching: .any).matching(identifier: "chat.reactions.filter").matching(NSPredicate(format: "label BEGINSWITH '🔥'")).firstMatch
        XCTAssertTrue(fire.waitFor(timeout: 3))
        pause(1)
        moment("pick")
        fire.tap()
        shot("reactions-pick")
        pause(1)
        moment("all")
        app.descendants(matching: .any)["chat.reactions.filter.all"].firstMatch.tap()
        shot("reactions-all")
        pause(1)
    }

    private func ivysQuestion(in app: XCUIApplication) -> XCUIElement {
        let row = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'chat.bubble' AND label CONTAINS %@", "Who's in for Sunday")
        ).firstMatch
        let history = app.descendants(matching: .any).matching(identifier: "chat.messages").firstMatch
        for _ in 0..<6 where !row.waitFor(timeout: 3) {
            history.swipeDown(velocity: .slow)
            pause(0.8)
        }
        XCTAssertTrue(row.waitFor(timeout: 10), "Ivy's question")
        return row
    }

    /// The people rows the card shows now, top to bottom.
    private func people(in app: XCUIApplication) -> [String] {
        let rows = app.descendants(matching: .any).matching(NSPredicate(format: "identifier IN %@", ["chat.reactions.mine", "chat.reactions.row"]))
            .allElementsBoundByIndex
        return rows.sorted { $0.frame.minY < $1.frame.minY }.map(\.label)
    }

    /// A tap clear of the card closes it (the card is all the tests reach while it shows).
    private func dismissCard(_ card: XCUIElement, in app: XCUIApplication) {
        let screen = app.windows.firstMatch.frame
        let rows = app.descendants(matching: .any).matching(NSPredicate(format: "identifier IN %@", ["chat.reactions.mine", "chat.reactions.row"]))
            .allElementsBoundByIndex.map(\.frame)
        let top = rows.map(\.minY).min() ?? screen.midY, bottom = rows.map(\.maxY).max() ?? screen.midY
        let y = top - 90 > screen.minY + 140 ? top - 90 : min(bottom + 40, screen.maxY - 40)
        let x = rows.isEmpty ? screen.midX : (rows.map(\.minX).min()! + rows.map(\.maxX).max()!) / 2
        app.windows.firstMatch.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y)).tap()
    }

    /// A moment the strips are cut from, in epoch seconds (`run-t0.txt` is the recording's start).
    private func moment(_ name: String) {
        print(String(format: "REACTIONS moment %@ %.3f", name, Date().timeIntervalSince1970))
    }

    /// Where the last tap found the pill, from the row's top left: tried first next time.
    private var pillOffset: CGVector?

    /// The row is one element for VoiceOver; the pill sits on the bubble's lower edge, toward the
    /// middle of the conversation. Taps there (where it was found before, else along that edge,
    /// leading to trailing) until the card shows; the card waits for its people, read off the
    /// main thread, so each tap gets two seconds. A tap on the bubble or beside it does nothing.
    private func tapPill(of row: XCUIElement, until card: XCUIElement) -> Bool {
        let frame = row.frame
        var tries: [CGVector] = pillOffset.map { [$0] } ?? []
        for dy in [frame.height - 10, frame.height - 6] {
            var x: CGFloat = 60
            while x < frame.width - 16 {
                tries.append(CGVector(dx: x, dy: dy))
                x += 20
            }
        }
        for offset in tries {
            row.coordinate(withNormalizedOffset: .zero).withOffset(offset).tap()
            if card.waitFor(timeout: 2) {
                pillOffset = offset
                return true
            }
        }
        return false
    }

    /// The tap to the card's first frame, as the app measured it (Debug builds put it in the
    /// card's value).
    private func report(_ card: XCUIElement, _ name: String) {
        _ = waitUntil(timeout: 3) { ((card.value as? String) ?? "").isEmpty == false }
        print("REACTIONS open \(name) ms=\((card.value as? String) ?? "?")")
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

    /// Every screen (the Duo's inner screen is not `main` while it is open); the matrix keeps the
    /// one the app is on.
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
