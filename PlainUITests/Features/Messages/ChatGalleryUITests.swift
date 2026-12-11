#if DEBUG
import XCTest

/// A chat's gallery in its Info (docs/research/chat-gallery-design.md) on the made-up data:
/// `-PlainMessagesDesign gallery` (Trail Crew, a group of six with 3,000 items, first in the list;
/// Ivy's and Sam's chats from the media world) and `hidden` (Ivy's chat hides its media).
@MainActor
final class ChatGalleryUITests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    private func launch(_ scenario: String = "gallery", extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", scenario, "-PlainMessagesOpen", "conversation:0"] + extra
        app.launch()
        let cancel = app.buttons["search.cancel"].firstMatch
        if cancel.waitFor(timeout: 3), cancel.isHittable { cancel.tap() }
        XCTAssertTrue(app.descendants(matching: .any)["chat.messages"].firstMatch.waitFor(timeout: 30), "the conversation opens")
        return app
    }

    /// The header's name opens Info, with the tabs and a row of tiles at its first height.
    private func openInfo(_ app: XCUIApplication) {
        let title = app.descendants(matching: .any).matching(identifier: "chat.title").firstMatch
        XCTAssertTrue(title.waitFor(timeout: 10))
        title.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat.gallery.tabs"].firstMatch.waitFor(timeout: 10), "Info shows the gallery's tabs")
    }

    private func tiles(_ app: XCUIApplication) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(identifier: "chat.gallery.tile")
    }

    private func pick(_ app: XCUIApplication, _ name: String) {
        let tabs = app.segmentedControls["chat.gallery.tabs"].firstMatch
        XCTAssertTrue(tabs.waitFor(timeout: 5))
        tabs.buttons[name].tap()
    }

    /// Media, Links and Files each show the chat's items; the first row of tiles is on screen at
    /// Info's first height, and Report and Leave are in the bar's menu.
    func testTheGroupsInfoShowsItsThreeTabs() throws {
        let app = launch()
        openInfo(app)
        XCTAssertTrue(tiles(app).firstMatch.waitFor(timeout: 10), "photos and videos show")
        XCTAssertTrue(tiles(app).firstMatch.isHittable, "a row of tiles at the first height")
        XCTAssertTrue(app.descendants(matching: .any)["chat.info.members"].firstMatch.exists, "a group's members are one row")
        XCTAssertFalse(app.staticTexts["Photos, videos, files and links in this chat stay covered until you show them."].exists, "no line under Hide Media")
        pick(app, "Links")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "chat.gallery.link").firstMatch.waitFor(timeout: 10), "links show")
        pick(app, "Files")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "chat.gallery.file").firstMatch.waitFor(timeout: 10), "files show")
        pick(app, "Media")
        XCTAssertTrue(tiles(app).firstMatch.waitFor(timeout: 5))
        let more = app.buttons["chat.info.more"].firstMatch
        XCTAssertTrue(more.waitFor(timeout: 5), "the bar has its menu")
        more.tap()
        XCTAssertTrue(app.buttons["Leave Group"].firstMatch.waitFor(timeout: 5), "Leave Group is in the menu")
    }

    /// The members row opens every member.
    func testTheMembersRowOpensTheList() throws {
        let app = launch()
        openInfo(app)
        app.descendants(matching: .any)["chat.info.members"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Noor Haddad"].firstMatch.waitFor(timeout: 5), "every member is listed")
        XCTAssertTrue(app.buttons["chat.info.add"].firstMatch.exists, "the admin can add people")
    }

    /// Hold a tile, Pin: it shows first, with the pin's mark; Unpin takes it back.
    func testPinShowsAnItemFirst() throws {
        let app = launch()
        openInfo(app)
        XCTAssertTrue(tiles(app).firstMatch.waitFor(timeout: 10))
        // The first tiles are the pinned ones; a tile further down is not.
        let candidates = tiles(app).allElementsBoundByIndex.filter { $0.isHittable && ($0.value as? String ?? "").isEmpty }
        let tile = try XCTUnwrap(candidates.first, "an unpinned tile on screen")
        let label = tile.label
        tile.press(forDuration: 0.8)
        let pin = app.buttons["chat.gallery.pin"].firstMatch
        XCTAssertTrue(pin.waitFor(timeout: 5), "the menu offers Pin")
        XCTAssertTrue(app.buttons["chat.gallery.showInChat"].firstMatch.exists, "and Show in Chat")
        XCTAssertFalse(app.buttons["Delete"].exists, "no Delete (the chat's menu has none)")
        pin.tap()
        let first = tiles(app).firstMatch
        let end = Date().addingTimeInterval(5)
        while !(first.label == label && (first.value as? String ?? "").contains("Pinned")), Date() < end { pause(0.2) }
        XCTAssertEqual(first.label, label, "the pinned item shows first")
        XCTAssertTrue((first.value as? String ?? "").contains("Pinned"))
        first.press(forDuration: 0.8)
        let unpin = app.buttons["chat.gallery.unpin"].firstMatch
        XCTAssertTrue(unpin.waitFor(timeout: 5))
        unpin.tap()
        pause(1)
        XCTAssertNotEqual(tiles(app).firstMatch.label, label, "unpinned, it goes back to its month")
    }

    /// Links pin too: hold a link, Pin, and it shows first with the pin's mark.
    func testPinALinkShowsItFirst() throws {
        let app = launch()
        openInfo(app)
        pick(app, "Links")
        let links = app.descendants(matching: .any).matching(identifier: "chat.gallery.link")
        XCTAssertTrue(links.firstMatch.waitFor(timeout: 10), "links show")
        let row = try XCTUnwrap(links.allElementsBoundByIndex.first { $0.isHittable && ($0.value as? String ?? "").isEmpty }, "an unpinned link on screen")
        let label = row.label
        row.press(forDuration: 0.8)
        let pin = app.buttons["chat.gallery.pin"].firstMatch
        XCTAssertTrue(pin.waitFor(timeout: 5), "the menu offers Pin")
        pin.tap()
        let first = links.firstMatch
        let end = Date().addingTimeInterval(5)
        while !(first.label == label && (first.value as? String ?? "").contains("Pinned")), Date() < end { pause(0.2) }
        XCTAssertEqual(first.label, label, "the pinned link shows first")
    }

    /// Show in Chat closes Info and the chat shows the message.
    func testShowInChatClosesInfo() throws {
        let app = launch("media")
        openInfo(app)
        let tile = tiles(app).firstMatch
        XCTAssertTrue(tile.waitFor(timeout: 10))
        tile.press(forDuration: 0.8)
        let show = app.buttons["chat.gallery.showInChat"].firstMatch
        XCTAssertTrue(show.waitFor(timeout: 5))
        show.tap()
        XCTAssertTrue(app.segmentedControls["chat.gallery.tabs"].waitForNonExistence(timeout: 5), "Info closes")
        XCTAssertTrue(app.descendants(matching: .any)["chat.messages"].firstMatch.exists, "the chat shows")
    }

    /// A tile opens the viewer over Info.
    func testATileOpensTheViewer() throws {
        let app = launch("media")
        openInfo(app)
        let tile = tiles(app).firstMatch
        XCTAssertTrue(tile.waitFor(timeout: 10))
        pause(1.5)
        tile.tap()
        XCTAssertTrue(app.descendants(matching: .any)["viewer"].firstMatch.waitFor(timeout: 5), "the viewer opens")
        app.buttons["viewer.close"].firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["viewer"].firstMatch.waitForNonExistence(timeout: 5))
    }

    /// A Hide Media chat's gallery is one cover with Show All, on every tab; Show All asks, then shows.
    func testHideMediaCoversTheGalleryUntilShowAll() throws {
        let app = launch("hidden", extra: ["-PlainPrivateLock", "faceID", "-PlainPrivateLockAnswer", "unlock"])
        openInfo(app)
        let cover = app.descendants(matching: .any)["chat.gallery.cover"].firstMatch
        XCTAssertTrue(cover.waitFor(timeout: 5), "the gallery is covered")
        XCTAssertFalse(tiles(app).firstMatch.exists, "no tile behind the cover")
        pick(app, "Links")
        XCTAssertTrue(cover.waitFor(timeout: 5), "Links is covered too")
        XCTAssertFalse(app.descendants(matching: .any)["chat.gallery.empty"].exists, "an empty tab does not say so")
        pick(app, "Media")
        app.buttons["chat.gallery.showAll"].firstMatch.tap()
        XCTAssertTrue(tiles(app).firstMatch.waitFor(timeout: 8), "Show All shows the gallery")
    }
}
#endif
