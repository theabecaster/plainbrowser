#if canImport(UIKit)
import DesignSystem
import Foundation
import Testing
import UIKit
@testable import FeatureUI

/// The pinned chats in the account's order, and moving one (owner, 2026-12-18: "Pinned chats
/// should be draggable when held for a while"): the grid's places, the order it shows, and
/// VoiceOver's Move Before and Move After.
@MainActor
@Suite struct PinnedReorderTests {
    private static let noon = Date(timeIntervalSince1970: 1_796_472_000)

    private static func row(_ number: Int, at minutes: Double, pinned: Bool = false, order: Int? = nil) -> ChatSummary {
        var row = ChatSummary(
            id: MessagesFixtureModel.id(900 + number), title: "c\(number) Person", isGroup: false, people: [], preview: "",
            date: noon.addingTimeInterval(minutes * 60), isPinned: pinned
        )
        row.pinOrder = order
        return row
    }

    private static func ids(_ rows: [ChatSummary]) -> [Int] {
        rows.map { row in Int(row.title.dropFirst().prefix { $0.isNumber })! }
    }

    /// The pinned follow the account's order, not their activity; a model with no order keeps the
    /// list's (the made-up chats before any move).
    @Test func thePinnedFollowTheirOrder() {
        let rows = [Self.row(1, at: 50, pinned: true, order: 2), Self.row(2, at: 40, pinned: true, order: 0), Self.row(3, at: 30),
                    Self.row(4, at: 20, pinned: true, order: 1)]
        #expect(Self.ids(ConversationListViewController.pinnedInOrder(rows)) == [2, 4, 1])
        let unordered = [Self.row(1, at: 50, pinned: true), Self.row(2, at: 40), Self.row(3, at: 30, pinned: true)]
        #expect(Self.ids(ConversationListViewController.pinnedInOrder(unordered)) == [1, 3])
        // As rows (the accessibility sizes), the pinned lead in their order, then newest first.
        #expect(Self.ids(ConversationListViewController.ordered(rows, engineOrder: rows.map(\.id))) == [2, 4, 1, 3])
    }

    /// Three to a row, each a third of the width and as tall as a tile; a short last row sits
    /// centered; the place nearest a point is the one under it.
    @Test func theGridsPlaces() {
        let grid = PinnedGrid(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        let rows = (0..<5).map { Self.row(20 + $0, at: Double($0), pinned: true) }
        for row in rows {
            let tile = PinnedTile()
            tile.bind(row, open: { _ in }, menu: { _ in nil })
            grid.tiles[row.id] = tile
            grid.addSubview(tile)
        }
        grid.order = rows.map(\.id)
        grid.layoutIfNeeded()
        let height = grid.rowHeight
        #expect(height > 60, "a tile is its face and its name: \(height)")
        let frames = (0..<5).map { grid.frame(at: $0, count: 5) }
        #expect(frames[0].minX == 0 && abs(frames[2].maxX - 300) < 0.5 && abs(frames[0].width - 100) < 0.5)
        #expect(frames[3].minY >= frames[0].maxY, "the fourth starts the second row, below the first")
        #expect(abs(frames[3].minX - 50) < 0.5 && abs(frames[4].maxX - 250) < 0.5, "a short row is centered")
        #expect(abs(grid.intrinsicContentSize.height - (2 * height + Spacing.m)) < 0.5)
        #expect(grid.tiles[rows[4].id]?.center == CGPoint(x: frames[4].midX, y: frames[4].midY), "laid out at its place")
        #expect(grid.slot(nearest: CGPoint(x: frames[4].midX, y: frames[4].midY)) == 4)
        #expect(grid.slot(nearest: CGPoint(x: 299, y: 0)) == 2)
        #expect(PinnedGrid.moving(rows[0].id, by: -1, in: grid.order) == nil)
        #expect(PinnedGrid.moving(rows[0].id, by: 1, in: grid.order) == [rows[1].id, rows[0].id] + rows[2...].map(\.id))
    }

    /// A move from the model (another phone's, or this one's drop) puts the tiles in the new
    /// order, and they stay the same views, so a finger on one keeps its target.
    @Test func aMoveReordersTheSameTiles() async {
        let (model, controller, window) = await Self.showPinnedList()
        defer { Self.tearDownWindow(window) }
        let before = controller.pinnedTilesForTest
        #expect(before.compactMap(\.chatID) == [Self.row(10, at: 0).id, Self.row(11, at: 0).id, Self.row(12, at: 0).id])

        model.setPinOrder([Self.row(12, at: 0).id, Self.row(10, at: 0).id, Self.row(11, at: 0).id])
        await Self.flushMain()
        controller.view.layoutIfNeeded()

        let after = controller.pinnedTilesForTest
        #expect(after.compactMap(\.chatID) == [Self.row(12, at: 0).id, Self.row(10, at: 0).id, Self.row(11, at: 0).id])
        #expect(Set(after.map(ObjectIdentifier.init)) == Set(before.map(ObjectIdentifier.init)), "the same tile views")
        // In reading order, each at its own place.
        let xs = after.map { $0.convert($0.bounds, to: window).minX }
        #expect(xs == xs.sorted() && Set(xs).count == 3, "\(xs)")
    }

    /// VoiceOver: each tile can move before or after its neighbours, named; the first has no
    /// Move Before, the last no Move After. The action moves the chat on the model.
    @Test func voiceOverMovesAPinnedChat() async throws {
        let (model, controller, window) = await Self.showPinnedList()
        defer { Self.tearDownWindow(window) }
        let tiles = controller.pinnedTilesForTest
        #expect(tiles[0].accessibilityCustomActions?.map(\.name) == [MessagesWording.movePinAfter("c11")])
        #expect(tiles[1].accessibilityCustomActions?.map(\.name) == [MessagesWording.movePinBefore("c10"), MessagesWording.movePinAfter("c12")])
        #expect(tiles[2].accessibilityCustomActions?.map(\.name) == [MessagesWording.movePinBefore("c11")])

        let action = try #require(tiles[2].accessibilityCustomActions?.first)
        #expect(action.actionHandler?(action) == true)
        await Self.flushMain()
        controller.view.layoutIfNeeded()
        #expect(ConversationListViewController.pinnedInOrder(model.conversations).map(\.id)
            == [Self.row(10, at: 0).id, Self.row(12, at: 0).id, Self.row(11, at: 0).id])
        #expect(controller.pinnedTilesForTest.compactMap(\.chatID) == [Self.row(10, at: 0).id, Self.row(12, at: 0).id, Self.row(11, at: 0).id])
        #expect(controller.pinnedTilesForTest[1].accessibilityCustomActions?.map(\.name)
            == [MessagesWording.movePinBefore("c10"), MessagesWording.movePinAfter("c11")], "names follow the new neighbours")
    }

    /// The hold: each tile carries a context-menu interaction (the round face lifts) and a drag
    /// interaction, which is what takes a hold out of its menu; the drag's own picture is clear,
    /// so its fade at the let-go shows nothing (fix-pinned-drop-fade). Not UIControl's own menu:
    /// that one shows without a lifted preview and never gives way to a drag.
    @Test func theHoldOpensTheMenuThatTheCarryClosesOutOf() async throws {
        let (_, controller, window) = await Self.showPinnedList()
        defer { Self.tearDownWindow(window) }
        let tile = try #require(controller.pinnedTilesForTest.first)
        #expect(!tile.isContextMenuInteractionEnabled, "not the button-style menu")
        let menu = try #require(tile.interactions.compactMap { $0 as? UIContextMenuInteraction }.first)
        let drag = try #require(tile.interactions.compactMap { $0 as? UIDragInteraction }.first)
        #expect(drag.isEnabled)
        let delegate = try #require(menu.delegate)
        let configuration = try #require(delegate.contextMenuInteraction(menu, configurationForMenuAtLocation: .zero))
        let preview = delegate.contextMenuInteraction?(menu, configuration: configuration,
                                                       highlightPreviewForItemWithIdentifier: configuration.identifier)
        #expect(preview?.target.container === tile.avatarView, "the face lifts")
        let lift = try #require(controller.pinnedCellForTest?.liftPreviewForTest(tile))
        #expect(lift.view !== tile.avatarView && lift.view.backgroundColor == .clear, "the drag's picture is clear")
        #expect(lift.target.container === tile.avatarView)
    }

    /// A carry: the others make room as the tile passes their places, and the let-go keeps the
    /// order; one let go away from the grid goes back home and writes nothing.
    @Test func aCarryMovesAndALetGoAwayGoesHome() async throws {
        let (model, controller, window) = await Self.showPinnedList()
        defer { Self.tearDownWindow(window) }
        let cell = try #require(controller.pinnedCellForTest)
        var tiles = controller.pinnedTilesForTest
        let ids = tiles.compactMap(\.chatID)
        cell.carryForTest(from: tiles[0].center, through: [CGPoint(x: tiles[0].center.x + 20, y: tiles[0].center.y), tiles[2].center],
                          inside: false)
        try await Self.landed(cell, controller)
        #expect(controller.pinnedTilesForTest.compactMap(\.chatID) == ids, "let go away: home")
        #expect(Self.ids(ConversationListViewController.pinnedInOrder(model.conversations)) == [10, 11, 12])

        tiles = controller.pinnedTilesForTest
        cell.carryForTest(from: tiles[0].center, through: [CGPoint(x: tiles[0].center.x + 20, y: tiles[0].center.y), tiles[1].center])
        try await Self.landed(cell, controller)
        #expect(controller.pinnedTilesForTest.compactMap(\.chatID) == [ids[1], ids[0], ids[2]])
        #expect(Self.ids(ConversationListViewController.pinnedInOrder(model.conversations)) == [11, 10, 12])
    }

    /// A chat pinned on another device mid-carry shows the model's order under the finger, and
    /// the drop still goes where the finger is (Codex on fix-pinned-drop-fade).
    @Test func aPinFromElsewhereMidCarryKeepsTheDrop() async throws {
        let (model, controller, window) = await Self.showPinnedList()
        defer { Self.tearDownWindow(window) }
        let cell = try #require(controller.pinnedCellForTest)
        let tiles = controller.pinnedTilesForTest
        let start = tiles[0].center, end = tiles[2].center
        cell.carryForTest(from: start, through: [CGPoint(x: start.x + 20, y: start.y), end]) {
            model.setPinned(true, for: Self.row(1, at: 0).id)
            // The model's new pins reach the cell now, between the last move and the drop.
            cell.show(ConversationListViewController.pinnedInOrder(model.conversations), open: { _ in }, menu: { _ in nil })
            #expect(cell.tilesForTest.compactMap(\.chatID).count == 4, "the new pin shows mid-carry")
        }
        try await Self.landed(cell, controller)
        let order = Self.ids(ConversationListViewController.pinnedInOrder(model.conversations))
        #expect(order.firstIndex(of: 10) == 2, "the carried chat lands in the third place: \(order)")
        #expect(Set(order) == [10, 11, 12, 1])
    }

    /// A pin made after a reorder lands last; an unpin closes its gap.
    @Test func aNewPinLandsLast() {
        let model = MessagesFixtureModel(.standard)
        model.conversations = [Self.row(10, at: 50, pinned: true), Self.row(11, at: 40, pinned: true), Self.row(1, at: 30)]
        model.setPinOrder([Self.row(11, at: 0).id, Self.row(10, at: 0).id])
        model.setPinned(true, for: Self.row(1, at: 0).id)
        #expect(Self.ids(ConversationListViewController.pinnedInOrder(model.conversations)) == [11, 10, 1])
        model.setPinned(false, for: Self.row(10, at: 0).id)
        #expect(Self.ids(ConversationListViewController.pinnedInOrder(model.conversations)) == [11, 1])
        #expect(model.conversations.compactMap(\.pinOrder).sorted() == [0, 1])
    }

    // MARK: Helpers

    #if DEBUG
    private static func showPinnedList() async -> (MessagesFixtureModel, ConversationListViewController, UIWindow) {
        let model = MessagesFixtureModel(.standard)
        model.conversations = [
            Self.row(10, at: 50, pinned: true),
            Self.row(11, at: 40, pinned: true),
            Self.row(12, at: 35, pinned: true),
            Self.row(1, at: 30),
        ]
        let controller = ConversationListViewController(model: model, host: StubPinnedHost())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        CATransaction.flush()
        await Self.flushMain()
        if !controller.hasDrawnForTest { controller.viewDidAppear(false) }
        controller.view.layoutIfNeeded()
        return (model, controller, window)
    }
    #endif

    /// Until the carried tile has sprung into its place.
    private static func landed(_ cell: PinnedCell, _ controller: ConversationListViewController) async throws {
        let deadline = Date().addingTimeInterval(5)
        while cell.isCarryingForTest, Date() < deadline { await flushMain() }
        #expect(!cell.isCarryingForTest, "the landing ends")
        controller.view.layoutIfNeeded()
    }

    private static func flushMain() async {
        await Task.yield()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        await Task.yield()
    }

    private static func tearDownWindow(_ window: UIWindow) {
        window.isHidden = true
        window.rootViewController = nil
        CATransaction.flush()
    }
}

#if DEBUG
@MainActor
private final class StubPinnedHost: ConversationListHost {
    func listOpen(_ conversation: UUID) {}
    func listNewMessage() {}
    func listDone() {}
    func listAddFriend() {}
    func listShowPassport() {}
    func listStartFresh() {}
    func listUseAnotherDevice() {}
    func listScanJoinCode() {}
    func listShowRequests() {}
    func listMenuItems(for conversation: UUID) -> [UIMenuElement] { [] }
    var listShowsDone: Bool { false }
    var listCanAddFriend: Bool { true }
    var listCanShowPassport: Bool { false }
}
#endif
#endif
