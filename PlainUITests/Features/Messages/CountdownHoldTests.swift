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
        let ana = bubble(saying: "Squads in 10", and: "minutes left", in: app)
        XCTAssertTrue(ana.waitFor(timeout: 5) && ana.waitForStableFrame(timeout: 5), "Ana's countdown is at rest")
        let rest = ana.frame

        hold(ana, own: false, in: app, showing: "chat.menu.countdown.in")
        // The menu's items show before the system's lift has ended, and nothing reports its end:
        // the place is read once the lifted message stands still.
        pause(0.8)
        // Up: the lift's own motion has ended (the probe reads the drawn opacity, not the model's).
        let first = try XCTUnwrap(
            probe(in: app, until: { $0.menu && $0.mirror && $0.seconds != nil }),
            "the probe reads the held countdown in the system's mirror of the lifted message"
        )
        XCTAssertFalse(app.keyboards.firstMatch.exists, "no keyboard over the held countdown's menu (fix-hold-keyboard)")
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

        closeMenu(in: app)
        let landed = try XCTUnwrap(probe(in: app, timeout: 5, until: { !$0.menu && $0.landed > first.landed && !$0.mirror }), "the message lands")
        XCTAssertTrue(landed.inLift, "the time is part of the message in its row: \(landed.raw)")
        XCTAssertTrue(rest.insetBy(dx: -1, dy: -1).contains(landed.frame), "the time is back on the row: \(landed.raw) in \(rest)")
        if let shotLanded = activeShot(app) {
            attach(shotLanded, "held-countdown-landed")
            XCTAssertGreaterThan(ink(in: landed.frame, of: shotLanded), 0.25, "the time shows in the row: \(landed.raw)")
        }
        XCTAssertTrue(capsule.exists, "the answers stayed in the row")
    }

    /// Every kind and state of countdown, held, for the sheets and a recording made alongside.
    func testCaptureHeldCountdowns() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        var app = launch("countdownKinds")
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        XCTAssertTrue(list.waitFor(timeout: 30))
        // Leo's countdown reaches zero about 25 s after the made-up world is built: it is held a
        // few seconds before, so the menu is up as the time turns to "Now".
        let built = Date()
        XCTAssertTrue(open("Leo Park", in: app), "Leo's chat opens")
        let leo = bubble(saying: "On in 1 min", and: "Countdown", in: app)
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
        let history = app.descendants(matching: .any).matching(identifier: "chat.messages").firstMatch
        let cover = app.descendants(matching: .any).matching(identifier: "chat.cover").firstMatch
        for _ in 0..<4 where !(cover.exists && cover.isHittable) {
            history.swipeUp(velocity: .slow)
            pause(0.8)
        }
        if cover.exists {
            capture(cover, "1to1-theirs-hidden", own: false, menuFor: 2, in: app)
        } else {
            print("hold-mark skipped 1to1-theirs-hidden: no hidden message's cover reached on this screen")
        }
        app.terminate()

        app = launch("countdownKinds")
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
        hold(row, own: own, in: app, showing: nil)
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
        closeMenu(in: app)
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
    private func hold(_ row: XCUIElement, own: Bool, in app: XCUIApplication, showing item: String?, file: StaticString = #filePath, line: UInt = #line) {
        let menu = item.map { app.descendants(matching: .any)[$0].firstMatch }
            ?? app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'chat.menu.' OR identifier BEGINSWITH 'chat.react.'")).firstMatch
        let height = row.frame.height
        let x = own ? row.frame.width - 44 : 16 + 28 + 6 + 24
        for y in [min(20, height / 2), min(40, height / 2), height * 0.5, height * 0.85] where !menu.exists {
            row.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y)).press(forDuration: 0.9)
            _ = menu.waitFor(timeout: 3)
        }
        XCTAssertTrue(menu.exists, "the message's menu opens", file: file, line: line)
    }

    /// A tap on the dimmed conversation, clear of the menu: the system places the menu above or
    /// below the message, so the tap goes where no item is (a tap at a fixed place once fell on
    /// Reply, which opened the keyboard and moved the row).
    private func closeMenu(in app: XCUIApplication) {
        let items = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'chat.menu.' OR identifier BEGINSWITH 'chat.react.'"))
        let any = items.firstMatch
        let history = app.descendants(matching: .any).matching(identifier: "chat.messages").firstMatch
        let menu = items.allElementsBoundByIndex.map(\.frame).reduce(CGRect.null) { $0.union($1) }.insetBy(dx: -40, dy: -40)
        let place = history.frame
        for dy in [0.04, 0.96, 0.5, 0.2, 0.8] where any.exists {
            let point = CGPoint(x: place.minX + place.width * 0.5, y: place.minY + place.height * dy)
            guard menu.isNull || !menu.contains(point) else { continue }
            history.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: dy)).tap()
            _ = any.waitForAbsence(timeout: 3)
        }
        XCTAssertFalse(any.exists, "the menu closes")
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

    /// fix-hold-keyboard (2026-12-16): a cold launch dives into search, and a notification's tap
    /// (its chat link, the same route the tap takes) opens the chat full screen over it. Holding a
    /// message then shows its menu whole, with no keyboard: the hidden search field kept it and
    /// brought it back over the menu (b83 to b89).
    func testAChatOpenedFromANotificationHoldsWithNoKeyboard() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "countdown"]
        // Game night (`id(113)`) at Ana's running countdown (`id(9005)`), as a notification opens it.
        app.open(chatLink(conversation: "00000000-0000-4000-8000-000000000113", message: "00000000-0000-4000-8000-000000009005"))
        let confirm = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"]
        if confirm.waitFor(timeout: 3) { confirm.tap() }
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 20), "the link opens the chat")
        let ana = bubble(saying: "Squads in 10", and: "minutes left", in: app)
        XCTAssertTrue(ana.waitFor(timeout: 10) && ana.waitForStableFrame(timeout: 5), "Ana's countdown is there")
        pause(1)
        hold(ana, own: false, in: app, showing: "chat.menu.countdown.in")
        pause(0.8)
        if let shot = activeShot(app) { attach(shot, "notification-chat-held") }
        XCTAssertFalse(app.keyboards.firstMatch.exists, "no keyboard over the held message's menu")
        XCTAssertTrue(app.descendants(matching: .any)["chat.menu.countdown.in"].firstMatch.isHittable, "the menu is whole")
        closeMenu(in: app)
    }

    /// The app's link scheme from this bundle's Info.plist (the Debug build's own).
    private func chatLink(conversation: String, message: String) -> URL {
        guard let scheme = Bundle(for: CountdownHoldTests.self).object(forInfoDictionaryKey: "PlainLinkScheme") as? String else {
            preconditionFailure("PlainUITests/Info.plist has no PlainLinkScheme")
        }
        var components = URLComponents(string: "\(scheme)://chat")!
        components.queryItems = [URLQueryItem(name: "c", value: conversation), URLQueryItem(name: "m", value: message)]
        return components.url!
    }

    // MARK: Helpers

    private func launch(_ scenario: String) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", scenario, "-PlainMessagesOpen", "list", "-PlainHoldProbe"]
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
        let history = app.descendants(matching: .any).matching(identifier: "chat.messages").allElementsBoundByIndex
            .first { $0.isHittable } ?? app.descendants(matching: .any)["chat.messages"].firstMatch
        let row = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'chat.bubble' AND label CONTAINS %@", text)
        ).firstMatch
        let room = history.frame.insetBy(dx: 0, dy: 60)
        // Not in view: newer first (a short way: the walk goes from the newest up), then older,
        // a page at a time (a slow swipe moved too little on the Duo's outer screen).
        for step in 0..<26 {
            if row.waitFor(timeout: 1) {
                let frame = row.frame
                // Whole in view, or as much as there is room for (a photo in the Duo's side pane
                // is taller than the room between its bars).
                let whole = history.frame.insetBy(dx: 0, dy: 8)
                if room.contains(frame) || (frame.height > room.height && whole.contains(CGPoint(x: frame.midX, y: frame.midY))) { return row }
                if frame.minY < room.minY { history.swipeDown(velocity: .slow) } else { history.swipeUp(velocity: .slow) }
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
