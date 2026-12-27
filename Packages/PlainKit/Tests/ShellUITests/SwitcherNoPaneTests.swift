#if canImport(UIKit)
import BrowserCore
@testable import DesignSystem
@testable import FeatureUI
import Messages
@testable import ShellUI
@testable import Storage
@testable import TabGalleryUI
import Testing
import UIKit

/// While the tab switcher shows nothing stands beside it (owner, 2026-12-22): the side pane is put
/// away, not closed, and is back as it was when the switcher leaves, however it leaves.
@MainActor
@Suite(.serialized, .ownMessages) struct SwitcherNoPaneTests {
    /// The ways out of the switcher that a person has.
    enum WayOut: CaseIterable { case done, card, otherCard, emptySpace, key }

    @Test(arguments: SidePaneSection.allCases, [SidePaneWidth.narrow, .half, .wide])
    func thePaneIsPutAwayAndComesBackAsItWas(section: SidePaneSection, width: SidePaneWidth) async throws {
        for way in WayOut.allCases {
            let world = try await World.make()
            defer { world.end() }
            let browser = world.browser
            try world.openPane(section, width: width)
            let shownWidth = browser.sidePaneUI.restWidth
            let column = try #require(browser.duo.layout?.sidePaneColumn)
            let page = world.pageFrame
            let pane = try #require(browser.sidePaneUI.controller)
            #expect(world.paneIsOnScreen)

            browser.presentGallery(source: "test")
            await world.landSwitcher(at: .gallery)
            #expect(browser.isShowingGallery)
            #expect(!world.paneIsOnScreen, "\(way): nothing of the pane beside the switcher")
            #expect(world.switcherTakes(column), "\(way): the pane's column is the switcher's")
            #expect(browser.sidePaneUI.isRequested, "put away, not closed")
            #expect(world.pageFrame == page, "the page is not laid out again")

            await world.leave(by: way)
            #expect(!browser.isShowingGallery)
            #expect(world.paneIsOnScreen, "\(way): the pane is back")
            #expect(browser.sidePaneUI.controller === pane)
            #expect(browser.sidePaneUI.section == section)
            #expect(browser.sidePaneUI.restWidth == shownWidth)
            #expect(browser.duo.layout?.sidePaneColumn == column)
            #expect(world.pageFrame == page)
            #expect(browser.sidePaneUI.stage?.transform == .identity)
            #expect(browser.sidePaneUI.stage?.isUserInteractionEnabled == true)
        }
    }

    /// With the whole width the pane is what the switcher opens over: it covers it, and Done goes
    /// back to it (docs/decisions.md, "A page covered by Messages").
    @Test(arguments: SidePaneSection.allCases)
    func atFullWidthTheSwitcherIsOverThePaneAndGoesBackToIt(section: SidePaneSection) async throws {
        let world = try await World.make()
        defer { world.end() }
        let browser = world.browser
        try world.openPane(section, width: .narrow)
        browser.sidePaneUI.set(takesOver: true, cause: .user)
        browser.updateDuoLayout()
        browser.view.layoutIfNeeded()
        let column = try #require(browser.duo.layout?.sidePaneColumn)
        #expect(browser.duo.layout?.sidePaneTakesOver == true)

        browser.presentGallery(source: "test")
        await world.landSwitcher(at: .gallery)
        #expect(world.switcherTakes(column))
        #expect(browser.sidePaneUI.stage?.isUserInteractionEnabled == false, "nothing in it takes the keys' focus")

        await world.leave(by: .done)
        #expect(browser.duo.layout?.sidePaneTakesOver == true)
        #expect(world.paneIsOnScreen)
        #expect(browser.sidePaneUI.stage?.isUserInteractionEnabled == true)
    }

    /// A tab with no picture leaves its card with the card's own face, never as an empty sheet.
    @Test func aCardWithNoPictureZoomsWithItsOwnFace() async throws {
        let world = try await World.make()
        defer { world.end() }
        let browser = world.browser
        browser.presentGallery(source: "test")
        await world.landSwitcher(at: .gallery)
        #expect(browser.session.pool.thumbnails.cachedThumbnail(for: world.other) == nil)
        browser.galleryOpenTab(world.other)
        try #require(browser.tabsUI.galleryTransition != nil)
        func words(in view: UIView) -> [String] {
            ((view as? UILabel)?.text).map { [$0] } ?? view.subviews.flatMap(words)
        }
        // The moving page is a view of the window's own, beside the switcher's; the face held over
        // the page at rest (`CardFaceHold`) is not it.
        let moving = browser.view.subviews.filter {
            $0 !== browser.tabsUI.gallery?.view && $0 !== browser.chromeGlass && !browser.webContainer.isDescendant(of: $0)
        }
        #expect(moving.flatMap(words).contains("example.com"))
        await world.landSwitcher(at: .page)
    }

    /// One motion: the pane is as far out as the switcher is in, under a finger too.
    @Test func thePaneFollowsTheSwitchersProgress() async throws {
        let world = try await World.make()
        defer { world.end() }
        let browser = world.browser
        try world.openPane(.history, width: .narrow)
        let column = try #require(browser.duo.layout?.sidePaneColumn)
        let stage = try #require(browser.sidePaneUI.stage)

        let run = try #require(browser.presentGallery(source: "test", interactive: true))
        #expect(stage.transform == .identity, "the first frame is the page beside the pane")
        for progress in [0.25, 0.5, 0.75, 0.4, 0] {
            run.update(progress: progress)
            browser.setChromeGalleryProgress(progress)
            #expect(abs(stage.transform.tx - browser.sidePaneTravelOut(column) * progress) < 0.01)
            #expect(!stage.isHidden)
        }
        run.land(at: .page)
        #expect(!browser.isShowingGallery)
        #expect(world.paneIsOnScreen)
        #expect(stage.transform == .identity)
    }

    /// Turned around on its way in (a tap on the moving page), the pane turns with it.
    @Test func aSwitcherTurnedAroundBringsThePaneBack() async throws {
        let world = try await World.make()
        defer { world.end() }
        let browser = world.browser
        try world.openPane(.history, width: .narrow)
        let run = try #require(browser.presentGallery(source: "test"))
        #expect(browser.sidePaneUI.stage?.transform != .identity, "on its way out")
        run.reverse()
        #expect(browser.sidePaneUI.stage?.transform == .identity, "heads back")
        run.land(at: .page)
        #expect(world.paneIsOnScreen)
    }

    @Test func aPaneStillOpeningRestsBeforeTheSwitcherOpens() async throws {
        let world = try await World.make()
        defer { world.end() }
        let browser = world.browser
        #expect(browser.openSidePane(.history, cause: .user))
        browser.presentGallery(source: "test")
        #expect(!browser.sidePaneUI.isAnimating)
        await world.landSwitcher(at: .gallery)
        #expect(!world.paneIsOnScreen)
        await world.leave(by: .done)
        #expect(world.paneIsOnScreen)
        #expect(browser.sidePaneUI.controller?.view.transform == .identity)
    }

    /// Nothing opens, closes or resizes a pane out of sight.
    @Test func noWayInWhileTheSwitcherShows() async throws {
        let world = try await World.make()
        defer { world.end() }
        let browser = world.browser
        try world.openPane(.history, width: .narrow)
        #expect(!browser.sidePaneKeyCommands().isEmpty)
        browser.presentGallery(source: "test")
        await world.landSwitcher(at: .gallery)
        #expect(browser.sidePaneKeyCommands().isEmpty)
        #expect(!browser.canPerformAction(#selector(BrowserViewController.sidePaneKeyToggle), withSender: nil))
        #expect(!browser.sidePaneDividerMayAct)
        #expect(!browser.allowsShortcut(.history))
        await world.leave(by: .done)

        browser.closeSidePane(animated: false, cause: .user)
        browser.presentGallery(source: "test")
        await world.landSwitcher(at: .gallery)
        #expect(!browser.sidePaneSwipeMayBegin)
        #expect(browser.sidePaneKeyCommands().isEmpty)
    }

    /// A message's notice or link: the switcher leaves, then Messages shows, over whatever section
    /// the pane had, open or closed.
    @Test(arguments: [true, false])
    func messagesAskedForLeavesTheSwitcherFirst(paneWasOpen: Bool) async throws {
        let world = try await World.make()
        defer { world.end() }
        let browser = world.browser
        if paneWasOpen { try world.openPane(.history, width: .narrow) }
        browser.presentGallery(source: "test")
        await world.landSwitcher(at: .gallery)

        browser.openMessagesFromNotification(conversationID: MessagesFixtureModel.Conversation.ana.uuidString, cause: .user)
        await world.spin { !browser.isShowingGallery }
        #expect(!browser.isShowingGallery)
        // The pane's own slide runs on the screen's clock, which a package test does not have.
        browser.settleSidePane()
        #expect(browser.isMessagesInPane)
        #expect(world.paneIsOnScreen)
        #expect(browser.sidePaneUI.controller?.messages?.openConversation == MessagesFixtureModel.Conversation.ana)
        #expect(browser.sidePaneUI.controller?.messages?.isShown == true)
    }

    /// An in-app notice over the switcher: the chat list put away with its pane keeps nothing back,
    /// the card is in the middle of the window, and a link in its held chat shows its page. The one
    /// scene is shared with suites that cover it: it takes its turn with them.
    @Test(.ownMotion) func aNoticeOverTheSwitcher() async throws {
        let world = try await World.make()
        defer { world.end() }
        let browser = world.browser
        try world.openPane(.messages, width: .narrow)
        world.window.makeKeyAndVisible()
        browser.view.layoutIfNeeded()
        let id = MessagesFixtureModel.Conversation.ana.uuidString.lowercased()
        let push = InAppPush(
            identifier: "one", category: NotificationChoices.category, title: "Ana Reyes", body: "Hello", sounds: true, thread: id,
            userInfo: [NotificationChoices.conversationKey: id], deliveredAt: Date()
        )
        let notice = try #require(InAppNoticeRules.notice(for: push, app: .init(account: "test", previewsOff: false, conversation: id)))
        try #require(browser.sidePaneUI.controller?.messages?.isListShownAlone == true)
        #expect(browser.inAppNoticeForm(notice) == .nothing, "the list shows it")

        browser.presentGallery(source: "test")
        await world.landSwitcher(at: .gallery)
        // A notice shows in the key window only, and another suite's window may have become it meanwhile.
        world.window.makeKey()
        #expect(browser.inAppNoticeForm(notice) != .nothing, "the list is out of sight")
        let card = InAppNoticeCard(isPrivate: false)
        card.show(.init(title: "Ana Reyes", body: "Hello", chat: nil))
        #expect(abs(browser.placeInAppNotice(card, in: world.window).midX - world.window.bounds.midX) <= 1)

        let opener = AppLinkCenter.shared.opener
        AppLinkCenter.shared.opener = NoAppOpener()
        defer { AppLinkCenter.shared.opener = opener }
        let url = try #require(URL(string: "http://127.0.0.1:9/"))
        browser.messagesOpenLink(url, cause: .user)
        await world.spin { !browser.isShowingGallery }
        #expect(!browser.isShowingGallery)
    }

    /// No app claims any link.
    private final class NoAppOpener: AppLinkOpening {
        func openInApp(_ url: URL) async -> Bool { false }
    }

    /// The chat is out of sight: it marks nothing read, its keyboard goes and its draft stays.
    @Test func theChatRestsAndKeepsItsDraft() async throws {
        let world = try await World.make()
        defer { world.end() }
        let browser = world.browser
        try world.openPane(.messages, width: .narrow)
        let messages = try #require(browser.sidePaneUI.controller?.messages)
        messages.open(MessagesFixtureModel.Conversation.ana, animated: false)
        browser.view.layoutIfNeeded()
        let composer = try #require(messages.openConversationControllerForTests?.composer)
        let field = try #require(Self.first(UITextView.self, in: composer))
        field.text = "Half a thought"
        world.window.makeKeyAndVisible()
        #expect(field.becomeFirstResponder())
        try #require(field.isFirstResponder)
        #expect(messages.isShown)

        browser.presentGallery(source: "test")
        #expect(!field.isFirstResponder)
        #expect(!messages.isShown)
        await world.landSwitcher(at: .gallery)
        browser.updateDuoLayout()
        #expect(!messages.isShown, "a layout pass never marks it on screen")

        await world.leave(by: .done)
        #expect(messages.isShown)
        #expect(messages.openConversation == MessagesFixtureModel.Conversation.ana)
        #expect(field.text == "Half a thought")
    }

    /// A fold, an unfold or a resize under the switcher: never beside the cards, and back only
    /// where it fits.
    @Test func thePaneComesBackOnlyWhereItFits() async throws {
        let world = try await World.make()
        defer { world.end() }
        let browser = world.browser
        try world.openPane(.history, width: .narrow)
        browser.presentGallery(source: "test")
        await world.landSwitcher(at: .gallery)
        world.fold()
        #expect(!world.paneIsOnScreen)
        await world.leave(by: .done)
        #expect(!world.paneIsOnScreen, "no room for it")

        browser.presentGallery(source: "test")
        await world.landSwitcher(at: .gallery)
        world.unfold(CGSize(width: 834, height: 1194))
        #expect(browser.duo.layout?.sidePaneColumn != nil)
        #expect(!world.paneIsOnScreen, "unfolded under the switcher")
        await world.leave(by: .done)
        #expect(world.paneIsOnScreen)
        let column = try #require(browser.duo.layout?.sidePaneColumn)
        #expect(world.paneFrame?.minX == column.minX && world.paneFrame?.width == column.width)
    }

    @Test func aPaneFirstMadeUnderTheSwitcherIsNotBesideIt() async throws {
        let world = try await World.make()
        defer { world.end() }
        let browser = world.browser
        browser.presentGallery(source: "test")
        await world.landSwitcher(at: .gallery)
        browser.sidePaneUI.restore(requested: true, section: .history)
        browser.makeSidePaneIfNeeded().show(.history)
        browser.updateDuoLayout()
        browser.view.layoutIfNeeded()
        #expect(!world.paneIsOnScreen)
        await world.leave(by: .done)
        #expect(world.paneIsOnScreen)
    }

    /// The switcher opens (a key) while a finger is still bringing the pane in: the pane goes back,
    /// and the finger's release opens nothing.
    @Test func anEdgeSwipeStillDownOpensNothingUnderTheSwitcher() async throws {
        let world = try await World.make()
        defer { world.end() }
        let browser = world.browser
        let page = world.pageFrame
        let pan = StubEdgePan()
        pan.stubState = .began
        browser.sidePaneEdgePanChanged(pan)
        pan.stubState = .changed
        pan.travel = -400
        browser.sidePaneEdgePanChanged(pan)
        try #require(world.paneIsOnScreen)

        browser.presentGallery(source: "test")
        await world.landSwitcher(at: .gallery)
        pan.stubState = .ended
        browser.sidePaneEdgePanChanged(pan)
        #expect(!browser.sidePaneUI.isRequested)
        #expect(browser.sidePaneUI.dragColumn == nil)
        #expect(world.pageFrame == page)
        await world.leave(by: .done)
        #expect(!world.paneIsOnScreen)
    }

    /// Folded and unfolded under the switcher, the article is the one that was there, at its
    /// place; folded for good, the pane lets go of it as the switcher leaves.
    @Test func theArticleStaysThroughAFoldUnderTheSwitcher() async throws {
        let world = try await World.make()
        defer { world.end() }
        let browser = world.browser
        try world.openPane(.reader, width: .narrow)
        let reader = try #require(browser.sidePaneUI.controller?.children.compactMap { $0 as? SidePaneReader }.first)
        let profile = try #require(browser.currentTab).profileID
        reader.presenter.prepare(
            pool: browser.session.pool, isPrivate: false, profile: profile, in: reader.view, scrollDelegate: reader
        )
        let article = try #require(reader.presenter.webView)

        browser.presentGallery(source: "test")
        await world.landSwitcher(at: .gallery)
        world.fold()
        world.unfold(CGSize(width: 1194, height: 834))
        #expect(reader.presenter.webView === article)
        world.fold()
        await world.leave(by: .done)
        #expect(reader.presenter.webView == nil, "no room for the pane: the web view goes")
    }

    /// A tab rail on the right stands beyond the pane's column: the pane still leaves the window.
    @Test func thePaneLeavesPastARailOnTheRight() async throws {
        let world = try await World.make()
        defer { world.end() }
        let browser = world.browser
        browser.duo.tabLayout = .right
        world.layout()
        try world.openPane(.history, width: .narrow)
        let column = try #require(browser.duo.layout?.sidePaneColumn)
        try #require(column.maxX < browser.view.bounds.maxX)
        let run = try #require(browser.presentGallery(source: "test", interactive: true))
        browser.setChromeGalleryProgress(1)
        #expect(try #require(world.paneFrame).minX >= browser.view.bounds.maxX)
        run.land(at: .page)
        #expect(world.paneFrame?.minX == column.minX)
    }

    /// A window made narrower under the switcher turns the open sidebar into a drawer over the
    /// bar: never over the switcher.
    @Test func aSidebarThatBecomesADrawerStaysUnderTheSwitcher() async throws {
        let world = try await World.make()
        defer { world.end() }
        let browser = world.browser
        browser.duo.tabLayout = .left
        browser.duo.sidebarRequest = .expanded
        world.layout()
        try #require(browser.duo.layout?.sidebar == .expanded)
        browser.presentGallery(source: "test")
        await world.landSwitcher(at: .gallery)
        world.unfold(CGSize(width: 744, height: 834))
        try #require(browser.duo.layout?.expandedSidebarCoversChrome == true)
        #expect(!browser.duo.isSidebarOverChrome)
        #expect(browser.duo.sidebarScrim == nil)
        await world.leave(by: .done)
        #expect(browser.duo.isSidebarOverChrome, "open over the bar again once the switcher left")
    }

    /// Where the pane stood, the switcher's ground is the same as everywhere else; with nothing
    /// beside the page there is none, and it goes with the switcher.
    @Test(arguments: [true, false])
    func theGroundUnderTheSwitcherIsEven(paneIsOpen: Bool) async throws {
        let world = try await World.make()
        defer { world.end() }
        let browser = world.browser
        if paneIsOpen { try world.openPane(.history, width: .narrow) }
        browser.presentGallery(source: "test")
        await world.landSwitcher(at: .gallery)
        let ground = browser.tabsUI.switcherGround
        #expect((ground != nil) == paneIsOpen)
        if let ground {
            #expect(ground.frame == browser.view.bounds)
            #expect(ground.alpha == 1)
            #expect(ground.backgroundColor == browser.sidePanePageBackground)
        }
        await world.leave(by: .done)
        #expect(browser.tabsUI.switcherGround == nil)
        #expect(ground?.superview == nil)
    }

    /// Over a private tab the ground is Coal, never the page's white; a regular tab picked from
    /// there leaves over its own page's color.
    @Test func theGroundOverAPrivateTabIsCoal() async throws {
        let world = try await World.make()
        defer { world.end() }
        let browser = world.browser
        try world.openPane(.history, width: .narrow)
        browser.show(browser.session.tabs.newTab(url: URL(string: "https://example.com/private")!, isPrivate: true))
        world.layout()
        browser.presentGallery(source: "test")
        let ground = try #require(browser.tabsUI.switcherGround)
        #expect(ground.backgroundColor == Paper.privateBackground)
        // UIKit hands a new view its traits with the next layout.
        ground.updateTraitsIfNeeded()
        #expect(ground.traitCollection.userInterfaceStyle == .dark, "Coal itself, not its light step")
        await world.landSwitcher(at: .gallery)
        browser.galleryOpenTab(world.first)
        #expect(ground.backgroundColor == browser.sidePanePageBackground)
        #expect(browser.currentTab?.isPrivate == false)
        await world.landSwitcher(at: .page)
        #expect(browser.tabsUI.switcherGround == nil)
    }

    // MARK: Helpers

    /// The swipe in from the edge, driven by hand.
    private final class StubEdgePan: UIScreenEdgePanGestureRecognizer {
        var stubState = UIGestureRecognizer.State.possible
        var travel: CGFloat = 0

        override var state: UIGestureRecognizer.State {
            get { stubState }
            set { stubState = newValue }
        }

        override func translation(in view: UIView?) -> CGPoint { CGPoint(x: travel, y: 0) }
        override func velocity(in view: UIView?) -> CGPoint { CGPoint(x: -1000, y: 0) }
    }

    static func first<V: UIView>(_ type: V.Type, in view: UIView) -> V? {
        if let found = view as? V { return found }
        for subview in view.subviews { if let found = first(type, in: subview) { return found } }
        return nil
    }

    /// A browser with three pages in a wide window, Messages' fixtures behind it.
    @MainActor final class World {
        let browser: BrowserViewController
        let window: BrowserWindow
        let first: TabID
        let other: TabID
        let third: TabID
        private let previousModel = MessagesEntry.debugModelOverride
        private let previousService = MessagesEntry.service

        /// Ready as a person finds it: the page drawn (it has a picture to zoom from), no field open.
        /// `other`: the second tab's page, never shown (nothing loads it before a pick).
        static func make(other: URL? = nil) async throws -> World {
            let world = try World(other: other)
            world.browser.tabsUI.isLaunchDone = true
            world.browser.endAddressEditing()
            await world.spin { world.pageHasPicture }
            try #require(world.pageHasPicture)
            try #require(!world.browser.isEditingAddress)
            return world
        }

        private var pageHasPicture: Bool { browser.webContainer.snapshotView(afterScreenUpdates: false) != nil }

        /// A world leaves nothing of its window (its pane, its sidebar) in the test app's scene
        /// (`SceneState`) for a later test to start from.
        private static func forgetKeptState(in scene: UIWindowScene?) {
            guard let scene else { return }
            for key in ["plain.sidePane", "plain.sidebarState"] { SceneState.set("", forKey: key, in: scene.session) }
        }

        private init(other page: URL?) throws {
            MessagesEntry.debugModelOverride = MessagesFixtureModel(.standard)
            MessagesEntry.service = nil
            let database = try AppDatabase.inMemory()
            let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
            let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
            let data = LiveAddressBarData()
            browser = BrowserViewController(
                session: session, data: data, sheets: FeatureSheets(addressBar: data), launch: .search, onLaunchReady: {}
            )
            // Nothing comes back from the scene: a world made in the same turn as the last one ended
            // still read what that one had kept.
            browser.sidePaneUI.didRestore = true
            browser.duo.didRestoreSidebar = true
            browser.loadViewIfNeeded()
            let frame = CGRect(x: 0, y: 0, width: 1194, height: 834)
            if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
                window = BrowserWindow(windowScene: scene)
                window.frame = frame
            } else {
                window = BrowserWindow(frame: frame)
            }
            let tabs = (1...3).map { session.tabs.newTab(url: $0 == 2 && page != nil ? page! : URL(string: "https://example.com/\($0)")!) }
            first = tabs[0].id
            other = tabs[1].id
            third = tabs[2].id
            browser.traitOverrides.horizontalSizeClass = .regular
            browser.traitOverrides.verticalSizeClass = .regular
            window.rootViewController = browser
            window.isHidden = false
            browser.show(tabs[0])
            layout()
        }

        func end() {
            browser.tabsUI.galleryTransition?.cancel()
            browser.sidePaneUI.divider?.cancel(relayout: false)
            browser.settleSidePane()
            browser.sheetUI.driver.jump(to: 0)
            browser.messagesUI.surfaceDriver.jump(to: 0)
            // The window's own: a package test's application lists no connected scene.
            let scene = window.windowScene
            window.isHidden = true
            window.rootViewController = nil
            Self.forgetKeptState(in: scene)
            MessagesEntry.debugModelOverride = previousModel
            MessagesEntry.service = previousService
        }

        func layout() {
            browser.updateTraitsIfNeeded()
            browser.updateDuoLayout()
            browser.view.layoutIfNeeded()
        }

        func openPane(_ section: SidePaneSection, width: SidePaneWidth) throws {
            browser.sidePaneUI.set(restWidth: width, cause: .user)
            try #require(!browser.sidePaneUI.isRequested, "a world starts with no pane")
            try #require(browser.openSidePane(section, cause: .user))
            browser.settleSidePane()
            browser.view.layoutIfNeeded()
        }

        /// The page's web content as laid out, in the window.
        var pageFrame: CGRect { browser.pageClip.convert(browser.pageClip.bounds, to: browser.view) }

        var paneFrame: CGRect? {
            guard let pane = browser.sidePaneUI.controller?.view else { return nil }
            return pane.convert(pane.bounds, to: browser.view)
        }

        /// The pane shows: nothing over it hides it, and it is inside the window.
        var paneIsOnScreen: Bool {
            guard let pane = browser.sidePaneUI.controller?.view, let frame = paneFrame else { return false }
            var view: UIView? = pane
            while let current = view {
                if current.isHidden || current.alpha < 0.01 { return false }
                view = current.superview
            }
            return pane.window != nil && frame.intersects(browser.view.bounds)
        }

        /// A touch in `column` lands in the switcher.
        func switcherTakes(_ column: CGRect) -> Bool {
            guard let gallery = browser.tabsUI.gallery?.view,
                  let hit = browser.view.hitTest(CGPoint(x: column.midX, y: column.midY), with: nil) else { return false }
            return hit.isDescendant(of: gallery)
        }

        /// The run to `end` is over, at once.
        func landSwitcher(at end: TabGalleryTransition.End) async {
            if let run = browser.tabsUI.galleryTransition { return run.land(at: end) }
            // It fades: its own end hides the page's bar, or takes the switcher away.
            await spin { end == .gallery ? browser.chromeGlass.isHidden : !browser.isShowingGallery }
        }

        func leave(by way: WayOut) async {
            switch way {
            case .done: browser.tabsButtonTapped()
            case .card: browser.galleryOpenTab(first)
            case .otherCard: browser.galleryOpenTab(other)
            case .emptySpace: browser.leaveGalleryWithoutChoice()
            case .key: browser.perform(.dismiss)
            }
            if browser.tabsUI.galleryTransition != nil {
                await landSwitcher(at: .page)
            } else {
                await spin { !browser.isShowingGallery }
            }
            browser.view.layoutIfNeeded()
        }

        func fold() {
            browser.traitOverrides.horizontalSizeClass = .compact
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            window.layoutIfNeeded()
            layout()
        }

        func unfold(_ size: CGSize) {
            browser.traitOverrides.horizontalSizeClass = .regular
            window.frame = CGRect(origin: .zero, size: size)
            window.layoutIfNeeded()
            layout()
        }

        /// Lets the main queue run until `condition` holds, for 15 seconds at most: a fade ends
        /// there, so waiting never blocks it.
        func spin(until condition: () -> Bool) async {
            let limit = Date(timeIntervalSinceNow: 15)
            while !condition(), Date() < limit {
                await withCheckedContinuation { (next: CheckedContinuation<Void, Never>) in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { next.resume() }
                }
            }
        }
    }
}
#endif
