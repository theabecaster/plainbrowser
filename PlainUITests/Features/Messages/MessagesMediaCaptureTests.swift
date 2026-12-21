#if DEBUG
import XCTest

/// Captures of photos, videos and files in a conversation (media-ui lane, 2026-12-07) on the
/// made-up data (`-PlainMessagesDesign media`), and frame strips of their motions
/// (`-PlainMediaWalk` with `-PlainAnimationSpeed`). It skips itself unless `PLAIN_CAPTURE=1`
/// reaches the runner. Run it through
/// `scripts/matrix.sh --rows 17,17-dark,se,se-dark,duo-inner,duo-inner-dark -only-testing:PlainUITests/MessagesMediaCaptureTests`.
@MainActor
final class MessagesMediaCaptureTests: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        executionTimeAllowance = 900
    }

    /// Every state in Ivy's conversation, the grid, the viewer and its carousel, the menus, the
    /// double tap's reactions, the earlier versions of an edit, a file in Quick Look.
    func testCapture1Conversation() throws {
        let app = launch()
        let history = onScreen(app.descendants(matching: .any).matching(identifier: "chat.messages"))
        XCTAssertTrue(history.waitFor(timeout: 30), "the conversation opens")
        pause(3)
        shot("media-conversation")

        // "Edited" opens the earlier versions.
        let edited = message(app, containing: "See you at 9")
        if edited.waitFor(timeout: 5) {
            edited.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1)).withOffset(CGVector(dx: -40, dy: -6)).tap()
            pause(1.5)
            shot("media-edited-history")
        }
        // The double tap's reactions on a message's text.
        let asked = message(app, containing: "group shot")
        if asked.exists {
            asked.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5)).doubleTap()
            pause(1.2)
            shot("media-tapback")
            app.descendants(matching: .any)["chat.tapback"].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)).tap()
            pause(0.8)
        }

        history.swipeDown(velocity: .slow)
        pause(1.5)
        shot("media-files")
        // A file that waits for a tap: it loads, with its ring.
        let results = message(app, containing: "Race results")
        if results.exists {
            results.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.3)).tap()
            pause(0.6)
            shot("media-file-loading")
            pause(2.5)
        }
        history.swipeDown(velocity: .slow)
        pause(1.5)
        shot("media-single-stack")

        // The stack opens as a grid.
        let stack = message(app, containing: "4 Photos")
        if stack.waitFor(timeout: 5) {
            stack.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)).tap()
            pause(1.5)
            shot("media-grid")
            // A tile opens the viewer; a swipe goes to the next.
            let grid = message(app, containing: "4 Photos")
            grid.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.75)).tap()
            pause(1.5)
            shot("media-viewer")
            // Across the viewer's own pages: a swipe on the whole app misses on the Duo's inner screen.
            let pages = app.descendants(matching: .any)["viewer.pages"].firstMatch
            app.point(in: pages, at: CGVector(dx: 0.8, dy: 0.5)).press(
                forDuration: 0.05, thenDragTo: app.point(in: pages, at: CGVector(dx: 0.2, dy: 0.5)),
                withVelocity: .fast, thenHoldForDuration: 0
            )
            pause(1.2)
            shot("media-viewer-carousel")
            let close = app.buttons["viewer.close"].firstMatch
            if close.waitFor(timeout: 3) { close.tap() }
            pause(1.2)
        }

        // A photo's menu: the reactions on top, then Reply, Save. The press lands on the part of
        // the picture that is on screen, once the list is still: the run that missed this menu
        // pressed the middle of a row half under the header, on the header (media-polish, 2026-12-07).
        let single = message(app, containing: "Trail this morning")
        if single.waitFor(timeout: 5) {
            // Down from under the conversation's header, which lies over the list's top and takes the
            // press: until the whole picture is clear of it, or the list is at its start.
            var top = -CGFloat.infinity
            while single.frame.minY < app.windowFrame.minY + 150, single.frame.minY > top + 1 {
                top = single.frame.minY
                app.scroll(history, from: 0.4, to: 0.7)
            }
            // The list may still be moving after the viewer: a long press on a moving list is a
            // scroll, never a menu. Wait until the row holds still.
            var waits = 0
            var last = single.frame
            while waits < 12 {
                pause(0.5)
                let now = single.frame
                if now == last { break }
                last = now
                waits += 1
            }
            print("media-menu: row \(last), still after \(waits) waits")
            photoPress(single, in: app).press(forDuration: 0.8)
            let opened = app.buttons["chat.menu.save"].firstMatch.waitFor(timeout: 3)
            if !opened {
                // Diagnosis: where the row is now, and whether a second press opens it.
                print("media-menu: no menu; row now \(single.frame)")
                pause(2)
                photoPress(single, in: app).press(forDuration: 0.8)
                print("media-menu: second press opened: \(app.buttons["chat.menu.save"].firstMatch.waitFor(timeout: 3))")
            }
            XCTAssertTrue(opened, "a single photo's menu opens, with Save")
            pause(1.2)
            shot("media-menu")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.05)).tap()
            pause(1)
        }

        // A file opens in Quick Look.
        history.swipeUp(velocity: .slow)
        pause(1)
        let map = message(app, containing: "Trail map")
        if map.exists {
            map.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5)).tap()
            pause(2.5)
            shot("media-quicklook")
        }
        app.terminate()
    }

    /// The composer: the + menu, the tray, a send's upload ring, Undo Send, the unsent line.
    func testCapture2Composer() throws {
        let app = launch(extra: ["-PlainMediaTray"])
        XCTAssertTrue(onScreen(app.descendants(matching: .any).matching(identifier: "chat.messages")).waitFor(timeout: 30))
        pause(4)
        shot("media-tray")
        let field = app.textViews["chat.composer.field"].firstMatch
        field.tap()
        field.typeText("From the top")
        app.buttons["chat.composer.send"].firstMatch.tap()
        pause(0.5)
        shot("media-uploading")
        pause(4)
        shot("media-sent")
        // The just-sent photos' menu offers Undo Send for 2 minutes.
        let sent = message(app, containing: "From the top")
        if sent.exists {
            sent.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.9)).press(forDuration: 0.8)
            pause(1.2)
            shot("media-menu-undo-send")
            let undo = app.buttons["chat.menu.unsend"].firstMatch
            if undo.exists {
                undo.tap()
                pause(1.5)
                shot("media-unsent")
            }
        }
        app.buttons["chat.composer.attach"].firstMatch.tap()
        pause(1)
        shot("media-attach-menu")
        app.terminate()
    }

    /// Frame strips: the stack opening as a grid, a photo zooming into the viewer, the carousel,
    /// the swipe down back into the bubble, and the grid closing (animations at 12% speed).
    func testCapture3MotionStrips() throws {
        // The walk waits 30 s, so a runner slow to its first query still sees all of it.
        let app = launch(extra: ["-PlainMediaWalk", "-PlainAnimationSpeed", "0.12", "-PlainMediaWalkLead", "30"])
        XCTAssertTrue(onScreen(app.descendants(matching: .any).matching(identifier: "chat.messages")).waitFor(timeout: 30))
        // The walk's own start, which the app writes on its conversation (same wall clock).
        let marker = app.descendants(matching: .any)["chat.conversation"].firstMatch
        let began = (marker.value as? String).flatMap(Double.init).map { Date(timeIntervalSince1970: $0) }
        let start = began ?? Date().addingTimeInterval(30)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2, "the walk's strips start after the runner is ready")
        func strip(_ name: String, from: Double, to: Double) {
            while Date().timeIntervalSince(start) < from { pause(0.05) }
            var frame = 0
            while Date().timeIntervalSince(start) < to {
                // An open Duo's main screen is the outer one, which is off (black): the strip
                // is Plain's own window, on whichever screen shows it.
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
        strip("grid", from: 2.4, to: 7.5)
        strip("zoom", from: 8.6, to: 13.8)
        strip("carousel", from: 14, to: 19.8)
        strip("dismiss", from: 20, to: 27.5)
        strip("stack", from: 28, to: 33)
        app.terminate()
    }

    // MARK: Pieces

    private func launch(extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "media", "-PlainMessagesOpen", "conversation:0"] + extra
        app.launch()
        let cancel = app.buttons["search.cancel"].firstMatch
        if cancel.waitFor(timeout: 3), cancel.isHittable { cancel.tap() }
        return app
    }

    /// A point on a row's picture that is on screen: the leading side of someone else's, the
    /// trailing side of the user's own (a row is as wide as the conversation; its bubble keeps to
    /// one side), in the visible part of the row's top three quarters (the caption is below).
    private func photoPress(_ row: XCUIElement, in app: XCUIApplication) -> XCUICoordinate {
        let own = row.identifier == "chat.bubble.own"
        let frame = row.frame
        let picture = CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height * 0.75)
        let visible = picture.intersection(app.windows.firstMatch.frame.insetBy(dx: 0, dy: 110))
        let y = visible.isNull || visible.isEmpty ? picture.midY : visible.midY
        return row.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.width * (own ? 0.85 : 0.2), dy: y - frame.minY))
    }

    /// The on-screen row whose spoken label holds `text`.
    private func message(_ app: XCUIApplication, containing text: String) -> XCUIElement {
        onScreen(app.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@ AND (identifier == 'chat.bubble.own' OR identifier == 'chat.bubble.theirs')", text
        )), in: app, timeout: 3)
    }

    /// The copy of an element whose frame is inside the screen's message area (cells scrolled
    /// out of view have no hit point, and asking them for one fails the test).
    private func onScreen(_ query: XCUIElementQuery, in app: XCUIApplication? = nil, timeout: TimeInterval = 10) -> XCUIElement {
        _ = query.firstMatch.waitFor(timeout: timeout)
        guard let app else { return query.firstMatch }
        let screen = app.windows.firstMatch.frame
        let visible = screen.insetBy(dx: 0, dy: 110)
        if let element = query.allElementsBoundByIndex.first(where: { $0.exists && visible.intersects($0.frame) && !$0.frame.isEmpty }) {
            return element
        }
        return query.firstMatch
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
