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

    /// The tabs dragged up to the top of Info, so the gallery's first rows are on screen: on an
    /// iPhone Info opens with the tabs low (the header grew with the group's Add Photo, dev
    /// 2026-12-11), and a row below them was not there to find (tier 1 at da39565f5). Dragged
    /// from just above the tabs and held at the end, so the list moves by the drag and no more.
    private func raiseTabs(_ app: XCUIApplication) {
        let tabs = app.segmentedControls["chat.gallery.tabs"].firstMatch
        let list = app.descendants(matching: .any)["chat.info.list"].firstMatch
        guard tabs.waitFor(timeout: 5), list.exists else { return }
        let from = tabs.frame.minY - list.frame.minY - 24
        let to: CGFloat = 40
        guard from - to > 40 else { return }
        let origin = list.coordinate(withNormalizedOffset: .zero)
        origin.withOffset(CGVector(dx: 40, dy: from))
            .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: 40, dy: to)), withVelocity: .slow, thenHoldForDuration: 0.4)
        pause(0.6)
    }

    /// A tile with no pin whose whole frame is inside Info's list.
    private func unpinnedTile(_ app: XCUIApplication) -> XCUIElement? {
        let area = app.descendants(matching: .any)["chat.info.list"].firstMatch.frame
        return tiles(app).allElementsBoundByIndex.first {
            $0.isHittable && ($0.value as? String ?? "").isEmpty && area.contains($0.frame)
        }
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
        raiseTabs(app)
        // The first tiles are the pinned ones; a tile further down is not.
        let tile = try XCTUnwrap(unpinnedTile(app), "an unpinned tile on screen")
        let label = tile.label
        tile.press(forDuration: 0.8)
        let pin = app.buttons["chat.gallery.pin"].firstMatch
        XCTAssertTrue(pin.waitFor(timeout: 5), "the menu offers Pin")
        XCTAssertTrue(app.buttons["chat.gallery.showInChat"].firstMatch.exists, "and Show in Chat")
        XCTAssertFalse(app.buttons["Delete"].exists, "no plain Delete: the delivered item offers Delete for Me")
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

    /// Delete for Me on a tile (owner, 2026-12-11): last in the hold menu, red; the tile leaves
    /// the gallery. Ivy's chat has two videos: the one that is here goes, the other stays.
    func testDeleteForMeTakesATileAway() throws {
        let app = launch("media")
        openInfo(app)
        raiseTabs(app)
        let videos = tiles(app).matching(NSPredicate(format: "label BEGINSWITH %@", "Video"))
        let ready = NSPredicate { _, _ in videos.count == 2 }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: ready, object: nil)], timeout: 10), .completed, "both videos are listed")
        let tile = try XCTUnwrap(videos.allElementsBoundByIndex.first { $0.isHittable && ($0.value as? String ?? "").isEmpty }, "the video that is here")
        tile.press(forDuration: 0.8)
        let delete = app.buttons["chat.gallery.deleteForMe"].firstMatch
        XCTAssertTrue(delete.waitFor(timeout: 5), "the menu offers Delete for Me")
        XCTAssertFalse(app.buttons["Undo Send"].exists, "someone else's item has no Undo Send")
        delete.tap()
        // The one left is the other video, still on the server: the held one went.
        let one = NSPredicate { _, _ in videos.count == 1 && (videos.firstMatch.value as? String ?? "").contains("Tap to load") }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: one, object: nil)], timeout: 5), .completed, "the held tile leaves the gallery, the other stays")
        XCTAssertTrue(app.segmentedControls["chat.gallery.tabs"].exists, "Info stays open")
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
        XCTAssertTrue(
            first.label == label && (first.value as? String ?? "").contains("Pinned"),
            "the pinned link shows first with its pin mark (label: \(first.label), value: \(first.value as? String ?? ""))"
        )
    }

    /// Files pin too: hold a file, Pin, and it shows first with the pin's mark; Unpin puts it
    /// back (the owner asked for pins in every tab; independent review 7).
    func testPinAFileShowsItFirst() throws {
        let app = launch()
        openInfo(app)
        pick(app, "Files")
        let files = app.descendants(matching: .any).matching(identifier: "chat.gallery.file")
        XCTAssertTrue(files.firstMatch.waitFor(timeout: 10), "files show")
        let row = try XCTUnwrap(files.allElementsBoundByIndex.first { $0.isHittable && ($0.value as? String ?? "").isEmpty }, "an unpinned file on screen")
        let label = row.label
        row.press(forDuration: 0.8)
        let pin = app.buttons["chat.gallery.pin"].firstMatch
        XCTAssertTrue(pin.waitFor(timeout: 5), "the menu offers Pin")
        pin.tap()
        let first = files.firstMatch
        let pinned = NSPredicate { _, _ in first.label == label && (first.value as? String ?? "").contains("Pinned") }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: pinned, object: nil)], timeout: 5), .completed, "the pinned file shows first")
        first.press(forDuration: 0.8)
        let unpin = app.buttons["chat.gallery.unpin"].firstMatch
        XCTAssertTrue(unpin.waitFor(timeout: 5), "the menu offers Unpin")
        unpin.tap()
        let back = NSPredicate { _, _ in !files.allElementsBoundByIndex.contains { $0.label == label && ($0.value as? String ?? "").contains("Pinned") } }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: back, object: nil)], timeout: 5), .completed, "unpinned, it loses the mark")
    }

    /// Show in Chat closes Info and the chat goes to the message: an older one, not loaded in the
    /// chat yet (its history paged, as the store's is), is paged in and comes on screen (review
    /// indep-8).
    func testShowInChatClosesInfo() throws {
        let app = launch("media", extra: ["-PlainMessagesPaged", "6"])
        // Ivy's oldest file, pages above the chat's end where it opens.
        let bubble = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Trail map.pdf")).firstMatch
        XCTAssertFalse(bubble.exists, "the file's message is not loaded in the chat")
        showInChat(app, "Trail map.pdf")
        XCTAssertTrue(app.descendants(matching: .any)["chat.messages"].firstMatch.exists, "the chat shows")
        let there = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in bubble.exists && bubble.isHittable }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [there], timeout: 10), .completed, "the chat paged in the file's message and went to it")
    }

    /// A hidden item Show All showed in the gallery stays shown through Show in Chat, when its
    /// message has to be paged into the chat first: the grant passes from the gallery to the
    /// history (review indep-8).
    func testShowInChatKeepsAShownHiddenItemShown() throws {
        let app = launch("hidden", extra: ["-PlainMessagesPaged", "6", "-PlainPrivateLock", "faceID", "-PlainPrivateLockAnswer", "unlock"])
        let bubble = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Trail map.pdf")).firstMatch
        XCTAssertFalse(bubble.exists, "the file's message is not loaded in the chat")
        openInfo(app)
        pick(app, "Files")
        let showAll = app.buttons["chat.gallery.showAll"].firstMatch
        XCTAssertTrue(showAll.waitFor(timeout: 5), "Hide Media covers the files")
        showAll.tap()
        showInChat(app, "Trail map.pdf", opened: true)
        // Shown, not a cover: the bubble's own name is there to read.
        let there = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in bubble.exists && bubble.isHittable }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [there], timeout: 10), .completed, "the file's message is paged in and shows, uncovered")
        XCTAssertEqual(
            app.descendants(matching: .any).matching(identifier: "chat.cover").matching(NSPredicate(format: "label CONTAINS %@", "Trail map")).count, 0,
            "no cover for it"
        )
    }

    /// The file's row in Files (Info open), its menu's Show in Chat; Info closes.
    private func showInChat(_ app: XCUIApplication, _ name: String, opened: Bool = false) {
        if !opened {
            openInfo(app)
            pick(app, "Files")
        }
        // Info opens with the tabs low; with Show All's row above the files the file's row is
        // below the sheet's edge (tier1-m: the press missed it and no menu came).
        raiseTabs(app)
        let row = app.descendants(matching: .any).matching(identifier: "chat.gallery.file")
            .matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        XCTAssertTrue(row.waitFor(timeout: 10), "the file is listed")
        XCTAssertTrue(row.isHittable, "the file's row is on screen")
        row.press(forDuration: 0.8)
        let show = app.buttons["chat.gallery.showInChat"].firstMatch
        XCTAssertTrue(show.waitFor(timeout: 5), "the menu offers Show in Chat")
        show.tap()
        XCTAssertTrue(app.segmentedControls["chat.gallery.tabs"].waitForNonExistence(timeout: 5), "Info closes")
    }

    /// A file's row opens it in Quick Look over Info; Done comes back to Info.
    func testAFileOpensQuickLook() throws {
        let app = launch("media")
        openInfo(app)
        pick(app, "Files")
        raiseTabs(app)
        let row = app.descendants(matching: .any).matching(identifier: "chat.gallery.file")
            .matching(NSPredicate(format: "label CONTAINS %@", "Trail map.pdf")).firstMatch
        XCTAssertTrue(row.waitFor(timeout: 10), "the file is listed")
        let title = app.navigationBars.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Trail map")).firstMatch
        let quickLook = app.descendants(matching: .any)["QLPreviewControllerView"].firstMatch
        // The made-up document is written to disk just after launch: until it is there the row
        // has no file to open, so a tap that opened nothing is tried again (three at most). A
        // Quick Look slow to come is waited for, never tapped through (tier1-m: the second tap
        // looked for the row under Quick Look).
        for _ in 0..<3 where !quickLook.exists {
            row.tap()
            _ = quickLook.waitFor(timeout: 10)
        }
        XCTAssertTrue(title.waitFor(timeout: 10), "Quick Look shows the file")
        // iOS 27's Quick Look closes with a glyph button ("close"), not a "Done" word (tier 1 at
        // da39565f5): found by its identifier, or either label.
        app.navigationBars.buttons.matching(NSPredicate(
            format: "identifier == 'QLOverlayDoneButtonAccessibilityIdentifier' OR label == 'Done' OR label == 'close'"
        )).firstMatch.tap()
        XCTAssertTrue(title.waitForNonExistence(timeout: 5), "Quick Look closes")
        XCTAssertTrue(app.segmentedControls["chat.gallery.tabs"].firstMatch.exists, "Info is still there")
    }

    /// A plain address opens in a tab, as its tap in the bubble does: Messages closes and the
    /// address bar has the site.
    func testALinkOpensATab() throws {
        let app = launch()
        openInfo(app)
        pick(app, "Links")
        // Info opens with the tabs low (the group's Add Photo): the rows are below the sheet's
        // edge until the tabs are raised (tier1-m).
        raiseTabs(app)
        let row = app.descendants(matching: .any).matching(identifier: "chat.gallery.link")
            .matching(NSPredicate(format: "label CONTAINS %@", "alltrails.com")).firstMatch
        XCTAssertTrue(row.waitFor(timeout: 10), "the chat's address is listed")
        row.tap()
        XCTAssertTrue(app.segmentedControls["chat.gallery.tabs"].waitForNonExistence(timeout: 5), "Info closes")
        let pill = app.descendants(matching: .any)["addressPill"].firstMatch
        XCTAssertTrue(pill.waitFor(timeout: 10), "a tab shows")
        let end = Date().addingTimeInterval(10)
        func says() -> String { pill.label + " " + (pill.value as? String ?? "") }
        while !says().contains("alltrails.com"), Date() < end { pause(0.2) }
        XCTAssertTrue(says().contains("alltrails.com"), "the tab has the address: \(says())")
    }

    /// A post card's row opens Post View over the chat, as the card's tap does.
    func testACardOpensPostView() throws {
        let app = launch()
        openInfo(app)
        pick(app, "Links")
        raiseTabs(app)
        let row = app.descendants(matching: .any).matching(identifier: "chat.gallery.link")
            .matching(NSPredicate(format: "label CONTAINS %@", "Building a cabin")).firstMatch
        XCTAssertTrue(row.waitFor(timeout: 10), "the chat's card is listed")
        row.tap()
        XCTAssertTrue(app.segmentedControls["chat.gallery.tabs"].waitForNonExistence(timeout: 5), "Info closes")
        XCTAssertTrue(app.descendants(matching: .any)["postViewer"].firstMatch.waitFor(timeout: 10), "Post View opens")
    }

    /// A pin outlives a relaunch (the test store on disk keeps the made-up pins).
    func testAPinSurvivesARelaunch() throws {
        let keep = ["-PlainTestStore", "-PlainMessagesKeepPins"]
        var app = launch(extra: keep + ["-PlainResetStore"])
        openInfo(app)
        XCTAssertTrue(tiles(app).firstMatch.waitFor(timeout: 10))
        raiseTabs(app)
        let tile = try XCTUnwrap(unpinnedTile(app), "an unpinned tile on screen")
        let label = tile.label
        tile.press(forDuration: 0.8)
        let pin = app.buttons["chat.gallery.pin"].firstMatch
        XCTAssertTrue(pin.waitFor(timeout: 5), "the menu offers Pin")
        pin.tap()
        let end = Date().addingTimeInterval(5)
        while !(tiles(app).firstMatch.label == label), Date() < end { pause(0.2) }
        XCTAssertEqual(tiles(app).firstMatch.label, label, "pinned, it shows first")
        app.terminate()
        app = launch(extra: keep)
        openInfo(app)
        let first = tiles(app).firstMatch
        XCTAssertTrue(first.waitFor(timeout: 10))
        XCTAssertEqual(first.label, label, "after a relaunch the pin still shows first")
        XCTAssertTrue((first.value as? String ?? "").contains("Pinned"), "with the pin's mark")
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
