#if DEBUG
import XCTest

/// A held countdown looks as it does in the chat (owner, 2026-12-15: "when i hold a message with a
/// countdown the countdown text acts weird and disappears"). The ring and the time are part of the
/// message, so they lift with it, stay inside its outline and keep counting under the menu; the
/// answers row stays in the row with the rest of its furniture.
///
/// The app reports what the held message's time shows (`-PlainHoldProbe`, `plainHoldProbe`):
/// whether it lifted with the message and sits inside its outline, its words, its opacity and
/// whether the system's mirror of the lifted message holds it; once landed, the test reads the
/// screen where the time is.
///
/// With `PLAIN_CAPTURE=1`, `testCaptureHeldCountdowns` holds a countdown of every kind and state
/// (`-PlainMessagesDesign countdownKinds`), with shots at rest, lifted, 2 s and 5 s into the menu,
/// dismissing and landed, and prints each moment for a recording made alongside
/// (`scripts/matrix.sh --record`).
@MainActor
final class CountdownHoldTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    /// Game night: Ana's running countdown, held. Under the menu its time is in the lifted
    /// message, inside its outline, drawn, and it counts down at least two seconds in the same
    /// place; after the menu it is back in its row.
    func testAHeldCountdownKeepsCounting() throws {
        let app = launch("countdown")
        XCTAssertTrue(open("Game night", in: app), "Game night opens")
        let capsule = app.descendants(matching: .any)["chat.countdown.answer.in"].firstMatch
        XCTAssertTrue(capsule.waitFor(timeout: 10), "Ana's countdown offers In")
        let ana = bubble(saying: "Squads in 10", and: testLanguage == "es" ? "minutos" : "minutes left", in: app)
        XCTAssertTrue(ana.waitFor(timeout: 5) && ana.waitForStableFrame(timeout: 5), "Ana's countdown is at rest")
        let rest = ana.frame

        hold(ana, own: false, in: app, showing: "chat.menu.countdown.in")
        // The menu's items show before the system's lift has ended, and nothing reports its end:
        // the place is read once the lifted message stands still.
        pause(0.8)
        try app.skipForTheSimulatorsKeyboard()
        // Up: the lift's own motion has ended (the probe reads the drawn opacity, not the model's).
        let first = try XCTUnwrap(
            probe(in: app, until: { $0.menu && $0.mirror && $0.seconds != nil }),
            "the probe reads the held countdown in the system's mirror of the lifted message"
        )
        XCTAssertTrue(first.inLift, "the time lifts with the message: \(first.raw)")
        XCTAssertTrue(first.inPath, "the time is inside the lifted outline: \(first.raw)")
        XCTAssertGreaterThan(first.alpha, 0.95, "the time is drawn: \(first.raw)")
        // The system's mirror stands where it places the lifted message, which the app cannot
        // convert to the screen exactly (its container is offset): under the menu the probe's
        // own readings decide, and the shots are kept for the eye.
        if let shot = activeShot(app) { attach(shot, "held-countdown-first") }

        // Two ticks later, under the same menu.
        let seconds = try XCTUnwrap(first.seconds)
        let later = try XCTUnwrap(
            probe(in: app, timeout: 8, until: { $0.menu && $0.mirror && ($0.seconds ?? .max) <= seconds - 2 }),
            "the time counts down under the menu (from \(first.raw))"
        )
        if let shot = activeShot(app) { attach(shot, "held-countdown-later") }
        XCTAssertTrue(later.inLift && later.inPath, "still in the lifted message: \(later.raw)")
        XCTAssertGreaterThan(later.alpha, 0.95, "still drawn: \(later.raw)")
        XCTAssertEqual(later.frame.minX, first.frame.minX, accuracy: 0.5, "the time stays in place: \(first.raw) then \(later.raw)")
        XCTAssertEqual(later.frame.minY, first.frame.minY, accuracy: 0.5, "the time stays in place: \(first.raw) then \(later.raw)")
        XCTAssertEqual(later.frame.width, first.frame.width, accuracy: 0.5, "the time keeps its width: \(first.raw) then \(later.raw)")

        app.closeMessageMenu()
        let landed = try XCTUnwrap(probe(in: app, timeout: 5, until: { !$0.menu && $0.landed > first.landed && !$0.mirror }), "the message lands")
        XCTAssertTrue(landed.inLift, "the time is part of the message in its row: \(landed.raw)")
        XCTAssertTrue(rest.insetBy(dx: -1, dy: -1).contains(landed.frame), "the time is back on the row: \(landed.raw) in \(rest)")
        if let shotLanded = activeShot(app) {
            attach(shotLanded, "held-countdown-landed")
            XCTAssertGreaterThan(ink(in: landed.frame, of: shotLanded), 0.25, "the time shows in the row: \(landed.raw)")
        }
        XCTAssertTrue(capsule.exists, "the answers stayed in the row")
    }

    /// Every kind and state of countdown in a 1-to-1 chat, held, for the sheets and a recording
    /// made alongside. The group's samples are `testCaptureHeldCountdownsInAGroup`: both in one
    /// test took 538 of its 600 s on the Duo's outer screen (2026-12-20), and the inner screen's
    /// side pane is slower.
    func testCaptureHeldCountdowns() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        // Eight samples, each held 2 to 10 s with its shots, and the walks to reach them: over
        // the 5 minutes a test gets by default on a loaded Mac (17, 2026-12-19).
        executionTimeAllowance = 600
        let app = launch("countdownKinds")
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        XCTAssertTrue(list.waitFor(timeout: 30))
        // Leo's countdown reaches zero about 25 s after the made-up world is built: it is held a
        // few seconds before, so the menu is up as the time turns to "Now".
        let built = Date()
        XCTAssertTrue(open("Leo Park", in: app), "Leo's chat opens")
        let leo = bubble(saying: "On in 1 min", and: L("Countdown"), in: app)
        XCTAssertTrue(leo.waitFor(timeout: 10))
        let leoCapsules = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'chat.countdown.answer.'"))
        XCTAssertTrue(
            leoCapsules.allElementsBoundByIndex.contains { $0.exists && $0.frame.intersects(leo.frame.union(leo.frame.offsetBy(dx: 0, dy: 50))) },
            "Leo's countdown offers its answers while it runs"
        )
        let wait = built.addingTimeInterval(18).timeIntervalSinceNow
        if wait > 0 { pause(wait) }
        capture(leo, "1to1-theirs-to-now", own: false, menuFor: 10, in: app)
        // Zero came under the menu: once the message has landed its row closes up, In, Late,
        // Can't gone (state-rules: only while it runs), and the row stays at the bottom.
        let capsules = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'chat.countdown.answer.'"))
        let gone = NSPredicate { _, _ in
            // The message and the band under it where its answers row sits.
            let row = leo.frame.union(leo.frame.offsetBy(dx: 0, dy: 50))
            return !capsules.allElementsBoundByIndex.contains { $0.exists && $0.frame.intersects(row) }
        }
        XCTAssertEqual(
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gone, object: nil)], timeout: 5), .completed,
            "no answers beside Now"
        )
        shot("1to1-theirs-to-now-6-closed-up")
        for (text, name, own) in [
            ("Long one", "1to1-own-long-running", true), ("Table's set", "1to1-theirs-photo-running", false),
            ("Meet at the trailhead", "1to1-own-link-running", true), ("Last round's score", "1to1-theirs-photo-ended", false),
            ("This one instead", "1to1-theirs-link-ended", false), ("Movie at 8", "1to1-own-cancelled", true),
            ("Pizza in 20", "1to1-theirs-replaced", false),
        ] {
            guard let row = row(saying: text, in: app) else {
                // A sample this screen's walk cannot reach (the Duo's side pane) is left out of
                // the sheets, and the log says so: a capture never costs another run.
                print("hold-mark skipped \(name): no message saying \(text) reached on this screen")
                continue
            }
            capture(row, name, own: own, menuFor: 5, in: app)
        }
        // The hidden one: its cover lifts, nothing of the countdown shows.
        let history = self.history(in: app)
        let cover = app.descendants(matching: .any).matching(identifier: "chat.cover").firstMatch
        // Seen when it stands in the part of the history between the header and the composer
        // (`isHittable` on a cover half under a bar fails the test instead of answering).
        func seen() -> Bool { cover.exists && cover.frame.intersection(band(of: history, in: app)).height >= min(44, cover.frame.height) }
        for _ in 0..<4 where !seen() {
            history.swipeUp(velocity: .slow)
            pause(0.8)
        }
        if seen() {
            capture(cover, "1to1-theirs-hidden", own: false, menuFor: 2, in: app)
        } else {
            print("hold-mark skipped 1to1-theirs-hidden: no hidden message's cover reached on this screen")
        }
    }

    /// Every kind and state of countdown in a group, held, for the sheets and a recording made
    /// alongside (`testCaptureHeldCountdowns` has the 1-to-1 chat's).
    func testCaptureHeldCountdownsInAGroup() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        // Eleven samples, each held 2.5 to 5 s with its shots, and the walks to reach them.
        executionTimeAllowance = 600
        let app = launch("countdownKinds")
        XCTAssertTrue(open("Game night", in: app), "Game night opens")
        XCTAssertTrue(app.descendants(matching: .any)["chat.countdown.answer.in"].firstMatch.waitFor(timeout: 10))
        for (text, name, own) in [
            ("Squads in 10", "group-theirs-running", false), ("I'm on", "group-own-running", true),
            ("Round two?", "group-own-now", true), ("Rocket League at 9", "group-own-ended", true),
            ("Long one", "group-own-long-running", true), ("Table's set", "group-theirs-photo-running", false),
            ("Meet at the trailhead", "group-own-link-running", true), ("Last round's score", "group-theirs-photo-ended", false),
            ("This one instead", "group-theirs-link-ended", false), ("Movie at 8", "group-own-cancelled", true),
            ("Pizza in 20", "group-theirs-replaced", false),
        ] {
            guard let row = row(saying: text, in: app) else {
                // A sample this screen's walk cannot reach (the Duo's side pane) is left out of
                // the sheets, and the log says so: a capture never costs another run.
                print("hold-mark skipped \(name): no message saying \(text) reached on this screen")
                continue
            }
            capture(row, name, own: own, menuFor: name.contains("running") ? 5 : 2.5, in: app)
        }
    }

    // MARK: Holding

    /// At rest, held (its press and lift in the recording), 2 s and `menuFor` s into the menu,
    /// dismissing, and landed: a shot of each and a printed moment for the recording.
    private func capture(_ row: XCUIElement, _ name: String, own: Bool, menuFor: TimeInterval, in app: XCUIApplication) {
        _ = row.waitForStableFrame(timeout: 3)
        shot("\(name)-0-rest")
        mark(name, "press", app)
        // A press that brings no menu can move the history (the Duo's short screens): a sample
        // gone from view, or one no press opens, is left out of the sheets, and the log says so.
        guard hold(row, own: own, in: app, showing: nil, required: false) else {
            return print("hold-mark skipped \(name): no menu on this screen")
        }
        mark(name, "lift", app)
        shot("\(name)-1-lift")
        pause(2)
        mark(name, "plus2", app)
        shot("\(name)-2-plus2s")
        if menuFor > 2 {
            pause(menuFor - 2)
            mark(name, "plus\(Int(menuFor))", app)
            shot("\(name)-3-menu-end")
        }
        mark(name, "dismiss", app)
        app.closeMessageMenu()
        shot("\(name)-4-dismissing")
        pause(1.2)
        mark(name, "landed", app)
        shot("\(name)-5-landed")
    }

    private func mark(_ name: String, _ moment: String, _ app: XCUIApplication) {
        let probe = app.descendants(matching: .any)["plainHoldProbe"].firstMatch
        let value = probe.exists ? (probe.value as? String ?? "") : "no probe"
        print(String(format: "hold-mark %@ %@ %.3f %@", name, moment, Date().timeIntervalSince1970, value))
    }

    /// Presses the message's text until its menu is up (`item`, or any item of a message's menu).
    @discardableResult
    private func hold(
        _ row: XCUIElement, own: Bool, in app: XCUIApplication, showing item: String?, required: Bool = true,
        file: StaticString = #filePath, line: UInt = #line
    ) -> Bool {
        let menu = item.map { app.descendants(matching: .any)[$0].firstMatch }
            ?? app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'chat.menu.' OR identifier BEGINSWITH 'chat.react.'")).firstMatch
        let frame = row.frame
        let label = row.label
        let height = frame.height
        let x = own ? frame.width - 44 : 16 + 28 + 6 + 24
        // Only points the user sees: a press on the part of a row under the header or the
        // composer lands on the bar (a photo's top under the Duo's side-pane header, 2026-12-20).
        let seen = band(of: history(in: app), in: app).insetBy(dx: 0, dy: 4)
        let shown = frame.intersection(seen)
        var ys = [min(20, height / 2), min(40, height / 2), height * 0.5, height * 0.85].filter { seen.minY...seen.maxY ~= frame.minY + $0 }
        if ys.isEmpty, !shown.isNull, !shown.isEmpty { ys = [shown.midY - frame.minY] }
        var pressed: [CGFloat] = []
        for y in ys where !menu.exists && row.exists {
            pressed.append(y)
            row.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y)).press(forDuration: 0.9)
            _ = menu.waitFor(timeout: 3)
        }
        if !menu.exists {
            // What was pressed and what the screen showed then: the tree and a shot, so a press
            // that brings no menu tells the app's fault from the test's.
            print("hold-miss row \(frame) seen \(seen) x \(x) ys \(pressed) label \(label)")
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "hold-miss-tree"
            tree.lifetime = .keepAlways
            add(tree)
            shot("hold-miss")
        }
        if required { XCTAssertTrue(menu.exists, "the message's menu opens", file: file, line: line) }
        return menu.exists
    }

    /// The conversation's history that is on screen (a pushed chat keeps the one under it).
    private func history(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "chat.messages").allElementsBoundByIndex
            .first { $0.isHittable } ?? app.descendants(matching: .any)["chat.messages"].firstMatch
    }

    /// The part of the history the user sees, in the screen's points: under the conversation's
    /// header and above its composer. The history runs under both; in the Duo's side pane the
    /// header with the pane's own bar above it takes about 145 pt of a 668 pt screen.
    private func band(of history: XCUIElement, in app: XCUIApplication) -> CGRect {
        var area = history.frame
        func overHistory(_ e: XCUIElement) -> Bool { e.exists && !e.frame.isEmpty && area.minX...area.maxX ~= e.frame.midX }
        let title = app.descendants(matching: .any).matching(identifier: "chat.title").allElementsBoundByIndex.first(where: overHistory)
        if let title, title.frame.maxY > area.minY, title.frame.maxY < area.midY {
            // The header's hairline sits a few points under its title's 44 pt target.
            let top = title.frame.maxY + 8
            area = CGRect(x: area.minX, y: top, width: area.width, height: area.maxY - top)
        }
        let field = app.textViews.matching(identifier: "chat.composer.field").allElementsBoundByIndex.first(where: overHistory)
        if let field, field.frame.minY < area.maxY, field.frame.minY > area.midY {
            // The composer's bar starts above its field.
            area.size.height = field.frame.minY - 12 - area.minY
        }
        return area
    }

    // MARK: The probe

    struct Probe {
        let raw: String
        let menu: Bool, mirror: Bool, inLift: Bool, inPath: Bool
        let landed: Int
        let alpha: Double
        let frame: CGRect
        let text: String

        /// The time's seconds left ("9:42", "1:05:00"); nil for any other words.
        var seconds: Int? {
            let parts = text.split(separator: ":").map { Int($0) }
            guard (2...3).contains(parts.count), !parts.contains(nil) else { return nil }
            return parts.compactMap(\.self).reduce(0) { $0 * 60 + $1 }
        }

        init?(_ raw: String) {
            self.raw = raw
            let words = raw.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            func value(_ key: String) -> String? {
                guard let i = words.firstIndex(of: key), i + 1 < words.count else { return nil }
                return words[i + 1]
            }
            guard let frameAt = words.firstIndex(of: "frame"), frameAt + 4 < words.count,
                  let textAt = raw.range(of: " text ") else { return nil }
            let f = words[(frameAt + 1)...(frameAt + 4)].compactMap(Double.init)
            guard f.count == 4 else { return nil }
            menu = value("menu") == "1"
            mirror = value("mirror") == "1"
            landed = Int(value("landed") ?? "") ?? 0
            inLift = value("inLift") == "1"
            inPath = value("inPath") == "1"
            alpha = Double(value("alpha") ?? "") ?? 0
            frame = CGRect(x: f[0], y: f[1], width: f[2], height: f[3])
            text = String(raw[textAt.upperBound...])
        }
    }

    /// The probe once `until` holds, polled; nil when it never did.
    private func probe(in app: XCUIApplication, timeout: TimeInterval = 5, until: (Probe) -> Bool) -> Probe? {
        let element = app.descendants(matching: .any)["plainHoldProbe"].firstMatch
        let deadline = Date().addingTimeInterval(timeout)
        var last: String?
        repeat {
            if element.exists, let raw = element.value as? String {
                last = raw
                if let p = Probe(raw), until(p) { return p }
            }
            // A poll's interval inside a bounded wait: the probe changes once a second.
            pause(0.2)
        } while Date() < deadline
        print("hold-probe last: \(last ?? "none")")
        return nil
    }

    // MARK: Reading the screen

    /// The screen the app is on: on an open Duo the main screen is the outer one, dark; the
    /// app's window has the size of the one it is on (points), in the scene's space the probe uses.
    /// The screen the app is on, upright in its window's points: on an open Duo the main
    /// screen is the outer one, dark, and the inner one's shot keeps its panel's pixels with an
    /// orientation tag that turns them (2006 by 2852 px for a landscape window); the tag is
    /// applied here. Nil only when no screen matches the window.
    private func activeShot(_ app: XCUIApplication) -> UIImage? {
        let window = app.windows.firstMatch.frame.size
        for screen in XCUIScreen.screens {
            let shot = screen.screenshot()
            guard let tagged = UIImage(data: shot.pngRepresentation, scale: shot.image.scale) else { continue }
            let format = UIGraphicsImageRendererFormat()
            format.scale = tagged.scale
            let upright = tagged.imageOrientation == .up ? tagged
                : UIGraphicsImageRenderer(size: tagged.size, format: format).image { _ in tagged.draw(at: .zero) }
            if abs(upright.size.width - window.width) < 2, abs(upright.size.height - window.height) < 2 { return upright }
        }
        XCTFail("no screen's shot is the app's window (\(window))")
        return nil
    }

    /// The spread of light under `rect` (points), 0 to 1: dark words on a light bubble, or light
    /// on dark, read high; a bare plate or a blur reads low.
    private func ink(in rect: CGRect, of image: UIImage) -> Double {
        let lights = pixels(of: rect, in: image).map { 0.2126 * $0[0] + 0.7152 * $0[1] + 0.0722 * $0[2] }
        guard let low = lights.min(), let high = lights.max() else { return 0 }
        return high - low
    }

    /// The screen's pixels under `rect` (points), one per point, as RGB 0 to 1.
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

    // MARK: Helpers

    private func launch(_ scenario: String) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        // No launch search: nothing raises a keyboard the simulator could leave drawn over the menu.
        app.launchArguments += ["-PlainMessagesDesign", scenario, "-PlainMessagesOpen", "list", "-PlainHoldProbe", "-PlainNoLaunchSearch"]
        app.launch()
        return app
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

    /// The message whose spoken label has `text` and, after it, `more`.
    private func bubble(saying text: String, and more: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", text, more)).firstMatch
    }

    /// A message's row by its words, scrolled whole into view: toward older messages first, then
    /// back toward newer ones (a row out of view is not in the tree).
    private func row(saying text: String, in app: XCUIApplication) -> XCUIElement? {
        let history = self.history(in: app)
        let row = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'chat.bubble' AND label CONTAINS %@", text)
        ).firstMatch
        // The part the user sees, between the header and the composer: the history's frame runs
        // under both, and in the Duo's side pane its top 145 pt are the bars (2026-12-20).
        let band = self.band(of: history, in: app)
        let room = band.insetBy(dx: 0, dy: 8)
        // Not in view: newer first (a short way: the walk goes from the newest up), then older,
        // a page at a time (a slow swipe moved too little on the Duo's outer screen).
        for step in 0..<26 {
            if row.waitFor(timeout: 1) {
                let frame = row.frame
                // Whole in view, or as much as there is room for (a photo in the Duo's side pane
                // is taller than the room between its bars): the room filled with it.
                let tall = frame.height > room.height
                if room.contains(frame) || (tall && frame.intersection(room).height >= room.height * 0.9) { return row }
                // Into view by the distance it lacks, held at the end: a slow swipe's fling
                // carried it past the room and back, step after step, until the walk ran out
                // (iPhone 17, 2026-12-19; MessageHoldTests' row search does the same). A row
                // taller than the room is brought to fill it from its top.
                let lack = tall || frame.minY < room.minY ? room.minY - frame.minY : -(frame.maxY - room.maxY)
                // A margin past the edge, at most half the room's spare height: a full 12 pt on a
                // row nearly the room's height carried it past the other edge, step after step.
                let margin = tall ? 0 : min(12, (room.height - frame.height) / 2)
                let move = max(-room.height * 0.8, min(room.height * 0.8, lack + (lack > 0 ? margin : -margin)))
                // From inside the room: a drag that starts on the header or the composer moves
                // nothing (the Duo's side pane, 2026-12-20).
                let start = CGPoint(x: room.midX, y: move > 0 ? room.minY + 4 : room.maxY - 4)
                let from = history.coordinate(withNormalizedOffset: .zero)
                    .withOffset(CGVector(dx: start.x - history.frame.minX, dy: start.y - history.frame.minY))
                from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: move)), withVelocity: .slow, thenHoldForDuration: 0.3)
                pause(0.8)
                // The history would not move it (the newest message at its end, under the
                // composer on the Duo's short panes): held where it is when the user sees enough
                // of it to press, else left out at once rather than dragged at for the rest of
                // the walk. Never `isHittable` here: on a row half under a bar it fails the test.
                if row.exists, abs(row.frame.minY - frame.minY) < 2 {
                    return row.frame.intersection(band).height >= min(44, row.frame.height) ? row : nil
                }
                continue
            } else if step < 4 {
                history.swipeUp()
            } else {
                history.swipeDown()
            }
            pause(0.8)
        }
        return nil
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
#endif
