#if DEBUG
import XCTest

/// Hidden messages (docs/state-rules.md, "Messages: hidden messages") on the made-up data
/// (`-PlainMessagesDesign hidden`: Ivy's conversation hides its media and has two texts marked
/// hidden). The simulator has no passcode, so `-PlainPrivateLock faceID` makes the device-owner
/// ask act as on a device with Face ID, and `-PlainPrivateLockAnswer` answers the asks in turn.
@MainActor
final class HiddenMessagesTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    /// - Parameter state: the visit's counts as a hidden element (`plainHiddenState`). Off for the
    /// VoiceOver order test, so it reads the app as a user's phone has it (no Debug element).
    private func launch(answer: String, trace: Bool = false, state: Bool = true) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainMessagesDesign", "hidden", "-PlainMessagesOpen", "conversation:0",
            "-PlainPrivateLock", "faceID", "-PlainPrivateLockAnswer", answer,
        ] + (state ? ["-PlainHiddenState"] : []) + (trace ? ["-PlainHiddenTrace"] : [])
        app.launch()
        // Beside the page (a wide window) the launch opens the address field's search over the
        // chat: its Cancel, else Command-period, as the captures close it. On the Duo's inner
        // screen Cancel takes no tap, and the search left open took the sliver test's taps
        // (duo-inner, 2026-12-11).
        let cancel = app.buttons["search.cancel"].firstMatch
        if cancel.waitFor(timeout: 3) {
            if cancel.isHittable { cancel.tap() }
            for _ in 0..<4 where cancel.exists && !cancel.waitForNonExistence(timeout: 4) {
                app.typeKey(".", modifierFlags: .command)
            }
            XCTAssertTrue(cancel.waitForNonExistence(timeout: 10), "the launch's search is closed")
        }
        XCTAssertTrue(app.descendants(matching: .any)["chat.messages"].firstMatch.waitFor(timeout: 30), "the conversation opens")
        XCTAssertTrue(covers(app).firstMatch.waitFor(timeout: 10), "the conversation shows covers")
        pause(1)
        return app
    }

    private func covers(_ app: XCUIApplication) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(identifier: "chat.cover")
    }

    /// The covers whose frame is in the message area (a cell scrolled out has no hit point).
    private func visibleCovers(_ app: XCUIApplication) -> [XCUIElement] {
        let area = app.windows.firstMatch.frame.insetBy(dx: 0, dy: 110)
        return covers(app).allElementsBoundByIndex.filter { $0.exists && !$0.frame.isEmpty && area.intersects($0.frame) }
    }

    private func waitForCoverCount(_ app: XCUIApplication, _ count: Int, timeout: TimeInterval = 4) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if visibleCovers(app).count == count { return true }
            pause(0.2)
        }
        return visibleCovers(app).count == count
    }

    /// The visit's count of shown and covered hidden messages in the history, and how many message
    /// menus have landed (`-PlainHiddenState`, the conversation's hidden element
    /// `plainHiddenState`: "shown N covered M landed K").
    private func hiddenState(_ app: XCUIApplication) -> (shown: Int, covered: Int, landed: Int)? {
        let mark = app.descendants(matching: .any)["plainHiddenState"].firstMatch
        guard mark.waitFor(timeout: 3), let value = mark.value as? String else { return nil }
        let parts = value.split(separator: " ")
        guard parts.count == 6, let shown = Int(parts[1]), let covered = Int(parts[3]), let landed = Int(parts[5]) else { return nil }
        return (shown, covered, landed)
    }

    /// Taps `cover` and waits for its message to show: no cover is left where it was (the row
    /// keeps its top; rows below make room, so a cover lower down may leave the screen too).
    /// Only that one shows: the visit shows exactly one more hidden message and covers one fewer,
    /// and still does a second later (independent Codex review, rounds 24 and 25). `counted`:
    /// launched with the visit's counts (`launch(state:)`). `inWindow`: the tap lands at the
    /// cover's middle measured in the window (`windowPoint`), as on the Duo's inner screen, where
    /// XCTest finds no hit point for an element (duo-inner, 2026-12-11).
    private func tapAndWaitForShown(_ app: XCUIApplication, _ cover: XCUIElement, timeout: TimeInterval = 4, counted: Bool = true, inWindow: Bool = false) -> Bool {
        // Read before the tap: the element is bound by index and means another cover after.
        let y = cover.frame.minY, count = visibleCovers(app).count
        let before = counted ? hiddenState(app) : nil
        if counted, before == nil {
            XCTFail("the hidden state is published")
            return false
        }
        if inWindow {
            // On the bubble, not the row's middle, which is empty space beside it (17, cc77880f0).
            let frame = cover.frame, own = cover.label.hasPrefix("Hidden message, You")
            windowPoint(app, CGPoint(x: own ? frame.maxX - 46 : frame.minX + 46, y: frame.midY)).tap()
        } else {
            cover.tap()
        }
        let end = Date().addingTimeInterval(timeout)
        repeat {
            let now = visibleCovers(app)
            if now.count < count, !now.contains(where: { abs($0.frame.minY - y) < 2 }) {
                pause(1)
                guard let before else { return true }
                guard let after = hiddenState(app), after.shown == before.shown + 1, after.covered == before.covered - 1 else {
                    XCTFail("only the tapped message shows: \(before) then \(String(describing: hiddenState(app)))")
                    return false
                }
                return true
            }
            pause(0.2)
        } while Date() < end
        return false
    }

    /// The point at `point`, given in the elements' frames (the window's axes), for a tap or press.
    /// Measured from the window, never from `app.coordinate`, which lands off the Duo's inner
    /// screen (`windowPoint(_:)` in IsolatedApplication.swift).
    private func windowPoint(_ app: XCUIApplication, _ point: CGPoint) -> XCUICoordinate {
        let window = app.windowFrame
        return app.windowPoint(.zero).withOffset(CGVector(dx: point.x - window.minX, dy: point.y - window.minY))
    }

    /// The visit's first show asks and shows that one; the next tap shows without asking. After
    /// Hide Again the next tap asks again. Every ask after the first fails (`unlock,fail`), so a
    /// second ask in the visit would leave its cover, and the ask after Hide Again must.
    func testShowOneAsksOnceThenShowsTheNextAtOnce() throws {
        let app = launch(answer: "unlock,fail")
        let before = visibleCovers(app)
        XCTAssertGreaterThanOrEqual(before.count, 2, "two covers on screen")
        XCTAssertFalse(app.buttons["chat.hideAgain"].exists, "no Hide Again before anything shows")
        XCTAssertTrue(tapAndWaitForShown(app, before[0]), "the tapped message shows")
        XCTAssertTrue(app.buttons["chat.hideAgain"].waitFor(timeout: 2), "Hide Again comes")
        XCTAssertTrue(tapAndWaitForShown(app, visibleCovers(app)[0]), "the next one shows")
        // Hide Again: everything covers again.
        app.buttons["chat.hideAgain"].tap()
        XCTAssertTrue(app.buttons["chat.hideAgain"].waitForNonExistence(timeout: 4), "Hide Again goes with what it covered")
        // The history is shorter again and keeps its place, so as many covers show as at the
        // start, or more (one scrolled in above).
        let end = Date().addingTimeInterval(6)
        while visibleCovers(app).count < before.count, Date() < end { pause(0.2) }
        XCTAssertGreaterThanOrEqual(visibleCovers(app).count, before.count, "Hide Again covers every message again")
        // Hide Again ended the unlock: this tap asks, the ask fails, the cover stays.
        let again = visibleCovers(app)
        again[0].tap()
        pause(1)
        XCTAssertEqual(visibleCovers(app).count, again.count, "after Hide Again the next show asks")
        XCTAssertFalse(app.buttons["chat.hideAgain"].exists, "nothing shows")
    }

    /// Cancel leaves the cover where it was, and the next tap asks again.
    func testCancelKeepsTheCover() throws {
        let app = launch(answer: "cancel,unlock")
        let before = visibleCovers(app)
        before[0].tap()
        pause(1)
        XCTAssertEqual(visibleCovers(app).count, before.count, "Cancel shows nothing")
        XCTAssertTrue(tapAndWaitForShown(app, visibleCovers(app)[0]), "the next ask shows it")
    }

    /// A failed ask leaves every cover.
    func testFailureKeepsTheCover() throws {
        let app = launch(answer: "fail")
        let before = visibleCovers(app)
        before[0].tap()
        pause(1)
        XCTAssertEqual(visibleCovers(app).count, before.count, "a failed ask shows nothing")
        XCTAssertFalse(app.buttons["chat.hideAgain"].exists)
    }

    /// A cover's menu offers Show All and nothing that reads its message; Show All shows them.
    func testShowAllFromACoversMenu() throws {
        let app = launch(answer: "unlock")
        let landed = try XCTUnwrap(hiddenState(app)?.landed, "the hidden state is published")
        visibleCovers(app)[0].press(forDuration: 0.8)
        let showAll = app.buttons["chat.menu.showAll"].firstMatch
        XCTAssertTrue(showAll.waitFor(timeout: 3), "Show All is in the menu")
        XCTAssertFalse(app.buttons["chat.menu.reply"].exists, "no Reply on a cover")
        XCTAssertFalse(app.buttons["chat.menu.save"].exists, "no Save on a cover")
        showAll.tap()
        XCTAssertTrue(waitForCoverCount(app, 0), "every hidden message shows")
        assertLandedShown(app, landedBefore: landed)
    }

    /// After Show All from a cover's menu: once the lifted message has landed (the menu's close
    /// reported over, `landed` past `before`), no cover is left on screen and the visit covers
    /// nothing (Codex rounds 23 and 26: under the menu the lifted cell is out of the
    /// accessibility tree, so a count read earlier could miss a stale cover).
    private func assertLandedShown(_ app: XCUIApplication, landedBefore before: Int, file: StaticString = #filePath, line: UInt = #line) {
        let end = Date().addingTimeInterval(8)
        while (hiddenState(app)?.landed ?? before) <= before, Date() < end { pause(0.2) }
        XCTAssertGreaterThan(hiddenState(app)?.landed ?? before, before, "the lifted message lands", file: file, line: line)
        XCTAssertTrue(waitForCoverCount(app, 0), "no cover once the message has landed", file: file, line: line)
        XCTAssertEqual(hiddenState(app)?.covered, 0, "the visit covers nothing", file: file, line: line)
    }

    /// Show All from a cover's menu with the visit already open: no ask, so the reveal lands
    /// while the menu still holds the lifted cover, and that cover opens too (independent Codex
    /// review, round 22). Every ask after the first fails, so a second ask would leave covers.
    func testShowAllFromACoversMenuWithTheVisitOpen() throws {
        let app = launch(answer: "unlock,fail")
        XCTAssertTrue(tapAndWaitForShown(app, visibleCovers(app)[0]), "the first show asks and shows")
        let lifted = visibleCovers(app)
        XCTAssertGreaterThan(lifted.count, 0, "a cover is left on screen")
        let landed = try XCTUnwrap(hiddenState(app)?.landed, "the hidden state is published")
        lifted[0].press(forDuration: 0.8)
        let showAll = app.buttons["chat.menu.showAll"].firstMatch
        XCTAssertTrue(showAll.waitFor(timeout: 3), "Show All is in the menu")
        showAll.tap()
        XCTAssertTrue(waitForCoverCount(app, 0, timeout: 6), "every hidden message shows, the lifted one too")
        assertLandedShown(app, landedBefore: landed)
    }

    /// The header says the way out of the state the chat is in: Show All while only covers show
    /// (it shows them all), Hide Again while anything hidden shows (hidden-rework).
    func testTheHeaderShowsAllAndHidesAgain() throws {
        let app = launch(answer: "unlock")
        let showAll = app.buttons["chat.showAll"].firstMatch
        XCTAssertTrue(showAll.waitFor(timeout: 3), "Show All is in the header while covers show")
        showAll.tap()
        XCTAssertTrue(waitForCoverCount(app, 0), "every hidden message shows")
        let again = app.buttons["chat.hideAgain"].firstMatch
        XCTAssertTrue(again.waitFor(timeout: 3), "the header turns into Hide Again")
        XCTAssertFalse(app.buttons["chat.showAll"].exists, "one word at a time")
        again.tap()
        XCTAssertTrue(app.buttons["chat.showAll"].firstMatch.waitFor(timeout: 4), "and back to Show All")
        XCTAssertGreaterThan(visibleCovers(app).count, 0, "everything is covered again")
    }

    /// Hide on a shown text covers it at once, with no ask.
    func testHideCoversAMessage() throws {
        let app = launch(answer: "fail")
        let before = visibleCovers(app).count
        let edited = app.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@ AND (identifier == 'chat.bubble.own' OR identifier == 'chat.bubble.theirs')", "See you at 9"
        )).firstMatch
        XCTAssertTrue(edited.waitFor(timeout: 5))
        edited.press(forDuration: 0.8)
        let hide = app.buttons["chat.menu.hide"].firstMatch
        XCTAssertTrue(hide.waitFor(timeout: 3), "Hide is in the menu")
        hide.tap()
        XCTAssertTrue(waitForCoverCount(app, before + 1), "the message is covered")
    }

    // MARK: A cover cut by the edge (hidden-rework, 2026-12-11)

    /// A cover cut by the history's top edge, only a sliver of it drawn below the header: a long
    /// press on that sliver opens its menu or does nothing; it never shows the message. A press
    /// taken for a tap would show it: with no ask once two are shown, or after the first ask, which
    /// answers yes. On the Duo's inner screen a cover can be cut at launch, and the stills' press on
    /// one showed it (duo-inner, 2 of 2, 2026-12-11).
    func testAPressOnTheDrawnSliverOfACutCoverNeverShowsIt() throws {
        executionTimeAllowance = 420
        let app = launch(answer: "unlock,fail")
        let history = app.descendants(matching: .any)["chat.messages"].firstMatch
        func cut() -> XCUIElement? {
            let top = history.frame.minY
            return covers(app).allElementsBoundByIndex.first { $0.exists && $0.frame.minY < top - 6 && $0.frame.maxY > top + 12 }
        }
        var cover = cut()
        // Up a little at a time, held before letting go so nothing flings.
        func scrollUntilCut(_ tries: Int) {
            for _ in 0..<tries where cover == nil {
                let area = history.frame
                let from = windowPoint(app, CGPoint(x: area.midX, y: area.minY + area.height * 0.7))
                from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -26)), withVelocity: .slow, thenHoldForDuration: 0.3)
                pause(0.5)
                cover = cut()
            }
        }
        // None cut at launch: the lowest covers shown, one at a time (the first asks, the rest show
        // at once), so the history grows below the covers at its top and scrolling on takes them
        // past the top edge. Two at least (shown at the top, the history ended before any cover got
        // there on an iPhone 17), more where the history is short (the Duo's inner screen in
        // landscape: 40 drags after two cut none, 2026-12-11). Two covers always stay. Only covers
        // drawn whole in the history: one under the composer takes no tap.
        func lowest() -> XCUIElement? {
            let frame = history.frame
            return visibleCovers(app).filter { frame.contains($0.frame) }.max { $0.frame.minY < $1.frame.minY }
        }
        var shows = 0
        while cover == nil, shows < 5, covers(app).count > 2 {
            guard let next = lowest() else { break }
            XCTAssertTrue(tapAndWaitForShown(app, next, inWindow: true), shows == 0 ? "the first show asks and shows" : "the next shows at once")
            shows += 1
            cover = cut()
            if shows >= 2 { scrollUntilCut(20) }
        }
        if cover == nil {
            let frames = covers(app).allElementsBoundByIndex.filter(\.exists).map { "\($0.frame)" }.joined(separator: " ")
            print("SLIVER-NONE history=\(history.frame) shows=\(shows) covers=\(frames)")
        }
        guard let cover else { return XCTFail("a cover cut by the history's top edge") }
        let frame = cover.frame, top = history.frame.minY
        let before = try XCTUnwrap(hiddenState(app), "the hidden state is published")
        // The middle of the drawn sliver, on the cover's bubble (leading for theirs, trailing for own).
        let own = cover.label.hasPrefix("Hidden message, You")
        let x = own ? frame.maxX - 46 : frame.minX + 46
        let y = (top + frame.maxY) / 2
        windowPoint(app, CGPoint(x: x, y: y)).press(forDuration: 0.8)
        pause(1.5)
        let menu = app.buttons["chat.menu.showAll"].firstMatch.exists
        let after = try XCTUnwrap(hiddenState(app), "the hidden state is published")
        print("SLIVER menu=\(menu) shown \(before.shown)->\(after.shown) cover=\(frame) top=\(top) press=\(x),\(y)")
        XCTAssertEqual(after.shown, before.shown, "a press on a cover's sliver shows nothing (menu: \(menu), cover \(frame), history top \(top), pressed \(x),\(y))")
        if menu {
            // Closed as a person closes it: a touch outside, on the chat's name under the dim
            // (Escape never closed a message menu in these runs, on any simulator).
            app.descendants(matching: .any)["chat.title"].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            XCTAssertTrue(app.buttons["chat.menu.showAll"].waitForNonExistence(timeout: 4), "the cover's menu closes")
            XCTAssertEqual(hiddenState(app)?.shown, before.shown, "closing the menu shows nothing")
        }
    }

    // MARK: VoiceOver (hidden-rework; docs/research/hidden-rework.md, "What VoiceOver hears")

    /// What VoiceOver reads in each state, in its order: the header (back, the name, its word)
    /// before the history, the history top to bottom; a cover is a button that says who and when,
    /// never what; a shown message says what it holds; Show All and Hide Again say themselves.
    /// The custom actions and where VoiceOver goes after a double tap: `HiddenVoiceOverTests`.
    func testVoiceOverHearsEachState() throws {
        let app = launch(answer: "unlock", state: false)
        let secrets = ["Send me the group shot?", "The view from the top"]
        func checkCovers(_ state: String) {
            let shown = visibleCovers(app)
            XCTAssertFalse(shown.isEmpty, "\(state): covers on screen")
            for cover in shown {
                // XCUITest types a collection view row as a cell whatever its traits; VoiceOver
                // reads the button trait, which HiddenVoiceOverTests checks on the cell itself.
                XCTAssertTrue([.cell, .button].contains(cover.elementType), "\(state): a cover is a row VoiceOver lands on")
                XCTAssertTrue(cover.label.hasPrefix("Hidden message, "), "\(state): \(cover.label)")
                XCTAssertGreaterThan(cover.label.count, "Hidden message, ".count, "\(state): who and when follow")
                for secret in secrets { XCTAssertFalse(cover.label.contains(secret), "\(state): a cover never says what it holds") }
                XCTAssertEqual((cover.value as? String) ?? "", "", "\(state): no value")
            }
        }
        func checkOrder(_ state: String, word: String) {
            let ids: Set<String> = ["chat.back", "chat.title", word, "chat.cover", "chat.bubble.own", "chat.bubble.theirs"]
            // The order is the accessibility tree's: the conversation's own ordering
            // (`accessibilityElements`, handed to automation as `automationElements`), walked
            // from the conversation down. A query's matches come in an order of XCTest's
            // own: it listed the history before the header while the tree had the header first
            // (tier 1, 2026-12-11, build/hidden-rework-proof/runs/vodiag.log).
            guard let root = try? app.otherElements["chat.conversation"].firstMatch.snapshot() else {
                return XCTFail("\(state): the conversation's accessibility tree")
            }
            struct Read { let identifier: String, frame: CGRect }
            var elements: [Read] = []
            func walk(_ node: XCUIElementSnapshot) {
                if ids.contains(node.identifier), !node.frame.isEmpty { elements.append(Read(identifier: node.identifier, frame: node.frame)) }
                node.children.forEach(walk)
            }
            walk(root)
            let order = elements.map(\.identifier)
            guard let firstRow = order.firstIndex(where: { $0.hasPrefix("chat.cover") || $0.hasPrefix("chat.bubble") }) else {
                return XCTFail("\(state): no rows in \(order)")
            }
            for id in ["chat.back", "chat.title", word] {
                guard let index = order.firstIndex(of: id) else { XCTFail("\(state): \(id) is read (\(order))"); continue }
                XCTAssertLessThan(index, firstRow, "\(state): \(id) comes before the history (\(order))")
            }
            let header = elements.filter { ["chat.back", "chat.title", word].contains($0.identifier) }.map(\.frame.midX)
            XCTAssertEqual(header, header.sorted(), "\(state): the header reads leading to trailing")
            let tops = elements[firstRow...].filter { $0.identifier.hasPrefix("chat.") }.map(\.frame.minY)
            XCTAssertGreaterThan(Set(tops).count, 2, "\(state): several rows are read (\(order))")
            XCTAssertEqual(tops, tops.sorted(), "\(state): the history reads top to bottom")
        }

        // Covered: Show All in the header, covers that say only who and when.
        let showAll = app.buttons["chat.showAll"].firstMatch
        XCTAssertTrue(showAll.waitFor(timeout: 3))
        XCTAssertEqual(showAll.label, "Show All")
        checkCovers("covered")
        checkOrder("covered", word: "chat.showAll")

        // One shown: the message at the cover's place says who and what; the header says Hide Again.
        let cover = visibleCovers(app).sorted { $0.frame.minY < $1.frame.minY }[0]
        let y = cover.frame.minY
        XCTAssertTrue(tapAndWaitForShown(app, cover, counted: false), "the tapped message shows")
        let message = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == 'chat.bubble.own' OR identifier == 'chat.bubble.theirs'"
        )).allElementsBoundByIndex.first { abs($0.frame.minY - y) < 2 }
        XCTAssertNotNil(message, "a message stands where the cover was")
        if let message {
            XCTAssertFalse(message.label.hasPrefix("Hidden message"), message.label)
            XCTAssertTrue(message.label.hasPrefix("Ivy") || message.label.hasPrefix("You"), "who first: \(message.label)")
        }
        let again = app.buttons["chat.hideAgain"].firstMatch
        XCTAssertTrue(again.waitFor(timeout: 3))
        XCTAssertEqual(again.label, "Hide Again")
        XCTAssertFalse(app.buttons["chat.showAll"].exists)
        checkOrder("one shown", word: "chat.hideAgain")

        // Hide Again: covers again, and the header says Show All.
        again.tap()
        XCTAssertTrue(app.buttons["chat.showAll"].firstMatch.waitFor(timeout: 4))
        XCTAssertEqual(app.buttons["chat.showAll"].firstMatch.label, "Show All")
        checkCovers("covered again")
        checkOrder("covered again", word: "chat.showAll")
    }

    // MARK: The reader's place (hidden-rework)

    /// A tap on a cover opens it where it is: every frame of the motion (`-PlainHiddenTrace`) has
    /// the tapped message's top where the tap found it, so nothing above it moves. At the newest
    /// message, and again part way up the history.
    func testRevealKeepsTheReadersPlace() throws {
        let app = launch(answer: "unlock", trace: true)
        for place in ["end", "up"] {
            if place == "up" {
                // Part way up: one short drag down, then the newest cover still on screen.
                let history = app.descendants(matching: .any)["chat.messages"].firstMatch
                history.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
                    .press(forDuration: 0.05, thenDragTo: history.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55)))
                pause(1.5)
            }
            let covers = visibleCovers(app).sorted { $0.frame.minY < $1.frame.minY }
            guard let cover = covers.first else { return XCTFail("\(place): a cover on screen") }
            cover.tap()
            let rows = traceRows(app, "show-\(place)")
            XCTAssertGreaterThan(rows.count, 20, "\(place): the trace ran")
            let tops = rows.compactMap { $0.targetTop }
            XCTAssertGreaterThan(tops.count, 20, "\(place): the tapped row is sampled through the move")
            guard let first = tops.first else { return XCTFail("\(place): the tapped row is in the trace") }
            let drift = tops.map { abs($0 - first) }.max() ?? 0
            XCTAssertLessThanOrEqual(drift, 1, "\(place): the tapped message stays where it was (moved \(drift) pt)")
        }
    }

    /// Hide Again closes every cover with no step: between two frames the history moves no more
    /// than a spring can (no frame where it lands at once), and it ends where it started.
    func testHideAgainMovesInOneMotion() throws {
        let app = launch(answer: "unlock", trace: true)
        visibleCovers(app)[0].press(forDuration: 0.8)
        let showAll = app.buttons["chat.menu.showAll"].firstMatch
        XCTAssertTrue(showAll.waitFor(timeout: 3))
        showAll.tap()
        let shown = traceRows(app, "show-all")
        XCTAssertGreaterThan(shown.count, 20)
        pause(1)
        let again = app.buttons["chat.hideAgain"].firstMatch
        XCTAssertTrue(again.waitFor(timeout: 3))
        again.tap()
        let rows = traceRows(app, "hide-again")
        XCTAssertGreaterThan(rows.count, 20)
        var moved = 0.0
        for (name, column) in [("offset", \TraceRow.offset), ("eye", \TraceRow.eyeTop)] {
            let values = rows.compactMap { $0[keyPath: column] }
            XCTAssertGreaterThan(values.count, 20, "hide again: \(name) is sampled through the move")
            guard values.count > 2 else { continue }
            let steps = zip(values, values.dropFirst()).map { abs($1 - $0) }
            let total = abs(values.last! - values.first!)
            moved = max(moved, total)
            // A move spread over the spring: no single frame carries most of it.
            if total > 20 {
                XCTAssertLessThan(steps.max() ?? 0, total * 0.5, "hide again: \(name) moves in one motion, not a step")
            }
        }
        // The shown messages were taller than their covers: closing them moves the history or the
        // row under the eye, so the check above had a move to judge.
        XCTAssertGreaterThan(moved, 20, "hide again moves something")
        // And it ends covered.
        XCTAssertTrue(app.buttons["chat.showAll"].firstMatch.waitFor(timeout: 4), "Show All again")
        XCTAssertGreaterThan(visibleCovers(app).count, 0, "covers again")
    }

    struct TraceRow {
        var time: Double
        var offset: Double?
        var targetTop: Double?
        var eyeTop: Double?
    }

    private var lastTrace: String?

    /// The next run's table, attached under `name`.
    private func traceRows(_ app: XCUIApplication, _ name: String) -> [TraceRow] {
        let mark = app.otherElements["plainHiddenTrace"]
        let deadline = Date().addingTimeInterval(6)
        var table: String?
        while Date() < deadline {
            if mark.exists, let value = mark.value as? String, value.split(separator: "\n").first.map(String.init) != lastTrace {
                table = value
                break
            }
            pause(0.2)
        }
        guard let table else {
            XCTFail("\(name): no trace")
            return []
        }
        lastTrace = table.split(separator: "\n").first.map(String.init)
        let attachment = XCTAttachment(string: table)
        attachment.name = "trace-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
        for line in table.split(separator: "\n") { print("HIDDENTRACE \(name) \(line)") }
        return table.split(separator: "\n").dropFirst(2).compactMap { line in
            let cells = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard cells.count >= 7, let time = Double(cells[0]) else { return nil }
            return TraceRow(time: time, offset: Double(cells[2]), targetTop: Double(cells[4]), eyeTop: Double(cells[6]))
        }
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
#endif
