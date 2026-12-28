#if DEBUG
import UIKit
import XCTest

/// Back by touch on every screen that has a Back (docs/research/gestures-audit.md), the way
/// iMessage and Settings do it: a swipe from the leading edge pops and follows the finger, a short
/// swipe let go springs back and stays, and in a conversation a swipe anywhere off a bubble pops
/// too (the full-width swipe of iOS 26). A swipe right on a bubble stays the reply. Sheets with no
/// Back close with a swipe down. Debug builds (the made-up Messages and Passport data).
@MainActor
final class SwipeBackTests: XCTestCase {
    private var server: TestServer?

    override func setUp() async throws {
        continueAfterFailure = false
    }

    override func tearDown() async throws {
        if (testRun?.failureCount ?? 0) > 0 { attachEveryScreen("failure") }
        server?.stop()
        server = nil
    }

    // MARK: Messages

    /// A conversation: the edge swipe goes back to the list; a short one stays.
    func testConversationEdgeSwipePopsAndAShortOneStays() throws {
        let app = launchConversation()
        let conversation = onScreen(app.descendants(matching: .any).matching(identifier: "chat.conversation"))
        // Beside the page the pane's leading edge is the divider's (it resizes the pane): the side
        // pane's own test covers Back there.
        if app.descendants(matching: .any)["sidePane"].firstMatch.exists {
            throw XCTSkip("Messages is in the side pane: testSidePaneConversationGoesBackBeforeTheSwipeClosesThePane")
        }
        let surface = conversation.frame
        shortEdgeSwipe(app, in: surface)
        XCTAssertTrue(conversation.isHittable, "a short edge swipe let go stays on the conversation")
        edgeSwipe(app, in: surface)
        XCTAssertTrue(waitForList(app), "the edge swipe goes back to the list")
    }

    /// iMessage's full-width swipe: from the middle of the conversation, off any bubble, it goes
    /// back; a short one stays.
    func testConversationContentSwipePopsOffABubble() throws {
        let app = launchConversation()
        if app.descendants(matching: .any)["sidePane"].firstMatch.exists {
            throw XCTSkip("Messages is in the side pane: testSidePaneConversationGoesBackBeforeTheSwipeClosesThePane")
        }
        let own = onScreen(app.descendants(matching: .any).matching(identifier: "chat.bubble.own"))
        XCTAssertTrue(own.waitFor(timeout: 5), "a message of mine is on screen")
        // Beside my own message, in the empty half of its row (my bubbles sit on the trailing side).
        let window = app.windows.firstMatch
        let y = own.frame.midY / window.frame.height
        let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: y))
        start.press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.38, dy: y)),
                    withVelocity: .slow, thenHoldForDuration: 0.4)
        pause(0.8)
        XCTAssertFalse(app.descendants(matching: .any)["messages.list"].firstMatch.isHittable, "a short swipe stays")
        start.press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: y)),
                    withVelocity: .default, thenHoldForDuration: 0.05)
        XCTAssertTrue(waitForList(app), "a swipe across the conversation goes back to the list")
    }

    /// A swipe right on someone's bubble is the reply, not Back.
    func testSwipeRightOnABubbleRepliesAndStays() throws {
        let app = launchConversation()
        // A one-line text of theirs, wholly on screen (the made-up conversation's last), not a
        // tall card whose middle can sit under the header.
        let window = app.windows.firstMatch
        let theirs = onScreen(app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == 'chat.bubble.theirs' AND label CONTAINS %@", "second half"
        )))
        XCTAssertTrue(theirs.waitFor(timeout: 5), "their message is on screen")
        let y = theirs.frame.midY / window.frame.height
        // On the bubble, clear of the edge's own swipe back (which wins near the edge, as in
        // Messages): a third of the way into the row.
        let x = (theirs.frame.minX + max(60, theirs.frame.width * 0.3)) / window.frame.width
        window.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)).press(
            forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: x + 0.3, dy: y)),
            withVelocity: .default, thenHoldForDuration: 0.1
        )
        pause(1)
        XCTAssertTrue(app.descendants(matching: .any)["chat.composer.context"].firstMatch.waitFor(timeout: 3), "the swipe set up a reply")
        XCTAssertFalse(app.descendants(matching: .any)["messages.list"].firstMatch.isHittable, "the conversation stays")
    }

    /// Beside someone's bubble, in the empty trailing side of its row: Back, not a reply (owner
    /// 2026-12-07: the reply "should only happen if I swipe the bubble of that message").
    func testContentSwipeBesideTheirBubblePops() throws {
        // Pin Large text and measure with .large below; keep the launch argument and measurement together.
        let app = launchConversation(extraArguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL"])
        if app.descendants(matching: .any)["sidePane"].firstMatch.exists {
            throw XCTSkip("Messages is in the side pane: testSidePaneConversationGoesBackBeforeTheSwipeClosesThePane")
        }
        let window = app.windows.firstMatch
        let messageText = "The second half is the good part"
        let theirs = onScreen(app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == 'chat.bubble.theirs' AND label CONTAINS %@", messageText
        )))
        XCTAssertTrue(theirs.waitFor(timeout: 5), "their message is on screen")
        let row = theirs.frame
        let windowFrame = window.frame
        // ChatMessageCell sets isAccessibilityElement = true on the cell, so no child element
        // exposes bubbleView or textLabel: theirs.frame is the whole row. Measure the one-line
        // bubble with ChatMeasurer's rules for a direct chat (16 pt leading margin, 24 pt
        // horizontal bubble insets, max width min(floor(row * 0.76), 420), Large body font — matching
        // the pinned launch argument above), then clear ChatMessageCell.isOnMessage's 4 pt slop
        // (FixedChoices.messagesReplySwipeSlop) by 12 pt. At Large body text (~247 pt wide) the
        // bubble ends near x=287 pt (hit edge 291 pt), so starting at ~303 pt stays clear of the
        // bubble on both iPhone 17 (402 pt) and iPhone Duo (466 pt) while giving ~98-162 pt of
        // travel to the trailing edge instead of a 40 pt drag.
        let margin: CGFloat = 16
        let horizontalInsets: CGFloat = 24
        let maxBubble = max(0, min(floor(row.width * 0.76), 420, row.width - margin * 2))
        let bodyFont = UIFont.preferredFont(
            forTextStyle: .body,
            compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)
        )
        let textWidth = ceil((messageText as NSString).boundingRect(
            with: CGSize(width: max(0, maxBubble - horizontalInsets), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: bodyFont],
            context: nil
        ).width)
        let bubbleTrailing = row.minX + margin + min(maxBubble, textWidth + horizontalInsets)
        let replyHitEdge = bubbleTrailing + 4
        let startX = replyHitEdge + 12
        let endX = windowFrame.maxX - 1
        XCTAssertTrue(
            startX >= windowFrame.minX && startX < endX,
            "swipe start (\(startX)) must be inside the window (\(windowFrame.minX)...\(windowFrame.maxX), drag end \(endX))"
        )
        let minimumTravel = min(80, windowFrame.width * 0.18)
        XCTAssertGreaterThanOrEqual(
            endX - startX, minimumTravel,
            "swipe travel (\(endX - startX) pt, from \(startX) to \(endX)) must be at least \(minimumTravel) pt for window width \(windowFrame.width) pt so the drag is long and fast enough for Back to commit (the old ~40 pt drag flaked)"
        )
        // Drag to the window's trailing edge and release moving so velocity commits the pop.
        let origin = window.coordinate(withNormalizedOffset: .zero)
        let y = row.midY - windowFrame.minY
        origin.withOffset(CGVector(dx: startX - windowFrame.minX, dy: y)).press(
            forDuration: 0.05,
            thenDragTo: origin.withOffset(CGVector(dx: endX - windowFrame.minX, dy: y)),
            withVelocity: .fast,
            thenHoldForDuration: 0
        )
        XCTAssertTrue(waitForList(app), "a swipe beside their bubble goes back to the list")
        XCTAssertFalse(app.descendants(matching: .any)["chat.composer.context"].firstMatch.exists, "no reply was set up")
    }

    /// A swipe right on my own bubble (on the trailing side) is the reply too, not Back.
    func testSwipeRightOnMyBubbleRepliesAndStays() throws {
        let app = launchConversation()
        let window = app.windows.firstMatch
        // My reply under its quote: a wide bubble on the trailing side of its row (the element is
        // the whole row). The reply's text, well inside the bubble, with room to pull past the arm.
        let own = onScreen(app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == 'chat.bubble.own' AND label CONTAINS %@", "Not yet"
        )))
        XCTAssertTrue(own.waitFor(timeout: 5), "a message of mine is on screen")
        // Wholly below the header: on a short screen (the closed Duo) the row reads as hittable by
        // its last few points while its text is under the header, and the swipe landed on the header.
        let header = onScreen(app.descendants(matching: .any).matching(identifier: "chat.title")).frame
        let history = app.descendants(matching: .any)["chat.messages"].firstMatch
        for _ in 0..<4 where own.frame.minY < header.maxY + 12 {
            history.swipeDown(velocity: .slow)
            own.waitForStableFrame()
        }
        XCTAssertGreaterThan(own.frame.minY, header.maxY + 12, "my message is below the header")
        XCTAssertTrue(own.isHittable, "my message is on screen")
        let y = (own.frame.minY + own.frame.height * 0.7) / window.frame.height
        let x = (own.frame.maxX - 120) / window.frame.width
        window.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)).press(
            forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.99, dy: y)),
            withVelocity: .default, thenHoldForDuration: 0.1
        )
        pause(1)
        XCTAssertTrue(app.descendants(matching: .any)["chat.composer.context"].firstMatch.waitFor(timeout: 3), "the swipe set up a reply")
        XCTAssertFalse(app.descendants(matching: .any)["messages.list"].firstMatch.isHittable, "the conversation stays")
    }

    /// Beside the page (the Duo's inner screen, an iPad): a conversation in the side pane goes
    /// back to the list with a swipe across it toward the trailing edge, and only from the list
    /// does that swipe close the pane.
    func testSidePaneConversationGoesBackBeforeTheSwipeClosesThePane() throws {
        try skipUnlessAWideWindowIsPossible()
        let app = launchConversation()
        let pane = app.descendants(matching: .any)["sidePane"].firstMatch
        guard pane.waitFor(timeout: 5) else { throw XCTSkip("Messages is full screen in this window, not in the side pane") }
        let conversation = onScreen(app.descendants(matching: .any).matching(identifier: "chat.conversation"))
        let surface = conversation.frame
        // Along the header's row, between Back and the title: off any message.
        let window = app.windows.firstMatch
        let origin = window.coordinate(withNormalizedOffset: .zero)
        let y = onScreen(app.descendants(matching: .any).matching(identifier: "chat.title")).frame.midY
        // Most of the pane's narrow width, let go moving (as a flick back is).
        let across = { (from: CGFloat, to: CGFloat) in
            origin.withOffset(CGVector(dx: surface.minX + surface.width * from, dy: y)).press(
                forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: surface.minX + surface.width * to, dy: y)),
                withVelocity: .default, thenHoldForDuration: 0
            )
            pause(1)
        }
        // The pane's leading edge is the divider's strip (it resizes the pane): Back there is the
        // full-width swipe, from anywhere off a message.
        across(0.12, 0.98)
        XCTAssertTrue(waitForList(app), "a swipe across the pane's conversation goes back to the list")
        XCTAssertTrue(pane.exists && pane.isHittable, "the pane stays open")
        // From the list the same swipe closes the pane.
        across(0.12, 0.98)
        XCTAssertTrue(pane.waitForAbsence(timeout: 4), "from the list the swipe closes the pane")
    }

    /// A photo's viewer closes with a swipe down; a short one springs back.
    func testMediaViewerClosesWithASwipeDown() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "media", "-PlainMessagesOpen", "conversation:0"]
        app.launch()
        endLaunchSearch(app)
        let photos = app.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@ AND (identifier == 'chat.bubble.own' OR identifier == 'chat.bubble.theirs')", "Trail this morning"
        ))
        let history = app.descendants(matching: .any)["chat.messages"].firstMatch
        XCTAssertTrue(history.waitFor(timeout: 20))
        pause(1.5)
        // Up the conversation to the photo, as the media captures go.
        for _ in 0..<8 where !photos.allElementsBoundByIndex.contains(where: { $0.isHittable }) {
            history.swipeDown(velocity: .slow)
            pause(0.8)
        }
        let photo = onScreen(photos)
        XCTAssertTrue(photo.isHittable, "the photo is on screen")
        photo.waitForStableFrame()
        photo.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4)).tap()
        let close = app.buttons["viewer.close"].firstMatch
        XCTAssertTrue(close.waitFor(timeout: 5), "the viewer opened")
        pause(1)
        let window = app.windows.firstMatch
        let middle = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        middle.press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.58)),
                     withVelocity: .slow, thenHoldForDuration: 0.4)
        pause(1)
        XCTAssertTrue(close.exists, "a short swipe down keeps the viewer")
        middle.press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)),
                     withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(close.waitForAbsence(timeout: 4), "the swipe down closes the viewer")
    }

    // MARK: Passport

    /// Add Friends pushed on the Passport: the edge swipe goes back to the Passport.
    func testPassportAddFriendsEdgeSwipePops() throws {
        try passportPop(scene: "add-pushed", pushedTitle: "Add Friends")
    }

    /// The profile editor pushed on the Passport.
    func testPassportProfileEdgeSwipePops() throws {
        try passportPop(scene: "profile", pushedTitle: "Name and Photo")
    }

    // MARK: Settings

    /// A Settings page (Search Engine): the edge swipe goes back to Settings; a short one stays.
    /// Settings itself closes with a swipe down.
    func testSettingsPageEdgeSwipePopsAndSettingsSwipesDown() throws {
        let app = try launchSettings()
        let engineRow = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Search Engine'")).firstMatch
        XCTAssertTrue(engineRow.waitFor(timeout: 5))
        engineRow.tap()
        let duck = app.buttons["DuckDuckGo"]
        XCTAssertTrue(duck.waitFor(timeout: 3))
        pause(0.8)
        let sheet = sheetFrame(app, back: backButton(app))
        shortEdgeSwipe(app, in: sheet)
        XCTAssertTrue(duck.isHittable, "a short edge swipe stays on Search Engine")
        edgeSwipe(app, in: sheet)
        XCTAssertTrue(engineRow.waitFor(timeout: 3) && duck.waitForAbsence(timeout: 3), "the edge swipe goes back to Settings")
        // Settings has no Back: a swipe down closes it.
        pause(0.8)
        let window = app.windows.firstMatch
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).press(
            forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)),
            withVelocity: .fast, thenHoldForDuration: 0
        )
        XCTAssertTrue(engineRow.waitForAbsence(timeout: 4), "a swipe down closes Settings")
    }

    /// The strip beside a sheet's card, where the swipe back from the glass edge starts on the
    /// closed Duo: on Settings' first page that swipe goes nowhere and Settings stays; a tap there
    /// closes the sheet, on a pushed page too.
    func testStripBesideSettingsClosesOnATapAndHasNoSwipeOnTheFirstPage() throws {
        let app = try launchSettings()
        let engineRow = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Search Engine'")).firstMatch
        XCTAssertTrue(engineRow.waitFor(timeout: 5))
        pause(0.8)
        edgeSwipe(app)
        XCTAssertTrue(engineRow.isHittable, "a swipe from the edge on the first page keeps Settings")
        engineRow.tap()
        let duck = app.buttons["DuckDuckGo"]
        XCTAssertTrue(duck.waitFor(timeout: 3))
        pause(0.8)
        let sheet = app.descendants(matching: .any)["settingsSheet"].firstMatch.frame
        let window = app.windows.firstMatch
        guard sheet.minX - window.frame.minX >= 4 else { return }
        window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 3, dy: sheet.midY)).tap()
        XCTAssertTrue(duck.waitForAbsence(timeout: 4) && engineRow.waitForAbsence(timeout: 1), "a tap beside the card closes Settings")
    }

    /// About, then the intro music's credits: two pushes, two edge swipes back.
    func testAboutPagesEdgeSwipePop() throws {
        let app = try launchSettings()
        let about = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'About'")).firstMatch
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Search Engine'")).firstMatch.waitFor(timeout: 5))
        // About is the list's last row: the list makes it once it scrolls near.
        // Scroll the sheet itself (centered beside the page on a wide screen).
        let settingsSheet = app.descendants(matching: .any)["settingsSheet"].firstMatch
        let scroller: XCUIElement = settingsSheet.exists ? settingsSheet : app
        for _ in 0..<8 where !(about.exists && about.isHittable) { scroller.swipeUp(velocity: .slow) }
        XCTAssertTrue(about.isHittable, "About is in Settings")
        about.tap()
        let credits = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Intro Music'")).firstMatch
        XCTAssertTrue(credits.waitFor(timeout: 3), "About shows")
        for _ in 0..<4 where !credits.isHittable { scroller.swipeUp() }
        credits.tap()
        XCTAssertTrue(credits.waitForAbsence(timeout: 3), "the credits show")
        pause(0.8)
        let sheet = sheetFrame(app, back: backButton(app))
        edgeSwipe(app, in: sheet)
        XCTAssertTrue(credits.waitFor(timeout: 3), "the edge swipe goes back to About")
        pause(0.8)
        edgeSwipe(app, in: sheet)
        XCTAssertTrue(about.waitFor(timeout: 3) && credits.waitForAbsence(timeout: 3), "and again to Settings")
    }

    // MARK: Reader

    /// Reader over a page: the edge swipe closes it, as Back does; a short one keeps it.
    func testReaderEdgeSwipeClosesIt() throws {
        let app = try launchPage("/pinch-article", heading: "Pinch Article")
        pause(1.5)
        app.buttons["more"].firstMatch.tap()
        let showReader = app.buttons["menu.reader"]
        XCTAssertTrue(showReader.waitFor(timeout: 3), "Show Reader is in the page menu")
        showReader.tap()
        let reader = app.webViews["readerView"]
        XCTAssertTrue(reader.waitFor(timeout: 10), "the reader opened")
        pause(1)
        shortEdgeSwipe(app)
        XCTAssertTrue(reader.exists, "a short edge swipe keeps the reader")
        XCTAssertEqual(reader.frame.minX, app.windows.firstMatch.frame.minX, accuracy: 2, "the reader is back in place")
        // At a slow, deliberate pace too, as the system's swipe back answers.
        let window = app.windows.firstMatch
        window.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.55)).withOffset(CGVector(dx: 1, dy: 0)).press(
            forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.55)),
            withVelocity: XCUIGestureVelocity(260), thenHoldForDuration: 0.05
        )
        XCTAssertTrue(reader.waitForAbsence(timeout: 4), "a slow edge swipe closes the reader")
        XCTAssertTrue(app.webViews.staticTexts["Pinch Article"].exists, "the page is back")
    }

    // MARK: Pieces

    /// A page from the test server, so More is the page's menu.
    private func launchPage(_ path: String, heading: String) throws -> XCUIApplication {
        let server = try startTestServer()
        self.server = server
        let app = XCUIApplication.introSeen()
        app.launch()
        XCTAssertTrue(app.waitForFirstScreen(timeout: 15))
        app.go(to: server.address(path), heading: heading, timeout: 30)
        return app
    }

    private func launchSettings() throws -> XCUIApplication {
        let app = try launchPage("/a", heading: "Page A")
        let more = app.buttons["more"].firstMatch
        XCTAssertTrue(more.waitFor(timeout: 5))
        more.tap()
        let settings = app.buttons["menu.settings"]
        XCTAssertTrue(settings.waitFor(timeout: 3), "Settings is in the page menu")
        settings.tap()
        return app
    }

    private func launchConversation(extraArguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "conversation:0"] + extraArguments
        app.launch()
        endLaunchSearch(app)
        XCTAssertTrue(onScreen(app.descendants(matching: .any).matching(identifier: "chat.conversation"), timeout: 20).waitFor(timeout: 20))
        pause(1.2)
        return app
    }

    private func passportPop(scene: String, pushedTitle: String) throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", scene]
        app.launch()
        // The scene pushes the screen once the Passport has loaded. (The Passport's identifier
        // covers its rows, Back's too: Back by its label, the one on the Passport's sheet, not
        // the browser's own Back in the top bar beside the page on a wide screen.)
        let passportView = app.descendants(matching: .any)["passport"].firstMatch
        XCTAssertTrue(passportView.waitFor(timeout: 25), "the Passport shows")
        let backs = app.buttons.matching(NSPredicate(format: "label == 'Back'"))
        // The topmost one inside the sheet (a phone's bar keeps its own Back at the bottom).
        let sheetBack = {
            backs.allElementsBoundByIndex.filter { passportView.frame.insetBy(dx: -1, dy: -1).contains($0.frame) }
                .min { $0.frame.minY < $1.frame.minY }
                .flatMap { $0.frame.minY < passportView.frame.minY + 120 ? $0 : nil }
        }
        XCTAssertTrue(waitUntil(timeout: 25) { sheetBack() != nil }, "\(pushedTitle) shows, with Back")
        pause(1)
        // The Passport sheet's own frame (centered beside the page on a wide screen).
        let passport = app.descendants(matching: .any)["passport"].firstMatch.frame
        // A card a few points in from the screen's edge (the closed Duo): the short swipe starts on
        // the card, the long one at the glass edge, beside the card, as a finger does.
        let window = app.windows.firstMatch.frame
        let sheet = passport.width < window.width - 1 && !passport.isEmpty ? passport : nil
        let glass = passport.isEmpty || passport.minX - window.minX <= 16 ? nil : passport
        shortEdgeSwipe(app, in: sheet)
        XCTAssertTrue(waitUntil(timeout: 3) { sheetBack() != nil }, "a short edge swipe stays on \(pushedTitle)")
        edgeSwipe(app, in: glass)
        XCTAssertTrue(waitUntil(timeout: 3) { sheetBack() == nil }, "the edge swipe goes back from \(pushedTitle)")
        XCTAssertTrue(app.descendants(matching: .any)["passport"].firstMatch.exists, "the Passport stays")
    }

    private func waitForList(_ app: XCUIApplication) -> Bool {
        let list = app.descendants(matching: .any).matching(identifier: "messages.list")
        // The leaving conversation is asked where it is, never whether it is hittable: mid-pop its
        // activation point can be invalid, and XCUITest then fails the test outright ("Failed to
        // determine hittability", new-device-journey check-11, 2026-12-11).
        let window = app.windows.firstMatch.frame
        return waitUntil(timeout: 4) { list.allElementsBoundByIndex.contains { $0.isHittable } }
            && waitUntil(timeout: 3) {
                !app.descendants(matching: .any).matching(identifier: "chat.conversation").allElementsBoundByIndex.contains {
                    $0.exists && $0.frame.intersects(window) && $0.frame.minX < window.maxX - 1
                }
            }
    }

    /// From the leading edge of the screen that goes back across most of its width. `surface` is
    /// that screen's frame where it is narrower than the window (a centered sheet, the side pane);
    /// nil is the whole window.
    private func edgeSwipe(_ app: XCUIApplication, in surface: CGRect? = nil) {
        swipe(app, in: surface, to: 0.85, velocity: .default, hold: 0.05)
    }

    /// From the same edge a quarter of the way, held still, then let go: it springs back.
    private func shortEdgeSwipe(_ app: XCUIApplication, in surface: CGRect? = nil) {
        swipe(app, in: surface, to: 0.25, velocity: .slow, hold: 0.5)
    }

    private func swipe(_ app: XCUIApplication, in surface: CGRect?, to share: CGFloat, velocity: XCUIGestureVelocity, hold: TimeInterval) {
        let window = app.windows.firstMatch
        let frame = surface ?? window.frame
        let origin = window.coordinate(withNormalizedOffset: .zero)
        let y = frame.minY + frame.height * 0.55
        origin.withOffset(CGVector(dx: frame.minX + 1, dy: y)).press(
            forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: frame.minX + frame.width * share, dy: y)),
            withVelocity: velocity, thenHoldForDuration: hold
        )
        pause(1)
    }

    /// The pinned header's Back (by its label: an identifier on a container covers its rows').
    /// On a wide screen the browser's top bar has a Back too: the sheet's is the one inside
    /// Settings' sheet.
    private func backButton(_ app: XCUIApplication) -> XCUIElement {
        let backs = app.buttons.matching(NSPredicate(format: "label == 'Back'"))
        XCTAssertTrue(backs.firstMatch.waitFor(timeout: 3), "the screen has Back")
        let sheet = app.descendants(matching: .any)["settingsSheet"].firstMatch
        guard sheet.exists else { return backs.firstMatch }
        return backs.allElementsBoundByIndex.first { sheet.frame.insetBy(dx: -1, dy: -1).contains($0.frame) } ?? backs.firstMatch
    }

    /// A sheet's frame from its Back button: the button sits a list margin in from its edge.
    private func sheetFrame(_ app: XCUIApplication, back: XCUIElement) -> CGRect? {
        let window = app.windows.firstMatch.frame
        let edge = back.frame.minX - 16
        guard edge > window.minX + 8 else { return nil }
        return CGRect(x: edge, y: window.minY, width: window.maxX - 2 * (edge - window.minX), height: window.height)
    }

    private func onScreen(_ query: XCUIElementQuery, timeout: TimeInterval = 10) -> XCUIElement {
        _ = query.firstMatch.waitFor(timeout: timeout)
        for _ in 0..<10 {
            if let element = query.allElementsBoundByIndex.first(where: { $0.isHittable }) { return element }
            pause(0.5)
        }
        return query.firstMatch
    }

    /// Beside the page (a wide window) launch opens the address field's search: Cancel first.
    private func endLaunchSearch(_ app: XCUIApplication) {
        let cancel = app.buttons["search.cancel"].firstMatch
        guard cancel.waitFor(timeout: 3) else { return }
        // On the Duo's inner screen the button can read as not hittable while it is on screen:
        // by its place, then.
        if cancel.isHittable { cancel.tap() } else { cancel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
        pause(1)
    }
}
#endif
