#if DEBUG
import XCTest

/// Captures of hidden messages (hidden-media lane, 2026-12-08) on the made-up data
/// (`-PlainMessagesDesign hidden`), and frame strips of their motions (`-PlainHiddenWalk` with
/// `-PlainAnimationSpeed`). It skips itself unless `PLAIN_CAPTURE=1` reaches the runner. Run it
/// through `scripts/matrix.sh --rows 17,17-dark,se,duo-outer,17-ax3,17-motion
/// -only-testing:PlainUITests/HiddenMessagesCaptureTests`.
@MainActor
final class HiddenMessagesCaptureTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        executionTimeAllowance = 900
    }

    /// The covered conversation, a cover's menu, Show All, Hide Again, Info's Hide Media, the list.
    func testCapture1Stills() throws {
        let app = launch()
        let history = app.descendants(matching: .any)["chat.messages"].firstMatch
        XCTAssertTrue(history.waitFor(timeout: 30), "the conversation opens")
        pause(3)
        shot("hidden-conversation")

        let cover = covers(app).first
        if let cover {
            cover.press(forDuration: 0.8)
            pause(1.2)
            shot("hidden-cover-menu")
            let showAll = app.buttons["chat.menu.showAll"].firstMatch
            XCTAssertTrue(showAll.waitFor(timeout: 3), "a cover's menu offers Show All")
            showAll.tap()
            pause(2)
            shot("hidden-shown")
            let again = app.buttons["chat.hideAgain"].firstMatch
            XCTAssertTrue(again.waitFor(timeout: 3), "the header says Hide Again")
            again.tap()
            pause(2)
            shot("hidden-again")
        } else {
            XCTFail("the conversation shows covers")
        }

        // A shown message's menu: Hide.
        let edited = app.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@ AND (identifier == 'chat.bubble.own' OR identifier == 'chat.bubble.theirs')", "See you at 9"
        )).firstMatch
        XCTAssertTrue(edited.waitFor(timeout: 3), "a shown message is there")
        edited.press(forDuration: 0.8)
        pause(1.2)
        shot("hidden-message-menu")
        // Closed by key, not by a point: on the Duo's inner screen XCUITest takes the device as
        // portrait while the app is landscape, and a point tap landed on the menu's reactions
        // (duo-inner, 2026-12-10).
        let reply = app.buttons["Reply"].firstMatch
        close(reply, in: app, what: "the message menu")

        // Info: Hide Media under Mute.
        let title = app.descendants(matching: .any)["chat.title"].firstMatch
        XCTAssertTrue(title.waitFor(timeout: 3), "the header shows the chat's name")
        let hideMedia = app.descendants(matching: .any)["chat.info.hideMedia"].firstMatch
        // Already open when the menu's close touched the name through it (`close`'s log says so).
        if !hideMedia.exists { title.tap() }
        XCTAssertTrue(hideMedia.waitFor(timeout: 5), "Info shows Hide Media")
        pause(1)
        shot("hidden-info")
        // Its Done, an element tap (a point tap missed on the Duo's inner screen, above).
        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitFor(timeout: 3), "Info has Done")
        done.tap()
        XCTAssertTrue(hideMedia.waitForNonExistence(timeout: 5), "Info closed")

        // The list: the kind only.
        let back = app.buttons["chat.back"].firstMatch
        if back.waitFor(timeout: 3) { back.tap() }
        pause(1.5)
        shot("hidden-list")
        app.terminate()
    }

    /// Frame strips at 12% speed: Hide closing over a message, a cover opening off one, and Hide
    /// Again covering every shown one.
    func testCapture2MotionStrips() throws {
        let app = launch(extra: ["-PlainHiddenWalk", "-PlainAnimationSpeed", "0.12", "-PlainMediaWalkLead", "30"])
        XCTAssertTrue(app.descendants(matching: .any)["chat.messages"].firstMatch.waitFor(timeout: 30))
        let marker = app.descendants(matching: .any)["chat.conversation"].firstMatch
        let began = (marker.value as? String).flatMap(Double.init).map { Date(timeIntervalSince1970: $0) }
        let start = began ?? Date().addingTimeInterval(30)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2, "the walk's strips start after the runner is ready")
        func strip(_ name: String, from: Double, to: Double) {
            while Date().timeIntervalSince(start) < from { pause(0.03) }
            var frame = 0
            while Date().timeIntervalSince(start) < to {
                if XCUIScreen.screens.count > 1 {
                    let attachment = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
                    attachment.name = String(format: "strip-\(name)-%02d", frame)
                    attachment.lifetime = .keepAlways
                    add(attachment)
                } else {
                    shot(String(format: "strip-\(name)-%02d", frame), screens: 1)
                }
                frame += 1
            }
        }
        strip("hide", from: 1.9, to: 6.5)
        strip("show", from: 7.9, to: 14)
        strip("again", from: 14.9, to: 20)
        app.terminate()
    }

    /// Frame strips at 12% speed of the reveal (hidden-rework): the cover highest on screen shown
    /// alone, then Show All, then Hide Again (`-PlainHiddenWalk reveal`).
    func testCapture3RevealStrips() throws {
        let app = launch(extra: ["-PlainHiddenWalk", "reveal", "-PlainAnimationSpeed", "0.12", "-PlainMediaWalkLead", "30"])
        XCTAssertTrue(app.descendants(matching: .any)["chat.messages"].firstMatch.waitFor(timeout: 30))
        let marker = app.descendants(matching: .any)["chat.conversation"].firstMatch
        let began = (marker.value as? String).flatMap(Double.init).map { Date(timeIntervalSince1970: $0) }
        let start = began ?? Date().addingTimeInterval(30)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2, "the walk's strips start after the runner is ready")
        func strip(_ name: String, from: Double, to: Double) {
            while Date().timeIntervalSince(start) < from { pause(0.03) }
            var frame = 0
            while Date().timeIntervalSince(start) < to {
                if XCUIScreen.screens.count > 1 {
                    // The Duo: the app's window, on whichever screen is open (the first screen
                    // listed can be the outer one, off and black).
                    let attachment = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
                    attachment.name = String(format: "strip-\(name)-%02d", frame)
                    attachment.lifetime = .keepAlways
                    add(attachment)
                } else {
                    shot(String(format: "strip-\(name)-%02d", frame), screens: 1)
                }
                frame += 1
            }
        }
        strip("reveal-one", from: 1.9, to: 7)
        strip("reveal-all", from: 7.9, to: 14)
        strip("reveal-again", from: 14.9, to: 20)
        app.terminate()
    }

    /// The interruptions (ui-motion §4.3), slowed: a captioned photo's caption edited longer while
    /// its cover opens, then Hide Again and the same photo shown again while its cover closes.
    /// Each move goes on from where it is drawn: no snap, no pop.
    func testCapture4InterruptStrips() throws {
        let app = launch(extra: ["-PlainHiddenWalk", "interrupt", "-PlainAnimationSpeed", "0.12", "-PlainMediaWalkLead", "30"])
        XCTAssertTrue(app.descendants(matching: .any)["chat.messages"].firstMatch.waitFor(timeout: 30))
        let marker = app.descendants(matching: .any)["chat.conversation"].firstMatch
        let began = (marker.value as? String).flatMap(Double.init).map { Date(timeIntervalSince1970: $0) }
        let start = began ?? Date().addingTimeInterval(30)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2, "the walk's strips start after the runner is ready")
        stripFrames(app, "interrupt-edit", start: start, from: 1.9, to: 8)
        stripFrames(app, "interrupt-again", start: start, from: 8.9, to: 15)
        app.terminate()
    }

    /// Frames of the window from `from` to `to` seconds after `start`, as fast as they come.
    private func stripFrames(_ app: XCUIApplication, _ name: String, start: Date, from: Double, to: Double) {
        while Date().timeIntervalSince(start) < from { pause(0.03) }
        var frame = 0
        while Date().timeIntervalSince(start) < to {
            if XCUIScreen.screens.count > 1 {
                // The Duo: the app's window, on whichever screen is open.
                let attachment = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
                attachment.name = String(format: "strip-\(name)-%02d", frame)
                attachment.lifetime = .keepAlways
                add(attachment)
            } else {
                shot(String(format: "strip-\(name)-%02d", frame), screens: 1)
            }
            frame += 1
        }
    }

    // MARK: Pieces

    private func launch(extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainMessagesDesign", "hidden", "-PlainMessagesOpen", "conversation:0",
            "-PlainPrivateLock", "faceID", "-PlainPrivateLockAnswer", "unlock",
        ] + extra
        app.launch()
        // Beside the page (a wide window) the launch opens the address field's search over the
        // chat. Its Cancel, else Command-period: on the Duo's inner screen XCUITest takes the
        // device as portrait while the app is landscape, so the tap can miss (duo-inner, 2026-12-10).
        // With the strips' slowed animations (-PlainAnimationSpeed 0.12) the search may still be
        // coming in when the first key arrives and ignore it, so the key is tried again.
        let cancel = app.buttons["search.cancel"].firstMatch
        if cancel.waitFor(timeout: 3) {
            if cancel.isHittable { cancel.tap() }
            for _ in 0..<4 where cancel.exists && !cancel.waitForNonExistence(timeout: 4) {
                app.typeKey(".", modifierFlags: .command)
            }
            XCTAssertTrue(cancel.waitForNonExistence(timeout: 10), "the launch's search is closed")
        }
        return app
    }

    /// Escape, then a touch outside it as a person makes, then Command-period, then a swipe down:
    /// what `element` belongs to closes. Each step's outcome, and which element has the keys,
    /// go to the log (`CLOSE-DIAG`): on the Duo's inner screen the message menu once stayed open
    /// through the keys and the swipe (duo-inner, 2026-12-11).
    private func close(_ element: XCUIElement, in app: XCUIApplication, what: String) {
        func keyHolder() -> String {
            let focused = app.descendants(matching: .any).matching(NSPredicate(format: "hasKeyboardFocus == true")).allElementsBoundByIndex
            return focused.map { "\($0.elementType.rawValue):\($0.identifier)" }.joined(separator: ",")
        }
        print("CLOSE-DIAG \(what): open=\(element.exists) keys=[\(keyHolder())] keyboards=\(app.keyboards.count)")
        if element.exists { app.typeKey(XCUIKeyboardKey.escape, modifierFlags: []) }
        let afterEscape = element.waitForNonExistence(timeout: 2)
        print("CLOSE-DIAG \(what): escape closed=\(afterEscape) keys=[\(keyHolder())]")
        if element.exists {
            // A person's way out: a touch outside the menu, here on the chat's name under the dim.
            let title = app.descendants(matching: .any)["chat.title"].firstMatch
            title.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            let afterTouch = element.waitForNonExistence(timeout: 2)
            let info = app.descendants(matching: .any)["chat.info.hideMedia"].firstMatch.exists
            print("CLOSE-DIAG \(what): touch outside closed=\(afterTouch) infoOpened=\(info)")
        }
        if element.exists, !element.waitForNonExistence(timeout: 2) { app.typeKey(".", modifierFlags: .command) }
        if element.exists, !element.waitForNonExistence(timeout: 2) { app.swipeDown(velocity: .fast) }
        XCTAssertTrue(element.waitForNonExistence(timeout: 5), "\(what) closed")
    }

    private func covers(_ app: XCUIApplication) -> [XCUIElement] {
        _ = app.descendants(matching: .any)["chat.cover"].firstMatch.waitFor(timeout: 5)
        // Whole inside the history as it is drawn: in the Duo inner screen's pane the history
        // starts lower than a phone's, and a cover cut by its top edge was picked (duo-inner,
        // 2026-12-11, 2 of 2: the press showed that message instead of opening its menu).
        let history = app.descendants(matching: .any)["chat.messages"].firstMatch.frame
        return app.descendants(matching: .any).matching(identifier: "chat.cover").allElementsBoundByIndex
            .filter { $0.exists && !$0.frame.isEmpty && history.contains($0.frame) }
    }

    private func shot(_ name: String, screens: Int = .max) {
        for screen in XCUIScreen.screens.prefix(screens) {
            let image = screen.screenshot()
            let size = image.image.size
            let suffix = XCUIScreen.screens.count > 1 && screens > 1 ? "-\(Int(size.width))x\(Int(size.height))" : ""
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
