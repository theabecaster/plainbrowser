#if DEBUG
import PerfSignposts
import XCTest

/// A hold on a message lifts the message and nothing else (owner, 2026-12-09: "when I hold a
/// message in a group the person's profile pic bubble disappears"). On the made-up data: the
/// sender's face stays beside a held group message, where it was, while the menu is up and after
/// it closes; a direct conversation's messages land in rows that look as they did. The row is one
/// VoiceOver element, so the face is read from the screen: its color against the paper.
///
/// With `PLAIN_CAPTURE=1`: `testCaptureHolds` holds a message of every kind (shots, for the
/// matrix's sheets), and `testCaptureHoldWalk` lifts and drops messages with stills between,
/// for a screen recording made alongside (`simctl io recordVideo`). `testHoldSignposts` measures
/// the hold's own intervals (`messages.menu.lift`, `messages.menu.drop`); run it by name.
@MainActor
final class MessageHoldTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    /// Run club after people have read on: Ivy's "See you at the bridge" is the group's last
    /// message, the last of her run (her face beside it), with Noor's and Sam's faces under it.
    func testAHeldGroupMessageKeepsItsSendersFace() throws {
        let app = launch("seen")
        XCTAssertTrue(open("Run club", in: app), "Run club opens")
        let row = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "See you at the bridge", "Seen by Noor Haddad and Sam Okafor")
        ).firstMatch
        XCTAssertTrue(row.waitFor(timeout: 25), "Ivy's message, read by Noor and Sam")
        XCTAssertTrue(row.waitForStableFrame(timeout: 5))
        pause(1.5)
        let frame = row.frame
        // The face's column (16 pt in, 28 pt wide) and, as the paper to compare with, the same
        // column beside the user's own message above (no face there).
        let column = CGRect(x: frame.minX + 16, y: frame.minY, width: 28, height: frame.height)
        let own = app.descendants(matching: .any).matching(identifier: "chat.bubble.own").allElementsBoundByIndex
            .last { $0.exists && $0.frame.maxY <= frame.minY + 1 }
        let paper = try XCTUnwrap(own, "an own message above").frame
        let control = CGRect(x: frame.minX + 16, y: paper.minY, width: 28, height: min(paper.height, 28))

        let before = shot(of: app)
        let face = tint(of: column, against: control, in: before)
        XCTAssertGreaterThan(face.strength, 0.02, "the face shows beside the message at rest")

        // The message's text: past the face, on the bubble's first line.
        hold(row, at: CGVector(dx: 16 + 28 + 6 + 24, dy: bubbleLine(of: row)), in: app, showing: "chat.menu.reply")
        pause(0.8)
        let during = shot(of: app)
        attach(during, "hold-group-menu")
        try app.skipForTheSimulatorsKeyboard()
        let held = tint(of: column, against: control, in: during)
        print("hold-face rest=\(face) held=\(held)")
        // Behind the menu the conversation blurs, the face with it: still there, in its place,
        // as a wash of its color. On the iPhone 17 simulator (2026-12-09) the wash keeps 0.23 of
        // the face's tint at rest; with the face gone (the whole row lifted) 0.07 is left, from
        // the faces of who read it and the blur's own cast.
        XCTAssertGreaterThan(held.strength, face.strength * 0.14, "the face stays beside the message under the menu")
        XCTAssertEqual(held.center, face.center, accuracy: 6, "the face stays where it was")

        closeMenu(in: app)
        pause(1)
        let after = shot(of: app)
        attach(after, "hold-group-after")
        XCTAssertEqual(row.frame, frame, "the row is where it was")
        XCTAssertLessThan(difference(before, after, in: frame), 1.5, "the row looks as it did before the hold")
    }

    /// A direct conversation: someone's message (nothing beside it) and the user's own (its
    /// state under it). Each lifts and lands; the row is then as it was.
    func testHeldDirectMessagesLandWhereTheyWere() throws {
        let app = launch("standard")
        XCTAssertTrue(open("Leo Park", in: app), "Leo's conversation opens")
        let theirs = app.descendants(matching: .any).matching(identifier: "chat.bubble.theirs")
            .matching(NSPredicate(format: "label CONTAINS %@", "Sending you the recording now")).firstMatch
        let own = app.descendants(matching: .any).matching(identifier: "chat.bubble.own")
            .matching(NSPredicate(format: "label CONTAINS %@", "listen on the train")).firstMatch
        XCTAssertTrue(theirs.waitFor(timeout: 10) && own.waitFor(timeout: 5))
        XCTAssertTrue(own.waitForStableFrame(timeout: 5))
        pause(1)
        for (row, name, offset) in [(theirs, "theirs", CGVector(dx: 40, dy: 18)), (own, "own", CGVector(dx: own.frame.width - 44, dy: 18))] {
            let frame = row.frame
            let before = shot(of: app)
            hold(row, at: offset, in: app, showing: "chat.menu.reply")
            pause(0.8)
            let during = shot(of: app)
            attach(during, "hold-direct-\(name)-menu")
            closeMenu(in: app)
            pause(1)
            let after = shot(of: app)
            XCTAssertEqual(row.frame, frame, "\(name): the row is where it was")
            XCTAssertLessThan(difference(before, after, in: frame), 1.5, "\(name): the row looks as it did before the hold")
        }
    }

    /// A menu closed with the keyboard down leaves it down: the composer takes it back only when
    /// it held it at the press, as in Messages. (On the Duo's inner pane a close tap at a fixed
    /// place fell on Reply, which took the field and shrank the history to 121 pt, 2026-12-19.)
    func testAClosedMenuLeavesTheKeyboardDown() throws {
        let app = launch("standard")
        XCTAssertTrue(open("Leo Park", in: app), "Leo's conversation opens")
        let theirs = app.descendants(matching: .any).matching(identifier: "chat.bubble.theirs")
            .matching(NSPredicate(format: "label CONTAINS %@", "Sending you the recording now")).firstMatch
        XCTAssertTrue(theirs.waitFor(timeout: 10))
        XCTAssertTrue(theirs.waitForStableFrame(timeout: 5))
        pause(1)
        let history = app.descendants(matching: .any).matching(identifier: "chat.messages").firstMatch
        let height = history.frame.height
        for round in 1...2 {
            hold(theirs, at: CGVector(dx: 40, dy: 18), in: app, showing: "chat.menu.reply")
            pause(0.8)
            closeMenu(in: app)
            pause(1.5)
            app.assertNoFieldHoldsTheKeyboard()
            XCTAssertEqual(history.frame.height, height, accuracy: 1, "round \(round): the history keeps its height")
        }
    }

    /// The keyboard up for a draft before the hold: it steps aside for the menu and is back for
    /// the draft once the menu closes (decisions.md, "The keyboard steps aside for a message's menu").
    func testAKeyboardUpBeforeAHoldComesBack() throws {
        let app = launch("standard")
        XCTAssertTrue(open("Leo Park", in: app), "Leo's conversation opens")
        let theirs = app.descendants(matching: .any).matching(identifier: "chat.bubble.theirs")
            .matching(NSPredicate(format: "label CONTAINS %@", "Sending you the recording now")).firstMatch
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(theirs.waitFor(timeout: 10) && field.waitFor(timeout: 5))
        field.tap()
        field.typeText("On my way")
        XCTAssertTrue(theirs.waitForStableFrame(timeout: 5))
        pause(1)
        XCTAssertTrue(theirs.isHittable, "the message is in view over the keyboard")
        hold(theirs, at: CGVector(dx: 40, dy: min(18, theirs.frame.height / 2)), in: app, showing: "chat.menu.reply")
        pause(0.8)
        XCTAssertFalse(field.hasKeyboardFocus, "the keyboard steps aside for the menu")
        closeMenu(in: app)
        let back = NSPredicate { _, _ in field.hasKeyboardFocus }
        XCTAssertEqual(
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: back, object: nil)], timeout: 5), .completed,
            "the composer has the keyboard back for its draft"
        )
        XCTAssertTrue((field.value as? String ?? "").contains("On my way"), "the draft is kept")
        // The close tap chose nothing: no reply was started (Reply would take the field too).
        XCTAssertFalse(app.descendants(matching: .any)["chat.composer.context"].firstMatch.exists, "no reply under way")
    }

    /// Delete for Me (owner, 2026-12-11): on someone's delivered message it is the menu's last
    /// item, with no Undo Send; the message leaves the chat and the reply that quoted it reads
    /// "Original message not available". On the user's own message, just sent, Undo Send and
    /// Delete for Me both show, Undo Send first; Delete for Me leaves no "You unsent" line.
    func testDeleteForMeTakesAMessageAway() throws {
        let app = launch("standard")
        XCTAssertTrue(open("Ana Reyes", in: app), "Ana's conversation opens")
        let asked = try XCTUnwrap(row(saying: "Did you see what they posted this morning?", in: app), "Ana's question")
        XCTAssertTrue(asked.waitForStableFrame(timeout: 5))
        pause(1)
        hold(asked, at: CGVector(dx: 40, dy: 18), in: app, showing: "chat.menu.deleteForMe")
        XCTAssertFalse(app.descendants(matching: .any)["chat.menu.unsend"].exists, "no Undo Send on someone else's message")
        app.descendants(matching: .any)["chat.menu.deleteForMe"].firstMatch.tap()
        XCTAssertTrue(asked.waitForAbsence(timeout: 5), "the message leaves the chat")
        let reply = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'chat.bubble' AND label CONTAINS %@", "Not yet, send it")
        ).firstMatch
        XCTAssertTrue(reply.waitFor(timeout: 5), "the reply stays")
        let gone = NSPredicate { _, _ in reply.label.contains(L("Original message not available")) }
        XCTAssertEqual(
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gone, object: nil)], timeout: 5), .completed,
            "the reply's quote reads as gone (label: \(reply.label))"
        )

        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 5))
        field.tap()
        field.typeText("Delete me later")
        app.buttons["chat.composer.send"].firstMatch.tap()
        let sent = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'chat.bubble.own' AND label CONTAINS %@", "Delete me later")
        ).firstMatch
        XCTAssertTrue(sent.waitFor(timeout: 5), "the new message shows")
        // Held with the keyboard up: the history keeps the newest message whole above the
        // composer (a swipe to put the keyboard away scrolled it off screen, tier 1 092ac6eb7).
        XCTAssertTrue(sent.waitForStableFrame(timeout: 5), "the new message is at rest")
        XCTAssertTrue(sent.isHittable, "the new message is on screen")
        hold(sent, at: CGVector(dx: sent.frame.width - 44, dy: min(20, sent.frame.height / 2)), in: app, showing: "chat.menu.deleteForMe")
        let undo = app.descendants(matching: .any)["chat.menu.unsend"].firstMatch
        let delete = app.descendants(matching: .any)["chat.menu.deleteForMe"].firstMatch
        XCTAssertTrue(undo.exists, "Undo Send shows beside Delete for Me in its 2 minutes")
        XCTAssertLessThan(undo.frame.minY, delete.frame.minY, "Undo Send first, Delete for Me last")
        delete.tap()
        XCTAssertTrue(sent.waitForAbsence(timeout: 5), "the own message leaves the chat")
        XCTAssertFalse(app.staticTexts[L("You unsent a message.")].exists, "Delete for Me is no unsend")
    }

    /// A message of every kind, held: one shot each with the menu up (the matrix's sheets).
    func testCaptureHolds() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        var app = launch("seen")
        XCTAssertTrue(open("Run club", in: app), "Run club opens")
        let last = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "See you at the bridge")).firstMatch
        XCTAssertTrue(last.waitFor(timeout: 25))
        pause(2)
        shot("hold-0-group-rest")
        capture("See you at the bridge", "hold-1-group-last-seen", in: app)
        capture("We always do", "hold-2-group-own-reaction", in: app, own: true)
        capture("I'll be late", "hold-3-group-reply", in: app, low: true)
        capture("Okay even if it is", "hold-4-group-run-reaction", in: app)
        capture("Me, if it isn't raining", "hold-5-group-run-first", in: app)
        app.terminate()

        app = launch("standard")
        XCTAssertTrue(open("Ana Reyes", in: app), "Ana's conversation opens")
        pause(1.5)
        capture("The second half is the good part", "hold-6-direct-theirs", in: app)
        capture("Not yet, send it", "hold-7-direct-own-reply", in: app, own: true, low: true)
        capture("Their whole channel is like this", "hold-8-direct-own-edited", in: app, own: true)
        // With the keyboard up: it steps aside, the message lifts from where the keys left it.
        let field = app.textViews["chat.composer.field"].firstMatch
        if field.waitFor(timeout: 5) {
            // Back at the newest messages first (the edited one was further up).
            let history = app.descendants(matching: .any).matching(identifier: "chat.messages").firstMatch
            let jump = app.descendants(matching: .any)["chat.jump"].firstMatch
            if jump.exists, jump.isHittable { jump.tap() } else { history.swipeUp(velocity: .fast) }
            pause(1.2)
            field.tap()
            pause(1.2)
            capture("The second half is the good part", "hold-9-direct-keyboard", in: app, keyboardUp: true)
        }
    }

    /// For a recording made alongside: each message at rest for a second, lifted, its menu up
    /// for a second, dropped. A print marks each moment in the test's log.
    func testCaptureHoldWalk() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = launch("seen")
        XCTAssertTrue(open("Run club", in: app), "Run club opens")
        let last = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "See you at the bridge")).firstMatch
        XCTAssertTrue(last.waitFor(timeout: 25))
        pause(3)
        for (text, own) in [("See you at the bridge", false), ("We always do", true), ("Okay even if it is", false)] {
            guard let row = self.row(saying: text, in: app) else { continue }
            print("hold-walk press \(text) \(Date().timeIntervalSince1970)")
            hold(row, at: point(in: row, own: own, low: false), in: app, showing: nil)
            print("hold-walk menu \(text) \(Date().timeIntervalSince1970)")
            pause(1.2)
            closeMenu(in: app)
            print("hold-walk closed \(text) \(Date().timeIntervalSince1970)")
            pause(1.5)
            // After the drop: a keyboard brought back would be up by now.
            app.assertNoFieldHoldsTheKeyboard()
        }
    }

    /// The hold's own intervals: the press to the menu being up, and the menu's close to the
    /// message back in its row. A simulator reports no hitch data; a device does.
    func testHoldSignposts() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "measured on request only")
        let app = launch("seen")
        XCTAssertTrue(open("Run club", in: app), "Run club opens")
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "See you at the bridge")).firstMatch
        XCTAssertTrue(row.waitFor(timeout: 25))
        pause(3)
        let options = XCTMeasureOptions()
        options.iterationCount = 5
        func signpost(_ name: StaticString) -> XCTOSSignpostMetric {
            XCTOSSignpostMetric(subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(name))
        }
        let metrics: [any XCTMetric] = [
            signpost(Signposts.messagesMenuLift), signpost(Signposts.messagesMenuDrop), XCTHitchMetric(application: app),
            XCTCPUMetric(application: app), XCTClockMetric(),
        ]
        let at = point(in: row, own: false, low: false)
        measure(metrics: metrics, options: options) {
            hold(row, at: at, in: app, showing: "chat.menu.reply")
            closeMenu(in: app)
            pause(1)
        }
    }

    // MARK: Helpers

    private func launch(_ scenario: String) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        // No launch search: nothing raises a keyboard the simulator could leave drawn over the menu.
        app.launchArguments += ["-PlainMessagesDesign", scenario, "-PlainMessagesOpen", "list", "-PlainNoLaunchSearch"]
        app.launch()
        return app
    }

    /// Opens a conversation from the list (a pinned tile, or a row).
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

    private func row(saying text: String, in app: XCUIApplication) -> XCUIElement? {
        let history = app.descendants(matching: .any).matching(identifier: "chat.messages").allElementsBoundByIndex
            .first { $0.isHittable } ?? app.descendants(matching: .any)["chat.messages"].firstMatch
        let row = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'chat.bubble' AND label CONTAINS %@", text)
        ).firstMatch
        // Further up: a row out of view is not in the list yet.
        for _ in 0..<5 where !row.waitFor(timeout: 2) {
            history.swipeDown(velocity: .slow)
            pause(0.8)
        }
        guard row.exists else { return nil }
        // Into full view by the distance it lacks, held at the end: a swipe's fling carried a
        // message past the view on the Duo's short inner pane, and its frame went with it.
        for _ in 0..<3 where row.exists && !history.frame.insetBy(dx: 0, dy: 8).contains(row.frame) {
            let room = history.frame.insetBy(dx: 0, dy: 8)
            let lack = row.frame.minY < room.minY ? room.minY - row.frame.minY + 12 : -(row.frame.maxY - room.maxY + 12)
            let move = max(-room.height * 0.8, min(room.height * 0.8, lack))
            let from = history.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: move > 0 ? 0.1 : 0.9))
            from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: move)), withVelocity: .slow, thenHoldForDuration: 0.3)
            pause(0.8)
        }
        return row.exists ? row : nil
    }

    /// The first line of the bubble's text, from the row's top: under the sender's name when
    /// the row says it (the first message of someone's run in a group).
    private func bubbleLine(of row: XCUIElement) -> CGFloat {
        row.label.contains(L("Seen by")) || row.frame.height > 60 ? min(40, row.frame.height / 2) : min(20, row.frame.height / 2)
    }

    /// A point on the message's text. `low`: under a quote (a target of its own).
    private func point(in row: XCUIElement, own: Bool, low: Bool) -> CGVector {
        let height = row.frame.height
        let y = low ? height * 0.7 : height > 60 ? min(40, height / 2) : min(20, height / 2)
        return CGVector(dx: own ? row.frame.width - 44 : 16 + 28 + 6 + 24, dy: y)
    }

    /// Presses until the menu is up (`item`, or any of the message menu's items).
    private func hold(_ row: XCUIElement, at offset: CGVector, in app: XCUIApplication, showing item: String?, file: StaticString = #filePath, line: UInt = #line) {
        row.coordinate(withNormalizedOffset: .zero).withOffset(offset).press(forDuration: 0.9)
        let shown = item.map { app.descendants(matching: .any)[$0].firstMatch }
            ?? app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'chat.menu.' OR identifier BEGINSWITH 'chat.react.'")).firstMatch
        XCTAssertTrue(shown.waitFor(timeout: 5), "the message's menu opens", file: file, line: line)
    }

    private func closeMenu(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        app.closeMessageMenu(file: file, line: line)
    }

    /// One held message's shot. A press that brings no menu (the point fell on a quote, or under
    /// Jump to Latest on a short screen) tries lower and higher on the message; a message that
    /// can't be held on this screen is left out of the sheets, and the log says so.
    private func capture(_ text: String, _ name: String, in app: XCUIApplication, own: Bool = false, low: Bool = false, keyboardUp: Bool = false) {
        guard let row = row(saying: text, in: app) else { return print("hold-capture skipped \(name): no message saying \(text)") }
        let menu = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'chat.menu.' OR identifier BEGINSWITH 'chat.react.'")).firstMatch
        let first = point(in: row, own: own, low: low)
        let height = row.frame.height
        // A press that brought no menu can move the history (the Duo's short inner pane): a
        // message gone from view is left out, not read.
        for dy in [first.dy, height * 0.85, height * 0.5] where !menu.exists && row.exists {
            row.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: first.dx, dy: dy)).press(forDuration: 0.9)
            _ = menu.waitFor(timeout: 3)
        }
        guard menu.exists else { return print("hold-capture skipped \(name): no menu") }
        pause(0.9)
        if app.keyboards.firstMatch.exists {
            let owner = app.descendants(matching: .any).matching(NSPredicate(format: "hasKeyboardFocus == true")).firstMatch
            print("hold-capture keyboard up under \(name): \(owner.exists ? "\(owner.elementType.rawValue) \(owner.identifier) \(owner.label)" : "no owner found")")
        }
        shot(name)
        closeMenu(in: app)
        pause(0.9)
        // With the keyboard down before, closing the menu raises none.
        if !keyboardUp { app.assertNoFieldHoldsTheKeyboard() }
    }

    // MARK: Reading the screen

    /// The screen's pixels under `rect` (points), one per point, as RGB 0 to 1.
    /// The app's window as a picture laid out in the points its elements' frames use. Not
    /// `XCUIScreen.main`: on the Duo unfolded that is the outer screen, dark while the app is on
    /// the inner one, and the inner screen's own shot is landscape while XCUITest's frames there
    /// are upright, so the face read 0 (fix-duo-menu-keyboard, 2026-12-19, on dev too). The
    /// window's own picture comes in its frame's shape, wherever the window is.
    private func shot(of app: XCUIApplication) -> UIImage {
        let window = app.windows.firstMatch
        let frame = window.frame
        let image = window.screenshot().image
        let format = UIGraphicsImageRendererFormat()
        format.scale = max(1, image.scale)
        return UIGraphicsImageRenderer(size: CGSize(width: frame.maxX, height: frame.maxY), format: format).image { _ in
            image.draw(in: frame)
        }
    }

    private func pixels(of rect: CGRect, in image: UIImage) -> [[Double]] {
        let width = max(1, Int(rect.width)), height = max(1, Int(rect.height))
        let scale = image.scale
        guard let cut = image.cgImage?.cropping(to: CGRect(
            x: rect.minX * scale, y: rect.minY * scale, width: CGFloat(width) * scale, height: CGFloat(height) * scale
        )) else { return [] }
        var data = [UInt8](repeating: 0, count: width * height * 4)
        let context = CGContext(
            data: &data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.interpolationQuality = .medium
        context.draw(cut, in: CGRect(x: 0, y: 0, width: width, height: height))
        return stride(from: 0, to: data.count, by: 4).map { [Double(data[$0]) / 255, Double(data[$0 + 1]) / 255, Double(data[$0 + 2]) / 255] }
    }

    /// How far the colors under `rect` are from the paper under `control`, by hue and not by
    /// light (a menu's dimming and a lifted message's shadow darken the paper; a face tints it):
    /// the mean distance of each point's share of red, green and blue from the paper's, and the
    /// height (from the rect's top, in points) where that tint centers.
    private func tint(of rect: CGRect, against control: CGRect, in image: UIImage) -> (strength: Double, center: Double) {
        func shares(_ p: [Double]) -> [Double] {
            let sum = max(0.02, p[0] + p[1] + p[2])
            return [p[0] / sum, p[1] / sum, p[2] / sum]
        }
        let paperPixels = pixels(of: control, in: image).map(shares)
        guard !paperPixels.isEmpty else { return (0, 0) }
        let paper = (0..<3).map { channel in paperPixels.reduce(0) { $0 + $1[channel] } / Double(paperPixels.count) }
        let width = max(1, Int(rect.width))
        var total = 0.0, weighted = 0.0
        let all = pixels(of: rect, in: image)
        for (index, pixel) in all.enumerated() {
            let s = shares(pixel)
            let distance = abs(s[0] - paper[0]) + abs(s[1] - paper[1]) + abs(s[2] - paper[2])
            total += distance
            weighted += distance * Double(index / width)
        }
        guard total > 0 else { return (0, 0) }
        return (total / Double(all.count), weighted / total)
    }

    /// The mean difference per channel, 0 to 255, of two shots under `rect`.
    private func difference(_ a: UIImage, _ b: UIImage, in rect: CGRect) -> Double {
        let p = pixels(of: rect, in: a), q = pixels(of: rect, in: b)
        guard p.count == q.count, !p.isEmpty else { return 255 }
        var total = 0.0
        for (x, y) in zip(p, q) { total += abs(x[0] - y[0]) + abs(x[1] - y[1]) + abs(x[2] - y[2]) }
        return total / Double(p.count * 3) * 255
    }

    private func attach(_ image: UIImage, _ name: String) {
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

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

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}

extension XCUIApplication {
    /// Closes a message's menu with a tap on the dimmed conversation, clear of the menu and the
    /// keys. The system places the menu above or below the message; on the Duo's inner pane it
    /// covers the history's top, where a fixed tap fell on Reply, which rightly took the
    /// composer and its keyboard (fix-hold-composer-keyboard, 2026-12-19; CountdownHoldTests
    /// met it first).
    func closeMessageMenu(file: StaticString = #filePath, line: UInt = #line) {
        let items = descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'chat.menu.' OR identifier BEGINSWITH 'chat.react.'"))
        let any = items.firstMatch
        let history = descendants(matching: .any).matching(identifier: "chat.messages").firstMatch
        let menu = items.allElementsBoundByIndex.map(\.frame).reduce(CGRect.null) { $0.union($1) }.insetBy(dx: -40, dy: -40)
        // Clear of the keys and of the lifted message: it rides beside its menu, so the menu's
        // frame is widened to the history's whole width around it.
        let place = history.frame
        let keys = keyboards.firstMatch.exists ? keyboards.firstMatch.frame : .null
        let lifted = menu.isNull ? CGRect.null : CGRect(x: place.minX, y: menu.minY - 80, width: place.width, height: menu.height + 160)
        let spots = [0.04, 0.96, 0.5, 0.2, 0.8].flatMap { dy in [0.5, 0.15, 0.85].map { CGVector(dx: $0, dy: dy) } }
        // A history the menu and the keys fill (the Duo's short panes): beside it in the window,
        // at the history's heights only. While a menu is up the system takes a tap outside it to
        // close the menu, but not one on the status bar, which scrolls the history to its top.
        let window = windows.firstMatch
        let wide = CGRect(x: window.frame.minX, y: place.minY, width: window.frame.width, height: place.height)
        for (area, clear) in [(place, lifted), (wide, lifted), (wide, menu)] {
            for spot in spots where any.exists {
                let point = CGPoint(x: area.minX + area.width * spot.dx, y: area.minY + area.height * spot.dy)
                guard clear.isNull || !clear.contains(point), keys.isNull || !keys.contains(point) else { continue }
                window.coordinate(withNormalizedOffset: .zero)
                    .withOffset(CGVector(dx: point.x - window.frame.minX, dy: point.y - window.frame.minY)).tap()
                _ = any.waitForAbsence(timeout: 3)
            }
        }
        XCTAssertFalse(any.exists, "the menu closes", file: file, line: line)
    }

    /// On a Mac with no real keyboard (the test Macs) the simulator can draw a software keyboard
    /// for XCUITest's long press, with no field in focus; it moves the menu and the lifted message.
    /// The hold tests then skip with that reason, named in the run's summary, and count where none
    /// appears (this Mac, a phone). A field that does hold the focus fails: that is a real keyboard.
    /// On a phone any keyboard there fails: only the simulator draws one for the press.
    /// docs/testing.md, "A keyboard with no first responder".
    func skipForTheSimulatorsKeyboard(file: StaticString = #filePath, line: UInt = #line) throws {
        guard keyboards.firstMatch.exists else { return }
        let focused = descendants(matching: .any).matching(NSPredicate(format: "hasKeyboardFocus == true")).firstMatch
        XCTAssertFalse(focused.exists, "a field holds the keyboard under the menu: \(focused.debugDescription)", file: file, line: line)
        #if targetEnvironment(simulator)
        throw XCTSkip("the simulator drew a keyboard for the press with no field in focus (a Mac with no real keyboard)")
        #else
        XCTFail("a keyboard stands under the menu on a phone", file: file, line: line)
        #endif
    }

    /// `skipForTheSimulatorsKeyboard` for a check at the end of a longer test, whose earlier
    /// steps should still count: a field that holds the focus fails, as does any keyboard on a
    /// phone; on a simulator a keyboard with no field in focus is its own and passes, noted.
    func assertNoFieldHoldsTheKeyboard(file: StaticString = #filePath, line: UInt = #line) {
        // The focus first, keyboard or not: with a hardware keyboard none is drawn for a field.
        let focused = descendants(matching: .any).matching(NSPredicate(format: "hasKeyboardFocus == true")).firstMatch
        XCTAssertFalse(focused.exists, "a field holds the keys under the menu: \(focused.debugDescription)", file: file, line: line)
        guard keyboards.firstMatch.exists else { return }
        #if targetEnvironment(simulator)
        XCTContext.runActivity(named: "the simulator drew a keyboard for the press with no field in focus") { _ in }
        #else
        XCTFail("a keyboard stands under the menu on a phone", file: file, line: line)
        #endif
    }
}
#endif
