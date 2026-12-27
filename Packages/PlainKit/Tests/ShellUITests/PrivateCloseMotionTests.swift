#if os(iOS)
import BrowserCore
@testable import DesignSystem
@testable import FeatureUI
import Foundation
@testable import ShellUI
import Storage
@testable import TabGalleryUI
import Testing
import UIKit
@testable import WebEngine

/// Closing a tab moves the same in private mode as in regular mode (owner, 2026-12-22: on the Duo
/// and the iPad a private close read as a fade). The window keeps its mode for the whole close, so
/// the strip and the sidebar play the close instead of swapping their list for the other mode's,
/// and the page leaves as a card with no mode crossfade over it. A real change of mode still
/// crossfades.
@MainActor @Suite(.serialized, .ownMotion, .timeLimit(.minutes(2)))
struct PrivateCloseMotionTests {
    /// What a close did to the screen, compared between the two modes.
    private struct Outcome: Equatable {
        var modeSwaps = 0
        /// How often the row was laid out again for the close.
        var rowReloads = 0
        var modeCovers = 0
        var pageCovers = 0
        var staysInMode = false
        var tabsLeft = 0
    }

    private enum Close: CaseIterable {
        case shownTab, otherTab, lastTab, others, split
    }

    @Test(arguments: [TabLayout.above, .left])
    func aPrivateCloseMovesAsARegularOne(layout: TabLayout) async throws {
        for close in Close.allCases {
            let regular = try await outcome(of: close, private: false, layout: layout)
            let hidden = try await outcome(of: close, private: true, layout: layout)
            #expect(regular.modeSwaps == 0 && regular.modeCovers == 0 && regular.staysInMode, "\(close), regular: \(regular)")
            #expect(hidden == regular, "\(close): private \(hidden), regular \(regular)")
        }
    }

    /// Close All from the switcher: the mode under the cards never changes either.
    @Test func closeAllKeepsTheMode() async throws {
        for isPrivate in [false, true] {
            let (browser, window) = try await Self.makeHost(layout: .above)
            defer { Self.tearDown(browser, in: window) }
            Self.open(3, private: isPrivate, in: browser)
            await Self.settle(browser)
            let strip = try #require(browser.duo.strip)
            let before = strip.modeSwaps
            browser.galleryCloseAll(private: isPrivate, profile: browser.session.tabs.activeProfile)
            #expect(strip.modeSwaps == before, "private \(isPrivate)")
            #expect(browser.showsPrivateMode == isPrivate)
            #expect(browser.tabsUI.closingMode == nil, "nothing is held once the close is done")
        }
    }

    /// The chrome never passes through the other mode during a close: the lock, the field and the
    /// lists all read it.
    @Test func theModeHoldsWithNoTabOnScreen() async throws {
        let (browser, window) = try await Self.makeHost(layout: .above)
        defer { Self.tearDown(browser, in: window) }
        Self.open(2, private: true, in: browser)
        await Self.settle(browser)
        let tab = try #require(browser.currentTab)
        browser.tabsUI.closingMode = true
        browser.clearPage()
        #expect(browser.currentTab == nil)
        #expect(browser.showsPrivateMode && browser.pill.isPrivateTint && browser.data.isPrivate)
        browser.endClosingMode()
        #expect(!browser.showsPrivateMode && !browser.pill.isPrivateTint, "with no tab and no close, nothing is private")
        browser.show(tab)
        #expect(browser.showsPrivateMode)
    }

    /// A private page's picture never outlives private mode or the front: a closing pane's goes with
    /// a change of mode and as the app leaves, as the page's own cover does.
    @Test(arguments: [true, false])
    func aClosingPrivatePanesPictureNeverStays(leavingApp: Bool) async throws {
        let (browser, window) = try await Self.makeHost(layout: .above)
        defer { Self.tearDown(browser, in: window) }
        let regular = Self.open(1, private: false, in: browser)
        let hidden = Self.open(2, private: true, in: browser)
        browser.openInOtherPane(hidden[0], cause: .user)
        await Self.settle(browser)
        browser.closeTab(try #require(browser.currentTab), offer: .toast)
        #expect(Self.panePictures(browser) == 1, "the closed half leaves as a picture")
        if leavingApp { browser.privateSceneWillResignActive() } else { browser.show(regular[0]) }
        #expect(Self.panePictures(browser) == 0)
        #expect(browser.tabsUI.closeCovers.count == 0)
        if leavingApp { browser.privateSceneDidBecomeActive() }
    }

    /// Under the private shield a close takes no picture: the last private tab takes the shield
    /// down with it, and the picture would show what the lock hid.
    @Test func aCloseUnderTheShieldTakesNoPicture() async throws {
        let (browser, window) = try await Self.makeHost(layout: .above)
        defer { Self.tearDown(browser, in: window) }
        let tab = try #require(Self.open(1, private: true, in: browser).first)
        await Self.settle(browser)
        browser.privateLockUI.shield = PrivateShield()
        browser.closeTab(tab, offer: .undoOnly)
        #expect(browser.tabsUI.closeCovers.count == 0)
        #expect(browser.showsPrivateMode, "the window stays private")
    }

    /// Into private and out of it: the lists swap in their crossfade, once each way, and the page
    /// area crossfades from its picture, where it does not fold (`ModeFoldTests`).
    @Test(arguments: [TabLayout.above, .left])
    func aRealChangeOfModeStillCrossfades(layout: TabLayout) async throws {
        Motion.debugPlaysPaper = false
        defer { Motion.debugPlaysPaper = nil }
        let (browser, window) = try await Self.makeHost(layout: layout)
        defer { Self.tearDown(browser, in: window) }
        let regular = Self.open(2, private: false, in: browser)
        await Self.settle(browser)
        for (isPrivate, step) in [(true, "in"), (false, "out")] {
            let before = Self.modeSwaps(browser)
            if isPrivate { Self.open(1, private: true, in: browser) } else { browser.show(regular[0]) }
            #expect(Self.modeSwaps(browser) == before + 1, "\(step): the list swaps once")
            #expect(Self.modeCovers(browser) == 1, "\(step): the page area crossfades")
            #expect(browser.showsPrivateMode == isPrivate)
            browser.dropModeCrossfades()
            await Self.settle(browser)
        }
    }

    // MARK: Steps

    private func outcome(of close: Close, private isPrivate: Bool, layout: TabLayout) async throws -> Outcome {
        let (browser, window) = try await Self.makeHost(layout: layout)
        defer { Self.tearDown(browser, in: window) }
        let tabs = Self.open(close == .lastTab ? 1 : 4, private: isPrivate, in: browser)
        if close == .split {
            #expect(browser.canSplit)
            browser.openInOtherPane(tabs[2], cause: .user)
        }
        await Self.settle(browser)
        browser.dropModeCrossfades()
        #expect(browser.showsPrivateMode == isPrivate)
        // Counted on the lists on screen now too: the row leaves with the last tab, its count with it.
        let lists = Self.lists(browser)
        let swaps = Self.modeSwaps(lists)
        let strip = browser.duo.strip
        let reloads = strip?.reloadApplies ?? 0
        switch close {
        case .shownTab, .lastTab: browser.closeTab(try #require(browser.currentTab), offer: .toast)
        case .otherTab: browser.closeTab(tabs[0], offer: .toast)
        case .others:
            // The tab on screen closes: the kept one takes its place.
            browser.closeOtherTabs(
                besides: tabs[0], confirmed: browser.session.tabs.closeOthersTargets(keeping: tabs[0].id), offer: .toast, source: "test"
            )
        case .split:
            let split = try #require(browser.session.tabs.shownSplit)
            browser.closeSplit(split.id, offer: .toast)
        }
        #expect(browser.tabsUI.closingMode == nil, "nothing is held once the close is done")
        var outcome = Outcome()
        outcome.modeCovers = Self.modeCovers(browser)
        outcome.pageCovers = browser.tabsUI.closeCovers.count
        // The tabs-changed pass of the next turn counts too.
        await Self.settle(browser)
        let added = Self.lists(browser).filter { list in !lists.contains { $0 === list } }
        outcome.modeSwaps = Self.modeSwaps(lists + added) - swaps
        outcome.rowReloads = (strip?.reloadApplies ?? 0) - reloads
        outcome.staysInMode = browser.showsPrivateMode == isPrivate && browser.currentTab?.isPrivate == isPrivate
        outcome.tabsLeft = browser.session.tabs.userTabCount(private: isPrivate)
        return outcome
    }

    @discardableResult
    private static func open(_ count: Int, private isPrivate: Bool, in browser: BrowserViewController) -> [Tab] {
        (0..<count).map { index in
            let tab = browser.session.tabs.newTab(url: URL(string: "https://example.invalid/\(index)")!, isPrivate: isPrivate)
            browser.show(tab)
            return tab
        }
    }

    private static func modeSwaps(_ browser: BrowserViewController) -> Int { modeSwaps(lists(browser)) }

    private static func modeSwaps(_ lists: [UIViewController]) -> Int {
        lists.reduce(0) { $0 + (($1 as? TabStripViewController)?.modeSwaps ?? ($1 as? SideTabsViewController)?.modeSwaps ?? 0) }
    }

    /// The tab lists on screen: the row, the sidebar.
    private static func lists(_ browser: BrowserViewController) -> [UIViewController] {
        [browser.duo.strip, browser.duo.sidebar].compactMap { $0 }
    }

    private static func modeCovers(_ browser: BrowserViewController) -> Int {
        browser.view.subviews.count { $0.tag == BrowserViewController.modeCoverTag }
    }

    private static func panePictures(_ browser: BrowserViewController) -> Int {
        browser.panes.view.subviews.count { $0.tag == BrowserViewController.panePictureTag }
    }

    /// Lets the tabs-changed pass (the next main-actor turn) and the layout after it run.
    private static func settle(_ browser: BrowserViewController) async {
        for _ in 0..<3 {
            await Task.yield()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        browser.view.layoutIfNeeded()
    }

    // MARK: Host

    /// A window of the Duo's inner size with the tab list on screen, past its launch.
    private static func makeHost(layout: TabLayout) async throws -> (browser: BrowserViewController, window: UIWindow) {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let browser = BrowserViewController(
            session: session, data: data, sheets: FeatureSheets(addressBar: data), launch: .search, onLaunchReady: {}
        )
        // Nothing comes back from the test app's scene: a side pane another suite left open there leaves
        // the sidebar no room to open, and no split.
        browser.sidePaneUI.didRestore = true
        browser.duo.didRestoreSidebar = true
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1100, height: 800))
        window.traitOverrides.horizontalSizeClass = .regular
        window.traitOverrides.verticalSizeClass = .regular
        browser.traitOverrides.horizontalSizeClass = .regular
        browser.traitOverrides.verticalSizeClass = .regular
        window.rootViewController = browser
        window.makeKeyAndVisible()
        window.updateTraitsIfNeeded()
        browser.updateTraitsIfNeeded()
        // Said here, as in `ModeFoldTests`: these tests hang on nothing the simulator answers.
        stores.privateLock.owner = DeviceOwner(arguments: ["-PlainPrivateLock", "noPasscode"])
        _ = await session.tabs.restoreSession()
        browser.tabsUI.isLaunchDone = true
        browser.duo.tabLayout = layout
        // The list shows whatever its count, so a close to the last tab has one to move.
        browser.updateDuoLayout()
        browser.view.layoutIfNeeded()
        return (browser, window)
    }

    private static func tearDown(_ browser: BrowserViewController, in window: UIWindow) {
        browser.sheetUI.driver.stop()
        browser.tabsUI.closeCovers.removeAll()
        browser.tabsUI.toast.hide(animated: false)
        browser.pill.textField.resignFirstResponder()
        window.isHidden = true
        window.rootViewController = nil
    }
}
#endif
