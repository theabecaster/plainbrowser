#if DEBUG
import XCTest

/// Report… and Block wherever someone else's content shows (App Review 1.2, ugc-report-block): a
/// group member's row in Info's member list, someone else's row in the who-reacted card, and a
/// person listed under People Nearby. Messages through the app's own model and the engine's
/// preview (`-PlainMessagesFixtures`, Debug builds only): the group "Saturday hike", where Dario
/// asked "Who has the map?" and put ❤️ on Eli's "Count me in". People Nearby on the Passport's
/// scripted radio (`-PlainPassport nearby-found`).
@MainActor
final class SafetyMenusTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    /// A member's row, held: Report… opens the report sheet on their latest message in the group;
    /// Block asks first.
    func testAGroupMembersRowOffersReportAndBlock() throws {
        let app = launchHike()
        let title = app.descendants(matching: .any).matching(identifier: "chat.title").firstMatch
        XCTAssertTrue(title.waitFor(timeout: 10))
        title.tap()
        let members = app.descendants(matching: .any)["chat.info.members"].firstMatch
        XCTAssertTrue(members.waitFor(timeout: 10), "Info lists the members as one row")
        members.tap()
        // His row in the member list (the chat behind the sheet names him too).
        // Only his row has his handle with his name; the bubbles name him alone.
        let dario = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@", "Dario", "@dario")).firstMatch
        XCTAssertTrue(dario.waitFor(timeout: 10), "Dario is a member")

        dario.press(forDuration: 1)
        let report = app.buttons["chat.member.menu.report"].firstMatch
        XCTAssertTrue(report.waitFor(timeout: 5), "the member's menu has Report…")
        XCTAssertTrue(app.buttons["chat.member.menu.block"].firstMatch.exists, "and Block")
        shot("member-menu")
        report.tap()
        let chosen = app.descendants(matching: .any).matching(identifier: "report.message")
            .matching(NSPredicate(format: "label CONTAINS %@", "Who has the map?")).firstMatch
        XCTAssertTrue(chosen.waitFor(timeout: 10), "the report sends Dario's message in the group")
        shot("member-report")
        cancelReport(app)

        XCTAssertTrue(dario.waitFor(timeout: 5))
        dario.press(forDuration: 1)
        let block = app.buttons["chat.member.menu.block"].firstMatch
        XCTAssertTrue(block.waitFor(timeout: 5))
        block.tap()
        XCTAssertTrue(app.alerts.firstMatch.waitFor(timeout: 5), "Block asks first")
        XCTAssertTrue(app.alerts.buttons["Block"].firstMatch.exists)
        shot("member-block")
        app.alerts.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(app.alerts.firstMatch.waitForAbsence(timeout: 5))
    }

    /// Someone else's row in the who-reacted card, tapped: Report… sends the reaction, its emoji
    /// the words; Block asks first. The user's own row still takes theirs back (not tested here).
    func testSomeoneElsesReactionOffersReportAndBlock() throws {
        let app = launchHike()
        let row = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'chat.bubble' AND label CONTAINS %@", "Count me in")
        ).firstMatch
        XCTAssertTrue(row.waitFor(timeout: 10), "Eli's message")
        XCTAssertTrue(row.waitForStableFrame(timeout: 5))
        let card = app.descendants(matching: .any)["chat.reactions"].firstMatch
        XCTAssertTrue(tapPill(of: row, until: card), "a tap on the reactions opens the card")
        let dario = app.descendants(matching: .any).matching(identifier: "chat.reactions.row")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Dario")).firstMatch
        XCTAssertTrue(dario.waitFor(timeout: 5), "Dario's ❤️ row")
        dario.tap()
        let report = app.buttons["menu.report"].firstMatch
        XCTAssertTrue(report.waitFor(timeout: 5), "his row's menu has Report…")
        XCTAssertTrue(app.buttons["menu.block"].firstMatch.exists, "and Block")
        shot("reaction-menu")
        report.tap()
        let chosen = app.descendants(matching: .any).matching(identifier: "report.message")
            .matching(NSPredicate(format: "label CONTAINS %@", "❤️")).firstMatch
        XCTAssertTrue(chosen.waitFor(timeout: 10), "the report sends the reaction, its emoji the content")
        shot("reaction-report")
        cancelReport(app)

        if !card.exists { XCTAssertTrue(tapPill(of: row, until: card)) }
        XCTAssertTrue(dario.waitFor(timeout: 5))
        dario.tap()
        let block = app.buttons["menu.block"].firstMatch
        XCTAssertTrue(block.waitFor(timeout: 5))
        block.tap()
        XCTAssertTrue(app.alerts.firstMatch.waitFor(timeout: 5), "Block asks first")
        shot("reaction-block")
        app.alerts.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(app.alerts.firstMatch.waitForAbsence(timeout: 5))
    }

    /// Someone listed under People Nearby: the row's ••• has Report… and Block; Report… sends their
    /// profile, with no message needed.
    func testAPersonNearbyOffersReportAndBlock() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainPassport", "nearby-found"]
        app.launch()
        let person = app.descendants(matching: .any).matching(identifier: "addFriends.nearbyPerson").firstMatch
        // The sheet's list is lazy: People Nearby sits under the requests, so drag the sheet's own
        // list up from below its field (the browser behind has lists of its own).
        let field = app.descendants(matching: .any)["addFriends.field"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 15), "Add Friends is open")
        for _ in 0..<6 where !(person.exists && person.isHittable) {
            _ = person.waitFor(timeout: 3)
            if !(person.exists && person.isHittable) {
                let start = field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).withOffset(CGVector(dx: 0, dy: 260))
                start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -220)))
            }
        }
        XCTAssertTrue(person.waitFor(timeout: 15), "someone is listed nearby")
        let more = person.descendants(matching: .any)["addFriends.personMore"].firstMatch
        XCTAssertTrue(more.waitFor(timeout: 5), "the row has its •••")
        more.tap()
        XCTAssertTrue(app.buttons["addFriends.personReport"].firstMatch.waitFor(timeout: 5), "Report…")
        XCTAssertTrue(app.buttons["addFriends.personBlock"].firstMatch.exists, "and Block")
        shot("nearby-menu")
        // A stranger with no conversation: the report sends what the row showed (report-gaps).
        app.buttons["addFriends.personReport"].firstMatch.tap()
        let profile = app.descendants(matching: .any)["report.profile"].firstMatch
        XCTAssertTrue(profile.waitFor(timeout: 10), "the report lists the person's profile")
        XCTAssertFalse(app.staticTexts["No messages to report."].exists, "never the empty sheet")
        let send = app.buttons["report.send"].firstMatch
        XCTAssertTrue(send.exists && !send.isEnabled, "Send waits for a reason")
        app.descendants(matching: .any)["report.category.4"].firstMatch.tap()
        XCTAssertTrue(send.isEnabled, "a reason is all a profile report needs")
        shot("nearby-report")
        cancelReport(app)
    }

    // MARK: Pieces

    private func launchHike() -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesFixtures", "-PlainMessagesOpen", "list", "-PlainNoLaunchSearch"]
        app.launch()
        let list = app.descendants(matching: .any)["messages.list"].firstMatch
        XCTAssertTrue(list.waitFor(timeout: 30), "Messages' list")
        let match = NSPredicate(format: "label BEGINSWITH %@", "Saturday hike")
        let row = app.descendants(matching: .any).matching(identifier: "messages.row").matching(match).firstMatch
        for _ in 0..<4 where !(row.exists && row.isHittable) {
            list.swipeUp()
            pause(0.5)
        }
        XCTAssertTrue(row.waitFor(timeout: 10), "Saturday hike is listed")
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat.conversation"].firstMatch.waitFor(timeout: 10))
        // The menus show whole only with the keyboard down.
        if app.keyboards.firstMatch.waitFor(timeout: 2) {
            app.descendants(matching: .any).matching(identifier: "chat.conversation").firstMatch.swipeDown()
            _ = app.keyboards.firstMatch.waitForAbsence(timeout: 3)
        }
        return app
    }

    private func cancelReport(_ app: XCUIApplication) {
        let sheet = app.descendants(matching: .any)["reportSheet"].firstMatch
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(sheet.waitForAbsence(timeout: 5), "Cancel closes the report")
    }

    /// The pill sits on the bubble's lower edge: taps along it until the card shows (the card
    /// waits for its people, read off the main thread).
    private func tapPill(of row: XCUIElement, until card: XCUIElement) -> Bool {
        let frame = row.frame
        for dy in [frame.height - 10, frame.height - 6] {
            var x: CGFloat = 60
            while x < frame.width - 16 {
                row.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: dy)).tap()
                if card.waitFor(timeout: 2) { return true }
                x += 20
            }
        }
        return false
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
#endif
