#if canImport(UIKit)
import BrowserCore
@testable import DesignSystem
@testable import FeatureUI
@testable import ShellUI
@testable import Storage
@testable import TabGalleryUI
import Testing
import UIKit

/// While the tab switcher shows nothing stands beside it (owner, 2026-12-22): the side pane is put
/// away, not closed, and is back as it was when the switcher leaves, however it leaves.
@MainActor
@Suite(.serialized) struct SwitcherNoPaneTests {
    /// The ways out of the switcher that a person has.
    enum WayOut: CaseIterable { case done, card, otherCard, emptySpace, key }

    @Test(arguments: SidePaneSection.allCases, [SidePaneWidth.narrow, .half, .wide])
    func thePaneIsPutAwayAndComesBackAsItWas(section: SidePaneSection, width: SidePaneWidth) throws {
        for way in WayOut.allCases {
            let world = try World()
            defer { world.end() }
            let browser = world.browser
            try world.openPane(section, width: width)
            let shownWidth = browser.sidePaneUI.restWidth
            let column = try #require(browser.duo.layout?.sidePaneColumn)
            let page = world.pageFrame
            let pane = try #require(browser.sidePaneUI.controller)
            #expect(world.paneIsOnScreen)

            browser.presentGallery(source: "test")
            world.landSwitcher(at: .gallery)
            #expect(browser.isShowingGallery)
            #expect(!world.paneIsOnScreen, "\(way): nothing of the pane beside the switcher")
            #expect(world.switcherTakes(column), "\(way): the pane's column is the switcher's")
            #expect(browser.sidePaneUI.isRequested, "put away, not closed")
            #expect(world.pageFrame == page, "the page is not laid out again")

            world.leave(by: way)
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
    func atFullWidthTheSwitcherIsOverThePaneAndGoesBackToIt(section: SidePaneSection) throws {
        let world = try World()
        defer { world.end() }
        let browser = world.browser
        try world.openPane(section, width: .narrow)
        browser.sidePaneUI.set(takesOver: true, cause: .user)
        browser.updateDuoLayout()
        browser.view.layoutIfNeeded()
        let column = try #require(browser.duo.layout?.sidePaneColumn)
        #expect(browser.duo.layout?.sidePaneTakesOver == true)

        browser.presentGallery(source: "test")
        world.landSwitcher(at: .gallery)
        #expect(world.switcherTakes(column))
        #expect(browser.sidePaneUI.stage?.isUserInteractionEnabled == false, "nothing in it takes the keys' focus")

        world.leave(by: .done)
        #expect(browser.duo.layout?.sidePaneTakesOver == true)
        #expect(world.paneIsOnScreen)
        #expect(browser.sidePaneUI.stage?.isUserInteractionEnabled == true)
    }

    /// One motion: the pane is as far out as the switcher is in, under a finger too.
    @Test func thePaneFollowsTheSwitchersProgress() throws {
        let world = try World()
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
            #expect(abs(stage.transform.tx - browser.sidePaneTravel(column) * progress) < 0.01)
            #expect(!stage.isHidden)
        }
        run.land(at: .page)
        #expect(!browser.isShowingGallery)
        #expect(world.paneIsOnScreen)
        #expect(stage.transform == .identity)
    }

    /// Turned around on its way in (a tap on the moving page), the pane turns with it.
    @Test func aSwitcherTurnedAroundBringsThePaneBack() throws {
        let world = try World()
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

    @Test func aPaneStillOpeningRestsBeforeTheSwitcherOpens() throws {
        let world = try World()
        defer { world.end() }
        let browser = world.browser
        #expect(browser.openSidePane(.history, cause: .user))
        browser.presentGallery(source: "test")
        #expect(!browser.sidePaneUI.isAnimating)
        world.landSwitcher(at: .gallery)
        #expect(!world.paneIsOnScreen)
        world.leave(by: .done)
        #expect(world.paneIsOnScreen)
        #expect(browser.sidePaneUI.controller?.view.transform == .identity)
    }

    /// Nothing opens, closes or resizes a pane out of sight.
    @Test func noWayInWhileTheSwitcherShows() throws {
        let world = try World()
        defer { world.end() }
        let browser = world.browser
        try world.openPane(.history, width: .narrow)
        #expect(!browser.sidePaneKeyCommands().isEmpty)
        browser.presentGallery(source: "test")
        world.landSwitcher(at: .gallery)
        #expect(browser.sidePaneKeyCommands().isEmpty)
        #expect(!browser.canPerformAction(#selector(BrowserViewController.sidePaneKeyToggle), withSender: nil))
        #expect(!browser.sidePaneDividerMayAct)
        #expect(!browser.allowsShortcut(.history))
        world.leave(by: .done)

        browser.closeSidePane(animated: false, cause: .user)
        browser.presentGallery(source: "test")
        world.landSwitcher(at: .gallery)
        #expect(!browser.sidePaneSwipeMayBegin)
        #expect(browser.sidePaneKeyCommands().isEmpty)
    }

    /// A message's notice or link: the switcher leaves, then Messages shows, over whatever section
    /// the pane had, open or closed.
    @Test(arguments: [true, false])
    func messagesAskedForLeavesTheSwitcherFirst(paneWasOpen: Bool) throws {
        let world = try World()
        defer { world.end() }
        let browser = world.browser
        if paneWasOpen { try world.openPane(.history, width: .narrow) }
        browser.presentGallery(source: "test")
        world.landSwitcher(at: .gallery)

        browser.openMessagesFromNotification(conversationID: MessagesFixtureModel.Conversation.ana.uuidString, cause: .user)
        world.spin { !browser.isShowingGallery && !browser.sidePaneUI.isAnimating }
        #expect(!browser.isShowingGallery)
        #expect(browser.isMessagesInPane)
        #expect(world.paneIsOnScreen)
        #expect(browser.sidePaneUI.controller?.messages?.openConversation == MessagesFixtureModel.Conversation.ana)
        #expect(browser.sidePaneUI.controller?.messages?.isShown == true)
    }

    /// The chat is out of sight: it marks nothing read, its keyboard goes and its draft stays.
    @Test func theChatRestsAndKeepsItsDraft() throws {
        let world = try World()
        defer { world.end() }
        let browser = world.browser
        try world.openPane(.messages, width: .narrow)
        let messages = try #require(browser.sidePaneUI.controller?.messages)
        messages.open(MessagesFixtureModel.Conversation.ana, animated: false)
        browser.view.layoutIfNeeded()
        let composer = try #require(messages.openConversationControllerForTests?.composer)
        let field = try #require(Self.first(UITextView.self, in: composer))
        field.text = "Half a thought"
        field.becomeFirstResponder()
        #expect(messages.isShown)

        browser.presentGallery(source: "test")
        #expect(!field.isFirstResponder)
        #expect(!messages.isShown)
        world.landSwitcher(at: .gallery)
        browser.updateDuoLayout()
        #expect(!messages.isShown, "a layout pass never marks it on screen")

        world.leave(by: .done)
        #expect(messages.isShown)
        #expect(messages.openConversation == MessagesFixtureModel.Conversation.ana)
        #expect(field.text == "Half a thought")
    }

    /// A fold, an unfold or a resize under the switcher: never beside the cards, and back only
    /// where it fits.
    @Test func thePaneComesBackOnlyWhereItFits() throws {
        let world = try World()
        defer { world.end() }
        let browser = world.browser
        try world.openPane(.history, width: .narrow)
        browser.presentGallery(source: "test")
        world.landSwitcher(at: .gallery)
        world.fold()
        #expect(!world.paneIsOnScreen)
        world.leave(by: .done)
        #expect(!world.paneIsOnScreen, "no room for it")

        browser.presentGallery(source: "test")
        world.landSwitcher(at: .gallery)
        world.unfold(CGSize(width: 834, height: 1194))
        #expect(browser.duo.layout?.sidePaneColumn != nil)
        #expect(!world.paneIsOnScreen, "unfolded under the switcher")
        world.leave(by: .done)
        #expect(world.paneIsOnScreen)
        let column = try #require(browser.duo.layout?.sidePaneColumn)
        #expect(world.paneFrame == column)
    }

    @Test func aPaneFirstMadeUnderTheSwitcherIsNotBesideIt() throws {
        let world = try World()
        defer { world.end() }
        let browser = world.browser
        browser.presentGallery(source: "test")
        world.landSwitcher(at: .gallery)
        browser.sidePaneUI.restore(requested: true, section: .history)
        browser.makeSidePaneIfNeeded().show(.history)
        browser.updateDuoLayout()
        browser.view.layoutIfNeeded()
        #expect(!world.paneIsOnScreen)
        world.leave(by: .done)
        #expect(world.paneIsOnScreen)
    }

    // MARK: Helpers

    static func first<V: UIView>(_ type: V.Type, in view: UIView) -> V? {
        if let found = view as? V { return found }
        for subview in view.subviews { if let found = first(type, in: subview) { return found } }
        return nil
    }

    /// A browser with three pages in a wide window, Messages' fixtures behind it.
    @MainActor final class World {
        let browser: BrowserViewController
        let window: BrowserWindow
        private let first: TabID
        private let other: TabID
        private let previousModel = MessagesEntry.debugModelOverride
        private let previousService = MessagesEntry.service

        init() throws {
            MessagesEntry.debugModelOverride = MessagesFixtureModel(.standard)
            MessagesEntry.service = nil
            let database = try AppDatabase.inMemory()
            let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
            let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
            let data = LiveAddressBarData()
            browser = BrowserViewController(
                session: session, data: data, sheets: FeatureSheets(addressBar: data), launch: .search, onLaunchReady: {}
            )
            browser.loadViewIfNeeded()
            let frame = CGRect(x: 0, y: 0, width: 1194, height: 834)
            if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
                window = BrowserWindow(windowScene: scene)
                window.frame = frame
            } else {
                window = BrowserWindow(frame: frame)
            }
            let tabs = (1...3).map { session.tabs.newTab(url: URL(string: "https://example.com/\($0)")!) }
            first = tabs[0].id
            other = tabs[1].id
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
            window.isHidden = true
            window.rootViewController = nil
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
        func landSwitcher(at end: TabGalleryTransition.End) {
            if let run = browser.tabsUI.galleryTransition { return run.land(at: end) }
            // It fades: put it where its fade ends.
            browser.setChromeHiddenForGallery(end == .gallery, animated: false)
        }

        func leave(by way: WayOut) {
            switch way {
            case .done: browser.tabsButtonTapped()
            case .card: browser.galleryOpenTab(first)
            case .otherCard: browser.galleryOpenTab(other)
            case .emptySpace: browser.leaveGalleryWithoutChoice()
            case .key: browser.perform(.dismiss)
            }
            if browser.tabsUI.galleryTransition != nil {
                landSwitcher(at: .page)
            } else {
                spin { !browser.isShowingGallery }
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

        /// Runs the main run loop until `condition` holds, for 5 seconds at most.
        func spin(until condition: () -> Bool) {
            let limit = Date(timeIntervalSinceNow: 5)
            while !condition(), Date() < limit { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
        }
    }
}
#endif
