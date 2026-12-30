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

/// The window keeps its mode for the whole close, so the strip and the sidebar play the close
/// instead of swapping their list for the other mode's, and no mode crossfade lies over the leaving
/// page.
@MainActor @Suite(.serialized, .ownMotion, .timeLimit(.minutes(2)))
struct PrivateCloseMotionTests {
    /// Compared between the two modes.
    private struct Outcome: Equatable {
        var modeSwaps = 0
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

    /// The mode under the cards never changes either.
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

    /// The lock, the field and the lists all read the mode.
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

    /// A closing pane's picture goes with a change of mode and as the app leaves.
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

    /// The last private tab takes the shield down with it, and a picture would show what the lock
    /// hid.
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

    /// Where it does not fold (`ModeFoldTests`).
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
        // The row leaves with the last tab, its count with it.
        let lists = Self.lists(browser)
        let swaps = Self.modeSwaps(lists)
        let strip = browser.duo.strip
        let reloads = strip?.reloadApplies ?? 0
        switch close {
        case .shownTab, .lastTab: browser.closeTab(try #require(browser.currentTab), offer: .toast)
        case .otherTab: browser.closeTab(tabs[0], offer: .toast)
        case .others:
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

    /// The row and the sidebar.
    private static func lists(_ browser: BrowserViewController) -> [UIViewController] {
        [browser.duo.strip, browser.duo.sidebar].compactMap { $0 }
    }

    private static func modeCovers(_ browser: BrowserViewController) -> Int {
        browser.view.subviews.count { $0.tag == BrowserViewController.modeCoverTag }
    }

    private static func panePictures(_ browser: BrowserViewController) -> Int {
        browser.panes.view.subviews.count { $0.tag == BrowserViewController.panePictureTag }
    }

    /// The tabs-changed pass comes on the next main-actor turn.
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

    /// Past its launch.
    private static func makeHost(layout: TabLayout) async throws -> (browser: BrowserViewController, window: UIWindow) {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let browser = BrowserViewController(
            session: session, data: data, sheets: FeatureSheets(addressBar: data), launch: .search, onLaunchReady: {}
        )
        // A side pane another suite left open in the test app's scene leaves the sidebar no room,
        // and no split.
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
        // So nothing hangs on what the simulator answers.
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
