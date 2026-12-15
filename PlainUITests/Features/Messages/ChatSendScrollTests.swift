#if DEBUG
import PerfSignposts
import XCTest

/// A message just sent shows above the composer in a long, busy group (owner, 2026-12-10, the
/// TestFlight build: "the message I just sent would go under the text field"). The made-up long
/// group (`-PlainMessagesDesign scrollQuietAfterSend`): 3,000 messages read through the store's
/// window of 60, someone writing every 1.5 s until the first send, then the group is quiet, so
/// each send's place is checked with nothing coming in after it (a short side pane, Duo inner
/// screen, 2026-12-13); arrivals under the finger are the drag test's. The keyboard is up, the
/// person reads a little above the newest message, and sends three in a row: each shows whole
/// above the field. Debug builds. Each send's shot is attached (`send-scroll-<n>`), for the
/// matrix's contact sheets.
@MainActor
final class ChatSendScrollTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = true
    }

    func testSendsWhileReadingAboveShowAboveTheField() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "scrollQuietAfterSend", "-PlainMessagesOpen", "conversation:0", "-PlainReportSendRise"]
        app.launch()
        let history = app.descendants(matching: .any).matching(identifier: "chat.messages").firstMatch
        XCTAssertTrue(history.waitFor(timeout: 30), "the long group opens")
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 10))
        focus(field, in: app)
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 5), "the keyboard comes up")
        pause(1)
        for number in 1...3 {
            // A little above the newest message, as a person reading back a few lines.
            let top = history.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
            let lower = history.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))
            top.press(forDuration: 0.05, thenDragTo: lower, withVelocity: .slow, thenHoldForDuration: 0.1)
            pause(0.6)
            let text = "Sent while reading \(number)"
            focus(field, in: app)
            field.typeText(text)
            app.buttons["chat.composer.send"].firstMatch.tap()
            // Scoped to the history: the chats list behind the conversation shows the same text in its row (duo-outer, 2026-12-13).
            let bubble = history.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "chat.bubble.own", text))
                .firstMatch
            XCTAssertTrue(bubble.waitFor(timeout: 5), "\(text): its bubble is there")
            if let frame = settledFrame(of: bubble, within: 3) {
                assertBubbleAboveComposer(frame, in: history, above: field, label: text)
            } else {
                XCTFail("\(text): the sent bubble never settled")
            }
            // Only the first send drops earlier pages; the second and third run after they already went.
            assertSendWatch(number: number, in: text, history: history, expectsDrop: number == 1)
            shot("send-scroll-\(number)", app)
        }
    }

    /// The keyboard pulled down by the finger and held there while someone writes (Codex review,
    /// round 2: the history must not pull against the finger), then let go. Whether the keyboard
    /// went or sprang back, the next send shows whole above the field.
    func testAKeyboardDragWithAnArrivalUnderTheFingerThenASendShows() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "scrollQuietAfterSend", "-PlainMessagesOpen", "conversation:0", "-PlainReportHoldDrift", "-PlainReportSendRise"]
        app.launch()
        let history = app.descendants(matching: .any).matching(identifier: "chat.messages").firstMatch
        XCTAssertTrue(history.waitFor(timeout: 30), "the long group opens")
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 10))
        focus(field, in: app)
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitFor(timeout: 5), "the keyboard comes up")
        pause(1)
        // From the history down into the keyboard's top, held past the next arrival (one every
        // 1.5 s in this group).
        let start = history.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
        let into = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: history.frame.midX, dy: keyboard.frame.minY + 40))
        start.press(forDuration: 0.05, thenDragTo: into, withVelocity: .slow, thenHoldForDuration: 1.8)
        pause(1)
        shot("send-drag-released", app)
        attachState("state-released", app, field: field)
        // The row at the eye through every change of rows under the finger (the app measures it:
        // XCUITest cannot look during a gesture): it never moved (Codex rounds on the real-finger
        // test: only the next send was checked).
        let report = (history.value as? String) ?? ""
        let fields = Dictionary(uniqueKeysWithValues: report.split(separator: " ").compactMap { field -> (String, Double)? in
            let parts = field.split(separator: "=")
            guard parts.count == 2, let value = Double(parts[1]) else { return nil }
            return (String(parts[0]), value)
        })
        let changes = fields["changes"] ?? 0, drift = fields["drift"] ?? .infinity
        XCTAssertGreaterThanOrEqual(changes, 1, "no message came in under the finger: \(report)")
        XCTAssertLessThanOrEqual(drift, 0.5, "the history moved under the finger: \(report)")
        focus(field, in: app)
        let text = "Sent after the drag"
        field.typeText(text)
        attachState("state-before-send", app, field: field)
        app.buttons["chat.composer.send"].firstMatch.tap()
        print("STATE settle: send tapped")
        let bubble = history.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "chat.bubble.own", text))
            .firstMatch
        XCTAssertTrue(bubble.waitFor(timeout: 5), "its bubble is there")
        print("STATE settle: history=\(history.frame) field=\(field.frame)")
        // Arrivals stop at the send in this world, so a settled bubble is where the send put it.
        if let frame = settledFrame(of: bubble, within: 3) {
            assertBubbleAboveComposer(frame, in: history, above: field, label: text)
        } else {
            XCTFail("the sent bubble never settled: last frame \(bubble.frame)")
        }
        XCTAssertEqual(
            history.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "chat.bubble.own", text))
                .count,
            1,
            "one bubble for the sent message, no copy left"
        )
        // The fixture marks the sent message Sent at ~600 ms and Delivered at ~1,200 ms, which
        // adds the delivery footer and can change the row's height.
        let deliveredDeadline = Date().addingTimeInterval(4)
        var lastLabel = ""
        var delivered = false
        while Date() < deliveredDeadline {
            let label = bubble.label
            lastLabel = label
            if Date() >= deliveredDeadline { break }
            if label.contains("Delivered") {
                delivered = true
                break
            }
            pause(0.15)
        }
        if delivered {
            if let deliveredFrame = settledFrame(of: bubble, within: 3) {
                assertBubbleAboveComposer(deliveredFrame, in: history, above: field, label: "\(text) (delivered)")
            } else {
                XCTFail("the delivered bubble never settled: last frame \(bubble.frame)")
            }
        } else {
            XCTFail("the sent bubble never reached Delivered: last label \(String(reflecting: lastLabel))")
        }
        XCTAssertEqual(
            history.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "chat.bubble.own", text))
                .count,
            1,
            "one bubble for the sent message after delivery, no copy left"
        )
        attachState("state-after-send", app, field: field)
        pause(0.8)
        shot("send-drag-sent", app)
        print("STATE matches: history frame=\(history.frame)")
        let matches = history.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", text))
            .allElementsBoundByIndex
        if matches.isEmpty {
            print("STATE matches: none")
        } else {
            for (index, element) in matches.enumerated() {
                if element.exists {
                    print(
                        "STATE matches: [\(index)] type=\(element.elementType.rawValue) id=\(String(reflecting: element.identifier)) label=\(String(reflecting: element.label)) frame=\(element.frame) hittable=\(element.isHittable)"
                    )
                } else {
                    print("STATE matches: [\(index)] exists=false")
                }
            }
        }
        let cells = history.cells.allElementsBoundByIndex
        if cells.isEmpty {
            print("STATE cells: none")
        } else {
            for (index, cell) in cells.prefix(40).enumerated() {
                if cell.exists {
                    let label = String(cell.label.prefix(60))
                    print(
                        "STATE cells: [\(index)] id=\(String(reflecting: cell.identifier)) frame=\(cell.frame) label=\(String(reflecting: label))"
                    )
                } else {
                    print("STATE cells: [\(index)] exists=false")
                }
            }
        }
        // Wait for the app's per-frame send watch (2 s after the send) to publish its report.
        assertSendWatch(number: 1, in: text, history: history, expectsDrop: true)
    }

    /// A still finger stops the rows where the eye sees them (Codex reviews on 120de01ff and
    /// 72a3e659d: rows still rising into place went on under the finger, and jumped when the next
    /// message reloaded them). A short chat, motion at a tenth of its speed: each send's bubble
    /// rises from the composer and the rows glide up with it, and a still press comes down while
    /// they move. The app watches every row on screen at the touch, frame by frame, as drawn
    /// (XCUITest cannot look during a press): none moves, and the presses came while rows moved.
    /// XCUITest waits for the app to go idle around every event (2.3 s after a send at 1eac79b0e,
    /// so each press came after the rise), so the send's tap and the press skip those waits.
    /// (The typing world was tried first, at 535d2353e: its message comes as a typing bubble's
    /// handoff, which does not rise, so no press met a moving row.)
    func testAStillFingerStopsTheRowsWhereTheEyeSeesThem() throws {
        let report = try stillPresses(["-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "conversation:0", "-PlainAnimationSpeed", "0.1"], count: 6) { app, press in
            let history = app.descendants(matching: .any).matching(identifier: "chat.messages").firstMatch
            let field = app.textViews["chat.composer.field"].firstMatch
            self.focus(field, in: app)
            let text = "Still \(Int.random(in: 100...999))"
            field.typeText(text)
            let send = app.buttons["chat.composer.send"].firstMatch
            XCTAssertTrue(send.waitFor(timeout: 5), "the send button shows")
            let bubble = history.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
            try self.withoutIdleWaits {
                send.tap()
                // The press comes once the bubble is in the history, while it rises (02839fc1c:
                // pressed right after the tap, the send's rows came under the finger, unmoving).
                _ = bubble.waitForExistence(timeout: 3)
                press()
            }
        }
        XCTAssertGreaterThanOrEqual(report["caught"] ?? 0, 1, "no press came while rows were moving: \(report)")
        XCTAssertGreaterThan(report["frames"] ?? 0, 10, "the rows were not watched: \(report)")
        XCTAssertLessThanOrEqual(report["rows"] ?? .infinity, 0.5, "a row moved under the still finger: \(report)")
    }

    /// The same in the long, busy group (someone writes every 1.5 s, the window slides as each
    /// message comes in): under still presses, the row at the eye stays where it shows while
    /// messages come in. At 535d2353e and 1eac79b0e the row at the eye went 16 to 183 pt, with
    /// its drawing on its place and the offset's on the offset: the offset itself moved, frame
    /// by frame, though no change of rows moved it. The press at the right edge is where UIKit's
    /// scroll indicator is, and a held indicator moves the history: the presses run with it
    /// shown (reported only) and with it hidden (`-PlainHideScrollIndicator`, asserted).
    func testAStillFingerKeepsTheRowAtTheEyeInABusyGroup() throws {
        let arguments = ["-PlainMessagesDesign", "scroll", "-PlainMessagesOpen", "conversation:0", "-PlainAnimationSpeed", "0.25"]
        _ = try stillPresses(arguments, count: 10)
        let report = try stillPresses(arguments + ["-PlainHideScrollIndicator"], count: 10)
        XCTAssertGreaterThanOrEqual(report["changes"] ?? 0, 1, "no message came in under the finger: \(report)")
        XCTAssertGreaterThan(report["frames"] ?? 0, 10, "the rows were not watched: \(report)")
        XCTAssertLessThanOrEqual(report["seen"] ?? .infinity, 0.5, "the row at the eye moved under the still finger: \(report)")
    }

    /// Runs `body` with XCUITest's waits for the app to go idle, before and after each event,
    /// skipped (XCUIAutomation's own switches for them, read as on), so an event can come while
    /// the app still moves. Fails if this Xcode has no such switches.
    private func withoutIdleWaits(_ body: () throws -> Void) throws {
        let names = ["shouldSkipPreEventQuiescence", "shouldSkipPostEventQuiescence"]
        guard let process: AnyClass = NSClassFromString("XCUIApplicationProcess") else {
            XCTFail("XCUIApplicationProcess is gone: the idle waits cannot be skipped")
            return
        }
        var kept: [(Method, IMP)] = []
        defer { for (method, original) in kept { method_setImplementation(method, original) } }
        for name in names {
            guard let method = class_getInstanceMethod(process, NSSelectorFromString(name)) else {
                XCTFail("XCUIApplicationProcess has no \(name): the idle waits cannot be skipped")
                return
            }
            let on: @convention(block) @Sendable (AnyObject) -> Bool = { _ in true }
            kept.append((method, method_setImplementation(method, imp_implementationWithBlock(on))))
        }
        try body()
    }

    /// Still presses on the history (at its right edge, past the bubbles: no menu, no tap), each
    /// made by `each` if given (it gets the press to make), and what the app saw under them
    /// (`-PlainReportHoldDrift`), field by field.
    private func stillPresses(
        _ arguments: [String], count: Int, each: ((XCUIApplication, _ press: () -> Void) throws -> Void)? = nil
    ) throws -> [String: Double] {
        let app = XCUIApplication.introSeen()
        app.launchArguments += arguments + ["-PlainReportHoldDrift"]
        app.launch()
        let history = app.descendants(matching: .any).matching(identifier: "chat.messages").firstMatch
        XCTAssertTrue(history.waitFor(timeout: 30), "the conversation opens")
        // High in the history: with the keyboard up, its lower part is under the keyboard.
        let still = history.coordinate(withNormalizedOffset: CGVector(dx: 0.985, dy: 0.3))
        let press = { still.press(forDuration: 0.5) }
        for _ in 0..<count {
            if let each { try each(app, press) } else { press() }
            pause(0.2)
        }
        let report = (history.value as? String) ?? ""
        let fields = Dictionary(report.split(separator: " ").compactMap { field -> (String, Double)? in
            let parts = field.split(separator: "=")
            guard parts.count == 2, let value = Double(parts[1]) else { return nil }
            return (String(parts[0]), value)
        }, uniquingKeysWith: { $1 })
        let attachment = XCTAttachment(string: report)
        attachment.name = "still-presses"
        attachment.lifetime = .keepAlways
        add(attachment)
        print("STILL \(arguments.joined(separator: " ")): \(report)")
        return fields
    }

    /// The frame strip of one send while reading a little above (`PLAIN_CAPTURE=1` only): the
    /// app's motion at a quarter speed, shot after shot from the tap on, with no query between
    /// shots. The bubble rises from the composer and the history goes to it, no pop, no jump.
    func testCaptureSendStrip() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "scroll", "-PlainMessagesOpen", "conversation:0", "-PlainAnimationSpeed", "0.25"]
        app.launch()
        let history = app.descendants(matching: .any).matching(identifier: "chat.messages").firstMatch
        XCTAssertTrue(history.waitFor(timeout: 30), "the long group opens")
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 10))
        focus(field, in: app)
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 10), "the keyboard comes up")
        let top = history.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        top.press(forDuration: 0.05, thenDragTo: history.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55)), withVelocity: .slow, thenHoldForDuration: 0.1)
        focus(field, in: app)
        field.typeText("On my way, five minutes")
        let send = app.buttons["chat.composer.send"].firstMatch
        let before = XCUIScreen.main.screenshot()
        send.tap()
        var shots = [before]
        let start = Date()
        while Date().timeIntervalSince(start) < 4, shots.count < 25 { shots.append(XCUIScreen.main.screenshot()) }
        for (index, image) in shots.enumerated() {
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = String(format: "send-strip-%02d", index)
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    /// The send's own intervals in the long, busy group, keyboard up (`PLAIN_CAPTURE=1` only, so
    /// the matrix's rows run it): up the history until an earlier page comes (`messages.loadEarlier`),
    /// then a send (`messages.send`, Send to the bubble on screen) and the rows it brings
    /// (`messages.apply`). A simulator reports no hitch data; a device does.
    func testSendSignposts() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "measured on request only")
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "scroll", "-PlainMessagesOpen", "conversation:0"]
        app.launch()
        let history = app.descendants(matching: .any).matching(identifier: "chat.messages").firstMatch
        XCTAssertTrue(history.waitFor(timeout: 30), "the long group opens")
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 10))
        focus(field, in: app)
        XCTAssertTrue(app.keyboards.firstMatch.waitFor(timeout: 5), "the keyboard comes up")
        pause(1)
        let options = XCTMeasureOptions()
        options.iterationCount = 5
        func signpost(_ name: StaticString) -> XCTOSSignpostMetric {
            XCTOSSignpostMetric(subsystem: Signposts.subsystem, category: Signposts.category, name: Signposts.name(name))
        }
        let metrics: [any XCTMetric] = [
            signpost(Signposts.messagesLoadEarlier), signpost(Signposts.messagesSend), signpost(Signposts.messagesApply),
            XCTHitchMetric(application: app),
        ]
        var number = 0
        measure(metrics: metrics, options: options) {
            number += 1
            // Up past the top of the page of 60: the next page is asked for.
            for _ in 0..<3 { history.swipeDown(velocity: .fast) }
            pause(0.8)
            focus(field, in: app)
            let text = "Signposts \(number)"
            field.typeText(text)
            app.buttons["chat.composer.send"].firstMatch.tap()
            let bubble = history.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
            XCTAssertTrue(bubble.waitFor(timeout: 5), "\(text): its bubble is there")
            pause(0.8)
        }
    }

    /// Waits up to 4 s for send watch `number` to publish its 2 s per-frame report on `history`
    /// (`-PlainReportSendRise`), prints it, and asserts the sent bubble finished rising in and
    /// stayed on screen above the composer through the rest of the watch.
    private func assertSendWatch(
        number: Int, in label: String, history: XCUIElement, expectsDrop: Bool,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        func parseFields(_ report: String) -> [String: Double] {
            Dictionary(report.split(separator: " ").compactMap { field -> (String, Double)? in
                let parts = field.split(separator: "=")
                guard parts.count == 2, let number = Double(parts[1]) else { return nil }
                return (String(parts[0]), number)
            }, uniquingKeysWith: { $1 })
        }
        let watchDeadline = Date().addingTimeInterval(4)
        var value = (history.value as? String) ?? ""
        var sendFields = parseFields(value)
        while !(sendFields["sendWatchNumber"] == Double(number) && sendFields["sendFrames"] != nil), Date() < watchDeadline {
            pause(0.15)
            value = (history.value as? String) ?? ""
            sendFields = parseFields(value)
        }
        print("STATE send-watch: \(value)")
        guard sendFields["sendWatchNumber"] == Double(number), sendFields["sendFrames"] != nil else {
            XCTFail("\(label): send watch \(number) never published its report: \(value)", file: file, line: line)
            return
        }
        guard let sendEntered = sendFields["sendEntered"],
              let sendCoveredMs = sendFields["sendCoveredMs"],
              let sendSawDrop = sendFields["sendSawDrop"],
              let sendLateBelow = sendFields["sendLateBelow"],
              let sendLateMissing = sendFields["sendLateMissing"] else {
            XCTFail(
                "\(label): send watch report missing sendEntered/sendCoveredMs/sendSawDrop/sendLateBelow/sendLateMissing: \(value)",
                file: file, line: line
            )
            return
        }
        let sendSeen = sendFields["sendSeen"] ?? 0
        let sendMissing = sendFields["sendMissing"] ?? 0
        XCTAssertGreaterThanOrEqual(
            sendSeen, 1,
            "\(label): the sent bubble was never on screen in the second after the send (missing=\(Int(sendMissing))): \(value)",
            file: file, line: line
        )
        XCTAssertEqual(
            sendEntered, 1,
            "\(label): the sent bubble never finished rising in (sendEntered=\(Int(sendEntered)), sendCoveredMs=\(Int(sendCoveredMs))): \(value)",
            file: file, line: line
        )
        XCTAssertGreaterThanOrEqual(
            sendCoveredMs, 1000,
            "\(label): the watch covered only \(Int(sendCoveredMs)) ms after the send: \(value)",
            file: file, line: line
        )
        if expectsDrop {
            XCTAssertEqual(
                sendSawDrop, 1,
                "\(label): the earlier pages never dropped while the send was watched, so the watch did not see the moment the bug happens: \(value)",
                file: file, line: line
            )
        }
        XCTAssertLessThanOrEqual(
            sendLateBelow, 0.5,
            "\(label): after it rose in, the sent bubble went under the composer: \(value)",
            file: file, line: line
        )
        XCTAssertEqual(
            sendLateMissing, 0,
            "\(label): after it rose in, the sent bubble left the screen: \(value)",
            file: file, line: line
        )
    }

    /// A just-sent bubble must sit wholly on screen above the composer: at or above both the
    /// history's bottom edge and the top of the composer's text field, so a bubble tucked behind
    /// the composer fails even if the history extends underneath it (Codex r2 on 510b4bb73).
    private func assertBubbleAboveComposer(
        _ bubble: XCUIElement, in history: XCUIElement, above field: XCUIElement, label: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        assertBubbleAboveComposer(bubble.frame, in: history, above: field, label: label, file: file, line: line)
    }

    private func assertBubbleAboveComposer(
        _ bubbleFrame: CGRect, in history: XCUIElement, above field: XCUIElement, label: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let historyFrame = history.frame
        let fieldFrame = field.frame
        XCTAssertLessThanOrEqual(
            bubbleFrame.maxY, historyFrame.maxY,
            "\(label): bubble extends past history bottom (\(bubbleFrame), history bottom at \(historyFrame.maxY))",
            file: file, line: line
        )
        XCTAssertLessThanOrEqual(
            bubbleFrame.maxY, fieldFrame.minY,
            "\(label): bubble sits behind the composer's text field (\(bubbleFrame), field top at \(fieldFrame.minY))",
            file: file, line: line
        )
        XCTAssertGreaterThan(
            bubbleFrame.minY, historyFrame.minY,
            "\(label): bubble sits above the visible history (\(bubbleFrame), history top at \(historyFrame.minY))",
            file: file, line: line
        )
    }

    /// Waits for `element`'s frame to hold steady across two reads 0.15 s apart (within 0.5 pt on
    /// every edge), returning that frame if both reads finish before `seconds` elapse, or `nil`.
    private func settledFrame(of element: XCUIElement, within seconds: TimeInterval) -> CGRect? {
        let start = Date()
        let settleDeadline = start.addingTimeInterval(seconds)
        var frame = element.frame
        var ms = Int(Date().timeIntervalSince(start) * 1000)
        print("STATE settle: +\(ms)ms \(frame)")
        while Date() < settleDeadline {
            pause(0.15)
            let currentFrame = element.frame
            ms = Int(Date().timeIntervalSince(start) * 1000)
            print("STATE settle: +\(ms)ms \(currentFrame)")
            if Date() >= settleDeadline { return nil }
            let settled = abs(currentFrame.minX - frame.minX) <= 0.5
                && abs(currentFrame.minY - frame.minY) <= 0.5
                && abs(currentFrame.width - frame.width) <= 0.5
                && abs(currentFrame.height - frame.height) <= 0.5
            frame = currentFrame
            if settled { return currentFrame }
        }
        return nil
    }

    /// Gives the composer field keyboard focus, retrying up to four taps. On a wide
    /// window the start page's search sheet holds the keyboard and taps over the side pane do not
    /// reach the field, so after a missed first tap the test closes it as `KeyboardReturnTests`
    /// does (`SearchSheet.swift:628`, an app bug queued separately). It alternates coordinate and
    /// element taps because each lands on one of the two inner-screen setups (resizable window,
    /// real inner screen).
    private func focus(
        _ field: XCUIElement, in app: XCUIApplication,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        if (field.value(forKey: "hasKeyboardFocus") as? Bool) == true { return }
        for attempt in 0..<4 {
            if attempt.isMultiple(of: 2) {
                tap(field, in: app)
            } else {
                field.tap()
            }
            let deadline = Date().addingTimeInterval(1.5)
            while Date() < deadline {
                if (field.value(forKey: "hasKeyboardFocus") as? Bool) == true { return }
                pause(0.1)
            }
            if (field.value(forKey: "hasKeyboardFocus") as? Bool) == true { return }
            if attempt == 0,
               app.textFields["searchField"].firstMatch.exists
                || app.buttons["search.close"].exists
                || app.buttons["search.cancel"].exists {
                app.closeSearchSheet()
            }
        }
        XCTFail("the composer field never took keyboard focus", file: file, line: line)
    }

    /// A tap at the field's place on screen. In the matrix's resizable window (the Duo's inner
    /// screen row) an element tap can be sent in the display's pixels, a third of the way to the
    /// field, and the keyboard never comes up; a coordinate tap lands.
    private func tap(_ field: XCUIElement, in app: XCUIApplication) {
        let frame = field.frame
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
    }

    /// Attaches a plain-text snapshot of the keyboard, windows, composer field, send button,
    /// history report and any `otherElements`, `buttons` or `textViews` covering the send button's
    /// centre. Added after one failure on the iPhone Duo outer screen (`duo-outer`, 2026-12-13):
    /// after the drag release a `Keyboard` element still covered the composer and the send tap
    /// left the typed text in the field unsent, so looped runs record what sits over Send.
    /// Also prints the same lines to the test log so they land in the row's `xcodebuild.log`,
    /// because the matrix keeps only image attachments.
    private func attachState(_ name: String, _ app: XCUIApplication, field: XCUIElement) {
        var lines: [String] = []
        let keyboards = app.keyboards.allElementsBoundByIndex
        if keyboards.isEmpty {
            lines.append("keyboards: none")
        } else {
            for (index, keyboard) in keyboards.enumerated() {
                if keyboard.exists {
                    lines.append("keyboard[\(index)]: exists=true frame=\(keyboard.frame) hittable=\(keyboard.isHittable)")
                } else {
                    lines.append("keyboard[\(index)]: exists=false")
                }
            }
        }
        let windows = app.windows.allElementsBoundByIndex
        if windows.isEmpty {
            lines.append("windows: none")
        } else {
            for (index, window) in windows.enumerated() {
                if window.exists {
                    lines.append("window[\(index)]: frame=\(window.frame) hittable=\(window.isHittable)")
                } else {
                    lines.append("window[\(index)]: exists=false")
                }
            }
        }
        if field.exists {
            let value = field.value.map { String(reflecting: $0) } ?? "nil"
            let focus = (field.value(forKey: "hasKeyboardFocus") as? Bool).map { "\($0)" } ?? "nil"
            lines.append("field: frame=\(field.frame) hittable=\(field.isHittable) value=\(value) hasKeyboardFocus=\(focus)")
        } else {
            lines.append("field: exists=false")
        }
        let send = app.buttons["chat.composer.send"].firstMatch
        let sendFrame: CGRect?
        if send.exists {
            let frame = send.frame
            sendFrame = frame
            lines.append("send: exists=true frame=\(frame) hittable=\(send.isHittable) enabled=\(send.isEnabled)")
        } else {
            sendFrame = nil
            lines.append("send: exists=false")
        }
        let history = app.descendants(matching: .any).matching(identifier: "chat.messages").firstMatch
        if history.exists {
            let report = history.value.map { String(reflecting: $0) } ?? "nil"
            lines.append("history: value=\(report)")
        } else {
            lines.append("history: exists=false")
        }
        if let sendFrame {
            let center = CGPoint(x: sendFrame.midX, y: sendFrame.midY)
            let queries: [(String, XCUIElementQuery)] = [
                ("otherElements", app.otherElements),
                ("buttons", app.buttons),
                ("textViews", app.textViews),
            ]
            for (kind, query) in queries {
                var hits = 0
                for element in query.allElementsBoundByIndex {
                    guard element.exists else { continue }
                    let frame = element.frame
                    guard frame.contains(center) else { continue }
                    lines.append("at-send[\(kind)]: id=\(String(reflecting: element.identifier)) frame=\(frame)")
                    hits += 1
                    if hits == 20 { break }
                }
                if hits == 0 {
                    lines.append("at-send[\(kind)]: none")
                }
            }
        } else {
            lines.append("at-send: send does not exist")
        }
        for line in lines {
            print("STATE \(name): \(line)")
        }
        let attachment = XCTAttachment(string: lines.joined(separator: "\n"))
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func shot(_ name: String, _ app: XCUIApplication) {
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
