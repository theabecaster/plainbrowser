import XCTest

/// On its made-up data (`-PlainMessagesDesign`), every screen and state, for design review; with a
/// few checks of what the screens do on the way. It skips itself unless `PLAIN_CAPTURE=1` reaches
/// the runner. Run it through
/// `scripts/matrix.sh --rows 17,17-dark,se-ax3,duo-outer,duo-inner -only-testing:PlainUITests/MessagesCaptureTests`.
@MainActor
final class MessagesCaptureTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        server = try TestServer()
        try server.start()
    }

    override func tearDown() async throws {
        server?.stop()
    }

    /// In one launch.
    func testCapture1ListAndConversation() throws {
        let app = launch(scenario: "standard", open: "list")
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        XCTAssertTrue(list.waitFor(timeout: 30), "Messages opens on its list")
        pause(2)
        shot("messages-list")

        // The row's actions, behind a swipe each way.
        let row = app.descendants(matching: .any).matching(identifier: "messages.row").element(boundBy: 0)
        XCTAssertTrue(row.waitFor(timeout: 10))
        row.swipeLeft()
        pause(1)
        shot("messages-list-swipe-trailing")
        app.putRowActionsAway(row, in: list, leading: false)
        pause(0.6)
        XCTAssertLessThan(abs(row.frame.minX - list.frame.minX), 2, "the row is back in place: \(row.frame), list \(list.frame)")
        row.swipeRight()
        pause(1)
        XCTAssertTrue(list.exists && list.isHittable, "the list stays after the row's swipes")
        shot("messages-list-swipe-leading")
        app.putRowActionsAway(row, in: list, leading: true)
        pause(0.6)

        // A pinned conversation: Ana, with cards, a reply, reactions.
        let pinned = app.descendants(matching: .any).matching(identifier: "messages.pinned").element(boundBy: 0)
        if pinned.exists { pinned.tap() } else { row.tap() }
        let conversation = app.descendants(matching: .any)["chat.conversation"].firstMatch
        XCTAssertTrue(conversation.waitFor(timeout: 10), "a tap opens the conversation")
        pause(2)
        shot("conversation")

        // An own message's menu, from a press on its text (`openOwnMessageMenu`).
        if app.openOwnMessageMenu(showing: "chat.menu.reply") {
            pause(1.2)
            shot("conversation-menu")
            app.buttons["chat.menu.reply"].firstMatch.tap()
            pause(1)
            XCTAssertTrue(app.descendants(matching: .any)["chat.composer.context"].firstMatch.exists, "Reply shows what it answers")
        }
        // A link in the composer gets its card: text first, the picture after.
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 5))
        field.tap()
        field.typeText("Look at this https://www.youtube.com/watch?v=dQw4w9WgXcQ")
        XCTAssertTrue(app.descendants(matching: .any)["chat.composer.card"].firstMatch.waitFor(timeout: 8), "a link gets a card")
        pause(1.5)
        shot("composer-reply-card")
        app.buttons["chat.composer.send"].firstMatch.tap()
        pause(2)
        shot("conversation-sent")
        // The draft: typed, left, and still there in the list.
        field.typeText("Running late")
        pause(0.8)
        app.buttons["chat.back"].firstMatch.tap()
        pause(1.2)
        shot("messages-list-draft")

        // A group, and its info.
        // A pinned tile, or a row where the tiles give way (the largest text sizes).
        let groups = app.descendants(matching: .any)
            .matching(NSPredicate(format: "(identifier == 'messages.pinned' OR identifier == 'messages.row') AND label BEGINSWITH 'Run club'"))
        if groups.firstMatch.waitFor(timeout: 5) { onScreen(groups).tap() }
        XCTAssertTrue(conversation.waitFor(timeout: 10))
        pause(1.5)
        shot("group")
        onScreen(app.descendants(matching: .any).matching(identifier: "chat.title")).tap()
        pause(1)
        shot("group-info-medium")
        // A group's members are their own screen, from Info's Members row.
        let members = app.descendants(matching: .any)["chat.info.members"].firstMatch
        if members.waitFor(timeout: 5) { members.tap() }
        XCTAssertTrue(app.buttons["chat.info.add"].firstMatch.waitFor(timeout: 8), "the admin can add people")
        pause(1)
        shot("group-info")
        app.buttons["chat.info.add"].firstMatch.tap()
        pause(1.5)
        shot("group-add-people")
        app.buttons["messages.people.cancel"].firstMatch.tap()
        pause(0.8)
        // Back from the members to Info, then Done.
        let back = app.buttons.matching(NSPredicate(format: "identifier IN {'BackButton', 'chat.info.memberList'}")).firstMatch
        if back.waitFor(timeout: 3) { back.tap() }
        pause(0.8)
        app.buttons[L("Done")].firstMatch.tap()
        pause(0.8)
        app.buttons["chat.back"].firstMatch.tap()
        pause(1)

        app.buttons["messages.new"].firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "messages.people.row").firstMatch.waitFor(timeout: 8))
        pause(1)
        let people = app.descendants(matching: .any).matching(identifier: "messages.people.row")
        // One tap on a person opens their conversation: a group starts with New Group.
        app.buttons["messages.people.newGroup"].firstMatch.tap()
        pause(0.6)
        people.element(boundBy: 0).tap()
        people.element(boundBy: 1).tap()
        pause(0.8)
        shot("new-message-group")
        app.terminate()
    }

    /// A message that did not leave, one that waits, a card nothing could be read from, and the
    /// long history.
    func testCapture2ConversationStates() throws {
        for (index, name) in [(5, "failed"), (3, "waiting-muted"), (6, "fallback-sending"), (4, "long")] {
            let app = launch(scenario: "standard", open: "conversation:\(index)")
            XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 30), name)
            pause(2)
            shot("conversation-\(name)")
            if name == "long" {
                // Further up: the jump button shows; a pull shows the times.
                let messages = onScreen(app.descendants(matching: .any).matching(identifier: "chat.messages"))
                messages.swipeDown(velocity: .fast)
                pause(1.5)
                XCTAssertTrue(app.descendants(matching: .any)["chat.jump"].firstMatch.waitFor(timeout: 5), "Jump to latest shows")
                shot("conversation-long-scrolled")
            }
            app.terminate()
        }
    }

    func testCapture3EmptyAndOffline() throws {
        var app = launch(scenario: "empty", open: "list")
        XCTAssertTrue(app.descendants(matching: .any)["messages.empty"].firstMatch.waitFor(timeout: 30), "the empty list says so")
        pause(1.5)
        shot("messages-empty")
        app.terminate()
        app = launch(scenario: "offline", open: "list")
        XCTAssertTrue(app.descendants(matching: .any)["messages.banner"].firstMatch.waitFor(timeout: 30), "offline is said once")
        pause(1.5)
        shot("messages-offline")
        app.terminate()
    }

    func testCapture4PageSheetAndSend() throws {
        let app = launch(scenario: "standard", open: nil)
        let field = app.textFields["searchField"]
        XCTAssertTrue(field.waitFor(timeout: 20))
        field.typeText(server.address("/long") + "\n")
        XCTAssertTrue(app.webViews.staticTexts["Long Read"].waitFor(timeout: 30))
        let more = app.buttons["more"].firstMatch
        XCTAssertTrue(more.waitFor(timeout: 10))
        more.tap()
        let send = app.buttons["menu.sendInPlain"].firstMatch
        XCTAssertTrue(send.waitFor(timeout: 10), "the page sheet is up")
        pause(1.2)
        shot("page-sheet")
        send.tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "sendPage.person").firstMatch.waitFor(timeout: 10))
        pause(1.2)
        app.descendants(matching: .any).matching(identifier: "sendPage.person").element(boundBy: 0).tap()
        pause(0.8)
        shot("send-in-plain")
        app.buttons["sendPage.send"].firstMatch.tap()
        pause(1.5)
        shot("send-in-plain-sent")
        // The bar's Messages button opens Messages.
        let button = app.buttons["bar.messages"].firstMatch
        XCTAssertTrue(button.waitFor(timeout: 10))
        button.tap()
        XCTAssertTrue(app.descendants(matching: .any)["messages"].firstMatch.waitFor(timeout: 10), "the bar's button opens Messages")
        pause(1.5)
        shot("messages-from-bar")
        app.terminate()
    }

    /// The engine's own preview through the adapter (`-PlainMessagesFixtures`).
    func testCapture5ServicePreview() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesFixtures", "-PlainMessagesOpen", "list", "-PlainNoLaunchSearch"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30))
        pause(2)
        shot("service-list")
        let row = onScreen(app.descendants(matching: .any).matching(identifier: "messages.row"))
        XCTAssertTrue(row.waitFor(timeout: 10), "the engine's conversations show")
        row.tap()
        let conversation = app.descendants(matching: .any)["chat.conversation"].firstMatch
        XCTAssertTrue(conversation.waitFor(timeout: 10))
        pause(2)
        shot("service-conversation")
        let field = app.textViews["chat.composer.field"].firstMatch
        field.tap()
        field.typeText("See you there")
        app.buttons["chat.composer.send"].firstMatch.tap()
        pause(1.5)
        shot("service-sent")
        app.terminate()
    }

    /// On the engine's preview, on someone else's recent message: never on one the report sheet
    /// could not send.
    func testCapture8ServiceMessageMenuReport() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesFixtures", "-PlainMessagesOpen", "list", "-PlainNoLaunchSearch"]
        app.launch()
        let row = onScreen(app.descendants(matching: .any).matching(identifier: "messages.row")
            .matching(NSPredicate(format: "label CONTAINS %@", "Ana")), timeout: 30)
        XCTAssertTrue(row.waitFor(timeout: 30), "Ana's conversation shows")
        row.tap()
        // The menu shows whole only with the keyboard down.
        if app.keyboards.firstMatch.waitFor(timeout: 2) {
            onScreen(app.descendants(matching: .any).matching(identifier: "chat.conversation")).swipeDown()
            _ = app.keyboards.firstMatch.waitForNonExistence(timeout: 3)
        }
        let bubble = onScreen(app.descendants(matching: .any).matching(identifier: "chat.bubble.theirs")
            .matching(NSPredicate(format: "label CONTAINS %@", "olive oil")))
        XCTAssertTrue(bubble.waitFor(timeout: 10), "Ana's last message")
        pause(1)
        bubble.press(forDuration: 0.6)
        XCTAssertTrue(app.buttons["menu.report"].firstMatch.waitFor(timeout: 5), "Report… on a message the sheet can send")
        pause(0.8)
        shot("service-message-menu-report")
        app.terminate()
    }

    /// On the engine's preview: Report and Block are there, and Block asks first.
    func testCapture7ServiceInfoSafety() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesFixtures", "-PlainMessagesOpen", "list", "-PlainNoLaunchSearch"]
        app.launch()
        let row = onScreen(app.descendants(matching: .any).matching(identifier: "messages.row"), timeout: 30)
        XCTAssertTrue(row.waitFor(timeout: 30), "the engine's conversations show")
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 10))
        pause(1.5)
        onScreen(app.descendants(matching: .any).matching(identifier: "chat.title")).tap()
        pause(1.2)
        // The sheet opens at its medium height: drag it up by its bar (no title at rest, the
        // middle of Done's line) to see every row.
        let done = app.buttons[L("Done")].firstMatch
        if done.waitFor(timeout: 5) {
            let window = app.windows.firstMatch.frame
            let from = app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: window.midX, dy: done.frame.midY))
            from.press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)))
            pause(1)
        }
        // Report and Block are in the bar's menu.
        let more = app.buttons["chat.info.more"].firstMatch
        if more.waitFor(timeout: 5) { more.tap() }
        XCTAssertTrue(app.buttons["chat.info.menu.block"].firstMatch.waitFor(timeout: 8), "Info has Block")
        XCTAssertTrue(app.buttons["chat.info.menu.report"].firstMatch.exists, "Info has Report")
        pause(0.8)
        shot("service-info-safety")
        app.buttons["chat.info.menu.block"].firstMatch.tap()
        pause(1.2)
        shot("service-info-block")
        app.terminate()
    }

    func testCapture6CardOpensAndBackReturns() throws {
        let app = launch(scenario: "standard", open: "conversation:3")
        let conversation = app.descendants(matching: .any)["chat.conversation"].firstMatch
        XCTAssertTrue(conversation.waitFor(timeout: 30))
        pause(2)
        // The card's own button: the list under the conversation also names Ivy Tran.
        let card = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Ivy Tran")).firstMatch
        XCTAssertTrue(card.waitFor(timeout: 5), "the card is on screen")
        card.tap()
        pause(1.5)
        shot("post-open")
        let back = app.buttons["back"].firstMatch
        XCTAssertTrue(back.waitFor(timeout: 10), "the post's tab has Back")
        // Beside the page (the side pane) the conversation stays where it is.
        let beside = app.descendants(matching: .any)["sidePane"].firstMatch.exists
        if !beside { XCTAssertFalse(conversation.isHittable, "the tab covers the conversation") }
        back.tap()
        pause(1.5)
        XCTAssertTrue(conversation.waitFor(timeout: 10) && conversation.isHittable, "Back returns to the conversation")
        shot("post-back")
        app.terminate()
    }

    /// `-PlainMessagesDesign delivery`: the server out of reach, a group the user was removed from
    /// with its notices, and drafts near and past the text limit.
    func testCapture7DeliveryStates() throws {
        let app = launch(scenario: "delivery", open: "list")
        XCTAssertTrue(app.descendants(matching: .any)["messages.banner"].firstMatch.waitFor(timeout: 30), "unreachable is said")
        pause(1.5)
        shot("delivery-list")
        let conversation = app.descendants(matching: .any)["chat.conversation"].firstMatch
        // Beside the page (a wide screen) the new tab's address field takes the focus first.
        let cancel = app.buttons[L("Cancel")].firstMatch
        if cancel.exists, cancel.isHittable {
            cancel.tap()
            pause(1)
        }
        for (name, title) in [("removed", "Book club"), ("near-limit", "Leo Park"), ("over-limit", "Dad")] {
            let row = app.descendants(matching: .any).matching(identifier: "messages.row")
                .matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
            for _ in 0..<4 where !row.isHittable {
                app.descendants(matching: .any)["messages.list"].firstMatch.swipeUp()
                pause(0.5)
            }
            XCTAssertTrue(row.waitFor(timeout: 10), title)
            row.tap()
            XCTAssertTrue(conversation.waitFor(timeout: 10), name)
            pause(1.5)
            if name != "removed" {
                // The field's end, where the count shows.
                app.textViews["chat.composer.field"].firstMatch.tap()
                pause(1.2)
                XCTAssertTrue(app.descendants(matching: .any)["chat.composer.countdown"].firstMatch.exists, "the count shows near the limit")
            }
            shot("delivery-\(name)")
            // Beside the list (a wide screen) there is no Back: the next row is right there.
            let back = app.buttons["chat.back"].firstMatch
            if back.exists, back.isHittable { back.tap() }
            pause(1)
        }
        app.terminate()
    }

    /// In the list, the chat's header, and its Info with the name large and the username under it.
    func testCapture9FriendName() throws {
        let app = launch(scenario: "standard", open: "list")
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30), "Messages opens on its list")
        pause(1.5)
        shot("friend-name-list")
        let ana = app.descendants(matching: .any)
            .matching(NSPredicate(format: "(identifier == 'messages.pinned' OR identifier == 'messages.row') AND label BEGINSWITH 'Ana Reyes'"))
        XCTAssertTrue(ana.firstMatch.waitFor(timeout: 10), "Ana's chat is listed by her name")
        onScreen(ana).tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 10))
        pause(1.5)
        shot("friend-name-header")
        onScreen(app.descendants(matching: .any).matching(identifier: "chat.title")).tap()
        // The header reads as one element: the name, then the username.
        let header = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Ana Reyes' AND label CONTAINS '@ana'")).firstMatch
        XCTAssertTrue(header.waitFor(timeout: 8), "Info names the person, the username under the name")
        pause(1)
        shot("friend-name-info")
        app.terminate()
    }

    /// "Not sent · Retry", then "Sending…" with its spinner the moment Retry is chosen, then, with
    /// the server out of reach, "Couldn't send · Try Again".
    func testCapture10Retry() throws {
        let app = launch(scenario: "delivery", open: "list")
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30))
        pause(1.5)
        let cancel = app.buttons[L("Cancel")].firstMatch
        if cancel.exists, cancel.isHittable {
            cancel.tap()
            pause(1)
        }
        let row = app.descendants(matching: .any).matching(identifier: "messages.row")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Dad")).firstMatch
        for _ in 0..<4 where !row.isHittable {
            app.descendants(matching: .any)["messages.list"].firstMatch.swipeUp()
            pause(0.5)
        }
        XCTAssertTrue(row.waitFor(timeout: 10), "Dad")
        row.tap()
        let bubble = app.descendants(matching: .any).matching(identifier: "chat.bubble.own")
            .matching(NSPredicate(format: "label CONTAINS %@", L("Not sent"))).firstMatch
        XCTAssertTrue(bubble.waitFor(timeout: 10), "the failed message")
        pause(1)
        shot("retry-not-sent")
        bubble.press(forDuration: 0.6)
        let retry = app.buttons[L("Retry")].firstMatch
        XCTAssertTrue(retry.waitFor(timeout: 5), "Retry in the menu")
        retry.tap()
        let sending = app.descendants(matching: .any).matching(identifier: "chat.bubble.own")
            .matching(NSPredicate(format: "label CONTAINS %@", L("Sending…"))).firstMatch
        XCTAssertTrue(sending.waitFor(timeout: 2), "Sending… at once")
        shot("retry-sending")
        let again = app.descendants(matching: .any).matching(identifier: "chat.bubble.own")
            .matching(NSPredicate(format: "label CONTAINS %@", L("Couldn't send"))).firstMatch
        XCTAssertTrue(again.waitFor(timeout: 10), "failed again says so")
        pause(0.5)
        shot("retry-failed-again")
        app.terminate()
    }

    /// The other person has not accepted: the header says so once, the request's link card went
    /// without its picture, and the text and the photo sent after it wait with the clock, "Sends
    /// when Gabriela accepts", never "Not sent". Her accept lets them go.
    func testCapture11PendingRequest() throws {
        let app = launch(scenario: "pending", open: "list")
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30))
        pause(1.5)
        let cancel = app.buttons[L("Cancel")].firstMatch
        if cancel.exists, cancel.isHittable {
            cancel.tap()
            pause(1)
        }
        let row = app.descendants(matching: .any).matching(identifier: "messages.row")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Gabriela")).firstMatch
        for _ in 0..<4 where !row.isHittable {
            app.descendants(matching: .any)["messages.list"].firstMatch.swipeUp()
            pause(0.5)
        }
        XCTAssertTrue(row.waitFor(timeout: 10), "Gabriela")
        row.tap()
        let title = app.descendants(matching: .any)["chat.title"].firstMatch
        XCTAssertTrue(title.waitFor(timeout: 10))
        XCTAssertTrue(title.label.contains(L("Hasn't accepted yet")), "the header says the request waits: \(title.label)")
        let own = app.descendants(matching: .any).matching(identifier: "chat.bubble.own")
        let held = own.matching(NSPredicate(format: "label CONTAINS %@", LF("Sends when %@ accepts", "Gabriela")))
        XCTAssertTrue(held.firstMatch.waitFor(timeout: 10), "what waits says so")
        XCTAssertEqual(held.count, 2, "the text and the photo both wait")
        XCTAssertEqual(own.matching(NSPredicate(format: "label CONTAINS %@", L("Not sent"))).count, 0, "nothing reads as failed")
        pause(1.5)
        shot("pending-request")

        // One more message waits too.
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 5))
        field.tap()
        field.typeText("accept")
        let send = app.buttons["chat.composer.send"].firstMatch
        XCTAssertTrue(send.waitFor(timeout: 5))
        send.tap()
        // A tap while the keyboard was still settling can miss on a slow simulator: once more.
        if !held.element(boundBy: 2).waitFor(timeout: 4), send.exists, send.isHittable { send.tap() }
        XCTAssertTrue(held.element(boundBy: 2).waitFor(timeout: 5), "a new message waits as well")
        shot("pending-request-sent")
        let delivered = own.matching(NSPredicate(format: "label CONTAINS %@", L("Delivered"))).firstMatch
        XCTAssertTrue(delivered.waitFor(timeout: 10), "accepted: what waited went")
        XCTAssertEqual(held.count, 0, "nothing waits any more")
        XCTAssertFalse(title.label.contains(L("Hasn't accepted yet")), "the header's line is gone: \(title.label)")
        pause(1)
        shot("pending-request-accepted")
        app.terminate()
    }

    /// A friend no phone of whose can take a message: the last text and the photo say "Waiting to send",
    /// so does the list, and nothing reads as failed. What waits can be edited and deleted.
    func testCapture13FriendAway() throws {
        let app = launch(scenario: "away", open: "list")
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30))
        pause(1.5)
        let cancel = app.buttons[L("Cancel")].firstMatch
        if cancel.exists, cancel.isHittable {
            cancel.tap()
            pause(1)
        }
        let row = app.descendants(matching: .any).matching(identifier: "messages.row")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Gabriela")).firstMatch
        for _ in 0..<4 where !row.isHittable {
            app.descendants(matching: .any)["messages.list"].firstMatch.swipeUp()
            pause(0.5)
        }
        XCTAssertTrue(row.waitFor(timeout: 10), "Gabriela")
        XCTAssertTrue(row.label.contains(L("Waiting to send")), "the list says it: \(row.label)")
        shot("friend-away-list")
        row.tap()
        let own = app.descendants(matching: .any).matching(identifier: "chat.bubble.own")
        let waiting = own.matching(NSPredicate(format: "label CONTAINS %@", L("Waiting to send")))
        XCTAssertTrue(waiting.firstMatch.waitFor(timeout: 10), "what waits says so")
        XCTAssertEqual(own.matching(NSPredicate(format: "label CONTAINS %@", L("Not sent"))).count, 0, "nothing reads as failed")
        pause(1.5)
        shot("friend-away")
        own.matching(NSPredicate(format: "label CONTAINS %@", "Call me when you land")).firstMatch.press(forDuration: 1)
        XCTAssertTrue(app.buttons[L("Edit")].firstMatch.waitFor(timeout: 5), "it can be edited")
        XCTAssertTrue(app.buttons[L("Delete")].firstMatch.exists, "and deleted")
        pause(1)
        shot("friend-away-menu")
        app.terminate()
    }

    /// A photo the server has held for long: the words in place of its bar, and its ×.
    func testCapture14UploadWaits() throws {
        let app = launch(scenario: "media", open: "conversation:0", extra: ["-PlainMessagesUploadWaits"])
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 30))
        let waiting = app.descendants(matching: .any).matching(identifier: "chat.bubble.own")
            .matching(NSPredicate(format: "label CONTAINS %@", L("Waiting to send")))
        XCTAssertTrue(waiting.firstMatch.waitFor(timeout: 10), "the photo says it")
        pause(1.5)
        shot("upload-waits")
        app.terminate()
    }

    /// "Sent" with its mark in a group, after "Edited" and in a DM.
    func testCaptureSentMark() throws {
        let arrived = NSPredicate(format: "label CONTAINS %@", L("Delivered"))
        for (scenario, index, name) in [("standard", 1, "group"), ("delivery", 7, "edited"), ("standard", 2, "dm")] {
            let app = launch(scenario: scenario, open: "conversation:\(index)")
            XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 30), name)
            let own = app.descendants(matching: .any).matching(identifier: "chat.bubble.own")
            XCTAssertTrue(own.matching(arrived).firstMatch.waitFor(timeout: 10), "\(name): the mark is spoken")
            pause(1.5)
            shot("sent-mark-\(name)")
            app.terminate()
        }
    }

    /// Sends the draft that waits in the field, for a recording (`--record`) of the mark that draws in. Nothing
    /// asks for the screen meanwhile: each look at it holds the app's main thread, and the stroke jumps.
    func testCaptureSentMarkComes() throws {
        let app = launch(scenario: "standard", open: "conversation:2")
        let send = app.buttons["chat.composer.send"].firstMatch
        XCTAssertTrue(send.waitFor(timeout: 30))
        pause(1.5)
        send.tap()
        pause(4)
        let sent = NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "home ok", L("Delivered"))
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "chat.bubble.own").matching(sent).firstMatch.exists)
        shot("sent-mark-after-send")
    }

    /// It offers Retry and Delete on the message.
    func testCapture12FailedTap() throws {
        let app = launch(scenario: "delivery", open: "list")
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30))
        pause(1.5)
        let cancel = app.buttons[L("Cancel")].firstMatch
        if cancel.exists, cancel.isHittable {
            cancel.tap()
            pause(1)
        }
        let row = app.descendants(matching: .any).matching(identifier: "messages.row")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Dad")).firstMatch
        for _ in 0..<4 where !row.isHittable {
            app.descendants(matching: .any)["messages.list"].firstMatch.swipeUp()
            pause(0.5)
        }
        XCTAssertTrue(row.waitFor(timeout: 10), "Dad")
        row.tap()
        let failed = app.descendants(matching: .any).matching(identifier: "chat.bubble.own")
            .matching(NSPredicate(format: "label CONTAINS %@", L("Not sent")))
        XCTAssertTrue(failed.firstMatch.waitFor(timeout: 10), "the failed message")
        let before = failed.count
        pause(1)
        // The bubble's text, away from its footer (whose Retry is one tap).
        failed.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.25)).tap()
        let retry = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", L("Retry"))).firstMatch
        let delete = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", L("Delete"))).firstMatch
        XCTAssertTrue(retry.waitFor(timeout: 5), "a tap offers Retry")
        XCTAssertTrue(delete.exists, "and Delete")
        pause(0.6)
        shot("failed-tap-menu")
        delete.tap()
        pause(1)
        XCTAssertEqual(failed.count, before - 1, "Delete takes the message away")
        app.terminate()
    }

    /// A verified friend's (the list's mark, the DM's card and waiting composer, Accept and the
    /// settled line with what waited, the same change in a group), and an unverified friend's,
    /// taken by itself with the quiet notice.
    func testCapture8KeyChange() throws {
        let app = launch(scenario: "keychange", open: "list")
        XCTAssertTrue(app.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30))
        pause(1.5)
        let cancel = app.buttons[L("Cancel")].firstMatch
        if cancel.exists, cancel.isHittable {
            cancel.tap()
            pause(1)
        }
        shot("keychange-list")
        let conversation = app.descendants(matching: .any)["chat.conversation"].firstMatch
        func open(_ title: String) {
            let row = app.descendants(matching: .any).matching(identifier: "messages.row")
                .matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
            for _ in 0..<4 where !row.isHittable {
                app.descendants(matching: .any)["messages.list"].firstMatch.swipeUp()
                pause(0.5)
            }
            XCTAssertTrue(row.waitFor(timeout: 10), title)
            row.tap()
            XCTAssertTrue(conversation.waitFor(timeout: 10), title)
            pause(1.5)
        }
        func back() {
            let back = app.buttons["chat.back"].firstMatch
            if back.exists, back.isHittable { back.tap() }
            pause(1)
        }
        open("Leo Park")
        let accept = app.buttons["chat.keyChange.accept"].firstMatch
        XCTAssertTrue(accept.waitFor(timeout: 5), "the row offers Accept")
        XCTAssertTrue(app.buttons["chat.keyChange.check"].firstMatch.exists, "and Check Code")
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertEqual(field.label, LF("Waiting for you to accept %@'s new key", "Leo Park"), "the composer says what sending waits for")
        shot("keychange-dm")
        accept.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat.keyChange.settled"].firstMatch.waitFor(timeout: 5), "the row settles")
        pause(1.2)
        XCTAssertFalse(app.buttons["chat.keyChange.accept"].firstMatch.exists)
        shot("keychange-dm-accepted")
        back()
        shot("keychange-list-accepted")
        open("Dad")
        XCTAssertTrue(app.descendants(matching: .any)["chat.keyChange.quiet"].firstMatch.waitFor(timeout: 5), "the quiet notice")
        XCTAssertTrue(app.buttons["chat.keyChange.quietCheck"].firstMatch.exists, "with Check Code")
        XCTAssertFalse(app.buttons["chat.keyChange.accept"].firstMatch.exists, "and nothing to accept")
        XCTAssertEqual(app.textViews["chat.composer.field"].firstMatch.label, L("Message"), "nothing waits")
        shot("keychange-quiet")
        back()
        app.terminate()

        // The group, fresh: Leo's change waits among the messages.
        let again = launch(scenario: "keychange", open: "list")
        XCTAssertTrue(again.descendants(matching: .any)["messages.list"].firstMatch.waitFor(timeout: 30))
        pause(1.5)
        let cancelAgain = again.buttons[L("Cancel")].firstMatch
        if cancelAgain.exists, cancelAgain.isHittable {
            cancelAgain.tap()
            pause(1)
        }
        // A pinned tile, or a row where the tiles give way (the largest text sizes).
        let group = again.descendants(matching: .any)
            .matching(NSPredicate(format: "(identifier == 'messages.pinned' OR identifier == 'messages.row') AND label BEGINSWITH 'Run club'"))
            .firstMatch
        XCTAssertTrue(group.waitFor(timeout: 10))
        group.tap()
        XCTAssertTrue(again.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 10))
        pause(1)
        let row = again.descendants(matching: .any)["chat.keyChange.text"].firstMatch
        let history = again.descendants(matching: .any)["chat.messages"].firstMatch
        for _ in 0..<4 where history.exists && !(row.exists && row.isHittable) {
            history.swipeDown()
            pause(0.6)
        }
        pause(1)
        shot("keychange-group")
        again.terminate()
    }

    // MARK: Pieces

    /// The copy of an element that is on screen: beside the page (the side pane) the full-screen
    /// Messages keeps a hidden copy of the same rows and controls.
    private func onScreen(_ query: XCUIElementQuery, timeout: TimeInterval = 10) -> XCUIElement {
        _ = query.firstMatch.waitFor(timeout: timeout)
        for _ in 0..<10 {
            if let element = query.allElementsBoundByIndex.first(where: { $0.isHittable }) { return element }
            pause(0.5)
        }
        return query.firstMatch
    }

    private func launch(scenario: String, open: String?, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", scenario] + extra
        if let open { app.launchArguments += ["-PlainMessagesOpen", open, "-PlainNoLaunchSearch"] }
        app.launch()
        return app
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
