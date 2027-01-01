#if canImport(UIKit)
import Foundation
import Testing
import UIKit
@testable import FeatureUI

/// docs/state-rules.md, "Messages: list order".
@MainActor
@Suite struct ConversationListOrderTests {
    private static let noon = Date(timeIntervalSince1970: 1_796_472_000)

    private static func row(_ number: Int, at minutes: Double, pinned: Bool = false, draft: String? = nil) -> ChatSummary {
        ChatSummary(
            id: MessagesFixtureModel.id(900 + number), title: "c\(number)", isGroup: false, people: [], preview: "",
            date: noon.addingTimeInterval(minutes * 60), isPinned: pinned, draft: draft
        )
    }

    private static func ids(_ rows: [ChatSummary]) -> [Int] {
        rows.map { row in Int(row.title.dropFirst())! }
    }

    @Test func newestActivityLeads() {
        let rows = [Self.row(1, at: 0), Self.row(2, at: 30), Self.row(3, at: 10)]
        #expect(Self.ids(ConversationListViewController.ordered(rows, engineOrder: rows.map(\.id))) == [2, 3, 1])
    }

    /// A draft changes nothing: it is not a message.
    @Test func pinnedOverflowLeadsAndADraftDoesNotMove() {
        let rows = [Self.row(1, at: 0, pinned: true), Self.row(2, at: 30), Self.row(3, at: 10, draft: "later")]
        #expect(Self.ids(ConversationListViewController.ordered(rows, engineOrder: rows.map(\.id))) == [1, 2, 3])
    }

    /// The engine's own tie-break, never a shuffle from draw to draw.
    @Test func equalTimesKeepTheEnginesOrder() {
        let rows = [Self.row(1, at: 5), Self.row(2, at: 5), Self.row(3, at: 5)]
        let engine = [rows[2].id, rows[0].id, rows[1].id]
        #expect(Self.ids(ConversationListViewController.ordered(rows, engineOrder: engine)) == [3, 1, 2])
        #expect(Self.ids(ConversationListViewController.ordered(rows.reversed(), engineOrder: engine)) == [3, 1, 2])
    }

    @Test func aMoveIsOnlyAChangedOrder() {
        let a = UUID(), b = UUID(), c = UUID(), d = UUID()
        #expect(!ConversationListViewController.moves([a, b, c], from: [a, b, c]))
        #expect(ConversationListViewController.moves([c, a, b], from: [a, b, c]))
        // A row new to the list, or one gone, is no move of the others.
        #expect(!ConversationListViewController.moves([d, a, b, c], from: [a, b, c]))
        #expect(!ConversationListViewController.moves([a, c], from: [a, b, c]))
    }

    /// A new row leads.
    @Test func handsOnTheListHoldTheOrder() {
        let rows = [Self.row(3, at: 30), Self.row(4, at: 40), Self.row(1, at: 0), Self.row(2, at: 10)]
        let ordered = ConversationListViewController.ordered(rows, engineOrder: [])
        let shown = [rows[2].id, rows[3].id, rows[0].id]
        #expect(Self.ids(ConversationListViewController.held(ordered, places: shown)) == [4, 1, 2, 3])
    }

    /// Its shape needs no height read at the wrong moment. One pass, then a taller text size, then
    /// reuse.
    @Test func theSearchFieldIsACapsuleFromItsFirstLayout() throws {
        let cell = ListSearchCell(frame: CGRect(x: 0, y: 0, width: 390, height: 52))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.addSubview(cell)
        cell.layoutIfNeeded()
        func isCapsule() -> Bool {
            // The view's corner configuration, or its layer's.
            let height = cell.field.bounds.height
            let drawn = max(cell.field.effectiveRadius(corner: .topLeft), cell.field.layer.cornerRadius)
            return height > 0 && abs(drawn - height / 2) < 0.5
        }
        #expect(isCapsule(), "first pass: radius \(cell.field.effectiveRadius(corner: .topLeft))/\(cell.field.layer.cornerRadius), height \(cell.field.bounds.height)")
        cell.frame.size.height = 76
        cell.layoutIfNeeded()
        #expect(isCapsule(), "taller: radius \(cell.field.layer.cornerRadius), height \(cell.field.bounds.height)")
        cell.prepareForReuse()
        cell.frame.size.height = 52
        cell.layoutIfNeeded()
        #expect(isCapsule(), "reused: radius \(cell.field.layer.cornerRadius), height \(cell.field.bounds.height)")
        cell.overrideUserInterfaceStyle = .dark
        cell.layoutIfNeeded()
        #expect(isCapsule(), "dark: radius \(cell.field.layer.cornerRadius), height \(cell.field.bounds.height)")
    }

    /// At the largest text a long line wraps beside its symbol, never under it.
    @Test func aLongLineKeepsClearOfItsSymbol() throws {
        let cell = ListLineCell(frame: CGRect(x: 0, y: 0, width: 375, height: 400))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 800))
        window.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        window.addSubview(cell)
        cell.show(symbol: "exclamationmark.bubble", text: MessagesWording.loss, isAction: false, identifier: "line")
        cell.layoutIfNeeded()
        let row = try #require(cell.contentView.subviews.compactMap { $0 as? UIStackView }.first)
        let symbol = try #require(row.arrangedSubviews.first as? UIImageView)
        #expect(symbol.bounds.width >= symbol.intrinsicContentSize.width - 0.5)
        #expect(symbol.frame.maxX <= row.arrangedSubviews[1].frame.minX)
    }

    // MARK: Stale off-window & incremental refresh

    #if DEBUG
    private static func makeModel() -> MessagesFixtureModel {
        let model = MessagesFixtureModel(.empty)
        model.conversations = [Self.row(1, at: 30), Self.row(2, at: 20), Self.row(3, at: 10)]
        return model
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

    private static func show(_ controller: UIViewController, in window: UIWindow) async {
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        await flushMain()
    }

    /// The line about messages that are gone leads the chats. A passing look leaves it; read, it goes
    /// with the list, also for the next list.
    @Test func theLossLineGoesOnceItWasRead() async {
        let model = MessagesFixtureModel(.loss)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        defer { Self.tearDownWindow(window) }
        let passing = ConversationListViewController(model: model, host: StubListHost())
        await Self.show(passing, in: window)
        #expect(Array(passing.snapshotItemsForTest.prefix(2)) == [.search, .loss])
        await Self.show(UIViewController(), in: window)
        #expect(model.hasLoss, "a passing look does not put it away")

        let list = ConversationListViewController(model: model, host: StubListHost())
        list.lossRead = .zero
        await Self.show(list, in: window)
        #expect(list.snapshotItemsForTest.contains(.loss), "it stays while the list is there")
        await Self.show(UIViewController(), in: window)
        #expect(!model.hasLoss)
        await Self.show(list, in: window)
        #expect(!list.snapshotItemsForTest.contains(.loss))
    }

    /// The list ticks only while a running countdown is on screen, and the row gives the time back
    /// once it ends.
    @Test func runningCountdownShowsInItsRowAndTheTickerStopsAtItsEnd() async {
        let model = Self.makeModel()
        let now = Date()
        model.conversations[0].countdown = ChatRowCountdown(
            messageID: UUID(), start: now.addingTimeInterval(-60), end: now.addingTimeInterval(18 * 60 + 42)
        )
        let host = StubListHost()
        let controller = ConversationListViewController(model: model, host: host)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        defer { Self.tearDownWindow(window) }
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        CATransaction.flush()
        await Self.flushMain()

        let counting = controller.rowCellForTest(model.conversations[0].id)
        let quiet = controller.rowCellForTest(model.conversations[1].id)
        #expect(counting?.countdownTextForTest == "18:42" || counting?.countdownTextForTest == "18:41")
        #expect(counting?.showsTimeForTest == false)
        #expect(quiet?.countdownTextForTest == nil)
        #expect(quiet?.showsTimeForTest == true)
        #expect(controller.countdownTicker != nil)

        // Past its end: the time comes back and nothing ticks.
        controller.tickCountdowns(now: now.addingTimeInterval(20 * 60))
        #expect(counting?.countdownTextForTest == nil)
        #expect(counting?.showsTimeForTest == true)
        #expect(controller.countdownTicker == nil)
    }

    @Test func listWithoutCountdownsNeverTicks() async {
        let model = Self.makeModel()
        let controller = ConversationListViewController(model: model, host: StubListHost())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        defer { Self.tearDownWindow(window) }
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        CATransaction.flush()
        await Self.flushMain()
        #expect(controller.countdownTicker == nil)
        #expect(controller.rowCellForTest(model.conversations[0].id)?.showsTimeForTest == true)
    }

    /// Observation stays armed; joining a window refreshes once.
    @Test func offScreenListSkipsModelRefreshesAndCatchesUpOnceOnWindowJoin() async {
        let model = Self.makeModel()
        let host = StubListHost()
        let controller = ConversationListViewController(model: model, host: host)
        controller.loadViewIfNeeded()

        #expect(controller.view.window == nil)
        #expect(controller.isStaleForTest)
        #expect(controller.fullRefreshesForTest == 0)
        #expect(controller.incrementalRefreshesForTest == 0)

        model.conversations[1].preview = "first offscreen update"
        await Self.flushMain()
        #expect(controller.fullRefreshesForTest == 0)
        #expect(controller.incrementalRefreshesForTest == 0)
        #expect(controller.isStaleForTest)

        model.conversations[2].date = Self.noon.addingTimeInterval(60 * 60)
        model.conversations[2].preview = "second offscreen update"
        await Self.flushMain()
        #expect(controller.fullRefreshesForTest == 0)
        #expect(controller.incrementalRefreshesForTest == 0)
        #expect(controller.isStaleForTest)

        // It must match a freshly built list for the same model.
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        defer { Self.tearDownWindow(window) }
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        CATransaction.flush()
        await Self.flushMain()

        #expect(!controller.isStaleForTest)
        #expect(controller.fullRefreshesForTest == 1)
        #expect(controller.incrementalRefreshesForTest == 0)

        let freshHost = StubListHost()
        let fresh = ConversationListViewController(model: model, host: freshHost)
        let freshWindow = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        defer { Self.tearDownWindow(freshWindow) }
        freshWindow.rootViewController = fresh
        freshWindow.isHidden = false
        freshWindow.layoutIfNeeded()
        CATransaction.flush()
        await Self.flushMain()

        #expect(controller.snapshotItemsForTest == fresh.snapshotItemsForTest)
        #expect(controller.conversationIDsForTest == fresh.conversationIDsForTest)
        #expect(controller.conversationIDsForTest == [model.conversations[2].id, model.conversations[0].id, model.conversations[1].id])

        let refreshesBefore = controller.fullRefreshesForTest + controller.incrementalRefreshesForTest
        let trackedID = model.conversations[0].id
        model.conversations[0].preview = "live after join"
        await Self.flushMain()
        controller.view.layoutIfNeeded()
        #expect(controller.fullRefreshesForTest + controller.incrementalRefreshesForTest == refreshesBefore + 1)
        #expect(controller.shownRowAccessibilityLabelForTest(trackedID)?.contains("live after join") == true)
    }

    @Test func staleListRefreshesOnViewWillAppear() async {
        let model = Self.makeModel()
        let host = StubListHost()
        let controller = ConversationListViewController(model: model, host: host)
        controller.loadViewIfNeeded()

        model.conversations[2].date = Self.noon.addingTimeInterval(60 * 60)
        await Self.flushMain()
        #expect(controller.isStaleForTest)
        #expect(controller.fullRefreshesForTest == 0)

        controller.viewWillAppear(false)
        #expect(!controller.isStaleForTest)
        #expect(controller.fullRefreshesForTest == 1)
        #expect(controller.conversationIDsForTest == [model.conversations[2].id, model.conversations[0].id, model.conversations[1].id])

        controller.viewWillAppear(false)
        #expect(controller.fullRefreshesForTest == 1)
    }

    @Test func staleListRefreshesOnJoiningWindow() async {
        let model = Self.makeModel()
        let host = StubListHost()
        let controller = ConversationListViewController(model: model, host: host)
        controller.loadViewIfNeeded()

        model.conversations[2].date = Self.noon.addingTimeInterval(60 * 60)
        await Self.flushMain()
        #expect(controller.isViewLoaded)
        #expect(controller.viewIfLoaded?.window == nil)
        #expect(controller.isStaleForTest)
        #expect(controller.fullRefreshesForTest == 0)
        #expect(controller.incrementalRefreshesForTest == 0)

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        CATransaction.flush()
        defer {
            controller.view.removeFromSuperview()
            Self.tearDownWindow(window)
        }

        if root.traitCollection.horizontalSizeClass != .unspecified {
            controller.traitOverrides.horizontalSizeClass = root.traitCollection.horizontalSizeClass
            controller.updateTraitsIfNeeded()
        }

        #expect(controller.isStaleForTest)
        let fullBefore = controller.fullRefreshesForTest
        let incrementalBefore = controller.incrementalRefreshesForTest
        #expect(fullBefore == 0)
        #expect(incrementalBefore == 0)

        controller.view.frame = root.view.bounds
        root.view.addSubview(controller.view)

        #expect(controller.isViewLoaded)
        #expect(controller.viewIfLoaded?.window === window)
        #expect(controller.parent == nil)
        // UIKit forwards appearance when the view joins a window, so the refresh comes from viewWillAppear.
        #expect(!controller.isStaleForTest)
        #expect(controller.fullRefreshesForTest == fullBefore + 1)
        #expect(controller.incrementalRefreshesForTest == incrementalBefore)
        #expect(controller.conversationIDsForTest == [model.conversations[2].id, model.conversations[0].id, model.conversations[1].id])

        // Re-joining while not stale does not refresh again.
        controller.view.removeFromSuperview()
        root.view.addSubview(controller.view)
        #expect(controller.fullRefreshesForTest == fullBefore + 1)
        #expect(controller.incrementalRefreshesForTest == incrementalBefore)
    }

    @Test func staleListRefreshesOnForegroundNotificationOnlyWhenInWindow() async {
        let model = Self.makeModel()
        let host = StubListHost()
        let controller = ConversationListViewController(model: model, host: host)
        controller.loadViewIfNeeded()

        NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: nil)
        #expect(controller.isStaleForTest)
        #expect(controller.fullRefreshesForTest == 0)

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        defer { Self.tearDownWindow(window) }
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        CATransaction.flush()
        await Self.flushMain()
        #expect(!controller.isStaleForTest)

        controller.isStaleForTest = true
        let before = controller.fullRefreshesForTest + controller.incrementalRefreshesForTest
        NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: nil)
        #expect(!controller.isStaleForTest)
        #expect(controller.fullRefreshesForTest + controller.incrementalRefreshesForTest == before + 1)

        // When not stale, foreground notification does nothing.
        NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: nil)
        #expect(controller.fullRefreshesForTest + controller.incrementalRefreshesForTest == before + 1)
    }

    @Test func staleListRefreshesOnHorizontalSizeClassChangeInWindow() async {
        let model = Self.makeModel()
        let host = StubListHost()
        let controller = ConversationListViewController(model: model, host: host)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        defer { Self.tearDownWindow(window) }
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        CATransaction.flush()
        await Self.flushMain()
        #expect(!controller.isStaleForTest)

        controller.isStaleForTest = true
        let before = controller.fullRefreshesForTest + controller.incrementalRefreshesForTest
        let nextSizeClass: UIUserInterfaceSizeClass = controller.traitCollection.horizontalSizeClass == .regular ? .compact : .regular
        controller.traitOverrides.horizontalSizeClass = nextSizeClass
        controller.updateTraitsIfNeeded()

        #expect(!controller.isStaleForTest)
        #expect(controller.fullRefreshesForTest + controller.incrementalRefreshesForTest == before + 1)

        controller.traitOverrides.horizontalSizeClass = nextSizeClass == .regular ? .compact : .regular
        controller.updateTraitsIfNeeded()
        #expect(controller.fullRefreshesForTest + controller.incrementalRefreshesForTest == before + 1)
    }

    @Test func visibleListUpdatesChangedRowIncrementallyAndUsesFullPathOnMove() async {
        let model = MessagesFixtureModel(.standard)
        model.conversations = [
            Self.row(10, at: 50, pinned: true),
            Self.row(11, at: 40, pinned: true),
            Self.row(1, at: 30),
            Self.row(2, at: 20),
            Self.row(3, at: 10),
        ]
        let host = StubListHost()
        let controller = ConversationListViewController(model: model, host: host)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        defer { Self.tearDownWindow(window) }
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        CATransaction.flush()
        await Self.flushMain()
        if !controller.hasDrawnForTest { controller.viewDidAppear(false) }

        #expect(controller.snapshotItemsForTest.contains(.pinned))
        #expect(controller.snapshotItemsForTest.contains(.requests))

        let fullBefore = controller.fullRefreshesForTest
        let incrementalBefore = controller.incrementalRefreshesForTest
        let changedID = model.conversations[3].id

        // Only that row is configured again.
        model.conversations[3].preview = "incremental summary update"
        await Self.flushMain()
        controller.view.layoutIfNeeded()

        #expect(controller.incrementalRefreshesForTest == incrementalBefore + 1)
        #expect(controller.fullRefreshesForTest == fullBefore)
        #expect(controller.lastReconfiguredCountForTest == 1)
        #expect(controller.lastReconfiguredItemsForTest == [.conversation(changedID)])
        #expect(!controller.lastReconfiguredItemsForTest.contains(.pinned))
        #expect(!controller.lastReconfiguredItemsForTest.contains(.requests))
        #expect(controller.shownRowAccessibilityLabelForTest(changedID)?.contains("incremental summary update") == true)

        let movedID = model.conversations[4].id
        model.conversations[4].date = Self.noon.addingTimeInterval(60 * 60)
        model.conversations[4].preview = "moved to top"
        await Self.flushMain()
        controller.view.layoutIfNeeded()

        #expect(controller.fullRefreshesForTest == fullBefore + 1)
        #expect(controller.incrementalRefreshesForTest == incrementalBefore + 1)
        #expect(controller.conversationIDsForTest == [movedID, model.conversations[2].id, changedID])
        #expect(controller.shownRowAccessibilityLabelForTest(movedID)?.contains("moved to top") == true)
    }

    @Test func visibleListReconfiguresPinnedRowIncrementallyWhenPinnedSummaryChanges() async {
        let model = MessagesFixtureModel(.standard)
        model.conversations = [
            Self.row(10, at: 50, pinned: true),
            Self.row(11, at: 40, pinned: true),
            Self.row(1, at: 30),
            Self.row(2, at: 20),
        ]
        let host = StubListHost()
        let controller = ConversationListViewController(model: model, host: host)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        defer { Self.tearDownWindow(window) }
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        CATransaction.flush()
        await Self.flushMain()
        if !controller.hasDrawnForTest { controller.viewDidAppear(false) }

        #expect(controller.snapshotItemsForTest.contains(.pinned))
        #expect(controller.snapshotItemsForTest.contains(.requests))

        let fullBefore = controller.fullRefreshesForTest
        let incrementalBefore = controller.incrementalRefreshesForTest

        model.conversations[0].unreadCount = 3
        await Self.flushMain()
        controller.view.layoutIfNeeded()

        #expect(controller.incrementalRefreshesForTest == incrementalBefore + 1)
        #expect(controller.fullRefreshesForTest == fullBefore)
        #expect(controller.lastReconfiguredCountForTest == 1)
        #expect(controller.lastReconfiguredItemsForTest == [.pinned])
        #expect(!controller.lastReconfiguredItemsForTest.contains(.requests))
    }

    /// The pinned row is left alone, so a finger resting on a tile keeps its target.
    @Test func aPinnedChatsDraftLeavesThePinnedRowAlone() async {
        let (model, controller, window) = await Self.showPinnedList()
        defer { Self.tearDownWindow(window) }
        let tiles = controller.pinnedTilesForTest
        #expect(tiles.count == 2)
        let incrementalBefore = controller.incrementalRefreshesForTest

        model.conversations[0].draft = "later"
        await Self.flushMain()
        controller.view.layoutIfNeeded()

        #expect(controller.incrementalRefreshesForTest == incrementalBefore + 1)
        #expect(!controller.lastReconfiguredItemsForTest.contains(.pinned))
        #expect(controller.pinnedTilesForTest.count == tiles.count)
        #expect(zip(controller.pinnedTilesForTest, tiles).allSatisfy { $0 === $1 }, "the same tile views")
    }

    /// The same tile views stay, so a finger resting on one keeps its target.
    @Test func aPinnedChatsUnreadKeepsTheSameTiles() async {
        let (model, controller, window) = await Self.showPinnedList()
        defer { Self.tearDownWindow(window) }
        let tiles = controller.pinnedTilesForTest
        #expect(tiles.count == 2)

        model.conversations[0].unreadCount = 3
        await Self.flushMain()
        controller.view.layoutIfNeeded()

        #expect(controller.lastReconfiguredItemsForTest == [.pinned])
        #expect(controller.pinnedTilesForTest.count == tiles.count)
        #expect(zip(controller.pinnedTilesForTest, tiles).allSatisfy { $0 === $1 }, "the same tile views, held")
        #expect(controller.pinnedTilesForTest.first?.accessibilityLabel?.contains(MessagesWording.unread) == true)
        #expect(controller.pinnedTilesForTest.first?.chatID == model.conversations[0].id)
    }

    private static func showPinnedList() async -> (MessagesFixtureModel, ConversationListViewController, UIWindow) {
        let model = MessagesFixtureModel(.standard)
        model.conversations = [
            Self.row(10, at: 50, pinned: true),
            Self.row(11, at: 40, pinned: true),
            Self.row(1, at: 30),
            Self.row(2, at: 20),
        ]
        let controller = ConversationListViewController(model: model, host: StubListHost())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        CATransaction.flush()
        await Self.flushMain()
        if !controller.hasDrawnForTest { controller.viewDidAppear(false) }
        return (model, controller, window)
    }
    #endif
}

#if DEBUG
@MainActor
private final class StubListHost: ConversationListHost {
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
